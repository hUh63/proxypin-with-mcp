package com.network.proxy.plugin

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.HandlerThread
import android.provider.Settings
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 无障碍服务防掉线守护。
 *
 * 部分厂商系统（典型是 vivo / iQOO 的「反诈策略」）会在 QQ、微信切到前台时把系统里的
 * 无障碍开关直接关掉，导致 [McpAccessibilityService] 被系统解绑、UI 自动化 / 虚拟屏脚本
 * 全部失效。系统解绑时本应用收不到任何提示，唯一可做的就是把组件名重新写回
 * `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES`。
 *
 * 写这个 Secure 设置需要 `android.permission.WRITE_SECURE_SETTINGS`（普通应用拿不到，
 * 但可以通过 `adb shell pm grant` 或 Shizuku / Root 一次性授予）。因此这里提供三条路：
 * 1. 已有 WRITE_SECURE_SETTINGS -> 直接用 ContentResolver 写回（最快，不 fork 进程）；
 * 2. 没有权限但有 root -> `su -c settings put secure ...`；
 * 3. McpPlugin 侧还可以再借 Shizuku shell 兜底（由调用方传入 shellFallback）。
 *
 * 触发时机：
 * - [McpAccessibilityService.onUnbind]（系统真正把服务关掉时）；
 * - [McpAccessibilityService.onAccessibilityEvent] 检测到 QQ/微信到前台时延迟复查；
 * - App 回到前台时由 Dart 侧主动调用 restore（如果之前处于守护状态）；
 * - 用户手动点「立即恢复」。
 *
 * 只做「把本服务加回已启用列表 + 置总开关」，不覆盖/清除用户启用的其它无障碍服务。
 */
object AccessibilityGuard {
    private const val PREFS = "mcp_accessibility_guard"
    private const val KEY_ENABLED = "guard_enabled"
    private const val KEY_LAST_ATTEMPT = "last_attempt_at"
    private const val KEY_LAST_RESULT = "last_result"
    private const val KEY_LAST_ERROR = "last_error"
    private const val KEY_RESTORE_COUNT = "restore_count"

    /** QQ / 微信的包名：这两类 App 到前台时最容易被厂商策略关掉无障碍。 */
    private val WATCHED_PACKAGES = setOf("com.tencent.mm", "com.tencent.mobileqq")

    private val restoring = AtomicBoolean(false)

    @Volatile
    private var handlerThread: HandlerThread? = null

    @Volatile
    private var handler: Handler? = null

    private fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isGuardEnabled(ctx: Context): Boolean = prefs(ctx).getBoolean(KEY_ENABLED, false)

    fun setGuardEnabled(ctx: Context, enabled: Boolean) {
        prefs(ctx).edit().putBoolean(KEY_ENABLED, enabled).apply()
    }

    fun component(ctx: Context): String =
        ComponentName(ctx, McpAccessibilityService::class.java).flattenToString()

    fun componentShort(ctx: Context): String =
        ComponentName(ctx, McpAccessibilityService::class.java).flattenToShortString()

    /** 判断 enabled_accessibility_services 里的一条记录是否就是本服务。 */
    private fun matches(ctx: Context, entry: String): Boolean {
        val cn = ComponentName.unflattenFromString(entry.trim()) ?: return false
        return cn.packageName == ctx.packageName && cn.className == McpAccessibilityService::class.java.name
    }

    fun isEnabledInSettings(ctx: Context): Boolean {
        val list = runCatching {
            Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
        }.getOrNull() ?: return false
        return list.split(':').any { it.isNotBlank() && matches(ctx, it) }
    }

    /** 是否已拿到 WRITE_SECURE_SETTINGS（ADB / Shizuku / Root 一次性授权）。 */
    fun canWriteSecureSettings(ctx: Context): Boolean = runCatching {
        ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED
    }.getOrDefault(false)

    /** 在现有列表上追加本服务（保留其它已启用的无障碍服务），返回新的列表字符串。 */
    private fun mergedList(ctx: Context): String {
        val cur = runCatching {
            Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
        }.getOrNull() ?: ""
        val entries = cur.split(':').filter { it.isNotBlank() }.toMutableList()
        if (entries.none { matches(ctx, it) }) {
            entries.add(component(ctx))
        }
        return entries.joinToString(":")
    }

    /** 直接用 ContentResolver 写回（需要 WRITE_SECURE_SETTINGS）。 */
    private fun writeDirect(ctx: Context): Boolean {
        if (!canWriteSecureSettings(ctx)) return false
        return try {
            Settings.Secure.putString(
                ctx.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                mergedList(ctx)
            )
            Settings.Secure.putInt(ctx.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
            true
        } catch (t: Throwable) {
            false
        }
    }

    /** 用 `su -c` 执行 settings 命令（有 root 时的兜底）。 */
    private fun writeViaRoot(ctx: Context): Boolean {
        return try {
            val merged = mergedList(ctx).replace("\"", "")
            val cmd = "settings put secure enabled_accessibility_services \"$merged\" && " +
                "settings put secure accessibility_enabled 1"
            val process = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
            val finished = process.waitFor(6, java.util.concurrent.TimeUnit.SECONDS)
            if (!finished) process.destroyForcibly()
            finished && process.exitValue() == 0
        } catch (t: Throwable) {
            false
        }
    }

    private fun record(ctx: Context, ok: Boolean, mode: String, reason: String, error: String?) {
        val p = prefs(ctx)
        val edit = p.edit()
            .putLong(KEY_LAST_ATTEMPT, System.currentTimeMillis())
            .putString(KEY_LAST_RESULT, if (ok) "ok:$mode" else "fail")
            .putString(KEY_LAST_ERROR, error ?: "")
        if (ok) edit.putInt(KEY_RESTORE_COUNT, p.getInt(KEY_RESTORE_COUNT, 0) + 1)
        edit.apply()
    }

    /**
     * 尝试把无障碍服务补回来。
     *
     * @param shellFallback 可选的 shell 执行器（由 McpPlugin 注入 Shizuku/Dhizuku/su 通道），
     *                      返回 true 表示命令执行成功。
     * @return ok / alreadyEnabled / mode(direct|shell|root|none) / error
     */
    fun restore(ctx: Context, reason: String, shellFallback: ((String) -> Boolean)? = null): Map<String, Any> {
        if (!restoring.compareAndSet(false, true)) {
            return mapOf("ok" to false, "busy" to true)
        }
        try {
            if (isEnabledInSettings(ctx)) {
                // 已在启用列表里：把总开关拉起来即可（系统偶发把 accessibility_enabled 置 0）。
                val fixed = writeDirect(ctx) || runCatching {
                    Settings.Secure.putInt(ctx.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
                    true
                }.getOrDefault(false)
                record(ctx, true, "alreadyEnabled", reason, null)
                return mapOf("ok" to true, "alreadyEnabled" to true, "mode" to if (fixed) "alreadyEnabled" else "none")
            }
            var mode = "none"
            var ok = writeDirect(ctx)
            if (ok) mode = "direct"
            if (!ok && shellFallback != null) {
                val merged = mergedList(ctx).replace("\"", "")
                val cmd = "settings put secure enabled_accessibility_services \"$merged\" && " +
                    "settings put secure accessibility_enabled 1"
                if (runCatching { shellFallback.invoke(cmd) }.getOrDefault(false)) {
                    ok = true
                    mode = "shell"
                }
            }
            if (!ok) {
                ok = writeViaRoot(ctx)
                if (ok) mode = "root"
            }
            if (!ok) {
                val err = if (canWriteSecureSettings(ctx)) "write_failed" else "no_write_secure_settings"
                record(ctx, false, mode, reason, err)
                return mapOf("ok" to false, "mode" to mode, "error" to err, "alreadyEnabled" to false)
            }
            record(ctx, true, mode, reason, null)
            return mapOf("ok" to true, "mode" to mode, "alreadyEnabled" to false)
        } catch (t: Throwable) {
            record(ctx, false, "none", reason, t.message ?: "exception")
            return mapOf("ok" to false, "error" to (t.message ?: "exception"))
        } finally {
            restoring.set(false)
        }
    }

    fun status(ctx: Context): Map<String, Any> {
        val p = prefs(ctx)
        return mapOf(
            "guardEnabled" to p.getBoolean(KEY_ENABLED, false),
            "serviceEnabled" to isEnabledInSettings(ctx),
            "running" to McpAccessibilityService.isRunning(),
            "canWriteSecureSettings" to canWriteSecureSettings(ctx),
            "component" to component(ctx),
            "componentShort" to componentShort(ctx),
            "packageName" to ctx.packageName,
            "lastAttemptAt" to p.getLong(KEY_LAST_ATTEMPT, 0L),
            "lastResult" to (p.getString(KEY_LAST_RESULT, "") ?: ""),
            "lastError" to (p.getString(KEY_LAST_ERROR, "") ?: ""),
            "restoreCount" to p.getInt(KEY_RESTORE_COUNT, 0)
        )
    }

    private fun bgHandler(): Handler {
        var h = handler
        if (h == null) {
            synchronized(this) {
                h = handler
                if (h == null) {
                    val t = HandlerThread("a11y-guard").also { it.start() }
                    handlerThread = t
                    h = Handler(t.looper)
                    handler = h
                }
            }
        }
        return h!!
    }

    /** 系统把无障碍服务解绑（被关闭/被杀）时调用：延迟后尝试自动补回。 */
    fun onServiceUnbound(ctx: Context) {
        if (!isGuardEnabled(ctx)) return
        val appCtx = ctx.applicationContext
        val h = bgHandler()
        // 系统刚关掉时立刻写回可能被再次覆盖，所以先等一会再写，并在 2.5s 后复查一次。
        h.postDelayed({ runCatching { restore(appCtx, "unbind") } }, 600)
        h.postDelayed({ if (!McpAccessibilityService.isRunning()) runCatching { restore(appCtx, "unbind-retry") } }, 2600)
    }

    /** 无障碍事件里看到 QQ / 微信到前台时调用：厂商策略可能马上会关掉开关，延迟复查。 */
    fun onWatchedAppForeground(ctx: Context, packageName: String) {
        if (packageName !in WATCHED_PACKAGES) return
        if (!isGuardEnabled(ctx)) return
        val appCtx = ctx.applicationContext
        val h = bgHandler()
        h.postDelayed({ if (!McpAccessibilityService.isRunning()) runCatching { restore(appCtx, "watched-app") } }, 800)
        h.postDelayed({ if (!McpAccessibilityService.isRunning()) runCatching { restore(appCtx, "watched-app-retry") } }, 2500)
    }
}
