package vd;

import android.app.ActivityOptions;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.graphics.PixelFormat;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;

import java.io.BufferedReader;
import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;

/**
 * 隐藏虚拟屏宿主进程（非 root）。
 *
 * <p>由 ProxyPin 通过 Shizuku（shell uid 2000）以 {@code app_process} 启动：
 * <pre>
 *   CLASSPATH=$APK app_process /system/bin --nice-name=proxypin_vd vd.VdHost --start W H DPI CMD STATE
 * </pre>
 * 自己做出来的屏 owner 是 shell，系统才允许 {@code ActivityOptions.setLaunchDisplayId} 把别的
 * App 投到这块屏上（用 {@code settings put global overlay_display_devices} 建的屏 owner 是
 * system，会被 {@code SafeActivityOptions.checkPermissions} 直接拒绝）。
 *
 * <p>控制方式：宿主读命令文件（读一条删一条，60ms 一拍）+ 画面 socket 一行一条命令，命令都是一行文本：
 * <ul>
 *   <li>{@code launch <pkg> [activity]} —— 把应用启动到虚拟屏（activity 可省）</li>
 *   <li>{@code takeover <pkg>} —— 把应用拉回主屏（用户接管）</li>
 *   <li>{@code resize <w> <h> <dpi>} —— 重建虚拟屏（任务会重建，App 需要重新 launch）</li>
 *   <li>{@code tap x y} / {@code double_tap x y} / {@code longpress x y} /
 *       {@code swipe x1 y1 x2 y2} / {@code key <code>} / {@code text <s>}</li>
 *   <li>{@code stop} —— 释放虚拟屏并退出</li>
 * </ul>
 * 走画面 socket 下发的命令还会收到一行回执：{@code ok <op>} 或 {@code err <原因>}
 * （未知命令 `err unknown <op>`、displayId<=0 时注入被拦 `err tap: INJECT_SKIP ...`）；
 * 客户端给命令加 `@<seq> ` 前缀时，回执把序号原样带回（`ok @12 tap` / `err @12 ...`），
 * 客户端按序号把回执配对回命令 —— 迟到的回执直接丢弃，不会错配到后面的命令上。
 * 握手回执带版本号 `ack hello v2`：回执是硬约定（客户端会对每条控制命令等一条 ok/err）。
 * resize 成功后还会向所有画面客户端推一行 `size W H`（Dart / 悬浮窗据此刷新触摸坐标映射）。
 * 选文件而不是 socket：命令文件由 shell 侧用 echo 写入，App 侧不需要长连接、不担心断线重连。
 *
 * <p>注意：本类运行在独立的 app_process 进程里，进程内没有 Flutter、没有 Application 初始化，
 * 也不需要它们。所有依赖都通过反射拿系统 Context。
 */
public final class VdHost {
    private static final String NAME = "proxypin_vd";
    private static volatile boolean stopped = false;

    private static DisplayManager displayManager;
    private static VirtualDisplay virtualDisplay;
    private static ImageReader imageReader;
    private static HandlerThread imageThread;
    /** 跨线程共享：worker（命令）/ vd-img（采集）/ vd-stream-send（推帧）/ 读命令线程 /
     *  轮询主循环都会读，注入路径更是直接拿 displayId 决定「能不能往这块屏打事件」。
     *  以前是非 volatile 的普通静态字段：resize 换了 displayId 之后别的线程可能一直读到
     *  旧值（injectAllowed 放行到已经不存在的屏、触摸坐标按旧宽高换算）。 */
    private static volatile int width = 720;
    private static volatile int height = 1280;
    private static volatile int dpi = 320;
    private static volatile int displayId = -1;
    private static Context hostCtx;
    /// 上次写进 state 的锁屏状态（-1 = 还没写过），用于「变了才重写」
    private static volatile int lastLockedWritten = -1;

    /// 实时画面流（loopback TCP）：端口写进 state 的 port=。
    /// 为什么用 loopback TCP 而不是 unix socket：/data/local/tmp 是 0771 shell:shell，
    /// 普通 uid 的 App 根本进不去，只有 127.0.0.1 上的端口是 App 能直接连的。
    /// 协议：客户端→宿主 一行一条命令（与命令文件同协议，直接进 worker 按序执行，
    /// 省掉每次交互一条 Shizuku shell）；发 `stream start <maxWidth> <fps> [fmt] [quality]` 后宿主按帧推送
    /// 二进制帧（v2）：0xFF + fmt(1:PNG 2:JPEG) + width(4B) + height(4B) + len(4B) + payload。
    /// 支持多个客户端同时看（页面预览 / 悬浮窗），各自独立分辨率与帧率。
    private static ServerSocket streamServer;
    private static volatile int streamPort = 0;
    private static final Object clientsLock = new Object();
    private static final java.util.ArrayList<StreamClient> streamClients = new java.util.ArrayList<>();
    private static final int MAX_STREAM_CLIENTS = 4;

    /** 一个 tick 最多放行的命令文件行数（见 serve() 里的 CMD_BATCH_TRUNC）。 */
    private static final int MAX_CMD_BATCH = 64;

    /** 当前活着的流连接数（含还没通过 hello 握手的）：未握手的连接也要算进来，
     *  否则本机任意进程开几百条 socket 就能让宿主起几百个读线程（线程/内存暴涨）。 */
    private static final java.util.concurrent.atomic.AtomicInteger liveStreamConns =
            new java.util.concurrent.atomic.AtomicInteger(0);
    private static int lastFrameW = 0;
    private static int lastFrameH = 0;
    private static boolean forceFramePublish = true;
    private static volatile String activeStateFile;
    private static volatile java.util.concurrent.ExecutorService commandWorker;

    /// 虚拟屏自己的输出 surface 是 ImageReader —— 这里留一份最近一帧的紧凑 RGBA，
    /// 截图命令直接从内存编码 PNG（不再走 `screencap -d <displayId>`：那条路要额外拉
    /// 一个 shell 进程、部分机型对 virtual display 还返回空，预览就一直转圈）。
    private static final Object frameLock = new Object();

    /** 带引用计数的帧缓冲：采集线程填一块「不在池里」的缓冲，发布后旧缓冲等所有读者
     *  （画面流编码 / 截图）release 再回池。以前就地覆盖同一个 byte[]，流编码/截图
     *  可能读到写了一半的撕裂帧；resize 时还会出现「新尺寸 + 旧数组」直接越界。 */
    private static final class FrameBuf {
        final byte[] data;
        int refs;
        FrameBuf(byte[] data) { this.data = data; }
    }

    private static final class FrameSnap {
        final FrameBuf buf;
        final int w;
        final int h;
        final long seq;
        FrameSnap(FrameBuf buf, int w, int h, long seq) {
            this.buf = buf;
            this.w = w;
            this.h = h;
            this.seq = seq;
        }
    }

    private static FrameBuf publishedFrame;
    private static final java.util.ArrayDeque<byte[]> freeFrames = new java.util.ArrayDeque<>();
    private static int frameWidth = 0;
    private static int frameHeight = 0;
    private static long frameSeq = 0;

    /** 调用方必须 releaseFrame(snap.buf)。 */
    private static FrameSnap acquireFrame() {
        synchronized (frameLock) {
            if (publishedFrame == null || frameWidth <= 0 || frameHeight <= 0) return null;
            publishedFrame.refs++;
            return new FrameSnap(publishedFrame, frameWidth, frameHeight, frameSeq);
        }
    }

    private static void releaseFrameLocked(FrameBuf f) {
        if (f == null) return;
        if (--f.refs <= 0 && f != publishedFrame && freeFrames.size() < 4) {
            // resize 之后旧尺寸的缓冲对新帧没用，别再塞回池里占位
            int need = frameWidth * frameHeight * 4;
            if (need > 0 && f.data.length >= need) freeFrames.add(f.data);
        }
    }

    private static void releaseFrame(FrameBuf f) {
        if (f == null) return;
        synchronized (frameLock) {
            releaseFrameLocked(f);
        }
    }

    /** 从空闲池取一块 ≥need 的缓冲（调用方持有 frameLock）。 */
    private static byte[] takeFreeFrame(int need) {
        byte[] best = null;
        java.util.Iterator<byte[]> it = freeFrames.iterator();
        while (it.hasNext()) {
            byte[] b = it.next();
            if (b.length == need) {
                it.remove();
                return b;
            }
            if (b.length > need && (best == null || b.length < best.length)) best = b;
        }
        if (best != null) freeFrames.remove(best);
        return best;
    }
    private static final String DEFAULT_SHOT = "/data/local/tmp/proxypin_vd.shot.png";

    /// 被投到虚拟屏的包；用户如果在应用里 startActivity 抢到主屏，宿主会把它拉回来。
    /// 只在 launch 之后的 60 秒内检查（之后视为用户已接管，不再打扰）。
    private static volatile String trackedPackage;
    /** 交互后的一小段时间内密集检查「投屏 App 是否被系统弹到主屏」，平时低频兜底 */
    private static volatile long checkEscapedUntil = 0L;
    /** 跟踪到期时刻（launch 后 60 秒）：到期即清掉 trackedPackage，不再轮询 dumpsys */
    private static volatile long trackExpireAt = 0L;

    public static void main(String[] args) {
        try {
            enableHiddenApiExemptions();
            Looper.prepareMainLooper();
            final Context ctx = systemContext();
            if (ctx == null) {
                System.out.println("CTX_FAIL");
                return;
            }
            final String[] argv = args;
            Thread worker = new Thread(new Runnable() {
                @Override
                public void run() {
                    try {
                        serve(ctx, argv);
                    } catch (Throwable t) {
                        System.out.println("FATAL: " + t);
                        t.printStackTrace(System.out);
                    } finally {
                        stopped = true;
                        // 主线程还卡在 Looper.loop() 里：serve() 提前 return（没有 DisplayManager /
                        // createVirtualDisplay 失败）或抛异常时，进程会变成一只既不干活、也不写
                        // state、还占着虚拟屏和 ImageReader 的僵尸宿主，Dart 侧 status() 看不到它，
                        // 只能等下次 stop 才被 pidof 顺手杀掉。这里必须真的退出进程。
                        System.exit(1);
                    }
                }
            }, "vd-serve");
            worker.start();
            Looper.loop();
        } catch (Throwable t) {
            System.out.println("FATAL: " + t);
            t.printStackTrace(System.out);
        }
    }

    /**
     * 关掉 hidden API 限制：app_process 下要反射 InputManager.injectInputEvent /
     * MotionEvent.setDisplayId / ActivityOptions.setLaunchDisplayId，Android 9+ 默认会对
     * 非白名单调用方拦截，补一次 setHiddenApiExemptions 保证直注路径始终可用
     * （否则只能退回 `input -d`，老机型不支持 -d 时输入会落空）。
     */
    private static void enableHiddenApiExemptions() {
        try {
            Class<?> vm = Class.forName("dalvik.system.VMRuntime");
            Object rt = vm.getMethod("getRuntime").invoke(null);
            vm.getMethod("setHiddenApiExemptions", String[].class)
                    .invoke(rt, (Object) new String[]{"L"});
            System.out.println("HIDDEN_API_EXEMPT_OK");
        } catch (Throwable t) {
            System.out.println("HIDDEN_API_EXEMPT_FAIL " + t);
        }
    }

    /** 取系统 Context：ActivityThread.systemMain() → getSystemContext()，再尝试 shell 包上下文。 */
    private static Context systemContext() {
        try {
            Class<?> at = Class.forName("android.app.ActivityThread");
            Object thread = at.getMethod("systemMain").invoke(null);
            Context sys = (Context) at.getMethod("getSystemContext").invoke(thread);
            try {
                return sys.createPackageContext("com.android.shell",
                        Context.CONTEXT_INCLUDE_CODE | Context.CONTEXT_IGNORE_SECURITY);
            } catch (Throwable e) {
                return sys;
            }
        } catch (Throwable t) {
            return null;
        }
    }

    private static void serve(Context ctx, String[] args) throws Exception {
        hostCtx = ctx;
        String cmdFile = "/data/local/tmp/proxypin_vd.cmd";
        String stateFile = "/data/local/tmp/proxypin_vd.state";
        // --start W H DPI CMD STATE
        int base = 0;
        if (args.length > 0 && "--start".equals(args[0])) base = 1;
        if (args.length >= base + 3) {
            width = parseInt(args[base], width);
            height = parseInt(args[base + 1], height);
            dpi = parseInt(args[base + 2], dpi);
        }
        if (args.length >= base + 4) cmdFile = args[base + 3];
        if (args.length >= base + 5) stateFile = args[base + 4];

        displayManager = (DisplayManager) ctx.getSystemService(Context.DISPLAY_SERVICE);
        if (displayManager == null) {
            System.out.println("VD_FAIL no DisplayManager");
            return;
        }
        if (!createDisplay()) {
            System.out.println("VD_FAIL createVirtualDisplay returned null");
            return;
        }
        // 注意：这里不能先写一份 state —— 那时流服务还没起来，state 里的 port= 是 0，
        // Dart 侧 `start()` 的 shell 循环「等 state 出现」很可能就拿到那一份：
        // 页面拿到的 port=0，connect(0) 直接失败 → 首屏只能退回定时截图（1.2s 一帧），
        // 得等用户手动刷新才连上实时流。state 一律在 startStreamServer() 之后写。
        System.out.println("VD_READY display=" + displayId + " " + width + "x" + height + "@" + dpi);

        // 命令在单线程 worker 上按到达顺序串行执行：轮询循环只负责「读文件 + 入队」，
        // 不会被一次 swipe 的按住时长 / shot 的 PNG 编码 / shell fork 卡住
        // （之前都是同步执行：轮询间隔 200ms + 前一条命令的耗时会被叠成「点一下等半秒」）。
        final java.util.concurrent.ExecutorService worker =
                java.util.concurrent.Executors.newSingleThreadExecutor();
        final String stateFileFinal = stateFile;
        commandWorker = worker;
        activeStateFile = stateFile;
        startStreamServer();
        // 流服务起来之后再写 state：port= / token= 一定是最新的，Dart 拿到就能连
        writeState(stateFile);
        File cmd = new File(cmdFile);
        int tick = 0;
        while (!stopped) {
            Thread.sleep(60);
            tick++;
            // 每 3 秒检查一次锁屏状态变化，变了才重写 state（否则 locked= 停在启动那一刻）
            if (tick % 50 == 0) {
                final int lockedNow = isKeyguardLocked() ? 1 : 0;
                if (lockedNow != lastLockedWritten) {
                    worker.execute(new Runnable() {
                        @Override
                        public void run() {
                            writeState(stateFileFinal);
                        }
                    });
                }
            }
            // 「投屏 App 被弹到主屏」检测：交互后 6 秒内每 ~0.7s 查一次（点击触发的
            // startActivity 抢主屏能在半秒级被拉回），平时每 6 秒兜底一次
            if (trackedPackage != null) {
                final long nowMs = android.os.SystemClock.uptimeMillis();
                if (nowMs >= trackExpireAt) {
                    // 跟踪窗口已过：不再周期性 dumpsys，也不再抢回主屏
                    trackedPackage = null;
                } else {
                    final boolean burst = nowMs < checkEscapedUntil;
                    if (tick % (burst ? 25 : 100) == 0) {
                        worker.execute(new Runnable() {
                            @Override
                            public void run() {
                                try {
                                    recoverIfEscaped(ctx);
                                } catch (Throwable t) {
                                    System.out.println("RECOVER_FAIL " + t);
                                }
                            }
                        });
                    }
                }
            }
            if (!cmd.exists()) continue;
            java.util.List<String> batch = readAndClear(cmd);
            if (batch.isEmpty()) continue;
            if (batch.size() > MAX_CMD_BATCH) {
                // 命令文件天生无界（脚本连发 / 外部 `echo >>` 堆积）：一个 tick 只放行有限条，
                // 多出来的丢弃并留日志。否则 worker（单线程无界队列）会越积越多，
                // 内存涨 + 每条命令都要排在几秒前的积压后面（点了半天才响应）。
                boolean hasStop = false;
                for (String s : batch) {
                    if ("stop".equals(s.trim())) {
                        hasStop = true;
                        break;
                    }
                }
                if (hasStop) {
                    // stop 永远优先，不能被截断丢掉
                    stopped = true;
                    break;
                }
                System.out.println("CMD_BATCH_TRUNC " + batch.size());
                batch = batch.subList(0, MAX_CMD_BATCH);
            }
            for (String raw : batch) {
                final String line = raw.trim();
                if (line.isEmpty()) continue;
                if ("stop".equals(line)) {
                    // 置 stopped：只 break 内层 for 的话外层 while 还会继续跑
                    stopped = true;
                    break;
                }
                worker.execute(new Runnable() {
                    @Override
                    public void run() {
                        handleCommand(ctx, line, stateFileFinal, null, 0);
                    }
                });
            }
        }

        // 立刻打断正在 sleep 的手势（shutdownNow 会 interrupt 工作线程）
        closeAllStreamClients();
        closeStreamServer();
        worker.shutdownNow();
        try {
            worker.awaitTermination(600, java.util.concurrent.TimeUnit.MILLISECONDS);
        } catch (Throwable ignored) {
        }
        releaseDisplay();
        try {
            new File(stateFile).delete();
        } catch (Throwable ignored) {
        }
        try {
            cmd.delete();
        } catch (Throwable ignored) {
        }
        System.out.println("VD_STOPPED");
        // 主线程还在 Looper.loop()，直接退出进程
        System.exit(0);
    }

    /** 输入事件只允许注入到已创建好的虚拟屏（displayId>0）：绝不把点击/按键落到主屏。 */
    private static boolean injectAllowed() {
        if (displayId > 0) return true;
        System.out.println("INJECT_SKIP invalid displayId=" + displayId);
        return false;
    }

    /** 是否全 ASCII（`input text` 只支持 ASCII；中文/emoji 会被系统直接拒绝）。 */
    private static boolean isAscii(String s) {
        for (int i = 0; i < s.length(); i++) {
            if (s.charAt(i) > 127) return false;
        }
        return true;
    }

    /**
     * 非 ASCII 文本注入：剪贴板 + KEYCODE_PASTE(279)。
     * `input text` 不支持中文/emoji，但虚拟屏的输入框对粘贴事件是正常响应的；
     * 宿主以 shell uid 运行有剪贴板写权限，粘贴完成后尽量把用户原来的剪贴板内容还原。
     */
    private static boolean pasteText(Context ctx, String text) {
        ClipboardManager cm = null;
        ClipData prev = null;
        boolean setClip = false;
        try {
            cm = (ClipboardManager) ctx.getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null) return false;
            try {
                if (cm.hasPrimaryClip()) prev = cm.getPrimaryClip();
            } catch (Throwable ignored) {
            }
            cm.setPrimaryClip(ClipData.newPlainText("proxypin_vd", text));
            setClip = true;
            Thread.sleep(120);
            boolean ok = keyDirect(279);
            if (!ok) {
                ok = runShell("input -d " + displayId + " keyevent 279", 4000L) != null;
            }
            // 粘贴事件由目标 App 异步处理，等它读完剪贴板再进入 finally 还原
            Thread.sleep(450);
            return ok;
        } catch (Throwable t) {
            System.out.println("PASTE_FAIL " + t);
            return false;
        } finally {
            if (cm != null && setClip) {
                try {
                    // 只有剪贴板仍是我们写入的那份文本时才还原，避免覆盖用户/目标 App 的新剪贴板
                    ClipData cur = cm.getPrimaryClip();
                    boolean ours = cur != null && cur.getItemCount() > 0
                            && text.contentEquals(cur.getItemAt(0).getText());
                    if (ours) {
                        if (prev != null) {
                            cm.setPrimaryClip(prev);
                        } else {
                            // 原来剪贴板是空的：必须清掉刚写进去的文本，不能把用户输入的内容
                            // （可能是密码/验证码）留在系统剪贴板里
                            if (android.os.Build.VERSION.SDK_INT >= 28) {
                                cm.clearPrimaryClip();
                            } else {
                                cm.setPrimaryClip(ClipData.newPlainText("", ""));
                            }
                        }
                    }
                } catch (Throwable ignored) {
                }
            }
        }
    }

    /** 两帧缓冲是否有差异：按 8 字节 long 先比，首个不同立即返回 true（静态帧常见路径）。
     *  语义与整帧 FNV 哈希一致：**任意单字节变化**都会返回 true（帧推进 frameSeq）。 */
    public static boolean frameDiffers(byte[] cur, byte[] prev, int len) {
        if (cur == null || prev == null) return true;
        if (cur.length < len || prev.length < len) return true;
        java.nio.ByteBuffer a = java.nio.ByteBuffer.wrap(cur);
        java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(prev);
        int i = 0;
        for (; i + 8 <= len; i += 8) {
            if (a.getLong(i) != b.getLong(i)) return true;
        }
        for (; i < len; i++) {
            if (cur[i] != prev[i]) return true;
        }
        return false;
    }

    /** 命令回执：只写给发起命令的那个 socket 客户端（写在同一把客户端锁上，不会和帧字节交错）。
     *
     *  <p>[seq] > 0 时把客户端下发的序号原样回带（`ok @12 tap` / `err @12 ...`）：
     *  Dart 侧按序号把回执配对回命令，迟到的回执直接丢掉，不会错配到后面的命令上
     *  （以前是靠「超时的等待者继续占位」来对齐 FIFO，占位对象永远没人认领、无限增长）。
     * 同一条命令只允许回执一次 —— 多出来的那条会被当成别条命令的回执。 */
    private static void reply(StreamClient c, int seq, String line) {
        if (c == null || c.closed) return;
        String out = line;
        if (seq > 0) {
            // 序号插在 ok/err 之后、正文之前：`ok tap` → `ok @12 tap`
            int sp = line.indexOf(' ');
            out = sp < 0 ? (line + " @" + seq) : (line.substring(0, sp) + " @" + seq + line.substring(sp));
        }
        synchronized (c) {
            try {
                c.out.write((out + "\n").getBytes("UTF-8"));
                c.out.flush();
            } catch (Throwable ignored) {
            }
        }
    }

    /** 把一行文本推给所有画面客户端（如 resize 之后的 `size W H`）。 */
    private static void broadcastText(String line) {
        StreamClient[] snapshot;
        synchronized (clientsLock) {
            snapshot = streamClients.toArray(new StreamClient[0]);
        }
        for (StreamClient sc : snapshot) {
            reply(sc, 0, line);
        }
    }

    /** 需要往虚拟屏注入输入的命令：displayId<=0 时一律拒绝并回执，绝不让调用方以为成功了。 */
    private static final java.util.HashSet<String> INJECT_OPS = new java.util.HashSet<>(
            java.util.Arrays.asList("tap", "double_tap", "longpress", "swipe", "key",
                    "back", "home", "recents", "scroll", "text", "open_url"));

    /** handler 认识的全部命令（不认识的才回 `err unknown <op>`，参数不对回 `err <op>: bad arguments`）。 */
    private static final java.util.HashSet<String> KNOWN_OPS = new java.util.HashSet<>(
            java.util.Arrays.asList("stop", "launch", "takeover", "resize", "state", "shot", "tap",
                    "double_tap", "longpress", "swipe", "key", "back", "home", "recents", "scroll",
                    "text", "open_url"));

    private static void sleepQuietly(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /** 单次点击（直注优先，反射不可用回退 `input -d`）。双击命令连调两次用。 */
    private static void tapOnce(int tx, int ty, String rawX, String rawY) {
        if (!gestureDirect(tx, ty, tx, ty, 60)) {
            shell("input -d " + displayId + " tap " + rawX + " " + rawY);
        }
    }

    /**
     * 把坐标夹进虚拟屏范围：越界取边界值（[0, max-1]），max<=0 时返回 0。
     *
     * <p>命令里的坐标是『虚拟屏像素坐标』，来源有脚本、MCP、页面手势换算。任何一处算错
     * （resize 前后尺寸不一致、比例换算除以 0、模型瞎猜）都会传出一个屏外的点，以前原样
     * 注入：事件落在屏外完全没有反馈，用户看到的就是「点了没反应」，还查不出原因。
     */
    static int clampCoord(int v, int max) {
        if (max <= 0) return 0;
        if (v < 0) return 0;
        if (v >= max) return max - 1;
        return v;
    }

    /** 执行一条命令（在单线程 worker 上按到达顺序串行执行）。
     *  [replyTo] 非 null 表示命令来自画面 socket：执行结果用 `ok <op>` / `err <原因>`
     *  回执给调用方（未知命令、displayId<=0 的注入以前都是静默 no-op）；
     *  [seq] > 0 时把客户端下发的序号原样回带（`ok @12 tap`），回执按序号配对。 */
    private static void handleCommand(Context ctx, String line, String stateFile, StreamClient replyTo, int seq) {
        if (stopped) {
            // 宿主正在停机：队列里剩下的命令不会被执行。必须回执 err —— 以前直接 return 静默
            // 丢掉，Dart 侧 sendCommandWithAck 只能等满 900ms 超时，而超时被当成「已送达」
            // （lost=true 但 error==null），调用方以为 tap/launch 真的做了。
            if (line != null && !line.isEmpty()) {
                System.out.println("CMD_SKIP_STOPPING " + line);
                reply(replyTo, seq, "err " + line.split("\\s+")[0] + ": host is stopping");
            }
            return;
        }
        if (line.isEmpty()) return;
        System.out.println("CMD " + line);
        String[] p = line.split("\\s+");
        String op = p[0];
        try {
            // 点击/拖动/按键等交互后可能诱发 App 内 startActivity 抢主屏：进入密集检测窗口
            if (INJECT_OPS.contains(op)) {
                checkEscapedUntil = android.os.SystemClock.uptimeMillis() + 4000L;
            }
            // 统一兜底：displayId<=0（例如 resize 建屏失败）时注入类命令一律拒绝并回执错误
            if (INJECT_OPS.contains(op) && !injectAllowed()) {
                reply(replyTo, seq, "err " + op + ": INJECT_SKIP invalid displayId=" + displayId);
                return;
            }
            // 参数校验：坐标 / 时长 / keycode 必须是整数，滚动方向必须是枚举内的值。
            // 以前坏参数被 parseInt(x, 0) 静默当成 0（`tap abc def` 点在左上角，
            // `scroll sideways` 变成在屏幕中心按住不动），用户看不出是命令写错了。
            String argError = null;
            if ("tap".equals(op) || "double_tap".equals(op) || "longpress".equals(op)) {
                if (p.length < 3 || parseIntStrict(p[1]) == null || parseIntStrict(p[2]) == null) {
                    argError = "err " + op + ": bad arguments";
                }
            } else if ("swipe".equals(op)) {
                if (p.length < 5 || parseIntStrict(p[1]) == null || parseIntStrict(p[2]) == null
                        || parseIntStrict(p[3]) == null || parseIntStrict(p[4]) == null
                        || (p.length >= 6 && parseIntStrict(p[5]) == null)) {
                    argError = "err swipe: bad arguments";
                }
            } else if ("key".equals(op)) {
                if (p.length < 2 || parseIntStrict(p[1]) == null) {
                    argError = "err key: bad arguments";
                }
            } else if ("resize".equals(op)) {
                if (p.length < 4 || parseIntStrict(p[1]) == null || parseIntStrict(p[2]) == null
                        || parseIntStrict(p[3]) == null) {
                    argError = "err resize: bad arguments";
                }
            } else if ("scroll".equals(op)) {
                if (p.length < 2 || !("down".equals(p[1]) || "up".equals(p[1])
                        || "left".equals(p[1]) || "right".equals(p[1]))) {
                    argError = "err scroll: bad arguments";
                }
            }
            if (argError != null) {
                reply(replyTo, seq, argError);
                return;
            }
            // 触摸类命令：先确认屏有合法尺寸，再把坐标夹进 [0, width-1] / [0, height-1]。
            // 尺寸为 0 说明屏还没建好（或刚 release）：不能拿 0 去瞎注入。
            if ("tap".equals(op) || "double_tap".equals(op) || "longpress".equals(op)
                    || "swipe".equals(op)) {
                if (width <= 0 || height <= 0) {
                    reply(replyTo, seq,
                            "err " + op + ": INJECT_SKIP invalid screen size " + width + "x" + height);
                    return;
                }
            }
            boolean handled = false;
            // 已经被「专门的分支」回过执的命令，结尾不能再补一条 `ok <op>`：
            // Dart 侧按 FIFO 把回执一条条对到命令上，多出来的那条会把后续命令的回执
            // 整体错位（前一条的 err 之后又收到 ok，后面的 ok/err 全串位）。
            boolean replied = false;
            if ("stop".equals(op)) {
                stopped = true;
                handled = true;
            } else if ("launch".equals(op) && p.length >= 2) {
                handled = true;
                // displayId<=0（例如 resize 建屏失败）时 launchToDisplay 会把 <0 当 takeover，
                // 直接把 App 投到用户主屏 —— 必须在 launch 前拦住
                if (displayId <= 0) {
                    System.out.println("LAUNCH_FAIL invalid displayId=" + displayId);
                    reply(replyTo, seq, "err launch: INJECT_SKIP invalid displayId=" + displayId);
                    replied = true;
                } else if (!launchToDisplay(ctx, p[1], p.length >= 3 ? p[2] : null, displayId)) {
                    reply(replyTo, seq, "err launch: cannot resolve a launch activity for " + p[1]);
                    replied = true;
                }
            } else if ("takeover".equals(op) && p.length >= 2) {
                handled = true;
                // 拉回主屏：不指定 display，用户就能直接接管这个 App
                if (!launchToDisplay(ctx, p[1], p.length >= 3 ? p[2] : null, -1)) {
                    reply(replyTo, seq, "err takeover: cannot resolve a launch activity for " + p[1]);
                    replied = true;
                }
            } else if ("resize".equals(op) && p.length >= 4) {
                handled = true;
                int nw = parseInt(p[1], width), nh = parseInt(p[2], height), nd = parseInt(p[3], dpi);
                boolean ok = resize(ctx, nw, nh, nd, stateFile);
                reply(replyTo, seq, ok ? ("ok resize " + width + " " + height + " " + dpi)
                        : ("err resize failed (kept " + width + "x" + height + ")"));
                replied = true;
            } else if ("state".equals(op)) {
                handled = true;
                // 重新写 state（锁屏状态会变；Dart 解锁后发一条让它刷新）
                writeState(stateFile);
            } else if ("tap".equals(op) && p.length >= 3) {
                handled = true;
                // 先试直注（不 fork 进程，快 100~300ms）；反射不可用再回退 `input -d`
                // 越界坐标先夹进屏内，夹完再喂给回退的 `input`（否则 shell 那条路又用回原值）
                int tx = clampCoord(parseInt(p[1], 0), width);
                int ty = clampCoord(parseInt(p[2], 0), height);
                tapOnce(tx, ty, Integer.toString(tx), Integer.toString(ty));
            } else if ("double_tap".equals(op) && p.length >= 3) {
                handled = true;
                // 双击 = 同一坐标连发两次 tap，间隔 ~90ms：两条 tap 命令之间可能被别的
                // 命令插队（双击就散了），所以放在同一条命令里按序连发
                int dx = clampCoord(parseInt(p[1], 0), width);
                int dy = clampCoord(parseInt(p[2], 0), height);
                String rawX = Integer.toString(dx), rawY = Integer.toString(dy);
                tapOnce(dx, dy, rawX, rawY);
                sleepQuietly(90);
                tapOnce(dx, dy, rawX, rawY);
            } else if ("longpress".equals(op) && p.length >= 3) {
                handled = true;
                int tx = clampCoord(parseInt(p[1], 0), width);
                int ty = clampCoord(parseInt(p[2], 0), height);
                if (!gestureDirect(tx, ty, tx, ty, 600)) {
                    String sx = Integer.toString(tx), sy = Integer.toString(ty);
                    shell("input -d " + displayId + " swipe " + sx + " " + sy + " " + sx + " " + sy + " 600");
                }
            } else if ("swipe".equals(op) && p.length >= 5) {
                handled = true;
                // 可选第 5 个参数是时长（毫秒）：用户在预览上拖动时按滑动距离给时长，
                // 短拖是点拖、长拖是快滑，手感才对
                int sx = clampCoord(parseInt(p[1], 0), width);
                int sy = clampCoord(parseInt(p[2], 0), height);
                int ex = clampCoord(parseInt(p[3], 0), width);
                int ey = clampCoord(parseInt(p[4], 0), height);
                // 时长和 Dart 侧的 swipe 一样夹到 [30, 5000]：<=0 会让直注当成长按不放，
                // 几万毫秒会把 worker 线程占住（单线程串行，后面的命令全得等）
                int dur = clampInt(p.length >= 6 ? parseInt(p[5], 300) : 300, 30, 5000);
                if (!gestureDirect(sx, sy, ex, ey, dur)) {
                    shell("input -d " + displayId + " swipe " + sx + " " + sy + " " + ex + " " + ey
                            + " " + dur);
                }
            } else if ("key".equals(op) && p.length >= 2) {
                handled = true;
                if (!keyDirect(parseInt(p[1], 0))) {
                    shell("input -d " + displayId + " keyevent " + p[1]);
                }
            } else if ("back".equals(op)) {
                handled = true;
                if (!keyDirect(4)) shell("input -d " + displayId + " keyevent 4");
            } else if ("home".equals(op)) {
                handled = true;
                if (!keyDirect(3)) shell("input -d " + displayId + " keyevent 3");
            } else if ("recents".equals(op)) {
                handled = true;
                if (!keyDirect(187)) shell("input -d " + displayId + " keyevent 187");
            } else if ("open_url".equals(op) && line.length() > 9) {
                handled = true;
                String url = line.substring(9).trim().replace("'", "'\\''");
                shell("am start -a android.intent.action.VIEW -d '" + url + "' -f 0x18000000 --display " + displayId);
            } else if ("shot".equals(op)) {
                handled = true;
                // shot <path> [maxWidth]：maxWidth>0 时先缩到该宽度再编码，
                // 传输体积按平方下降（预览每 1.2s 一帧，720 宽改 540 宽 base64 小近一半）
                int maxW = p.length >= 3 ? parseInt(p[2], 0) : 0;
                shoot(p.length >= 2 ? p[1] : DEFAULT_SHOT, maxW);
            } else if ("scroll".equals(op) && p.length >= 2) {
                handled = true;
                // 以屏幕中心为基准的整屏滑动：down = 内容上移（看后面的内容）
                int cx = width / 2, cy = height / 2;
                String dir = p[1];
                int fromX = cx, fromY = cy, toX = cx, toY = cy;
                int delta = (int) (height * 0.35);
                if ("down".equals(dir)) { fromY = cy + delta; toY = cy - delta; }
                else if ("up".equals(dir)) { fromY = cy - delta; toY = cy + delta; }
                else if ("right".equals(dir)) { fromX = cx + (int) (width * 0.3); toX = cx - (int) (width * 0.3); }
                else if ("left".equals(dir)) { fromX = cx - (int) (width * 0.3); toX = cx + (int) (width * 0.3); }
                if (!gestureDirect(fromX, fromY, toX, toY, 260)) {
                    shell("input -d " + displayId + " swipe " + fromX + " " + fromY + " " + toX + " " + toY + " 260");
                }
            } else if ("text".equals(op) && line.length() > 5) {
                handled = true;
                String txt = line.substring(5);
                boolean done = false;
                if (!isAscii(txt)) done = pasteText(ctx, txt);
                if (!done) {
                    shell("input -d " + displayId + " text '" + txt.replace("'", "'\\''") + "'");
                }
            }
            if (!handled) {
                // 兜底：以前未知命令直接落到 if 链末尾，什么也不做也不回声 ——
                // Dart 只看到「命令已写入 socket」就当成功了
                if (KNOWN_OPS.contains(op)) {
                    reply(replyTo, seq, "err " + op + ": bad arguments");
                } else {
                    System.out.println("CMD_UNKNOWN " + line);
                    reply(replyTo, seq, "err unknown " + op);
                }
                return;
            }
            if (!replied) reply(replyTo, seq, "ok " + op);
        } catch (Throwable t) {
            System.out.println("CMD_FAIL " + t);
            reply(replyTo, seq, "err " + op + ": " + t);
        }
    }

    /** 创建虚拟屏（resize 时先 release 再由本方法重建） */
    private static boolean createDisplay() {
        // 虚拟屏必须给一个 surface，否则 screencap 拿不到内容。
        imageReader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3);
        imageThread = new HandlerThread("vd-img");
        imageThread.start();
        imageReader.setOnImageAvailableListener(new ImageReader.OnImageAvailableListener() {
            @Override
            public void onImageAvailable(ImageReader r) {
                Image img = null;
                try {
                    img = r.acquireLatestImage();
                    if (img != null) copyLatest(img);
                } catch (Throwable ignored) {
                } finally {
                    if (img != null) img.close();
                }
            }
        }, new Handler(imageThread.getLooper()));
        synchronized (frameLock) {
            publishedFrame = null;
            freeFrames.clear();
            frameWidth = 0;
            frameHeight = 0;
            forceFramePublish = true;
            frameLock.notifyAll();
        }

        virtualDisplay = displayManager.createVirtualDisplay(NAME, width, height, dpi,
                imageReader.getSurface(),
                DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
                        | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY,
                null, null);
        if (virtualDisplay == null || virtualDisplay.getDisplay() == null) {
            // 建屏失败：必须把刚申请的 ImageReader / HandlerThread 一起放掉。
            // 以前直接 return false，resize 回滚重试一次就多留一个 ImageReader(3 张
            // 缓冲的 Surface) + 一条 vd-img 线程，宿主进程一直活着的话越攒越多。
            releaseDisplay();
            return false;
        }
        displayId = virtualDisplay.getDisplay().getDisplayId();
        return true;
    }

    /** 把 ImageReader 最新一帧拷成紧凑 RGBA（rowStride 带对齐填充，必须逐像素处理）。 */
    private static void copyLatest(Image img) {
        int w = img.getWidth();
        int h = img.getHeight();
        if (w <= 0 || h <= 0) return;
        Image.Plane[] planes = img.getPlanes();
        if (planes == null || planes.length == 0) return;
        java.nio.ByteBuffer buf = planes[0].getBuffer();
        int pixelStride = planes[0].getPixelStride();
        int rowStride = planes[0].getRowStride();
        int need = w * h * 4;
        byte[] dst;
        synchronized (frameLock) {
            dst = takeFreeFrame(need);
        }
        if (dst == null) dst = new byte[need];
        if (pixelStride == 4 && rowStride == w * 4) {
            buf.rewind();
            buf.get(dst, 0, need);
        } else {
            for (int y = 0; y < h; y++) {
                int rowStart = y * rowStride;
                int dstOff = y * w * 4;
                for (int x = 0; x < w; x++) {
                    int src = rowStart + x * pixelStride;
                    dst[dstOff] = buf.get(src);
                    dst[dstOff + 1] = buf.get(src + 1);
                    dst[dstOff + 2] = buf.get(src + 2);
                    dst[dstOff + 3] = buf.get(src + 3);
                    dstOff += 4;
                }
            }
        }
        // 与上一帧缓冲直接比较（按 long 批比、首个不同即 break）：旧实现每帧都对
        // 3.7MB 缓冲跑一遍全量 FNV-1a（每字节一次乘法的串行依赖链），静止画面时
        // 采集线程 CPU 大头全花在这。语义不变：任意单字节变化都会推进 frameSeq。
        byte[] prevFrameBytes;
        synchronized (frameLock) {
            FrameBuf pf = publishedFrame;
            prevFrameBytes = pf == null ? null : pf.data;
        }
        boolean differs = w != lastFrameW || h != lastFrameH
                || prevFrameBytes == null || prevFrameBytes == dst
                || frameDiffers(dst, prevFrameBytes, need);
        boolean published = false;
        synchronized (frameLock) {
            if (forceFramePublish || differs || w != lastFrameW || h != lastFrameH) {
                forceFramePublish = false;
                lastFrameW = w;
                lastFrameH = h;
                FrameBuf previous = publishedFrame;
                publishedFrame = new FrameBuf(dst);
                frameWidth = w;
                frameHeight = h;
                frameSeq++;
                published = true;
                if (previous != null) releaseFrameLocked(previous);
                frameLock.notifyAll();
            }
        }
        if (!published) {
            // 静态帧：这块没发布出去的缓冲还回池里复用，避免每帧都新分配几 MB
            synchronized (frameLock) {
                if (freeFrames.size() < 4) freeFrames.add(dst);
            }
        }
    }

    /** 把最近一帧写成 PNG 文件（shell 身份创建，其它 uid 可读）。 */
    private static void shoot(String path, int maxWidth) {
        FrameSnap snap = acquireFrame();
        if (snap == null) {
            System.out.println("VD_SHOT_EMPTY");
            return;
        }
        try {
            byte[] rgba = snap.buf.data;
            int w = snap.w;
            int h = snap.h;
            if (maxWidth > 0 && w > maxWidth) {
                int dw = maxWidth;
                int dh = Math.max(1, (int) ((long) h * maxWidth / w));
                rgba = downscale(rgba, w, h, dw, dh);
                w = dw;
                h = dh;
            }
            byte[] png = encodePng(rgba, w, h);
            File f = new File(path);
            // 先写临时文件再原子 rename：Dart 侧靠「文件存在且非空」判断截图完成，
            // 直接写目标文件可能读到写了一半的 PNG。
            File tmp = new File(path + ".tmp." + android.os.Process.myPid());
            java.io.FileOutputStream fo = new java.io.FileOutputStream(tmp);
            try {
                fo.write(png);
                fo.flush();
            } finally {
                fo.close();
            }
            try {
                tmp.setReadable(true, false);
            } catch (Throwable ignored) {
            }
            if (!tmp.renameTo(f)) {
                try {
                    f.delete();
                } catch (Throwable ignored) {
                }
                if (!tmp.renameTo(f)) {
                    java.io.FileInputStream in = new java.io.FileInputStream(tmp);
                    try {
                        java.io.FileOutputStream fo2 = new java.io.FileOutputStream(f);
                        try {
                            byte[] b = new byte[65536];
                            int n;
                            while ((n = in.read(b)) > 0) fo2.write(b, 0, n);
                            fo2.flush();
                        } finally {
                            fo2.close();
                        }
                    } finally {
                        in.close();
                    }
                    try {
                        tmp.delete();
                    } catch (Throwable ignored) {
                    }
                }
            }
            try {
                f.setReadable(true, false);
            } catch (Throwable ignored) {
            }
            System.out.println("VD_SHOT_OK " + png.length + " " + w + "x" + h + " seq=" + snap.seq);
        } catch (Throwable t) {
            System.out.println("VD_SHOT_FAIL " + t);
        } finally {
            releaseFrame(snap.buf);
        }
    }

    /** 最近邻缩小（预览用）：只拷 4 字节像素，不依赖 Skia。 */
    private static byte[] downscale(byte[] src, int w, int h, int dw, int dh) {
        byte[] out = new byte[dw * dh * 4];
        for (int y = 0; y < dh; y++) {
            int sy = (int) ((long) y * h / dh);
            int srow = sy * w * 4;
            int drow = y * dw * 4;
            for (int x = 0; x < dw; x++) {
                int sx = (int) ((long) x * w / dw) * 4;
                int s = srow + sx;
                int d = drow + x * 4;
                out[d] = src[s];
                out[d + 1] = src[s + 1];
                out[d + 2] = src[s + 2];
                out[d + 3] = src[s + 3];
            }
        }
        return out;
    }

    /** 极简 PNG 编码（RGBA 8888 + Up 滤波）：不依赖 Bitmap / Skia，app_process 里一定可用。 */
    private static byte[] encodePng(byte[] rgba, int w, int h) throws Exception {
        int rowLen = w * 4 + 1;
        byte[] raw = new byte[rowLen * h];
        // 每行用 PNG filter 2（Up）：与上一行做差。UI 截图大片同色，差值多是 0，
        // Deflater 压缩率明显好于 filter 0（原样存），预览每帧 base64 更小、也更快
        for (int y = 0; y < h; y++) {
            int src = y * w * 4;
            int dst = y * rowLen;
            raw[dst] = 2;
            if (y == 0) {
                System.arraycopy(rgba, src, raw, dst + 1, w * 4);
            } else {
                int prev = src - w * 4;
                for (int i = 0; i < w * 4; i++) {
                    raw[dst + 1 + i] = (byte) ((rgba[src + i] & 0xff) - (rgba[prev + i] & 0xff));
                }
            }
        }
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        out.write(new byte[]{(byte) 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A});
        java.io.ByteArrayOutputStream ihdr = new java.io.ByteArrayOutputStream();
        writeInt(ihdr, w);
        writeInt(ihdr, h);
        ihdr.write(8);  // bit depth
        ihdr.write(6);  // color type RGBA
        ihdr.write(0);
        ihdr.write(0);
        ihdr.write(0);
        writeChunk(out, "IHDR", ihdr.toByteArray());

        java.util.zip.Deflater def = new java.util.zip.Deflater(4);
        def.setInput(raw);
        def.finish();
        java.io.ByteArrayOutputStream idat = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[65536];
        while (!def.finished()) {
            int n = def.deflate(buf);
            if (n > 0) idat.write(buf, 0, n);
        }
        def.end();
        writeChunk(out, "IDAT", idat.toByteArray());
        writeChunk(out, "IEND", new byte[0]);
        return out.toByteArray();
    }

    private static void writeInt(java.io.ByteArrayOutputStream out, int v) {
        out.write((v >>> 24) & 0xff);
        out.write((v >>> 16) & 0xff);
        out.write((v >>> 8) & 0xff);
        out.write(v & 0xff);
    }

    private static void writeChunk(java.io.ByteArrayOutputStream out, String type, byte[] data) throws Exception {
        writeInt(out, data.length);
        byte[] t = type.getBytes("US-ASCII");
        out.write(t);
        out.write(data);
        java.util.zip.CRC32 crc = new java.util.zip.CRC32();
        crc.update(t);
        crc.update(data);
        writeInt(out, (int) crc.getValue());
    }

    private static void releaseDisplay() {
        try {
            if (virtualDisplay != null) virtualDisplay.release();
        } catch (Throwable ignored) {
        }
        try {
            // 先摘掉回调再 close：否则 vd-img 线程的 Handler 队列里还会跑一次回调，
            // acquireLatestImage 在已关闭的 ImageReader 上抛 IllegalStateException。
            if (imageReader != null) imageReader.setOnImageAvailableListener(null, null);
        } catch (Throwable ignored) {
        }
        try {
            if (imageReader != null) imageReader.close();
        } catch (Throwable ignored) {
        }
        // 旧采集线程：quitSafely() 只是投递「退出请求」，线程还会把已排队的回调跑完。
        // 快速连续 resize 时新旧两个 vd-img 线程会同时在跑 ImageReader 回调（新屏的采集
        // 落到旧线程的 Handler 上 / 两个线程抢同一份帧缓冲）。这里 join 等它退干净，
        // 但带 2 秒上限：不能因为某个线程卡死把 worker（单线程命令队列）堵住。
        final HandlerThread oldImageThread = imageThread;
        if (oldImageThread != null) {
            try {
                oldImageThread.quitSafely();
                oldImageThread.join(2000);
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
            } catch (Throwable ignored) {
            }
        }
        virtualDisplay = null;
        imageReader = null;
        imageThread = null;
        // 屏已销毁：必须清掉 displayId，否则后续 injectAllowed() 仍放行，把点击注入到不存在的屏
        // （某些 ROM 会回退到默认屏 → 点到用户主屏）
        displayId = -1;
        // 屏没了，缓存的帧参数也不能留：resize 之后新屏尺寸不同，但 publishedFrame 里
        // 还是旧尺寸的画面 —— 推流会继续按旧宽高发（客户端坐标映射全错），
        // 空闲池里那几块旧尺寸缓冲白占内存。这里一并清掉并强制下一帧重新发布。
        synchronized (frameLock) {
            publishedFrame = null;
            frameWidth = 0;
            frameHeight = 0;
            lastFrameW = 0;
            lastFrameH = 0;
            forceFramePublish = true;
            freeFrames.clear();
            frameLock.notifyAll();
        }
    }

    /** 切换分辨率：release 后重建（屏上的任务会随之销毁，需要重新 launch）。
     *  返回 true 只有「新尺寸真的建成了」；回滚到旧尺寸 / 停机都返回 false（由调用方回执 err）。 */
    private static boolean resize(Context ctx, int w, int h, int d, String stateFile) {
        if (w <= 0 || h <= 0 || d <= 0) {
            System.out.println("RESIZE_FAIL invalid args");
            return false;
        }
        final int oldW = width, oldH = height, oldDpi = dpi;
        releaseDisplay();
        width = w;
        height = h;
        dpi = d;
        if (!createDisplay()) {
            // 新尺寸建屏失败：退回旧尺寸重建，别把正在跑的虚拟屏整没了
            System.out.println("RESIZE_FAIL create failed, rollback to " + oldW + "x" + oldH);
            width = oldW;
            height = oldH;
            dpi = oldDpi;
            if (!createDisplay()) {
                // 新尺寸和旧尺寸都建不出来：立即停机并删 state，
                // 绝不 writeState 留下 display=-1 但 pid 存活、Dart status 报 alive 的僵尸
                System.out.println("RESIZE_FAIL rollback failed, stopping host");
                releaseDisplay();
                stopped = true;
                try {
                    new File(stateFile).delete();
                } catch (Throwable ignored) {
                }
                return false;
            }
            writeState(stateFile);
            // 回滚后尺寸是旧的：把真实尺寸推给已连接的客户端，调用方也能据此判失败
            broadcastText("size " + width + " " + height);
            return false;
        }
        writeState(stateFile);
        // 尺寸推给所有画面客户端：Dart 悬浮小窗 / 原生悬浮窗的触摸坐标映射要跟着换，
        // 否则还按旧宽高换算（点哪儿都不对）
        broadcastText("size " + width + " " + height);
        System.out.println("VD_RESIZED display=" + displayId + " " + width + "x" + height + "@" + dpi);
        return true;
    }

    /**
     * 把应用启动到指定 display；targetDisplay < 0 表示主屏（takeover）。
     * 先试 launcher intent，拿不到就退回 `am start -n pkg/Activity`。
     * 返回是否真的投出去了（包不存在 / 解析不到入口 Activity 时返回 false，
     * 调用方据此回执 err，而不是让 Dart 以为投屏成功并把它记进「虚拟屏上的 App」）。
     */
    private static boolean launchToDisplay(Context ctx, String pkg, String activity, int targetDisplay) {
        try {
            Intent intent;
            if (activity != null && !activity.isEmpty()) {
                intent = new Intent(Intent.ACTION_MAIN).setClassName(pkg, activity);
            } else {
                intent = ctx.getPackageManager().getLaunchIntentForPackage(pkg);
            }
            if (intent == null) {
                System.out.println("LAUNCH_FALLBACK " + pkg);
                String explicit = resolveLauncherActivity(pkg);
                if (explicit == null) {
                    System.out.println("LAUNCH_FAIL no launch intent for " + pkg);
                    return false;
                }
                intent = new Intent(Intent.ACTION_MAIN).setClassName(pkg, explicit);
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            if (targetDisplay >= 0) {
                // 虚拟屏上强制开新任务实例：即使主屏已经开着同一个 App，也不复用/移动主屏那个任务
                // （复用主屏任务时系统可能把主屏任务拉到前台 → 用户点到虚拟屏里的 App 却跳回主屏）
                intent.addFlags(Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
                Bundle options = ActivityOptions.makeBasic().setLaunchDisplayId(targetDisplay).toBundle();
                ctx.startActivity(intent, options);
                trackedPackage = pkg;
                trackExpireAt = android.os.SystemClock.uptimeMillis() + 60000L;
                checkEscapedUntil = android.os.SystemClock.uptimeMillis() + 10000L;
                System.out.println("LAUNCH_OK " + pkg + " display=" + targetDisplay);
            } else {
                ctx.startActivity(intent);
                // 用户主动拉回主屏：不再自动抢回来
                trackedPackage = null;
                trackExpireAt = 0L;
                checkEscapedUntil = 0L;
                System.out.println("TAKEOVER_OK " + pkg);
            }
            return true;
        } catch (Throwable t) {
            System.out.println("LAUNCH_FAIL " + t);
            // 兜底：少数应用会拒绝带 launchDisplayId 的 ActivityOptions，退回 shell 的 am start --display
            String comp = (activity != null && !activity.isEmpty()) ? activity : resolveLauncherActivity(pkg);
            if (comp != null) {
                String displayArg = targetDisplay >= 0
                        ? (" --display " + targetDisplay + " -f 0x18000000")
                        : "";
                shell("am start" + displayArg + " -n " + pkg + "/" + comp);
                if (targetDisplay >= 0) {
                    trackedPackage = pkg;
                    trackExpireAt = android.os.SystemClock.uptimeMillis() + 60000L;
                    checkEscapedUntil = android.os.SystemClock.uptimeMillis() + 10000L;
                } else {
                    // 用户主动拉回主屏：不跟踪、不抢回
                    trackedPackage = null;
                    trackExpireAt = 0L;
                    checkEscapedUntil = 0L;
                }
                System.out.println("LAUNCH_AM_OK " + pkg + "/" + comp);
                return true;
            }
            return false;
        }
    }

    /** `cmd package resolve-activity --brief <pkg>` → "pkg/Activity" 取后半段 */
    private static String resolveLauncherActivity(String pkg) {
        String out = runShell("cmd package resolve-activity --brief " + pkg + " | tail -n1", 5000L);
        if (out == null) return null;
        String last = null;
        for (String line : out.split("\n")) {
            if (!line.trim().isEmpty()) last = line.trim();
        }
        if (last == null) return null;
        int slash = last.indexOf('/');
        if (slash < 0 || slash == last.length() - 1) return null;
        String comp = last.substring(slash + 1);
        // `resolve-activity --brief` 常见输出是 `pkg/.MainActivity`（短横线写法）：
        // Intent.setClassName(pkg, ".MainActivity") 不会自动补包名，必须展开成全类名
        if (comp.startsWith(".")) comp = last.substring(0, slash) + comp;
        return comp;
    }

    /**
     * 投屏的 App 自己 startActivity 抢到主屏（没带 launchDisplayId）时，把它拉回虚拟屏。
     * 只在 launch 后 60 秒内、每 3 秒检查一次 —— 长期轮询 dumpsys 太贵。
     *
     * <p>必须只看「主屏（display 0）上 resumed 的包」：旧实现 `grep -m1 topResumedActivity`
     * 拿的是整份 dumpsys 里第一条匹配，多屏时可能正好是虚拟屏自己的那一节 ——
     * 于是 App 明明好好地待在虚拟屏上，每 3 秒却被当成「逃逸」重新 launch 一次（界面被重置）。
     */
    private static void recoverIfEscaped(Context ctx) {
        final String pkg = trackedPackage;
        if (pkg == null || displayId <= 0) return;
        if (android.os.SystemClock.uptimeMillis() >= trackExpireAt) {
            trackedPackage = null;
            return;
        }
        final String[] top = resumedInfoOnDisplay(0);
        if (top == null || top[0] == null || !top[0].equals(pkg)) return;
        System.out.println("RECOVER " + pkg + " task=" + top[1]);
        // 优先把抢到主屏的那个任务「搬」回虚拟屏：以前直接在主屏按 HOME，
        // 会把主屏当前任务（用户可能正在用的别的 App）一起顶到桌面。
        boolean moved = false;
        if (top[1] != null) moved = moveTaskToDisplay(top[1], displayId);
        if (moved) {
            System.out.println("RECOVER_MOVED " + pkg + " task=" + top[1]);
            // 任务已整体搬到虚拟屏，界面状态还在，不用再 launch 一次（会重置页面）
            return;
        }
        // 搬不动才退回：只对主屏发 HOME（不带 -d 会同时发给当前焦点屏，
        // 虚拟屏若是焦点会把虚拟屏 App 也退掉）
        shell("input -d 0 keyevent 3");
        if (displayId <= 0) return;
        launchToDisplay(ctx, pkg, null, displayId);
    }

    /**
     * 把指定任务移到目标屏幕。Android 各版本可用的命令不同：
     * 11+ 支持 `am task move-task <taskId> <displayId>`，老版本用
     * `am stack move-task <taskId> <stackId> true`（需先从 `am stack list` 找到目标屏的 stack）。
     * 成功返回 true。
     */
    private static boolean moveTaskToDisplay(String taskId, int targetDisplay) {
        if (taskId == null || taskId.isEmpty()) return false;
        String out = shellOutput("am task move-task " + taskId + " " + targetDisplay);
        if (out != null && !out.contains("Error") && !out.contains("Exception")
                && !out.contains("Unknown command") && !out.contains("Usage")) {
            return true;
        }
        final String stackId = stackIdForDisplay(targetDisplay);
        if (stackId == null) return false;
        out = shellOutput("am stack move-task " + taskId + " " + stackId + " true");
        return out != null && !out.contains("Error") && !out.contains("Exception")
                && !out.contains("Unknown command") && !out.contains("Usage");
    }

    /** 解析 `am stack list` / `am root-task list` 找目标屏的 stack id。 */
    private static String stackIdForDisplay(int targetDisplay) {
        final String out = shellOutput("am stack list");
        if (out == null) return null;
        java.util.regex.Pattern idPat =
                java.util.regex.Pattern.compile("(?:Stack|RootTask|Task) id=(\\d+)\\b[^\\n]*displayId=(\\d+)");
        java.util.regex.Matcher m = idPat.matcher(out);
        while (m.find()) {
            try {
                if (Integer.parseInt(m.group(2)) == targetDisplay) return m.group(1);
            } catch (Throwable ignored) {
            }
        }
        return null;
    }

    /** 跑 shell 并把合并后的输出带回来（超时强杀子进程，绝不卡死单线程 worker）。 */
    private static String shellOutput(String command) {
        return runShell(command, 8000L);
    }

    /**
     * 统一的 shell 执行器：独立排空线程读干净 stdout/stderr（避免管道满卡死），
     * 调用线程用 waitFor(timeout) 限时；超时立即 destroyForcibly 强杀子进程。
     * 返回合并输出；超时或启动失败返回 null。
     */
    private static String runShell(String command, long timeoutMs) {
        Process p = null;
        Thread drainer = null;
        try {
            ProcessBuilder pb = new ProcessBuilder("sh", "-c", command);
            pb.redirectErrorStream(true);
            p = pb.start();
            final StringBuilder sb = new StringBuilder();
            final BufferedReader reader = new BufferedReader(new InputStreamReader(p.getInputStream()));
            drainer = new Thread(new Runnable() {
                @Override
                public void run() {
                    String line;
                    try {
                        while ((line = reader.readLine()) != null) {
                            if (!line.isEmpty() && line.startsWith("Error")) {
                                System.out.println("SHELL_ERR " + line + " · " + command);
                            }
                            if (sb.length() < 32768) sb.append(line).append('\n');
                        }
                    } catch (Throwable ignored) {
                    } finally {
                        try {
                            reader.close();
                        } catch (Throwable ignored) {
                        }
                    }
                }
            }, "vd-shell-drain");
            drainer.setDaemon(true);
            drainer.start();
            if (!p.waitFor(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                System.out.println("SHELL_TIMEOUT " + timeoutMs + "ms · " + command);
                try {
                    p.destroy();
                } catch (Throwable ignored) {
                }
                try {
                    p.destroyForcibly();
                } catch (Throwable ignored) {
                }
                try {
                    drainer.join(300);
                } catch (Throwable ignored) {
                }
                return null;
            }
            try {
                drainer.join(500);
            } catch (Throwable ignored) {
            }
            int code = p.exitValue();
            if (code != 0) System.out.println("SHELL_EXIT " + code + " · " + command);
            return sb.toString();
        } catch (Throwable t) {
            System.out.println("SHELL_FAIL " + t);
            return null;
        } finally {
            if (p != null) {
                try {
                    p.destroy();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    /** 指定屏幕 resumed 的 {包名, 所在 taskId}；只跑一次 dumpsys（不再重复解析）。 */
    private static String[] resumedInfoOnDisplay(int targetDisplay) {
        String dump = runShell("dumpsys activity activities", 8000L);
        return dump == null ? null : parseResumedInfo(dump, targetDisplay);
    }

    /** 纯函数：解析 `dumpsys activity activities` 文本里指定屏 resumed 的包名与 taskId。 */
    public static String[] parseResumedInfo(String dump, int targetDisplay) {
        java.util.regex.Pattern displayNum =
                java.util.regex.Pattern.compile("Display #(\\d+)|mDisplayId=(\\d+)");
        java.util.regex.Pattern pkgPattern = java.util.regex.Pattern.compile("u\\d+\\s+([^/\\s]+)/");
        java.util.regex.Pattern taskPat =
                java.util.regex.Pattern.compile("(?:Task|RootTask|ActivityStack)\\{[^}]*#(\\d+)");
        int curDisplay = -1;
        boolean sawDisplayHeader = false;
        String curTask = null;
        String[] result = null;
        for (String line : dump.split("\n")) {
            java.util.regex.Matcher dm = displayNum.matcher(line);
            if (dm.find()) {
                sawDisplayHeader = true;
                String g = dm.group(1) != null ? dm.group(1) : dm.group(2);
                try {
                    curDisplay = Integer.parseInt(g);
                } catch (Throwable ignored) {
                }
                curTask = null;
                continue;
            }
            java.util.regex.Matcher tm = taskPat.matcher(line);
            if (tm.find()) {
                curTask = tm.group(1);
            }
            if (!line.contains("ResumedActivity")) continue;
            java.util.regex.Matcher pm = pkgPattern.matcher(line);
            if (!pm.find()) continue;
            if (curDisplay == targetDisplay) {
                result = new String[]{pm.group(1), curTask};
                break;
            }
            // 老系统没有 Display 分段：把第一条当成主屏的
            if (!sawDisplayHeader && targetDisplay == 0 && result == null) {
                result = new String[]{pm.group(1), curTask};
            }
        }
        return result;
    }

    /** 跑一条不关心输出的 shell 命令（带超时保护）。 */
    private static void shell(String command) {
        runShell(command, 8000L);
    }

    private static boolean isKeyguardLocked() {
        try {
            Context c = hostCtx;
            if (c == null) return false;
            android.app.KeyguardManager km =
                    (android.app.KeyguardManager) c.getSystemService(Context.KEYGUARD_SERVICE);
            return km != null && km.isKeyguardLocked();
        } catch (Throwable t) {
            return false;
        }
    }

    private static void writeState(String path) {
        // 没有有效虚拟屏时禁止写出 display=-1 的「假 alive」状态；删掉旧 state 让 Dart 侧立刻看到停机
        if (displayId <= 0) {
            try {
                new File(path).delete();
            } catch (Throwable ignored) {
            }
            return;
        }
        // 先写 .tmp 再 rename：App 侧 status() 是「cat 这个文件」，直接覆盖写会被读到半截
        // （display= 那行还没落盘 → 误判成「没在运行」）
        final boolean lockedNow = isKeyguardLocked();
        lastLockedWritten = lockedNow ? 1 : 0;
        String content = "display=" + displayId + "\n"
                + "pid=" + android.os.Process.myPid() + "\n"
                + "width=" + width + "\n"
                + "height=" + height + "\n"
                + "dpi=" + dpi + "\n"
                + "locked=" + (lockedNow ? 1 : 0) + "\n"
                + "port=" + (streamPort > 0 ? streamPort : 0) + "\n"
                + "token=" + (streamToken == null ? "" : streamToken) + "\n";
        File tmp = new File(path + ".tmp");
        try {
            FileWriter fw = new FileWriter(tmp);
            fw.write(content);
            fw.close();
            File dst = new File(path);
            // rename(2) 本身就是原子替换；失败就直接覆盖写（FileWriter 默认截断）
            if (!tmp.renameTo(dst)) {
                FileWriter direct = new FileWriter(dst);
                direct.write(content);
                direct.close();
            }
        } catch (Throwable t) {
            System.out.println("STATE_FAIL " + t);
        }
    }

    /**
     * 原子读走命令文件里的全部命令并删除文件（宿主与写入方靠「读-删」交接，不需要锁）。
     * 返回 list 而不是单条：连点时后一条用 >> 追加，一次性取走才不会互相覆盖。
     */
    private static java.util.List<String> readAndClear(File file) {
        java.util.List<String> lines = new java.util.ArrayList<>();
        if (!file.exists()) return lines;
        // 先改名再读：改名是原子的，紧接着写入方 `echo >> 原路径` 会新建一个文件，
        // 不会出现「读完还没删」这段时间里追加的命令被 delete 一起删掉（快速连点丢手势）。
        File taken = new File(file.getPath() + ".take");
        if (file.renameTo(taken)) {
            BufferedReader reader = null;
            try {
                reader = new BufferedReader(new FileReader(taken));
                String line;
                while ((line = reader.readLine()) != null) {
                    lines.add(line);
                }
            } catch (Throwable ignored) {
            } finally {
                if (reader != null) {
                    try {
                        reader.close();
                    } catch (Throwable ignored) {
                    }
                }
                try {
                    taken.delete();
                } catch (Throwable ignored) {
                }
            }
            return lines;
        }
        // 改名失败（目录不可写等）：退回读+删
        BufferedReader reader = null;
        try {
            reader = new BufferedReader(new FileReader(file));
            String line;
            while ((line = reader.readLine()) != null) {
                lines.add(line);
            }
        } catch (Throwable t) {
            // 读失败按「没有命令」处理
        } finally {
            if (reader != null) {
                try {
                    reader.close();
                } catch (Throwable ignored) {
                }
            }
            try {
                file.delete();
            } catch (Throwable ignored) {
            }
        }
        return lines;
    }

    // ==================== 直接注入触摸 / 按键事件 ====================

    /// 反射 InputManager.injectInputEvent 直接把触摸 / 按键事件注入虚拟屏：
    /// 每次 tap / back 不用 fork 一个 `input` 进程（省 100~300ms，连点/拖动跟手得多）。
    /// 任何一步反射失败（机型屏蔽 hidden API / 没有 setDisplayId）都把对应开关置 true，
    /// 后面一律回退 `input -d` —— 绝不冒「事件落到主屏点到用户界面」的风险。
    private static boolean inputDirectBroken = false;
    private static boolean keyDirectBroken = false;
    private static boolean inputManagerFailed = false;
    private static Object inputManagerObj;
    private static java.lang.reflect.Method injectEventMethod;
    private static java.lang.reflect.Method motionSetDisplayMethod;
    private static java.lang.reflect.Method keySetDisplayMethod;

    private static synchronized boolean ensureInputManager() {
        if (inputManagerFailed) return false;
        if (injectEventMethod != null && inputManagerObj != null) return true;
        try {
            Class<?> imClass = Class.forName("android.hardware.input.InputManager");
            Object im = imClass.getMethod("getInstance").invoke(null);
            if (im == null) {
                inputManagerFailed = true;
                inputDirectBroken = true;
                keyDirectBroken = true;
                return false;
            }
            injectEventMethod = imClass.getMethod("injectInputEvent", android.view.InputEvent.class, int.class);
            inputManagerObj = im;
            return true;
        } catch (Throwable t) {
            inputManagerFailed = true;
            inputDirectBroken = true;
            keyDirectBroken = true;
            System.out.println("INPUT_DIRECT_UNAVAILABLE " + t);
            return false;
        }
    }

    private static synchronized boolean ensureMotionSetDisplay() {
        if (motionSetDisplayMethod != null) return true;
        try {
            motionSetDisplayMethod = android.view.MotionEvent.class.getMethod("setDisplayId", int.class);
            return true;
        } catch (Throwable t) {
            inputDirectBroken = true;
            System.out.println("INPUT_DIRECT_UNAVAILABLE " + t);
            return false;
        }
    }

    private static synchronized boolean ensureKeySetDisplay() {
        if (keySetDisplayMethod != null) return true;
        try {
            try {
                keySetDisplayMethod = android.view.KeyEvent.class.getMethod("setDisplayId", int.class);
            } catch (NoSuchMethodException e) {
                keySetDisplayMethod = Class.forName("android.view.InputEvent").getMethod("setDisplayId", int.class);
            }
            return true;
        } catch (Throwable t) {
            keyDirectBroken = true;
            System.out.println("KEY_DIRECT_UNAVAILABLE " + t);
            return false;
        }
    }

    private static android.view.MotionEvent.PointerProperties[] motionProps;
    private static android.view.MotionEvent.PointerCoords[] motionCoords;

    private static boolean sendMotion(int action, float x, float y, long downTime, long eventTime) {
        android.view.MotionEvent ev = null;
        try {
            if (displayId <= 0) return false;
            if (motionProps == null) {
                motionProps = new android.view.MotionEvent.PointerProperties[1];
                motionProps[0] = new android.view.MotionEvent.PointerProperties();
                motionProps[0].id = 0;
                motionProps[0].toolType = android.view.MotionEvent.TOOL_TYPE_FINGER;
                motionCoords = new android.view.MotionEvent.PointerCoords[1];
                motionCoords[0] = new android.view.MotionEvent.PointerCoords();
            }
            motionCoords[0].x = x;
            motionCoords[0].y = y;
            motionCoords[0].pressure = 1.0f;
            motionCoords[0].size = 1.0f;
            // 用带 PointerProperties 的 obtain：toolType=FINGER、pressure/size 正常，
            // 某些 App（Compose / WebView / 自定义手势识别）按 toolType、压力判断真假触摸
            ev = android.view.MotionEvent.obtain(downTime, eventTime, action, 1, motionProps, motionCoords,
                    0, 0, 1.0f, 1.0f, 0, 0, android.view.InputDevice.SOURCE_TOUCHSCREEN, 0);
            motionSetDisplayMethod.invoke(ev, displayId);
            Object ok = injectEventMethod.invoke(inputManagerObj, ev, 0);
            return Boolean.TRUE.equals(ok);
        } catch (Throwable t) {
            inputDirectBroken = true;
            System.out.println("INPUT_DIRECT_FAIL " + t);
            return false;
        } finally {
            if (ev != null) ev.recycle();
        }
    }

    private static boolean sendKey(int action, int code, long downTime, long eventTime) {
        android.view.KeyEvent ev = null;
        try {
            ev = new android.view.KeyEvent(downTime, eventTime, action, code, 0);
            ev.setSource(android.view.InputDevice.SOURCE_KEYBOARD);
            keySetDisplayMethod.invoke(ev, displayId);
            Object ok = injectEventMethod.invoke(inputManagerObj, ev, 0);
            return Boolean.TRUE.equals(ok);
        } catch (Throwable t) {
            keyDirectBroken = true;
            System.out.println("KEY_DIRECT_FAIL " + t);
            return false;
        }
    }

    /// 直接注入按键（back / home / recents / 任意 keycode）。失败返回 false，调用方回退 `input -d`。
    private static boolean keyDirect(int code) {
        if (keyDirectBroken) return false;
        if (!ensureInputManager()) return false;
        if (!ensureKeySetDisplay()) return false;
        long now = android.os.SystemClock.uptimeMillis();
        boolean down = sendKey(android.view.KeyEvent.ACTION_DOWN, code, now, now);
        boolean up = sendKey(android.view.KeyEvent.ACTION_UP, code, now, now + 40);
        return down && up;
    }

    /// 一次手势（tap / 长按 / 拖动共用）：p 点相同就是按住 duration 再抬起，否则按 60Hz 插值发 MOVE。
    /// 失败返回 false，调用方回退 `input -d`。
    private static boolean gestureDirect(float x1, float y1, float x2, float y2, int durationMs) {
        if (inputDirectBroken) return false;
        if (!ensureInputManager()) return false;
        if (!ensureMotionSetDisplay()) return false;
        long down = android.os.SystemClock.uptimeMillis();
        if (!sendMotion(android.view.MotionEvent.ACTION_DOWN, x1, y1, down, down)) return false;
        int dur = Math.max(30, durationMs);
        boolean samePoint = x1 == x2 && y1 == y2;
        try {
            if (samePoint) {
                // 按住不动：不发 MOVE，直接等够时长再抬（长按识别要求按下后无移动）
                Thread.sleep(dur);
                long up = android.os.SystemClock.uptimeMillis();
                if (!sendMotion(android.view.MotionEvent.ACTION_UP, x1, y1, down, up)) {
                    sendMotion(android.view.MotionEvent.ACTION_CANCEL, x1, y1, down, up + 1);
                    return false;
                }
                return true;
            }
            int steps = Math.max(2, dur / 16);
            long stepMs = Math.max(1, dur / steps);
            for (int i = 1; i <= steps; i++) {
                Thread.sleep(stepMs);
                float t = i / (float) steps;
                float x = x1 + (x2 - x1) * t;
                float y = y1 + (y2 - y1) * t;
                int action = i == steps ? android.view.MotionEvent.ACTION_UP : android.view.MotionEvent.ACTION_MOVE;
                long now = android.os.SystemClock.uptimeMillis();
                if (!sendMotion(action, x, y, down, now)) {
                    // 中途失败：补 ACTION_CANCEL 取消这次直注手势，再返回 false 让调用方
                    // 完整回退 `input -d`，避免既点了「按下」又跳过「抬起」导致界面卡住
                    sendMotion(android.view.MotionEvent.ACTION_CANCEL, x, y, down, now + 1);
                    return false;
                }
            }
        } catch (InterruptedException e) {
            // shutdownNow 会中断 worker：发 CANCEL 收尾并返回 false 触发回退，同时保留中断标记
            sendMotion(android.view.MotionEvent.ACTION_CANCEL, x2, y2, down,
                    android.os.SystemClock.uptimeMillis());
            Thread.currentThread().interrupt();
            return false;
        } catch (Throwable t) {
            inputDirectBroken = true;
            System.out.println("INPUT_DIRECT_FAIL " + t);
            sendMotion(android.view.MotionEvent.ACTION_CANCEL, x2, y2, down,
                    android.os.SystemClock.uptimeMillis());
            return false;
        }
        return true;
    }

    // ==================== 实时画面流 ====================

    /** 单个画面流客户端（最多 4 个：页面预览、悬浮小窗/原生悬浮窗互不踢线）。 */
    private static final class StreamClient {
        final Socket socket;
        final OutputStream out;
        volatile boolean enabled = false;
        volatile boolean closed = false;
        volatile int maxWidth = 360;
        volatile int fps = 30;
        /** 0=auto（能用 JPEG 就用），1=强制 PNG，2=强制 JPEG */
        volatile int format = 0;
        volatile int quality = 80;
        volatile long lastSeq = -1;
        volatile long nextAtNanos = 0;
        volatile boolean jpegBroken = false;
        /** 每个客户端自己的编码器状态：不同客户端的分辨率/格式不同，共用一套静态缓冲
         *  既会互相覆盖，也会让单个慢客户端阻塞所有客户端（现在的发送线程按客户端独立）。 */
        byte[] scaleBuf;
        byte[] rawBuf;
        byte[] deflateBuf = new byte[65536];
        java.util.zip.Deflater deflater;
        android.graphics.Bitmap bitmap;
        int bitmapW = 0;
        int bitmapH = 0;
        java.io.ByteArrayOutputStream jpegOut;
        java.io.ByteArrayOutputStream pngIdat;
        java.io.ByteArrayOutputStream pngOut;

        StreamClient(Socket socket) throws Exception {
            this.socket = socket;
            this.out = new BufferedOutputStream(socket.getOutputStream(), 512 * 1024);
        }

        void closeQuietly() {
            closed = true;
            try {
                out.close();
            } catch (Throwable ignored) {
            }
            try {
                socket.close();
            } catch (Throwable ignored) {
            }
        }
    }

    /** 画面流/控制 socket 的访问令牌：任何本机 App 都能连 127.0.0.1，必须握手认证，
     *  否则普通应用就能偷看虚拟屏画面或注入点击（令牌写进 /data/local/tmp 的 state，
     *  只有 shell 身份能读 → 只有本 App 通过 Shizuku/root 拿到）。 */
    private static volatile String streamToken = "";

    private static void ensureStreamToken() {
        if (streamToken != null && !streamToken.isEmpty()) return;
        try {
            java.security.SecureRandom r = new java.security.SecureRandom();
            byte[] b = new byte[16];
            r.nextBytes(b);
            StringBuilder sb = new StringBuilder(32);
            for (byte x : b) sb.append(String.format(java.util.Locale.US, "%02x", x & 0xff));
            streamToken = sb.toString();
        } catch (Throwable t) {
            streamToken = Long.toHexString(System.nanoTime()) + Long.toHexString(Double.doubleToLongBits(Math.random()));
        }
    }

    private static int clampInt(int v, int lo, int hi) {
        return v < lo ? lo : (v > hi ? hi : v);
    }

    private static void startStreamServer() {
        try {
            ensureStreamToken();
            streamServer = new ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"));
            streamPort = streamServer.getLocalPort();
            System.out.println("VD_STREAM_PORT " + streamPort);
            Thread accept = new Thread(new Runnable() {
                @Override
                public void run() {
                    while (!stopped) {
                        try {
                            // 局部快照：closeStreamServer() 会把 streamServer 置 null，
                            // 直接读字段可能 NPE（被 catch 成 VD_STREAM_ACCEPT_FAIL 日志噪声）
                            final ServerSocket srv = streamServer;
                            if (srv == null) break;
                            final Socket client = srv.accept();
                            client.setTcpNoDelay(true);
                            if (liveStreamConns.incrementAndGet() > MAX_STREAM_CLIENTS * 2) {
                                // 连接数上限：超过就直接关掉，不再为它起一个读线程
                                liveStreamConns.decrementAndGet();
                                try {
                                    client.close();
                                } catch (Throwable ignored) {
                                }
                                System.out.println("VD_STREAM_BUSY");
                                continue;
                            }
                            final StreamClient sc = new StreamClient(client);
                            // 不在 accept 时就登记/踢旧连接：未通过 hello 握手的连接不应该占名额，
                            // 否则本机任意 App 开几条不发数据的连接就能把正常预览挤掉。
                            startStreamReader(sc);
                        } catch (Throwable t) {
                            if (!stopped) System.out.println("VD_STREAM_ACCEPT_FAIL " + t);
                        }
                    }
                }
            }, "vd-stream-accept");
            accept.setDaemon(true);
            accept.start();
        } catch (Throwable t) {
            System.out.println("VD_STREAM_FAIL " + t);
        }
    }

    private static void removeStreamClient(StreamClient sc) {
        synchronized (clientsLock) {
            streamClients.remove(sc);
        }
        sc.closeQuietly();
    }

    private static void closeAllStreamClients() {
        StreamClient[] snapshot;
        synchronized (clientsLock) {
            snapshot = streamClients.toArray(new StreamClient[0]);
            streamClients.clear();
        }
        for (StreamClient sc : snapshot) {
            sc.closeQuietly();
        }
    }

    private static void startStreamReader(final StreamClient sc) {
        Thread reader = new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    BufferedReader br = new BufferedReader(new InputStreamReader(sc.socket.getInputStream(), "UTF-8"));
                    // 未握手的连接设读超时：防止本机程序开着一堆只连不发的 socket 无限占用读线程
                    try {
                        sc.socket.setSoTimeout(10000);
                    } catch (Throwable ignored) {
                    }
                    String line;
                    boolean authed = false;
                    while ((line = br.readLine()) != null) {
                        final String cmd = line.trim();
                        if (cmd.isEmpty()) continue;
                        if (!authed) {
                            // 第一条必须是 `hello <token>`；不带/带错直接断开（防本机其它 App 连上来偷画面/注入点击）
                            if (cmd.equals("hello " + streamToken)) {
                                authed = true;
                                try {
                                    sc.socket.setSoTimeout(0);
                                } catch (Throwable ignored) {
                                }
                                boolean rejected = false;
                                synchronized (clientsLock) {
                                    if (stopped) {
                                        rejected = true;
                                    } else {
                                        if (streamClients.size() >= MAX_STREAM_CLIENTS) {
                                            // 超过上限：踢掉最早的一路，保证新来的（通常是当前界面）能连上
                                            StreamClient old = streamClients.remove(0);
                                            old.closeQuietly();
                                        }
                                        streamClients.add(sc);
                                    }
                                }
                                if (rejected) break;
                                // 握手成功回一条文本 ack：客户端只有在收到它之后才把连接标为
                                // connected 并下发 stream start / 控制命令（避免命令抢在认证前丢失）
                                synchronized (sc) {
                                    try {
                                        // v2 后缀 = 本宿主会为每条控制命令回 ok/err（Dart 侧据此决定是否等回执）
                                        sc.out.write("ack hello v2\n".getBytes("UTF-8"));
                                        sc.out.flush();
                                    } catch (Throwable e) {
                                        break;
                                    }
                                }
                                System.out.println("VD_STREAM_CLIENT");
                                startClientSender(sc);
                            } else {
                                System.out.println("VD_STREAM_UNAUTH");
                                break;
                            }
                            continue;
                        }
                        // 客户端等下发的命令形如 `@<seq> <cmd>`：拆出序号（回执里原样带回），
                        // 剩下的部分再当普通命令处理。没有 `@` 前缀 = 不需要回执序号（旧命令文件通道同格式）。
                        int cmdSeq = 0;
                        final String body;
                        String seqErr = null;
                        if (cmd.startsWith("@")) {
                            int sp = cmd.indexOf(' ');
                            String head = sp < 0 ? cmd.substring(1) : cmd.substring(1, sp);
                            // 序号必须是纯数字：以前的 parseInt(head, 0) 遇到 `@12x tap` 解析成 0，
                            // 于是整行（含 @12x）被当成命令 → 回 `err unknown @12x`（没带序号），
                            // 客户端配不上回执，只能等满 900ms 超时再按「已送达」处理。
                            boolean digits = head.length() > 0 && head.length() <= 9;
                            for (int i = 0; digits && i < head.length(); i++) {
                                char ch = head.charAt(i);
                                if (ch < '0' || ch > '9') digits = false;
                            }
                            int parsed = digits ? parseInt(head, 0) : 0;
                            if (parsed > 0) {
                                cmdSeq = parsed;
                                body = sp < 0 ? "" : cmd.substring(sp + 1).trim();
                            } else {
                                body = "";
                                seqErr = "err bad seq prefix @" + head;
                            }
                        } else {
                            body = cmd;
                        }
                        if (seqErr != null) {
                            System.out.println("CMD_BAD_SEQ " + cmd);
                            reply(sc, 0, seqErr);
                            continue;
                        }
                        if (body.isEmpty()) {
                            // `@12` 后面没有任何命令：必须回一条 err，静默 continue 会让
                            // 客户端把这一条挂满 900ms 超时（还当成执行成功）
                            reply(sc, cmdSeq, "err empty command");
                            continue;
                        }
                        if (body.startsWith("stream ")) {
                            System.out.println("CMD " + body);
                            String[] p = body.split("\\s+");
                            if (p.length >= 2 && "stop".equals(p[1])) {
                                sc.enabled = false;
                            } else if (p.length >= 2 && "start".equals(p[1])) {
                                sc.maxWidth = clampInt(p.length >= 3 ? parseInt(p[2], 360) : 360, 60, 2160);
                                sc.fps = clampInt(p.length >= 4 ? parseInt(p[3], 30) : 30, 1, 240);
                                if (p.length >= 5) sc.format = clampInt(parseInt(p[4], 0), 0, 2);
                                if (p.length >= 6) sc.quality = clampInt(parseInt(p[5], 80), 30, 95);
                                sc.lastSeq = -1; // 立刻推一帧
                                sc.nextAtNanos = 0;
                                sc.enabled = true;
                                synchronized (frameLock) {
                                    frameLock.notifyAll();
                                }
                            }
                            // stream 命令在 reader 线程直接处理（不进 worker）：只有客户端
                            // 显式带了 `@<seq>` 时才回执，不带序号的（Dart 的 requestFrames /
                            // 悬浮窗）依旧不产生任何回执行。
                            if (cmdSeq > 0) reply(sc, cmdSeq, "ok stream");
                            continue;
                        }
                        final java.util.concurrent.ExecutorService w = commandWorker;
                        if (w == null) continue;
                        final int seqForCmd = cmdSeq;
                        w.execute(new Runnable() {
                            @Override
                            public void run() {
                                handleCommand(hostCtx, body, activeStateFile, sc, seqForCmd);
                            }
                        });
                    }
                } catch (Throwable ignored) {
                } finally {
                    // 读线程退出即释放一条连接名额（握手失败/超时也走这里）
                    liveStreamConns.decrementAndGet();
                    removeStreamClient(sc);
                }
            }
        }, "vd-stream-read");
        reader.setDaemon(true);
        reader.start();
    }

    /**
     * 每个已认证客户端一条独立发送线程：慢/挂死的客户端只会卡住自己（以前共用一条发送线程，
     * 一个客户端不读数据把 TCP 窗口塞满，所有客户端画面一起停摆）；空闲时在 frameLock 上等
     * 新帧通知而不是空转，按各自 fps 节流、各自 maxWidth 缩放。
     */
    private static void startClientSender(final StreamClient sc) {
        Thread sender = new Thread(new Runnable() {
            @Override
            public void run() {
                senderLoop(sc);
            }
        }, "vd-stream-send");
        sender.setDaemon(true);
        sender.start();
    }

    private static void senderLoop(StreamClient c) {
        try {
            while (!stopped && !c.closed) {
                try {
                    FrameSnap snap = null;
                    synchronized (frameLock) {
                        long seq = frameSeq;
                        if (!c.enabled || seq <= 0 || seq == c.lastSeq) {
                            long waitMs = 500;
                            frameLock.wait(waitMs);
                            continue;
                        }
                        long now = System.nanoTime();
                        if (now < c.nextAtNanos) {
                            long ms = (c.nextAtNanos - now) / 1000000L;
                            if (ms < 1) ms = 1;
                            frameLock.wait(Math.min(ms, 100));
                            continue;
                        }
                        if (publishedFrame == null || frameWidth <= 0 || frameHeight <= 0) {
                            frameLock.wait(50);
                            continue;
                        }
                        publishedFrame.refs++;
                        snap = new FrameSnap(publishedFrame, frameWidth, frameHeight, seq);
                    }
                    long started = System.nanoTime();
                    boolean ok;
                    try {
                        ok = sendStreamFrame(c, snap);
                    } finally {
                        releaseFrame(snap.buf);
                    }
                    if (!ok) break;
                    synchronized (frameLock) {
                        if (snap.seq > c.lastSeq) c.lastSeq = snap.seq;
                    }
                    c.nextAtNanos = started + 1000000000L / Math.max(1, c.fps);
                } catch (InterruptedException e) {
                    if (stopped) break;
                } catch (Throwable t) {
                    try {
                        Thread.sleep(20);
                    } catch (Throwable ignored) {
                    }
                }
            }
        } finally {
            try {
                if (c.bitmap != null && !c.bitmap.isRecycled()) c.bitmap.recycle();
            } catch (Throwable ignored) {
            }
            try {
                if (c.deflater != null) c.deflater.end();
            } catch (Throwable ignored) {
            }
            removeStreamClient(c);
        }
    }

    private static boolean sendStreamFrame(StreamClient c, FrameSnap snap) {
        try {
            byte[] rgba = snap.buf.data;
            int w = snap.w;
            int h = snap.h;
            if (rgba == null || w <= 0 || h <= 0) return false;
            int maxW = c.maxWidth;
            if (maxW > 0 && w > maxW) {
                int dw = maxW;
                int dh = Math.max(1, (int) ((long) h * maxW / w));
                int need = dw * dh * 4;
                if (c.scaleBuf == null || c.scaleBuf.length < need) c.scaleBuf = new byte[need];
                downscaleInto(rgba, w, h, dw, dh, c.scaleBuf);
                rgba = c.scaleBuf;
                w = dw;
                h = dh;
            }
            byte[] payload;
            int wireFmt;
            if (c.format != 1 && !c.jpegBroken) {
                byte[] jpg = null;
                try {
                    jpg = encodeJpegFast(c, rgba, w, h, c.quality);
                } catch (Throwable t) {
                    c.jpegBroken = true;
                    System.out.println("VD_JPEG_FAIL " + t);
                }
                if (jpg != null) {
                    payload = jpg;
                    wireFmt = 2;
                } else {
                    payload = encodePngFast(c, rgba, w, h);
                    wireFmt = 1;
                }
            } else {
                payload = encodePngFast(c, rgba, w, h);
                wireFmt = 1;
            }
            // v2 帧头：0xFF + fmt(1: PNG / 2: JPEG) + w(4B) + h(4B) + len(4B) = 14 字节
            byte[] header = new byte[14];
            header[0] = (byte) 0xFF;
            header[1] = (byte) wireFmt;
            putInt(header, 2, w);
            putInt(header, 6, h);
            putInt(header, 10, payload.length);
            synchronized (c) {
                c.out.write(header);
                c.out.write(payload);
                c.out.flush();
            }
            return true;
        } catch (Throwable t) {
            System.out.println("VD_STREAM_SEND_FAIL " + t);
            return false;
        }
    }

    private static void putInt(byte[] b, int off, int v) {
        b[off] = (byte) ((v >>> 24) & 0xff);
        b[off + 1] = (byte) ((v >>> 16) & 0xff);
        b[off + 2] = (byte) ((v >>> 8) & 0xff);
        b[off + 3] = (byte) (v & 0xff);
    }

    /** 最近邻缩到指定尺寸（写入调用方给的复用缓冲，流式推帧不每帧分配新数组）。 */
    private static void downscaleInto(byte[] src, int w, int h, int dw, int dh, byte[] out) {
        for (int y = 0; y < dh; y++) {
            int sy = (int) ((long) y * h / dh);
            int srow = sy * w * 4;
            int drow = y * dw * 4;
            for (int x = 0; x < dw; x++) {
                int sx = (int) ((long) x * w / dw) * 4;
                int s = srow + sx;
                int d = drow + x * 4;
                out[d] = src[s];
                out[d + 1] = src[s + 1];
                out[d + 2] = src[s + 2];
                out[d + 3] = src[s + 3];
            }
        }
    }

    /**
     * JPEG 编码（复用 Bitmap，走系统原生 libjpeg/skia）：比纯 Java Deflater PNG 快数倍、
     * 体积小 3~10 倍，高帧率（60~120fps）才推得动。
     * 首次失败（极少数机型 app_process 下 Bitmap 不可用）会置 jpegBroken 自动退回 PNG。
     */
    private static byte[] encodeJpegFast(StreamClient c, byte[] rgba, int w, int h, int quality) throws Exception {
        if (c.bitmap == null || c.bitmapW != w || c.bitmapH != h || c.bitmap.isRecycled()) {
            if (c.bitmap != null && !c.bitmap.isRecycled()) c.bitmap.recycle();
            c.bitmap = android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888);
            c.bitmapW = w;
            c.bitmapH = h;
        }
        // ImageReader(RGBA_8888) 的字节序与 Bitmap(ARGB_8888) 的内存布局一致（R,G,B,A），可直接拷
        c.bitmap.copyPixelsFromBuffer(java.nio.ByteBuffer.wrap(rgba, 0, w * h * 4));
        int q = clampInt(quality, 30, 95);
        if (c.jpegOut == null) c.jpegOut = new java.io.ByteArrayOutputStream(Math.max(2048, w * h / 6));
        else c.jpegOut.reset();
        if (!c.bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, q, c.jpegOut)) return null;
        return c.jpegOut.toByteArray();
    }

    /**
     * 流式专用的快速 PNG 编码：复用该客户端自己的 raw/deflate/输出缓冲（BEST_SPEED），
     * 避免每帧分配几 MB 临时数组与重复初始化压缩器。
     */
    private static byte[] encodePngFast(StreamClient c, byte[] rgba, int w, int h) throws Exception {
        int rowLen = w * 4 + 1;
        int rawLen = rowLen * h;
        if (c.rawBuf == null || c.rawBuf.length != rawLen) c.rawBuf = new byte[rawLen];
        byte[] raw = c.rawBuf;
        for (int y = 0; y < h; y++) {
            int src = y * w * 4;
            int dst = y * rowLen;
            raw[dst] = 2; // Up 滤波
            if (y == 0) {
                System.arraycopy(rgba, src, raw, dst + 1, w * 4);
            } else {
                int prev = src - w * 4;
                for (int i = 0; i < w * 4; i++) {
                    raw[dst + 1 + i] = (byte) ((rgba[src + i] & 0xff) - (rgba[prev + i] & 0xff));
                }
            }
        }
        if (c.deflater == null) {
            c.deflater = new java.util.zip.Deflater(1);
        } else {
            c.deflater.reset();
        }
        c.deflater.setInput(raw);
        c.deflater.finish();
        if (c.pngIdat == null) c.pngIdat = new java.io.ByteArrayOutputStream(Math.max(1024, rawLen / 16));
        else c.pngIdat.reset();
        byte[] buf = c.deflateBuf;
        while (!c.deflater.finished()) {
            int n = c.deflater.deflate(buf);
            if (n > 0) c.pngIdat.write(buf, 0, n);
        }
        if (c.pngOut == null) c.pngOut = new java.io.ByteArrayOutputStream(c.pngIdat.size() + 64);
        else c.pngOut.reset();
        java.io.ByteArrayOutputStream out = c.pngOut;
        out.write(new byte[]{(byte) 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A});
        java.io.ByteArrayOutputStream ihdr = new java.io.ByteArrayOutputStream();
        writeInt(ihdr, w);
        writeInt(ihdr, h);
        ihdr.write(8);
        ihdr.write(6);
        ihdr.write(0);
        ihdr.write(0);
        ihdr.write(0);
        writeChunk(out, "IHDR", ihdr.toByteArray());
        writeChunk(out, "IDAT", c.pngIdat.toByteArray());
        writeChunk(out, "IEND", new byte[0]);
        return out.toByteArray();
    }

    private static void closeStreamServer() {
        try {
            if (streamServer != null) streamServer.close();
        } catch (Throwable ignored) {
        }
        streamServer = null;
    }

    private static int parseInt(String value, int fallback) {
        try {
            return Integer.parseInt(value.trim());
        } catch (Throwable t) {
            return fallback;
        }
    }

    /** 严格整数解析：畸形参数返回 null。
     *  以前坐标/时长都靠 parseInt(x, 0) 兜底成 0 —— `tap abc def` 会静默点成左上角 (0,0)。 */
    private static Integer parseIntStrict(String value) {
        try {
            return Integer.parseInt(value.trim());
        } catch (Throwable t) {
            return null;
        }
    }
}
