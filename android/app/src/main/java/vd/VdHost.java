package vd;

import android.app.ActivityOptions;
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
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;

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
 * <p>控制方式：宿主每 200ms 读一次命令文件（读一条删一条），命令都是一行文本：
 * <ul>
 *   <li>{@code launch <pkg>} —— 把应用启动到虚拟屏</li>
 *   <li>{@code tap x y} / {@code swipe x1 y1 x2 y2} / {@code key <code>} / {@code text <s>}</li>
 *   <li>{@code stop} —— 释放虚拟屏并退出</li>
 * </ul>
 * 选文件而不是 socket：命令文件由 shell 侧用 echo 写入，App 侧不需要长连接、不担心断线重连。
 *
 * <p>注意：本类运行在独立的 app_process 进程里，进程内没有 Flutter、没有 Application 初始化，
 * 也不需要它们。所有依赖都通过反射拿系统 Context。
 */
public final class VdHost {
    private static final String NAME = "proxypin_vd";
    private static volatile boolean stopped = false;

    public static void main(String[] args) {
        try {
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
        int width = 720, height = 1280, dpi = 320;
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

        DisplayManager dm = (DisplayManager) ctx.getSystemService(Context.DISPLAY_SERVICE);
        if (dm == null) {
            System.out.println("VD_FAIL no DisplayManager");
            return;
        }

        // 虚拟屏必须给一个 surface，否则 screencap 拿不到内容。
        ImageReader reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3);
        HandlerThread ht = new HandlerThread("vd-img");
        ht.start();
        reader.setOnImageAvailableListener(new ImageReader.OnImageAvailableListener() {
            @Override
            public void onImageAvailable(ImageReader r) {
                Image img = null;
                try {
                    img = r.acquireLatestImage();
                } catch (Throwable ignored) {
                } finally {
                    if (img != null) img.close();
                }
            }
        }, new Handler(ht.getLooper()));

        VirtualDisplay vd = dm.createVirtualDisplay(NAME, width, height, dpi, reader.getSurface(),
                DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
                        | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY,
                null, null);
        if (vd == null || vd.getDisplay() == null) {
            System.out.println("VD_FAIL createVirtualDisplay returned null");
            return;
        }
        final int displayId = vd.getDisplay().getDisplayId();
        writeState(stateFile, displayId, width, height, dpi);
        System.out.println("VD_READY display=" + displayId + " " + width + "x" + height + "@" + dpi);

        File cmd = new File(cmdFile);
        while (!stopped) {
            Thread.sleep(200);
            if (!cmd.exists()) continue;
            String line = readAndClear(cmd);
            if (line == null) continue;
            line = line.trim();
            if (line.isEmpty()) continue;
            System.out.println("CMD " + line);
            String[] p = line.split("\\s+");
            try {
                String op = p[0];
                if ("stop".equals(op)) {
                    break;
                } else if ("launch".equals(op) && p.length >= 2) {
                    launch(ctx, displayId, p[1]);
                } else if ("tap".equals(op) && p.length >= 3) {
                    shell("input -d " + displayId + " tap " + p[1] + " " + p[2]);
                } else if ("swipe".equals(op) && p.length >= 5) {
                    shell("input -d " + displayId + " swipe " + p[1] + " " + p[2] + " " + p[3] + " " + p[4]);
                } else if ("key".equals(op) && p.length >= 2) {
                    shell("input -d " + displayId + " keyevent " + p[1]);
                } else if ("text".equals(op) && line.length() > 5) {
                    shell("input -d " + displayId + " text '" + line.substring(5).replace("'", "'\\''") + "'");
                }
            } catch (Throwable t) {
                System.out.println("CMD_FAIL " + t);
            }
        }

        try {
            vd.release();
        } catch (Throwable ignored) {
        }
        try {
            reader.close();
        } catch (Throwable ignored) {
        }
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

    private static void launch(Context ctx, int displayId, String pkg) {
        try {
            Intent intent = ctx.getPackageManager().getLaunchIntentForPackage(pkg);
            if (intent == null) {
                System.out.println("LAUNCH_FAIL no launch intent for " + pkg);
                return;
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            Bundle options = ActivityOptions.makeBasic().setLaunchDisplayId(displayId).toBundle();
            ctx.startActivity(intent, options);
            System.out.println("LAUNCH_OK " + pkg);
        } catch (Throwable t) {
            System.out.println("LAUNCH_FAIL " + t);
        }
    }

    private static void shell(String command) {
        try {
            Process p = Runtime.getRuntime().exec(new String[]{"sh", "-c", command});
            p.waitFor();
        } catch (Throwable t) {
            System.out.println("SHELL_FAIL " + t);
        }
    }

    private static void writeState(String path, int displayId, int w, int h, int dpi) {
        try {
            FileWriter fw = new FileWriter(path);
            fw.write("display=" + displayId + "\n");
            fw.write("pid=" + android.os.Process.myPid() + "\n");
            fw.write("width=" + w + "\n");
            fw.write("height=" + h + "\n");
            fw.write("dpi=" + dpi + "\n");
            fw.close();
        } catch (Throwable t) {
            System.out.println("STATE_FAIL " + t);
        }
    }

    /** 原子读一条命令并删除文件（宿主与写入方靠「读-删」交接，不需要锁）。 */
    private static String readAndClear(File file) {
        BufferedReader reader = null;
        try {
            reader = new BufferedReader(new FileReader(file));
            String line = reader.readLine();
            return line;
        } catch (Throwable t) {
            return null;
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
    }

    private static int parseInt(String value, int fallback) {
        try {
            return Integer.parseInt(value.trim());
        } catch (Throwable t) {
            return fallback;
        }
    }
}
