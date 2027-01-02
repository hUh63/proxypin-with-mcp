package com.network.proxy.plugin

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * 虚拟屏「跨应用悬浮窗」（原生小窗模式，类似系统小窗/画中画）。
 *
 * - 用 TYPE_APPLICATION_OVERLAY 窗口浮在所有 App 之上（离开 ProxyPin 也能看虚拟屏）；
 * - 自带一条到 VdHost 画面流（127.0.0.1:port）的 TCP 连接：读帧（PNG/JPEG）→ Bitmap；
 *   控制命令（tap/longpress/swipe/stream start）同一条 socket 写回，延迟最低；
 * - 标题栏可拖动移动（松手贴边），右下角把手可缩放（缩放后按新像素宽重新请求画面），
 *   点=点击、长按=长按、拖动=滑动，坐标按 FIT_CENTER 映射到虚拟屏像素；
 * - 关闭（✕ / stopVdOverlay / 虚拟屏 stop）即停止服务并断开连接。
 */
class VdOverlayService : Service() {

    companion object {
        private const val TAG = "VdOverlay"
        private const val CHANNEL_ID = "vd_overlay"
        private const val NOTIFICATION_ID = 0x5612

        @Volatile
        var isRunning = false

        fun stop(ctx: Context) {
            try {
                ctx.stopService(Intent(ctx, VdOverlayService::class.java))
            } catch (_: Throwable) {
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var wm: WindowManager? = null
    private var root: FrameLayout? = null
    private var imageView: ImageView? = null
    private var handleView: View? = null
    private var collapseBtn: TextView? = null
    private var lp: WindowManager.LayoutParams? = null
    /** 最近一帧的 Bitmap 引用：换新帧时 recycle 旧的，避免高帧率下每帧一张原生位图堆积 */
    private var currentBmp: android.graphics.Bitmap? = null

    /** 单槽最新帧 + 合并 posting：读帧线程绝不每帧 handler.post，避免 UI 消息队列被帧淹没 */
    private val frameLock = Any()
    private var pendingBmp: android.graphics.Bitmap? = null
    @Volatile
    private var framePosted = false

    /** 展开态窗口宽高（px）：折叠成单行标题栏时用它还原 */
    private var winW = 0
    private var winH = 0
    private var collapsed = false

    @Volatile
    private var running = false
    private var port = 0
    /** 宿主握手令牌（state 里的 token=）：连接后第一条必须是 hello <token> */
    @Volatile
    private var token = ""

    /** 网络线程代次：重启后旧线程发现自己代次过期就退出（避免两个线程同时读同一宿主）。 */
    private var netGen = 0
    private var fps = 60
    private var maxWidth = 360

    private val sockLock = Any()
    private var sock: Socket? = null
    private var out: OutputStream? = null

    /**
     * 虚拟屏真实像素尺寸：触摸坐标映射必须按它换算（流里的帧是缩放后的 maxWidth，
     * 不能拿帧尺寸当坐标范围，否则点击会落在错误位置）。
     */
    @Volatile
    private var displayW = 0

    @Volatile
    private var displayH = 0

    private val flushFrame = Runnable {
        framePosted = false
        val bmp = synchronized(frameLock) {
            val b = pendingBmp
            pendingBmp = null
            b
        } ?: return@Runnable
        if (!running) {
            bmp.recycle()
            return@Runnable
        }
        val prev = currentBmp
        imageView?.setImageBitmap(bmp)
        currentBmp = bmp
        if (prev != null && prev !== bmp && !prev.isRecycled) {
            prev.recycle()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "STOP") {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForegroundCompat()
        } catch (t: Throwable) {
            Log.w(TAG, "startForeground failed", t)
            stopSelf()
            return START_NOT_STICKY
        }
        val i = intent
        if (i == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        val newPort = i.getIntExtra("port", 0)
        if (newPort <= 0) {
            stopSelf()
            return START_NOT_STICKY
        }
        val newFps = i.getIntExtra("fps", 60).coerceIn(1, 240)
        val newMaxWidth = i.getIntExtra("maxWidth", 360).coerceIn(60, 2160)
        val vwIn = i.getIntExtra("virtualW", 0)
        val vhIn = i.getIntExtra("virtualH", 0)
        val newToken = i.getStringExtra("token") ?: ""
        // 令牌变了说明宿主换了实例，必须断开重新握手（两边都为空才算一致）
        if (running && newPort == port && newToken == token) {
            // 已在运行：只更新参数（resize 后虚拟屏宽高会变，必须同步，
            // 否则触摸坐标还按旧宽高映射，点到的地方全是错的）
            val streamChanged = newFps != fps || newMaxWidth != maxWidth
            fps = newFps
            maxWidth = newMaxWidth
            if (vwIn > 0 && vhIn > 0) {
                displayW = vwIn
                displayH = vhIn
            }
            // fps 变了也必须重新下发 stream start（以前只在 maxWidth 变化时发，
            // 导致 MCP overlay {fps:...} 对运行中的悬浮窗完全无效）
            if (streamChanged) sendCmd("stream start $maxWidth $fps")
            return START_NOT_STICKY
        }
        // 换端口 / 重启：先断旧连接和旧窗口
        stopNetwork()
        removeWindow()
        port = newPort
        fps = newFps
        maxWidth = newMaxWidth
        token = newToken
        val vw = i.getIntExtra("virtualW", 0)
        val vh = i.getIntExtra("virtualH", 0)
        if (vw > 0 && vh > 0) {
            displayW = vw
            displayH = vh
        }
        if (!showWindow(
                i.getIntExtra("widthDp", 180),
                i.getIntExtra("heightDp", 320)
            )
        ) {
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        isRunning = true
        startNetwork()
        return START_NOT_STICKY
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // 横竖屏切换 / 分屏 / 折叠屏展开：可用区域变了，把窗口重新夹回新屏幕内。
        // 以前完全不处理，竖→横之后窗口还留在竖向坐标上（跑出屏幕外，抓不回来）
        clampWindowInto()
    }

    // 把悬浮窗重新夹进当前屏幕范围（展开态按 winW/winH，折叠态按当前标题栏高度）。
    private fun clampWindowInto() {
        val params = lp ?: return
        val dm = resources.displayMetrics
        val sw = max(1, dm.widthPixels)
        val sh = max(1, dm.heightPixels)
        val targetW = if (collapsed) params.width else max(dp(120), min(winW, sw))
        val targetH = if (collapsed) dp(28) else max(dp(140), min(winH, sh))
        params.width = targetW.coerceIn(min(dp(120), sw), max(dp(120), sw))
        params.height = targetH.coerceIn(min(dp(140), sh), max(dp(140), sh))
        params.x = params.x.coerceIn(0, max(0, sw - params.width))
        params.y = params.y.coerceIn(0, max(0, sh - params.height))
        // 展开态把夹过的尺寸记回 winW/winH：否则折叠再展开时又按旧的大尺寸恢复，还是会超出屏幕
        if (!collapsed) {
            winW = params.width
            winH = params.height
        }
        root?.let {
            try {
                wm?.updateViewLayout(it, params)
            } catch (_: Throwable) {
            }
        }
        saveGeom()
    }

    override fun onDestroy() {
        // 断开连接就够了：宿主在 socket EOF 时会把这个客户端彻底摘掉（不再编码/推帧），
        // 这里再排一条 stream stop 也发不出去 —— 下面的 stopNetwork() 会把队列清空并
        // 置 out=null，那条命令只会永远留在队列里。
        saveGeom()
        running = false
        isRunning = false
        destroyed = true
        synchronized(cmdLock) {
            cmdLock.notifyAll()
        }
        stopNetwork()
        handler.removeCallbacksAndMessages(null)
        framePosted = false
        val pending = synchronized(frameLock) {
            val b = pendingBmp
            pendingBmp = null
            b
        }
        if (pending != null && !pending.isRecycled) {
            try {
                pending.recycle()
            } catch (_: Throwable) {
            }
        }
        val last = currentBmp
        currentBmp = null
        if (last != null && !last.isRecycled) {
            try {
                last.recycle()
            } catch (_: Throwable) {
            }
        }
        removeWindow()
        super.onDestroy()
    }

    private fun startForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(CHANNEL_ID, "虚拟屏悬浮窗", NotificationManager.IMPORTANCE_LOW)
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION") Notification.Builder(this)
        }
        val notification = builder
            .setContentTitle("ProxyPin 虚拟屏悬浮窗")
            .setContentText("离开应用也能查看/操作虚拟屏")
            .setSmallIcon(android.R.drawable.ic_menu_view)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).roundToInt()

    @SuppressLint("ClickableViewAccessibility")
    private fun showWindow(widthDp: Int, heightDp: Int): Boolean {
        val w = wm ?: return false
        val density = resources.displayMetrics.density
        val screenW = resources.displayMetrics.widthPixels
        val screenH = resources.displayMetrics.heightPixels
        val prefs = getSharedPreferences("vd_overlay", MODE_PRIVATE)
        // 记忆上次窗口大小/位置（跨重启/跨关闭），没有或越界就用默认值
        val savedW = prefs.getInt("w", 0)
        val savedH = prefs.getInt("h", 0)
        val wPx = if (savedW in dp(120)..screenW) savedW
        else (widthDp.coerceIn(120, 480) * density).roundToInt()
        val hPx = if (savedH in dp(140)..screenH) savedH
        else (heightDp.coerceIn(140, 900) * density).roundToInt()
        winW = wPx
        winH = hPx
        collapsed = false

        val frame = FrameLayout(this)
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }

        // 标题栏：按住拖动移动窗口，松手贴边；右侧 ✕ 关闭
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(0xE62B2B2B.toInt())
            setPadding(dp(8), dp(2), dp(2), dp(2))
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = TextView(this).apply {
            text = "虚拟屏"
            setTextColor(Color.WHITE)
            textSize = 12f
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val collapse = TextView(this).apply {
            text = "▾"
            setTextColor(Color.WHITE)
            textSize = 14f
            setPadding(dp(10), dp(2), dp(10), dp(2))
            setOnClickListener {
                val next = !collapsed
                setCollapsed(next)
                text = if (next) "▴" else "▾"
            }
        }
        val close = TextView(this).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            textSize = 14f
            setPadding(dp(10), dp(2), dp(10), dp(2))
            setOnClickListener { stopSelf() }
        }
        collapseBtn = collapse
        bar.addView(title)
        bar.addView(collapse)
        bar.addView(close)

        var moveRawX = 0f
        var moveRawY = 0f
        var moveBaseX = 0
        var moveBaseY = 0
        bar.setOnTouchListener { _, ev ->
            val params = lp ?: return@setOnTouchListener false
            when (ev.action) {
                MotionEvent.ACTION_DOWN -> {
                    moveRawX = ev.rawX
                    moveRawY = ev.rawY
                    moveBaseX = params.x
                    moveBaseY = params.y
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    // 屏幕尺寸每个事件都重新取：横竖屏切换后 showWindow 里捕获的
                    // screenW/screenH 已经过期，拿旧值夹取会把小窗推出新屏幕外
                    val dm = resources.displayMetrics
                    params.x = (moveBaseX + (ev.rawX - moveRawX).toInt())
                        .coerceIn(0, max(0, dm.widthPixels - params.width))
                    params.y = (moveBaseY + (ev.rawY - moveRawY).toInt())
                        .coerceIn(0, max(0, dm.heightPixels - params.height))
                    wm?.updateViewLayout(frame, params)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    // 松手贴边（手感像系统小窗）
                    val dw = resources.displayMetrics.widthPixels
                    val dh = resources.displayMetrics.heightPixels
                    params.x = if (params.x < dw / 2) 0 else max(0, dw - params.width)
                    params.y = params.y.coerceIn(0, max(0, dh - params.height))
                    wm?.updateViewLayout(frame, params)
                    saveGeom()
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    // 手势被系统/别的窗口打断：位置已经改过了，落盘避免下次启动跳回旧位置
                    saveGeom()
                    true
                }
                else -> false
            }
        }

        val iv = ImageView(this).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(Color.BLACK)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f
            )
            setOnTouchListener(makeTouchListener())
        }
        column.addView(bar, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(28)
        ))
        column.addView(iv)
        frame.addView(column, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT
        ))

        // 右下角缩放把手
        val handleSize = dp(22)
        val handle = View(this).apply {
            setBackgroundColor(0x99FFFFFF.toInt())
            setOnTouchListener(makeResizeListener())
        }
        handleView = handle
        frame.addView(handle, FrameLayout.LayoutParams(
            handleSize, handleSize, Gravity.END or Gravity.BOTTOM
        ))

        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE
        }
        val params = WindowManager.LayoutParams(
            wPx,
            hPx,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT
        )
        params.gravity = Gravity.TOP or Gravity.START
        val savedX = prefs.getInt("x", Int.MIN_VALUE)
        val savedY = prefs.getInt("y", Int.MIN_VALUE)
        params.x = if (savedX != Int.MIN_VALUE) savedX.coerceIn(0, max(0, screenW - wPx))
        else max(0, screenW - wPx - dp(10))
        params.y = if (savedY != Int.MIN_VALUE) savedY.coerceIn(0, max(0, screenH - hPx))
        else dp(90)
        try {
            w.addView(frame, params)
        } catch (t: Throwable) {
            Log.w(TAG, "addView failed", t)
            return false
        }
        root = frame
        imageView = iv
        lp = params
        return true
    }

    private fun saveGeom() {
        val params = lp ?: return
        try {
            getSharedPreferences("vd_overlay", MODE_PRIVATE).edit()
                .putInt("x", params.x)
                .putInt("y", params.y)
                .putInt("w", winW)
                .putInt("h", winH)
                .apply()
        } catch (_: Throwable) {
        }
    }

    /** 折叠成单行标题栏（不挡主屏）/ 展开：折叠时暂停视频流，展开时重拉 */
    private fun setCollapsed(collapse: Boolean) {
        if (collapsed == collapse) return
        collapsed = collapse
        val params = lp ?: return
        val barH = dp(28)
        imageView?.visibility = if (collapse) View.GONE else View.VISIBLE
        handleView?.visibility = if (collapse) View.GONE else View.VISIBLE
        if (collapse) {
            params.height = barH
            params.width = max(dp(110), min(params.width, dp(200)))
            sendCmd("stream stop")
        } else {
            params.width = winW
            params.height = winH
            sendCmd("stream start $maxWidth $fps")
        }
        root?.let { wm?.updateViewLayout(it, params) }
    }

    private fun removeWindow() {
        val r = root ?: return
        try {
            wm?.removeView(r)
        } catch (_: Throwable) {
        }
        root = null
        imageView = null
        // 这两个也必须清掉：它们是被移除的那棵 View 树的子节点，留着引用等于把
        // 整棵窗口（含 ImageView 上的位图）挂在 Service 上一路带到下次 showWindow。
        handleView = null
        collapseBtn = null
        lp = null
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun makeResizeListener(): View.OnTouchListener {
        var baseW = 0
        var baseH = 0
        var downX = 0f
        var downY = 0f
        return View.OnTouchListener { _, ev ->
            val params = lp ?: return@OnTouchListener false
            when (ev.action) {
                MotionEvent.ACTION_DOWN -> {
                    baseW = params.width
                    baseH = params.height
                    downX = ev.rawX
                    downY = ev.rawY
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    // 上限必须夹到屏幕可用范围：以前只有下限 max(dp(120)/dp(140))，
                    // 往右下角拖可以把窗口拉到比屏幕还大（画面被拉到屏幕外、
                    // 关不掉也拖不回来，saveGeom 还把超大尺寸落盘了）
                    val dm = resources.displayMetrics
                    params.width = (baseW + (ev.rawX - downX).toInt())
                        .coerceIn(dp(120), max(dp(120), dm.widthPixels))
                    params.height = (baseH + (ev.rawY - downY).toInt())
                        .coerceIn(dp(140), max(dp(140), dm.heightPixels))
                    params.x = params.x.coerceIn(0, max(0, dm.widthPixels - params.width))
                    params.y = params.y.coerceIn(0, max(0, dm.heightPixels - params.height))
                    root?.let { wm?.updateViewLayout(it, params) }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    winW = params.width
                    winH = params.height
                    saveGeom()
                    // 窗口变宽/变窄后按新像素宽度重新请求画面，不糊
                    val widthPx = params.width.coerceIn(120, 1080)
                    if (widthPx != maxWidth) {
                        maxWidth = widthPx
                        sendCmd("stream start $maxWidth $fps")
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    // 拖拽被打断（手指滑出窗口 / 系统手势抢走）也要把新尺寸记下来：
                    // 以前什么都不做，winW/winH 还是旧值，saveGeom() 存下去的就是错的大小，
                    // 下次打开悬浮窗又按旧尺寸还原。
                    winW = params.width
                    winH = params.height
                    saveGeom()
                    true
                }
                else -> false
            }
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun makeTouchListener(): View.OnTouchListener {
        val slop = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, 8f, resources.displayMetrics)
        var downX = 0f
        var downY = 0f
        var lastX = 0f
        var lastY = 0f
        var moved = false
        var longFired = false
        val longTask = Runnable {
            longFired = true
            val p = mapPoint(downX, downY)
            if (p != null) sendCmd("longpress ${p.first} ${p.second}")
        }
        return View.OnTouchListener { _, ev ->
            when (ev.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.x
                    downY = ev.y
                    lastX = ev.x
                    lastY = ev.y
                    moved = false
                    longFired = false
                    handler.removeCallbacks(longTask)
                    handler.postDelayed(longTask, 450)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    lastX = ev.x
                    lastY = ev.y
                    if (!moved && (abs(ev.x - downX) > slop || abs(ev.y - downY) > slop)) {
                        moved = true
                        handler.removeCallbacks(longTask)
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    handler.removeCallbacks(longTask)
                    moved = false
                    longFired = false
                    true
                }
                MotionEvent.ACTION_UP -> {
                    handler.removeCallbacks(longTask)
                    if (!longFired) {
                        val a = mapPoint(downX, downY)
                        val b = mapPoint(lastX, lastY)
                        if (a != null && b != null) {
                            if (!moved || (a.first == b.first && a.second == b.second)) {
                                sendCmd("tap ${a.first} ${a.second}")
                            } else {
                                val span = max(displayW, displayH).coerceAtLeast(1)
                                val dx = (b.first - a.first).toDouble()
                                val dy = (b.second - a.second).toDouble()
                                val dist = sqrt(dx * dx + dy * dy)
                                val dur = (80 + dist / span * 600).roundToInt().coerceIn(80, 800)
                                sendCmd("swipe ${a.first} ${a.second} ${b.first} ${b.second} $dur")
                            }
                        }
                    }
                    true
                }
                else -> true
            }
        }
    }

    /** 视图坐标 → 虚拟屏像素（ImageView FIT_CENTER 映射，超出部分夹到屏内） */
    private fun mapPoint(x: Float, y: Float): Pair<Int, Int>? {
        val v = imageView ?: return null
        val vw = v.width.toFloat()
        val vh = v.height.toFloat()
        if (vw <= 1f || vh <= 1f || displayW <= 0 || displayH <= 0) return null
        val aspect = displayW.toFloat() / displayH.toFloat()
        val cw: Float
        val ch: Float
        if (vw / vh > aspect) {
            ch = vh
            cw = vh * aspect
        } else {
            cw = vw
            ch = vw / aspect
        }
        val ox = (vw - cw) / 2f
        val oy = (vh - ch) / 2f
        val px = ((x - ox) / cw * displayW).roundToInt().coerceIn(0, displayW - 1)
        val py = ((y - oy) / ch * displayH).roundToInt().coerceIn(0, displayH - 1)
        return Pair(px, py)
    }

    // 命令队列：触摸回调/主线程绝不能直接写 socket
    // （Android 9+ 主线程做网络 IO 抛 NetworkOnMainThreadException，且对端不读时
    //  synchronized(sockLock) 会卡住 UI 线程 → 点一下悬浮窗界面就卡死/崩）
    // 控制命令（stream start/stop）单独排队且只合并同类最新一条，绝不被触摸命令挤掉。
    private val ctrlQueue = ArrayDeque<String>()
    private val streamQueue = ArrayDeque<String>()
    private val cmdLock = java.lang.Object()
    @Volatile
    private var destroyed = false
    private var writer: Thread? = null

    private fun sendCmd(line: String) {
        synchronized(cmdLock) {
            if (line.startsWith("stream start")) {
                // 窗口 resize / fps 变更连续触发时只保留最新的一次 stream start
                streamQueue.clear()
                streamQueue.addLast(line)
            } else if (line.startsWith("stream ") || line.startsWith("hello ")) {
                // 同样加上限：重连风暴时不能无限堆积
                if (streamQueue.size >= 8) streamQueue.removeFirst()
                streamQueue.addLast(line)
            } else {
                // 触摸命令队列满时丢最旧的一条，绝不丢 stream start 等控制命令
                if (ctrlQueue.size >= 256) ctrlQueue.removeFirst()
                ctrlQueue.addLast(line)
            }
            cmdLock.notifyAll()
        }
    }

    private fun ensureWriter() {
        if (writer?.isAlive == true) return
        writer = thread(name = "vd-overlay-writer", isDaemon = true) {
            while (!destroyed) {
                var line: String? = null
                synchronized(cmdLock) {
                    if (streamQueue.isEmpty() && ctrlQueue.isEmpty()) {
                        try {
                            cmdLock.wait(200)
                        } catch (_: InterruptedException) {
                        }
                    }
                    if (streamQueue.isNotEmpty()) line = streamQueue.removeFirst()
                    else if (ctrlQueue.isNotEmpty()) line = ctrlQueue.removeFirst()
                }
                val l = line ?: continue
                synchronized(sockLock) {
                    try {
                        val o = out
                        if (o != null) {
                            o.write((l + "\n").toByteArray(Charsets.UTF_8))
                            o.flush()
                        }
                    } catch (t: Throwable) {
                        Log.w(TAG, "send failed: $t")
                    }
                }
            }
        }
    }

    private fun stopNetwork() {
        running = false
        synchronized(cmdLock) {
            streamQueue.clear()
            ctrlQueue.clear()
        }
        // 丢掉还没画上去的那一帧：换端口 / 宿主重启后它属于上一条连接，残留下来会被
        // flushFrame 当成新画面画出来（旧宿主的最后一帧），而且位图还得等有关闭回。
        val stale = synchronized(frameLock) {
            val b = pendingBmp
            pendingBmp = null
            b
        }
        if (stale != null && !stale.isRecycled) {
            try {
                stale.recycle()
            } catch (_: Throwable) {
            }
        }
        val s: Socket?
        synchronized(sockLock) {
            s = sock
            sock = null
            out = null
        }
        try {
            s?.close()
        } catch (_: Throwable) {
        }
    }

    /**
     * 宿主推的文本行：目前只有 `size <w> <h>` 对悬浮窗有意义 —— resize 之后虚拟屏逻辑尺寸
     * 会变，触摸坐标映射必须跟着换（否则还是按旧宽高换算，点哪儿都不对）。
     */
    private fun handleTextLine(line: String) {
        if (!line.startsWith("size ")) return
        val p = line.split(' ')
        if (p.size < 3) return
        val w = p[1].toIntOrNull() ?: return
        val h = p[2].toIntOrNull() ?: return
        if (w > 0 && h > 0) {
            displayW = w
            displayH = h
        }
    }

    private fun startNetwork() {
        ensureWriter()
        val gen = ++netGen
        thread(name = "vd-overlay-net", isDaemon = true) {
            var delay = 400L
            while (running && gen == netGen) {
                var s: Socket? = null
                try {
                    if (token.isEmpty()) {
                        // 令牌为空说明宿主流服务还没起来：连上也会被宿主的 hello 校验断开（假连接），别空转
                        try {
                            Thread.sleep(delay)
                        } catch (_: InterruptedException) {
                            break
                        }
                        delay = min(3000L, delay + 400L)
                        continue
                    }
                    s = Socket()
                    s.connect(InetSocketAddress("127.0.0.1", port), 1500)
                    s.tcpNoDelay = true
                    val o = BufferedOutputStream(s.getOutputStream(), 64 * 1024)
                    // 握手直接写原始流、必须早于任何排队命令（顺序反了宿主会直接断开）
                    o.write(("hello $token\n").toByteArray(Charsets.UTF_8))
                    o.flush()
                    synchronized(sockLock) {
                        if (running) {
                            sock = s
                            out = o
                        }
                    }
                    if (!running) {
                        try {
                            s.close()
                        } catch (_: Throwable) {
                        }
                        break
                    }
                    sendCmd("stream start $maxWidth $fps")
                    delay = 400L
                    val din = DataInputStream(BufferedInputStream(s.getInputStream(), 64 * 1024))
                    val lineBuf = StringBuilder()
                    while (running) {
                        val b = din.readUnsignedByte()
                        if (b != 0xFF) {
                            // 0xFF 开头是二进制帧，其余是宿主推的文本行（ack hello / ok / err /
                            // size W H）。文本行恒为 ASCII（< 0x80），不可能含 0xFF，按行收完再解析。
                            if (b == '\n'.code) {
                                val line = lineBuf.toString().trim()
                                lineBuf.setLength(0)
                                if (line.isNotEmpty()) handleTextLine(line)
                            } else if (b != '\r'.code && lineBuf.length < 256) {
                                lineBuf.append(b.toChar())
                            }
                            continue
                        }
                        val fmt = din.readUnsignedByte()
                        if (fmt != 1 && fmt != 2) continue
                        val w = din.readInt()
                        val h = din.readInt()
                        val len = din.readInt()
                        if (w <= 0 || h <= 0 || len <= 0 || len > 32 * 1024 * 1024) {
                            break
                        }
                        val data = ByteArray(len)
                        din.readFully(data)
                        val bmp = try {
                            BitmapFactory.decodeByteArray(data, 0, len)
                        } catch (t: Throwable) {
                            null
                        }
                        if (bmp != null) {
                            // 显示/触摸的真实物理尺寸只认 Intent 传来的 state（virtualW/virtualH）
                            // 和宿主 resize 后推的 `size W H` 文本行：流里的 w/h 是按 maxWidth
                            // 缩放后的帧尺寸，拿它当物理尺寸会导致触摸错位。
                            synchronized(frameLock) {
                                val prev = pendingBmp
                                pendingBmp = bmp
                                if (prev != null && !prev.isRecycled) prev.recycle()
                            }
                            // 单槽合并：同一时刻最多排一个 flush 回调，绝不每帧 post 一次
                            if (!framePosted) {
                                framePosted = true
                                handler.post(flushFrame)
                            }
                        }
                    }
                } catch (t: Throwable) {
                    if (running) Log.w(TAG, "stream error: $t")
                } finally {
                    synchronized(sockLock) {
                        if (sock === s) {
                            sock = null
                            out = null
                        }
                    }
                    try {
                        s?.close()
                    } catch (_: Throwable) {
                    }
                }
                if (!running) break
                try {
                    Thread.sleep(delay)
                } catch (_: InterruptedException) {
                    break
                }
                delay = min(3000L, delay + 400L)
            }
        }
    }
}
