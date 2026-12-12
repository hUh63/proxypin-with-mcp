package com.network.proxy

import android.content.Intent
import android.content.res.Configuration
import com.network.proxy.plugin.AppLifecyclePlugin
import com.network.proxy.plugin.InstalledAppsPlugin
import com.network.proxy.plugin.McpPlugin
import com.network.proxy.plugin.MethodHandlerPlugin
import com.network.proxy.plugin.PictureInPicturePlugin
import com.network.proxy.plugin.ProcessInfoPlugin
import com.network.proxy.plugin.VpnServicePlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine


class MainActivity : FlutterActivity() {
    private val lifecycleChannel: AppLifecyclePlugin = AppLifecyclePlugin()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pluginRegister(flutterEngine)
        handleOpenMcpSettings(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleOpenMcpSettings(intent)
    }

    /** 悬浮球面板「MCP 设置」跳转：把 intent 目标转发给 Flutter 侧导航 */
    private fun handleOpenMcpSettings(intent: Intent?) {
        if (intent?.getBooleanExtra("com.proxy.openMcpSettings", false) == true) {
            McpPlugin.requestOpenMcpSettings()
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // 先在同步栈里自己进小窗（不等 Dart 往返，上游 #703 / #812），
        // 再通知 Dart 走原有逻辑（白名单 / 系统代理等需要 Dart 计算的参数）。
        PictureInPicturePlugin.instance?.enterPipOnLeaveHint()
        lifecycleChannel.onUserLeaveHint()
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration?
    ) {
        lifecycleChannel.onPictureInPictureModeChanged(isInPictureInPictureMode)
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
    }

    /**
     * 注册插件
     */
    private fun pluginRegister(flutterEngine: FlutterEngine) {
        flutterEngine.plugins.add(VpnServicePlugin())
        flutterEngine.plugins.add(PictureInPicturePlugin())
        flutterEngine.plugins.add(lifecycleChannel)
        flutterEngine.plugins.add(InstalledAppsPlugin())
        flutterEngine.plugins.add(ProcessInfoPlugin())
        flutterEngine.plugins.add(McpPlugin())
        flutterEngine.plugins.add(MethodHandlerPlugin())
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == VpnServicePlugin.REQUEST_CODE) {
            if (resultCode == RESULT_OK) {
                activity.startService(ProxyVpnService.startVpnIntent(activity))
                return
            }

            val alertDialog = Intent(applicationContext, VpnAlertDialog::class.java)
                .setAction("com.network.proxy.ProxyVpnService")
            alertDialog.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            startActivity(alertDialog)
            return
        }

        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
//        activity.startService(ProxyVpnService.stopVpnIntent(activity))
        super.onDestroy()
    }

}
