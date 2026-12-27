package com.network.proxy.plugin

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Resources
import android.graphics.Path
import android.graphics.Rect
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import org.json.JSONObject

/**
 * MCP Accessibility Service
 *
 * Provides UI automation capabilities for MCP (Model Context Protocol) integration:
 * - Dump UI hierarchy (accessibility tree)
 * - Perform tap, swipe, and gesture actions
 * - Set text on focused elements
 * - Execute global actions (home, back, recents, power, menu)
 * - Take screenshots (via root)
 *
 * This service can work with either:
 * 1. Android Accessibility Service (no root required)
 * 2. Root (su) commands as fallback
 */
class McpAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile
        var instance: McpAccessibilityService? = null
            private set

        @Volatile
        var currentPackage: String = ""

        @Volatile
        var currentClassName: String = ""

        fun isRunning(): Boolean = instance != null
    }

    private val resourceCache = mutableMapOf<String, Resources?>()

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    /**
     * 系统把无障碍服务关掉（被厂商策略 / 用户 / 系统清理）时会回调这里。
     * 返回 true 表示「以后还能 unbind/rebind」；同时通知守护延迟把开关写回去。
     */
    override fun onUnbind(intent: Intent?): Boolean {
        instance = null
        runCatching { AccessibilityGuard.onServiceUnbound(applicationContext) }
        return true
    }

    override fun onRebind(intent: Intent?) {
        super.onRebind(intent)
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event != null && event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            event.packageName?.let { pkg ->
                currentPackage = pkg.toString()
                // vivo/iQOO 等厂商会在 QQ/微信切到前台时关闭无障碍开关：提前预约一次复查。
                runCatching { AccessibilityGuard.onWatchedAppForeground(applicationContext, currentPackage) }
            }
            event.className?.let { currentClassName = it.toString() }
        }
    }

    override fun onInterrupt() {}

    /**
     * Dump the current UI hierarchy as a JSONArray.
     * @param clickableOnly if true, only include clickable elements
     * @param packageFilter if non-null, only include elements from this package
     * @return JSONArray of UI element JSONObjects
     */
    fun dumpUi(
        clickableOnly: Boolean,
        packageFilter: String?,
        compact: Boolean = true,
        withResId: Boolean = false
    ): String {
        val root = rootInActiveWindow ?: return JSONArray().toString()
        val jsonArray = JSONArray()
        traverseNode(root, jsonArray, clickableOnly, packageFilter, compact, withResId)
        root.recycle()
        return jsonArray.toString()
    }

    /**
     * 读指定 display 的窗口树。
     *
     * 虚拟屏不是默认屏，`rootInActiveWindow` 只覆盖用户当前操作的那块屏，
     * 所以读不到虚拟屏里的控件 —— 这是「虚拟屏无法自动化」的主要限制。
     * `AccessibilityService.getWindows()` 能拿到所有 display 的窗口，
     * 按 `AccessibilityWindowInfo.displayId` 过滤即可把虚拟屏的树读出来（API 30+）。
     */
    fun dumpUiForDisplay(
        displayId: Int,
        clickableOnly: Boolean,
        packageFilter: String?,
        compact: Boolean = true,
        withResId: Boolean = false
    ): String {
        val jsonArray = JSONArray()
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.R) {
            return jsonArray.toString()
        }
        try {
            for (window in windows) {
                if (window.displayId != displayId) continue
                val root = window.root ?: continue
                traverseNode(root, jsonArray, clickableOnly, packageFilter, compact, withResId)
                root.recycle()
            }
        } catch (e: Throwable) {
            android.util.Log.w("ProxyPin", "dumpUiForDisplay($displayId) failed", e)
        }
        return jsonArray.toString()
    }

    /**
     * 把文字写进**指定 display** 上当前聚焦的输入框（虚拟屏也支持）。
     *
     * `input text` 只支持 ASCII，中文/emoji 直接丢；走无障碍的 ACTION_SET_TEXT 则没有这个限制，
     * 这是「虚拟屏上没法输入中文」的解法。
     */
    fun setTextForDisplay(displayId: Int, text: String): Boolean {
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.R) return false
        try {
            for (window in windows) {
                if (window.displayId != displayId) continue
                val root = window.root ?: continue
                var target = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                if (target == null) target = findFirstEditable(root)
                if (target != null) {
                    val args = Bundle()
                    args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
                    val ok = target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
                    if (target !== root) target.recycle()
                    root.recycle()
                    // 该窗口里 SET_TEXT 没成功（比如命中的是不可编辑的焦点节点）：
                    // 继续看下一个窗口，别直接返回 false 让调用方误以为整个虚拟屏不能输入
                    if (ok) return true
                    continue
                }
                root.recycle()
            }
        } catch (e: Throwable) {
            android.util.Log.w("ProxyPin", "setTextForDisplay($displayId) failed", e)
        }
        return false
    }

    /** 深度优先找第一个可编辑节点（有些输入框不暴露 FOCUS_INPUT） */
    private fun findFirstEditable(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
        if (node.isEditable) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val found = findFirstEditable(child)
            if (found != null) {
                // found 可能就是 child 本身（isEditable 直接返回），那种情况不能回收
                if (found !== child) child.recycle()
                return found
            }
            child.recycle()
        }
        return null
    }

    /**
     * Set text on the currently focused element.
     * @param text the text to set
     * @return true if successful
     */
    fun setText(text: String): Boolean {
        val root = rootInActiveWindow ?: return false
        val focused = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (focused != null) {
            val args = Bundle()
            args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            val result = focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            focused.recycle()
            root.recycle()
            return result
        }
        root.recycle()
        return false
    }

    /**
     * Perform a global action (home, back, recents, etc.).
     * @param action keycode: 3=HOME, 4=BACK, 26=POWER, 82=MENU, 187=RECENTS
     * @return true if successful
     */
    fun performGlobalActionByKeycode(keycode: Int): Boolean {
        val globalAction = when (keycode) {
            3 -> GLOBAL_ACTION_HOME
            4 -> GLOBAL_ACTION_BACK
            26 -> GLOBAL_ACTION_POWER_DIALOG
            187 -> GLOBAL_ACTION_RECENTS
            // MENU(82) 无对应 AccessibilityService 全局动作，返回 false 由调用方走 root 降级
            else -> return false
        }
        return performGlobalAction(globalAction)
    }

    /**
     * Perform a tap gesture at the given coordinates.
     * @param x x coordinate
     * @param y y coordinate
     * @param callback called with true/false on completion
     */
    fun tap(x: Int, y: Int, callback: (Boolean) -> Unit) {
        val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, 50))
            .build()
        dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(gesture: GestureDescription?) { callback(true) }
            override fun onCancelled(gesture: GestureDescription?) { callback(false) }
        }, null)
    }

    /**
     * Perform a click (tap with duration) at the given coordinates.
     * @param x x coordinate
     * @param y y coordinate
     * @param duration press duration in ms
     * @param callback called with true/false on completion
     */
    fun click(x: Int, y: Int, duration: Long, callback: (Boolean) -> Unit) {
        val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, duration))
            .build()
        dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(gesture: GestureDescription?) { callback(true) }
            override fun onCancelled(gesture: GestureDescription?) { callback(false) }
        }, null)
    }

    /**
     * Perform a swipe gesture from (x1,y1) to (x2,y2).
     * @param x1 start x
     * @param y1 start y
     * @param x2 end x
     * @param y2 end y
     * @param duration swipe duration in ms
     * @param callback called with true/false on completion
     */
    fun swipe(x1: Int, y1: Int, x2: Int, y2: Int, duration: Long, callback: (Boolean) -> Unit) {
        val path = Path().apply {
            moveTo(x1.toFloat(), y1.toFloat())
            lineTo(x2.toFloat(), y2.toFloat())
        }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, duration))
            .build()
        dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(gesture: GestureDescription?) { callback(true) }
            override fun onCancelled(gesture: GestureDescription?) { callback(false) }
        }, null)
    }

    /**
     * Convert an AccessibilityNodeInfo to a JSONObject.
     */
    private fun nodeToJson(node: AccessibilityNodeInfo, withResId: Boolean = false): JSONObject? {
        val rect = Rect()
        node.getBoundsInScreen(rect)
        if (rect.width() <= 0 || rect.height() <= 0) return null

        val json = JSONObject()
        val viewIdResourceName = node.viewIdResourceName ?: ""

        json.put("text", node.text?.toString() ?: "")
        json.put("contentDesc", node.contentDescription?.toString() ?: "")
        json.put("resourceId", viewIdResourceName)
        // resId（0x7f080123 这种 hex）对自动化没价值，而算它要对每个节点调一次
        // Resources.getIdentifier —— 一屏几百个节点时这比遍历本身还贵。默认不算。
        if (withResId) json.put("resId", resolveResourceIdCached(viewIdResourceName))
        json.put("className", node.className?.toString() ?: "")
        json.put("packageName", node.packageName?.toString() ?: "")
        json.put("clickable", node.isClickable)
        json.put("enabled", node.isEnabled)
        json.put("focusable", node.isFocusable)
        json.put("scrollable", node.isScrollable)
        json.put("bounds", "[${rect.left},${rect.top}][${rect.right},${rect.bottom}]")
        json.put("centerX", rect.centerX())
        json.put("centerY", rect.centerY())
        return json
    }

    /**
     * Recursively traverse the accessibility tree and collect nodes.
     */
    private fun traverseNode(
        node: AccessibilityNodeInfo,
        jsonArray: JSONArray,
        clickableOnly: Boolean,
        packageFilter: String?,
        compact: Boolean = true,
        withResId: Boolean = false
    ) {
        val shouldInclude = if (packageFilter != null) {
            node.packageName?.toString() == packageFilter
        } else {
            true
        }

        if (shouldInclude) {
            if (!clickableOnly || node.isClickable) {
                // compact：只保留「对判断界面有用」的节点。一屏通常 300~800 个节点，其中大半是
                // 纯布局容器（无文字、不可点、不可滚），它们把 JSON 撑到几百 KB、模型读一遍几千
                // token，却没有任何信息量。跳过节点但仍然继续往子树里走。
                val informative = !compact || node.isClickable || node.isScrollable ||
                    node.isEditable || node.isChecked || node.isSelected ||
                    !node.text.isNullOrEmpty() || !node.contentDescription.isNullOrEmpty()
                if (informative) nodeToJson(node, withResId)?.let { jsonArray.put(it) }
            }
        }

        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            traverseNode(child, jsonArray, clickableOnly, packageFilter, compact, withResId)
            child.recycle()
        }
    }

    /** resolveResourceId 的结果缓存：同一个界面里同名 id 会重复出现几十次 */
    private val resIdCache = HashMap<String, String>()

    private fun resolveResourceIdCached(resourceId: String): String {
        if (resourceId.isEmpty()) return ""
        resIdCache[resourceId]?.let { return it }
        val hex = try {
            resolveResourceId(resourceId)
        } catch (e: Throwable) {
            ""
        }
        if (resIdCache.size > 800) resIdCache.clear()
        resIdCache[resourceId] = hex
        return hex
    }

    /**
     * Resolve a resource ID string to a hex resource identifier.
     * e.g. "com.example.app:id/button1" -> "0x7f080123"
     */
    private fun resolveResourceId(resourceId: String): String {
        if (resourceId.isEmpty()) return ""

        val colonIndex = resourceId.indexOf(':')
        if (colonIndex <= 0) return ""

        val packageName = resourceId.substring(0, colonIndex)
        val rest = resourceId.substring(colonIndex + 1)

        val slashIndex = rest.indexOf('/')
        if (slashIndex <= 0) return ""

        val type = rest.substring(0, slashIndex)
        val name = rest.substring(slashIndex + 1)

        val resources = getResourceForPackage(packageName) ?: return ""
        val identifier = resources.getIdentifier(name, type, packageName)
        return if (identifier != 0) "0x${Integer.toHexString(identifier)}" else ""
    }

    private fun getResourceForPackage(packageName: String): Resources? {
        return resourceCache.getOrPut(packageName) {
            try {
                packageManager.getResourcesForApplication(packageName)
            } catch (e: PackageManager.NameNotFoundException) {
                null
            }
        }
    }
}
