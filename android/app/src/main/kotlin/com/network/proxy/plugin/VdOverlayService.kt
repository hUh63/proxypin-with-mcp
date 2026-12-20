package com.network.proxy.plugin

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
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

    override fun onDestroy() {
        try {
            sendCmd("stream stop")
        } catch (_: Throwable) {
        }
        saveGeom()
        running = false
        isRunning = false
        destroyed = true
        synchronized(cmdLock) {
            cmdLock.notifyAll()
        }
        stopNetwork()
        handler.removeCallbacksAndMessages(null)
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
                    params.x = (moveBaseX + (ev.rawX - moveRawX).toInt())
                        .coerceIn(0, max(0, screenW - params.width))
                    params.y = (moveBaseY + (ev.rawY - moveRawY).toInt())
                        .coerceIn(0, max(0, screenH - params.height))
                    wm?.updateViewLayout(frame, params)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    // 松手贴边（手感像系统小窗）
                    params.x = if (params.x < screenW / 2) 0 else max(0, screenW - params.width)
                    wm?.updateViewLayout(frame, params)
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
                    params.width = max(dp(120), baseW + (ev.rawX - downX).toInt())
                    params.height = max(dp(140), baseH + (ev.rawY - downY).toInt())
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
                MotionEvent.ACTION_CANCEL -> {
                    handler.removeCallbacks(longTask)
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

    // 命令发送队列：触摸回调/主线程绝不能直接写 socket
    // （Android 9+ 主线程做网络 IO 抛 NetworkOnMainThreadException，且对端不读时
    //  synchronized(sockLock) 会卡住 UI 线程 → 点一下悬浮窗界面就卡死/崩）
    private val cmdQueue = ArrayDeque<String>()
    private val cmdLock = java.lang.Object()
    @Volatile
    private var destroyed = false
    private var writer: Thread? = null

    private fun sendCmd(line: String) {
        synchronized(cmdLock) {
            if (cmdQueue.size >= 128) cmdQueue.removeFirst()
            cmdQueue.addLast(line)
            cmdLock.notifyAll()
        }
    }

    private fun ensureWriter() {
        if (writer?.isAlive == true) return
        writer = thread(name = "vd-overlay-writer", isDaemon = true) {
            while (!destroyed) {
                var line: String? = null
                synchronized(cmdLock) {
                    if (cmdQueue.isEmpty()) {
                        try {
                            cmdLock.wait(200)
                        } catch (_: InterruptedException) {
                        }
                    }
                    if (cmdQueue.isNotEmpty()) line = cmdQueue.removeFirst()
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
            cmdQueue.clear()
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

    private fun startNetwork() {
        ensureWriter()
        thread(name = "vd-overlay-net", isDaemon = true) {
            var delay = 400L
            while (running) {
                var s: Socket? = null
                try {
                    s = Socket()
                    s.connect(InetSocketAddress("127.0.0.1", port), 1500)
                    s.tcpNoDelay = true
                    val o = BufferedOutputStream(s.getOutputStream(), 64 * 1024)
                    // 握手直接写原始流、必须早于任何排队命令（顺序反了宿主会直接断开）
                    if (token.isNotEmpty()) {
                        o.write(("hello $token\n").toByteArray(Charsets.UTF_8))
                        o.flush()
                    }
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
                    val din = DataInputStream(s.getInputStream())
                    while (running) {
                        val magic = din.readUnsignedByte()
                        if (magic != 0xFF) continue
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
                            // 没拿到虚拟屏真实尺寸时退回帧尺寸（老调用方）
                            if (displayW <= 0 || displayH <= 0) {
                                displayW = w
                                displayH = h
                            }
                            handler.post {
                                if (!running) {
                                    bmp.recycle()
                                    return@post
                                }
                                val prev = currentBmp
                                imageView?.setImageBitmap(bmp)
                                currentBmp = bmp
                                if (prev != null && prev !== bmp && !prev.isRecycled) {
                                    prev.recycle()
                                }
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
