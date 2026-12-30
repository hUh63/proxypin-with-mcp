package com.network.proxy.plugin

import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Rational
import com.network.proxy.ProxyVpnService
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import android.util.Log
import androidx.core.content.ContextCompat

/**
 * 画中画插件
 */
class PictureInPicturePlugin : AndroidFlutterPlugin() {
    private var registerBroadcast = false
    var channel: MethodChannel? = null
    var proxyHost: String? = null
    var proxyPort: Int? = null
    var allowApps: ArrayList<String>? = null
    var disallowApps: ArrayList<String>? = null
    var setSystemProxy = true

    ///广播事件接受者
    private val vpnBroadcastReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            Log.d("com.network.proxy", "onReceive ${intent?.action}")

            if (context == null || (intent?.action != VPN_ACTION && intent?.action != CLEAN_ACTION)) {
                return
            }
            if (intent.action == CLEAN_ACTION) {
                channel?.invokeMethod("cleanSession", null)
                return
            }

            val isRunning = ProxyVpnService.isRunning

            if (isRunning) {
                try {
                    activity.startService(ProxyVpnService.stopVpnIntent(activity))
                } catch (e: Exception) {
                    Log.w("PictureInPicturePlugin", "stopVpn from PiP failed, fallback stopService", e)
                    try {
                        activity.stopService(Intent(activity, ProxyVpnService::class.java))
                    } catch (e2: Exception) {
                        Log.w("PictureInPicturePlugin", "stopVpn fallback failed", e2)
                    }
                }
            } else {
                val prepareVpn = ProxyVpnService.prepareVpn(
                    activity,
                    proxyHost!!,
                    proxyPort!!,
                    allowApps,
                    disallowApps,
                    setSystemProxy
                )
                if (prepareVpn) {
                    try {
                        activity.startService(
                            ProxyVpnService.startVpnIntent(
                                activity,
                                proxyHost,
                                proxyPort,
                                allowApps,
                                disallowApps,
                                setSystemProxy
                            )
                        )
                    } catch (e: Exception) {
                        Log.w("PictureInPicturePlugin", "startVpn from PiP failed", e)
                    }
                }
            }

            //设置画中画参数
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                updatePictureInPictureParams(!isRunning)
            }
        }
    }

    companion object {
        const val CHANNEL = "com.proxy/pictureInPicture"
        const val VPN_ACTION = "VPN_ACTION"
        const val CLEAN_ACTION = "CLEAN_ACTION"

        /**
         * MainActivity.onUserLeaveHint 需要在**同一个同步栈**里直接进小窗
         * （上游 #703 / #812：走 Dart 往返会错过系统的窗口期，表现为「返回桌面却没有小窗」）。
         */
        @JvmStatic
        var instance: PictureInPicturePlugin? = null
    }

    /** 是否允许在用户离开应用时自动进小窗（对应 Dart 侧「小窗」开关） */
    var autoEnterEnabled = true

    /**
     * 在 onUserLeaveHint 的同步栈里直接进入小窗。
     *
     * 不做任何 await / 跨语言调用 / 网卡枚举：Activity 必须在 onUserLeaveHint 返回前
     * 调用 enterPictureInPictureMode，否则系统直接忽略。
     */
    fun enterPipOnLeaveHint() {
        if (!autoEnterEnabled) return
        if (!ProxyVpnService.isRunning) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            if (activity.isInPictureInPictureMode) return
            val param = PictureInPictureParams.Builder()
                .setAspectRatio(Rational(9, 16))
                .build()
            val ok = activity.enterPictureInPictureMode(param)
            Log.d("ProxyPin", "onUserLeaveHint enterPip=$ok")
        } catch (e: Throwable) {
            Log.w("ProxyPin", "onUserLeaveHint enterPip failed", e)
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        instance = this
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "enterPictureInPictureMode" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                        result.error("UNSUPPORTED", "Picture in picture requires Android O", null)
                        return@setMethodCallHandler
                    }

                    // activity 是 lateinit：未 attach 时访问会抛 UninitializedPropertyAccessException，
                    // 该异常同样被下面的 catch 兜住。这个 handler 一旦漏掉异常，result 就永远不会回调，
                    // Flutter 侧的 `await invokeMethod` 会永久挂起——返回键会因此完全不响应
                    // （既不进小窗、也不提示退出，上游 #812）。所以整体兜住并把错误回传。
                    try {
                        proxyHost = call.argument<String>("proxyHost")
                        proxyPort = call.argument<Int>("proxyPort")
                        allowApps = call.argument<ArrayList<String>>("allowApps")
                        disallowApps = call.argument<ArrayList<String>>("disallowApps")
                        setSystemProxy = call.argument<Boolean>("setSystemProxy") ?: true

                        val param = updatePictureInPictureParams(ProxyVpnService.isRunning)
                        if (!registerBroadcast) {
                            registerBroadcast = true
                            ContextCompat.registerReceiver(
                                activity,
                                vpnBroadcastReceiver,
                                IntentFilter().apply {
                                    addAction(VPN_ACTION)
                                    addAction(CLEAN_ACTION)
                                },
                                ContextCompat.RECEIVER_NOT_EXPORTED
                            )
                        }

                        result.success(activity.enterPictureInPictureMode(param))
                    } catch (e: Throwable) {
                        Log.w("ProxyPin", "enterPictureInPictureMode failed", e)
                        result.error("PIP_FAILED", e.message ?: e.toString(), null)
                    }
                }

                // Dart 在启动/停止抓包、切换「小窗」开关时下发，供 onUserLeaveHint 同步使用
                "updateConfig" -> {
                    autoEnterEnabled = call.argument<Boolean>("autoEnter") ?: true
                    val host = call.argument<String>("proxyHost")
                    val port = call.argument<Int>("proxyPort")
                    if (!host.isNullOrEmpty()) proxyHost = host
                    if (port != null && port > 0) proxyPort = port
                    result.success(true)
                }

                else -> {
                    result.notImplemented()
                }
            }
        }
    }

    // 画中画参数
    private fun updatePictureInPictureParams(isRunning: Boolean): PictureInPictureParams {

        val params = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            PictureInPictureParams.Builder()
                .setAspectRatio(Rational(9, 19))
                .apply {
                    setActions(actions(isRunning))   //vpn服务运行中，显示停止按钮
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        setSeamlessResizeEnabled(false)
                    }
                }
                .build()
        } else {
            throw RuntimeException("getPictureInPictureParams error")
        }
        activity.setPictureInPictureParams(params)
        return params
    }

    //停止vpn服务 RemoteAction
    private fun actions(isRunning: Boolean): List<RemoteAction> {
        val pIntent: PendingIntent = PendingIntent.getBroadcast(
            activity,
            if (isRunning) 0 else 1,
            Intent(VPN_ACTION).apply { setPackage(activity.packageName) },
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_IMMUTABLE else PendingIntent.FLAG_UPDATE_CURRENT
        )

        val cleanIntent: PendingIntent = PendingIntent.getBroadcast(
            activity,
            2,
            Intent(CLEAN_ACTION).apply { setPackage(activity.packageName) },
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_IMMUTABLE else PendingIntent.FLAG_UPDATE_CURRENT
        )

        //vpn服务运行中，显示停止按钮
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return listOf(
                RemoteAction(
                    Icon.createWithResource(
                        this@PictureInPicturePlugin.activity,
                        if (isRunning) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
                    ), "Proxy", "Proxy", pIntent
                ),
                RemoteAction(
                    Icon.createWithResource(
                        this@PictureInPicturePlugin.activity,
                        android.R.drawable.ic_menu_delete
                    ), "Clean", "Clean", cleanIntent
                )
            )
        } else {
            throw RuntimeException("action error")
        }
    }
}