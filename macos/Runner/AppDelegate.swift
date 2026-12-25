import Cocoa
import Darwin
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
    
    override func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.raiseOpenFileLimit()
        super.applicationDidFinishLaunching(notification)
    }

    /// macOS GUI 进程默认 `RLIMIT_NOFILE` 软限制只有 256 —— 代理每条连接至少占 2 个
    /// socket FD，再加 DNS socketpair 很快触顶（errno 24 "Too many open files"，上游 #1069）。
    /// 启动时把软限制抬到 8192（不超过系统硬限制；硬限制不足时尝试一并抬高）。
    private static func raiseOpenFileLimit() {
        let target: rlim_t = 8192
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        if limit.rlim_cur >= target { return }
        if limit.rlim_max < target {
            var hard = rlimit(rlim_cur: target, rlim_max: target)
            if setrlimit(RLIMIT_NOFILE, &hard) == 0 { return }
        }
        var soft = limit
        soft.rlim_cur = min(target, limit.rlim_max)
        if soft.rlim_cur > limit.rlim_cur {
            setrlimit(RLIMIT_NOFILE, &soft)
        }
    }

    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
    
    override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in NSApp.windows {
                if !window.isVisible {
                    window.setIsVisible(true)
                }
                window.makeKeyAndOrderFront(self)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        return true
    }
    
    override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
      return true
    }

    override func applicationWillTerminate(_ notification: Notification) {
        AppLifecycleChannel.appDetached()
        NSLog("applicationWillTerminate")
    }
    
}
