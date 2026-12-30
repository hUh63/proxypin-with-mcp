package com.network.proxy

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.IpPrefix
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import com.network.proxy.plugin.VpnServicePlugin.Companion.REQUEST_CODE
import com.network.proxy.vpn.ConnectionManager
import com.network.proxy.vpn.ProxyVpnThread
import com.network.proxy.vpn.socket.ProtectSocket
import com.network.proxy.vpn.socket.ProtectSocketHolder
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket

private data class VpnConfig(
    val proxyHost: String,
    val proxyPort: Int,
    val allowPackages: ArrayList<String>?,
    val disallowPackages: ArrayList<String>?,
    val setSystemProxy: Boolean,
    val proxyPassDomains: ArrayList<String>?,
)

/**
 * VPN服务
 * @author wanghongen
 */
class ProxyVpnService : VpnService(), ProtectSocket {
    private val lifecycleLock = Any()
    private var vpnInterface: ParcelFileDescriptor? = null
    private var vpnThread: ProxyVpnThread? = null
    private var vpnConfig: VpnConfig? = null
    private var currentVirtualHost: Long? = null

    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    @Volatile
    private var activeNetwork: Network? = null

    /**
     * 代理是否在本机。启动时根据 proxyHost 是否为本机网卡地址判定。
     * 仅本机代理在切网时需要把转发地址刷新为新网络的本地 IP；远程代理地址不变。见 issue #864。
     */
    @Volatile
    private var localProxy: Boolean = false

    companion object {
        const val MAX_PACKET_LEN = 1500
        private const val TUNNEL_STOP_TIMEOUT_MILLIS = 2_000L

        /** 选不出不冲突地址时的兜底（正规路径由 TunAddressSelector 挑）。 */
        const val VIRTUAL_HOST = "10.0.0.2"

        const val PROXY_HOST_KEY = "ProxyHost"
        const val PROXY_PORT_KEY = "ProxyPort"
        const val ALLOW_APPS_KEY = "AllowApps" //允许的名单
        const val DISALLOW_APPS_KEY = "DisallowApps" //禁止的名单
        const val SET_SYSTEM_PROXY_KEY = "SetSystemProxy"
        const val PROXY_PASS_DOMAINS_KEY = "ProxyPassDomains"
        const val BLOCK_QUIC_KEY = "BlockQuic" //拦截 QUIC (UDP:443) 强制回落 TCP
        const val QUIC_PROBE_KEY = "QuicProbe" //QUIC 元数据探测（UDP:443 首包抄送 Dart 解析）

        /**
         * 动作：断开连接
         */
        const val ACTION_DISCONNECT = "DISCONNECT"

        /**
         * 通知配置
         */
        private const val NOTIFICATION_ID = 9527
        const val VPN_NOTIFICATION_CHANNEL_ID = "vpn-notifications"

        @Volatile
        var isRunning = false

        var host: String? = null
        var port: Int = 9099
        var allowApps: ArrayList<String>? = null
        var disallowApps: ArrayList<String>? = null
        var setSystemProxy: Boolean = true

        var proxyPassDomains: ArrayList<String>? = null

        /** 拦截 QUIC：丢弃 UDP:443，让客户端回落 TCP HTTP 以便可抓包（上游 #489） */
        @Volatile
        var blockQuic: Boolean = true

        /** 已拦截的 QUIC 包计数 */
        @Volatile
        var quicBlockedCount: java.util.concurrent.atomic.AtomicLong =
            java.util.concurrent.atomic.AtomicLong(0)

        /** QUIC 元数据探测开关（VPN 运行时把 UDP:443 首包抄送本机 Dart 监听端口） */
        @Volatile
        var quicProbeEnabled: Boolean = true

        /** Dart 侧 QUIC 探测监听端口（server.dart QuicProbe 常驻监听） */
        const val QUIC_PROBE_PORT = 41745

        private const val QUIC_PROBE_THROTTLE_MS = 30_000L

        /** 抄送节流：key = "srcIP:srcPort"，避免洪泛 */
        private val quicProbeThrottle =
            java.util.concurrent.ConcurrentHashMap<String, Long>()

        /**
         * 抄送一个 QUIC 首包给 Dart 探测监听（本机 TCP 即发即断，低频安全）；
         * 同一五元组 30s 内只抄送一次。Dart 侧监听端口与常量一致。
         */
        @JvmStatic
        fun forwardQuicProbe(remoteKey: String, payload: ByteArray) {
            if (!quicProbeEnabled) return
            val now = System.currentTimeMillis()
            val last = quicProbeThrottle[remoteKey]
            if (last != null && now - last < QUIC_PROBE_THROTTLE_MS) return
            quicProbeThrottle[remoteKey] = now
            try {
                java.net.Socket().use { socket ->
                    socket.connect(
                        java.net.InetSocketAddress(java.net.InetAddress.getLoopbackAddress(), QUIC_PROBE_PORT),
                        300
                    )
                    socket.getOutputStream().write(payload)
                    socket.getOutputStream().flush()
                }
            } catch (_: Exception) {
                if (quicProbeThrottle.size > 2048) quicProbeThrottle.clear()
            }
        }

        @JvmStatic
        fun closeQuicProbeSocket() {
            quicProbeThrottle.clear()
        }

        fun stopVpnIntent(context: Context): Intent {
            return Intent(context, ProxyVpnService::class.java).also {
                it.action = ACTION_DISCONNECT
            }
        }

        fun startVpnIntent(
            context: Context,
            proxyHost: String? = host,
            proxyPort: Int? = port,
            allowApps: ArrayList<String>? = this.allowApps,
            disallowApps: ArrayList<String>? = this.disallowApps,
            setSystemProxy: Boolean = true,
            proxyPassDomains: ArrayList<String>? = null,
            blockQuic: Boolean = ProxyVpnService.blockQuic,
            quicProbeEnabled: Boolean = ProxyVpnService.quicProbeEnabled
        ): Intent {
            return Intent(context, ProxyVpnService::class.java).also {
                it.putExtra(PROXY_HOST_KEY, proxyHost)
                it.putExtra(PROXY_PORT_KEY, proxyPort)
                it.putStringArrayListExtra(ALLOW_APPS_KEY, allowApps)
                it.putStringArrayListExtra(DISALLOW_APPS_KEY, disallowApps)
                it.putExtra(SET_SYSTEM_PROXY_KEY, setSystemProxy)
                it.putStringArrayListExtra(PROXY_PASS_DOMAINS_KEY, proxyPassDomains)
                it.putExtra(BLOCK_QUIC_KEY, blockQuic)
                it.putExtra(QUIC_PROBE_KEY, quicProbeEnabled)
            }
        }

        /**
         * 准备vpn<br>
         * 设备可能弹出连接vpn提示
         */
        fun prepareVpn(
            activity: Activity,
            host: String,
            port: Int,
            allowApps: ArrayList<String>?,
            disallowApps: ArrayList<String>?,
            setSystemProxy: Boolean = true,
            proxyPassDomains: ArrayList<String>? = null
        ): Boolean {
            val intent = prepare(activity)
            if (intent != null) {
                ProxyVpnService.host = host
                ProxyVpnService.port = port
                ProxyVpnService.allowApps = allowApps
                ProxyVpnService.disallowApps = disallowApps
                ProxyVpnService.setSystemProxy = setSystemProxy
                ProxyVpnService.proxyPassDomains = proxyPassDomains

                activity.startActivityForResult(intent, REQUEST_CODE)
                return false
            }
            return true
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        disconnect()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            return START_NOT_STICKY
        }

        return if (intent.action == ACTION_DISCONNECT) {
            disconnect()
            // 旧实现只停线程/关接口，Service 仍处于 started 状态 → 进程不被回收，
            // 再次启动复用的是同一个旧实例（fd/线程残留）。
            stopSelf()
            START_NOT_STICKY
        } else {
            val proxyHost = intent.getStringExtra(PROXY_HOST_KEY) ?: (host ?: "127.0.0.1")
            val proxyPort = intent.getIntExtra(PROXY_PORT_KEY, port)
            val allowPackages =
                intent.getStringArrayListExtra(ALLOW_APPS_KEY) ?: allowApps ?: ArrayList()
            val disallowPackages =
                intent.getStringArrayListExtra(DISALLOW_APPS_KEY) ?: disallowApps ?: ArrayList()
            val setSystemProxy = intent.getBooleanExtra(SET_SYSTEM_PROXY_KEY, setSystemProxy)
            val proxyPassDomains = intent.getStringArrayListExtra(PROXY_PASS_DOMAINS_KEY)
            // QUIC：拦截 UDP:443 让客户端回落 TCP（可抓包），并可按开关抄送首包做元数据探测。
            blockQuic = intent.getBooleanExtra(BLOCK_QUIC_KEY, blockQuic)
            quicProbeEnabled = intent.getBooleanExtra(QUIC_PROBE_KEY, quicProbeEnabled)

            connect(
                proxyHost,
                proxyPort,
                allowPackages,
                disallowPackages,
                setSystemProxy,
                proxyPassDomains
            )
            START_STICKY
        }
    }

    private fun disconnect() {
        synchronized(lifecycleLock) {
            disconnectLocked()
        }
    }

    private fun disconnectLocked() {
        // 先更新状态，等待生命周期锁的迟到回调随后会直接返回。
        isRunning = false
        unregisterNetworkCallback()
        stopTunnelLocked()
        // 停止后把已建立的上游 socket 一并关掉：否则旧连接仍占着 fd/线程，
        // 表现为「点了暂停仍在收发请求」（#1077）并可能拖住进程回收。
        try {
            ConnectionManager.instance.closeAll()
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "closeAll on disconnect failed", e)
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
        vpnConfig = null
    }

    private fun connect(
        proxyHost: String,
        proxyPort: Int,
        allowPackages: ArrayList<String>?,
        disallowPackages: ArrayList<String>?,
        setSystemProxy: Boolean = true,
        proxyPassDomains: ArrayList<String>? = null
    ) {
        synchronized(lifecycleLock) {
            if (isRunning) {
                Log.i("ProxyVpnService", "VPN is already running, ignore duplicate start")
                return@synchronized
            }
            if (vpnThread != null && !stopTunnelLocked()) {
                // 上次停止超时后保留旧 worker 引用；确认退出前不得启动下一代。
                Log.e("ProxyVpnService", "Previous VPN workers are still stopping")
                showVpnAlert()
                return@synchronized
            }

            localProxy = isLocalProxyHost(proxyHost)
            Log.i(
                "ProxyVpnService",
                "startVpn $proxyHost:$proxyPort systemProxy: $setSystemProxy localProxy: $localProxy allowPackages: $allowPackages proxyPassDomains: $proxyPassDomains"
            )

            host = proxyHost
            port = proxyPort
            allowApps = allowPackages
            disallowApps = disallowPackages
            ProxyVpnService.proxyPassDomains = proxyPassDomains
            val config = VpnConfig(
                proxyHost,
                proxyPort,
                allowPackages,
                disallowPackages,
                setSystemProxy,
                proxyPassDomains
            )
            vpnConfig = config

            connectivityManager =
                getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val snapshot = collectPhysicalIpv4Snapshot(proxyHost)
            // 选不出不冲突的地址时回退默认值，而不是干脆不建 VPN ——
            // 「采不到网络信息」不该等于「用户上不了网」。
            val selected = snapshot?.let { TunAddressSelector.select(it) }
            if (selected == null) {
                Log.w("ProxyVpnService", "No conflict-free TUN address found, fallback to $VIRTUAL_HOST")
            }
            val virtualHost = selected ?: TunAddressSelector.parseIpv4(VIRTUAL_HOST)!!

            ProtectSocketHolder.setProtectSocket(this)
            showServiceNotification()
            if (!startTunnelLocked(config, virtualHost)) {
                disconnectLocked()
                showVpnAlert()
                return@synchronized
            }
            registerNetworkCallback()
        }
    }

    private fun startTunnelLocked(
        config: VpnConfig,
        virtualHost: Long,
        network: Network? = null
    ): Boolean {
        var newInterface: ParcelFileDescriptor? = null
        var newThread: ProxyVpnThread? = null
        try {
            val createdInterface = createVpnInterface(config, virtualHost) ?: return false
            newInterface = createdInterface
            newThread = ProxyVpnThread(
                createdInterface,
                config.proxyHost,
                config.proxyPort,
                config.proxyPassDomains
            )
            vpnInterface = createdInterface
            vpnThread = newThread
            currentVirtualHost = virtualHost

            if (network != null) {
                updateUnderlyingNetwork(network)
                updateLocalProxyAddress(network)
            }
            newThread.start()
            isRunning = true
            Log.i(
                "ProxyVpnService",
                "TUN established at ${TunAddressSelector.formatIpv4(virtualHost)}/32"
            )
            return true
        } catch (e: Exception) {
            Log.e("ProxyVpnService", "Failed to start VPN thread", e)
            newThread?.stopThread()
            try {
                newInterface?.close()
            } catch (closeError: Exception) {
                Log.w("ProxyVpnService", "Failed to close new VPN interface", closeError)
            }
            if (vpnInterface === newInterface) vpnInterface = null
            if (vpnThread === newThread) vpnThread = null
            currentVirtualHost = null
            isRunning = false
            return false
        }
    }

    private fun stopTunnelLocked(): Boolean {
        val oldThread = vpnThread
        val oldInterface = vpnInterface
        vpnInterface = null
        currentVirtualHost = null

        oldThread?.stopThread()
        try {
            oldInterface?.close()
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "Failed to close VPN interface", e)
        }

        val stopped = oldThread?.awaitTermination(TUNNEL_STOP_TIMEOUT_MILLIS) ?: true
        if (stopped) {
            vpnThread = null
        } else {
            // 保留引用供 disconnect/下次 connect 重试，禁止新旧 worker 重叠。
            Log.w("ProxyVpnService", "Old VPN workers did not stop in time")
        }
        return stopped
    }

    private fun showVpnAlert() {
        val alertDialog = Intent(applicationContext, VpnAlertDialog::class.java)
            .setAction("com.network.proxy.ProxyVpnService")
        alertDialog.flags = Intent.FLAG_ACTIVITY_NEW_TASK
        startActivity(alertDialog)
    }

    /**
     * 监听默认网络变化（WiFi <-> 移动数据）。见 issue #864。
     *
     * 网络切换后：
     *  1. 调用 [setUnderlyingNetworks] 把 VPN 底层网络更新为当前网络（VPN 标准做法，避免 Android
     *     把底层网络钉死在建立时的网络上；直连的 UDP / proxyPassDomains 绕过套接字仍走物理网络，需要它）。
     *  2. 本机代理模式下，把转发地址刷新为新网络的本地 IP（旧网络的本地 IP 已随网络失效）。
     *  3. 关闭旧连接，让切网瞬间残留的在途请求立即在新网络上重建。
     */
    private fun registerNetworkCallback() {
        if (networkCallback != null) return // 幂等：避免重复注册导致回调泄漏
        val cm = connectivityManager
            ?: getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        connectivityManager = cm
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                onNetworkStateChanged(this, network, propertiesOnly = false)
            }

            override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                // 只有具备 INTERNET 且明确不是 VPN 的上游才能当成底层网络（#1075）。
                if (!isUsableUnderlying(network)) return
                if (activeNetwork != network) onNetworkStateChanged(this, network, propertiesOnly = false)
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                onNetworkStateChanged(this, network, propertiesOnly = true)
            }

            override fun onLost(network: Network) {
                synchronized(lifecycleLock) {
                    if (this !== networkCallback || !isRunning) return@synchronized
                    // 只清理失效的上游（交还系统自动选择），不清空 activeNetwork：
                    // break-before-make（先 onLost 再 onAvailable）时若把 previous 置 null，
                    // 这次切网会被误判为「首次注册」而跳过残留连接重置。
                    if (activeNetwork == network) {
                        activeNetwork = null
                        updateUnderlyingNetwork(null)
                    }
                }
            }
        }
        networkCallback = callback
        try {
            // #1075：Android 15 上 registerDefaultNetworkCallback 可能把 VPN 自身回调进来，
            // 直接 setUnderlyingNetworks 会让 VPN 把自己登记成底层网络（441 -> 441），
            // 系统侧网络状态自相矛盾。改为显式要求 INTERNET + NOT_VPN 的网络请求。
            val request = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                cm.registerBestMatchingNetworkCallback(request, callback, Handler(Looper.getMainLooper()))
            } else {
                cm.registerNetworkCallback(request, callback)
            }
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "registerNetworkCallback failed", e)
            networkCallback = null
        }
    }

    /** 是否是可用作 VPN 上游的真实网络：有 INTERNET、不是 VPN、且未声明 TRANSPORT_VPN。 */
    private fun isUsableUnderlying(network: Network): Boolean {
        val cm = connectivityManager ?: return true
        return try {
            val caps = cm.getNetworkCapabilities(network) ?: return false
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "getNetworkCapabilities failed", e)
            true
        }
    }

    private fun onNetworkStateChanged(
        callback: ConnectivityManager.NetworkCallback,
        network: Network,
        propertiesOnly: Boolean
    ) {
        synchronized(lifecycleLock) {
            // 注销后迟到的旧回调不能作用于快速重启后的新会话。
            if (callback !== networkCallback || !isRunning || vpnThread == null) return@synchronized

            // #1075：系统若把 VPN 自身回调进来，直接忽略（不能把自己设成底层网络）。
            if (!isUsableUnderlying(network)) {
                Log.w("ProxyVpnService", "ignore non-upstream network callback (vpn/self?)")
                return@synchronized
            }

            val previous = activeNetwork
            // 同一默认网络的地址/DNS/网关变化也要重查；旧网络的迟到属性事件则忽略。
            if (propertiesOnly && previous != network) return@synchronized
            activeNetwork = network
            updateUnderlyingNetwork(network)

            val networkChanged = previous != null && previous != network
            val currentAddress = currentVirtualHost
            val config = vpnConfig ?: return@synchronized
            val snapshot = collectPhysicalIpv4Snapshot(config.proxyHost)
            val selectedAddress = snapshot?.let { TunAddressSelector.select(it, currentAddress) }
            when {
                snapshot == null -> {
                    Log.w("ProxyVpnService", "Unable to refresh physical networks, keep current TUN")
                }

                selectedAddress == null -> {
                    Log.e("ProxyVpnService", "No conflict-free TUN address after network change, disconnect")
                    disconnectLocked()
                    return@synchronized
                }

                selectedAddress != currentAddress -> {
                    replaceTunnelLocked(network, selectedAddress)
                    return@synchronized
                }
            }

            if (networkChanged) {
                Log.i("ProxyVpnService", "default network changed, reset connections (issue #864)")
                updateLocalProxyAddress(network)
                // 关闭旧连接，使其在新网络/新转发地址上重建。
                ConnectionManager.instance.closeAll()
            } else if (propertiesOnly && updateLocalProxyAddress(network)) {
                ConnectionManager.instance.closeAll()
            }
        }
    }

    private fun replaceTunnelLocked(network: Network, virtualHost: Long): Boolean {
        val config = vpnConfig ?: return false
        val previousAddress = currentVirtualHost?.let(TunAddressSelector::formatIpv4)
        Log.i(
            "ProxyVpnService",
            "Replacing conflicting TUN $previousAddress with ${TunAddressSelector.formatIpv4(virtualHost)}"
        )

        if (!stopTunnelLocked()) {
            // 旧 worker 仍在运行时不允许启动新 worker 操作共享 ConnectionManager。
            disconnectLocked()
            return false
        }
        ConnectionManager.instance.closeAll()
        if (!startTunnelLocked(config, virtualHost, network)) {
            Log.e("ProxyVpnService", "Failed to replace VPN tunnel")
            disconnectLocked()
            return false
        }
        return true
    }

    private fun updateUnderlyingNetwork(network: Network?) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
            try {
                // 传入前再次校验网络能力（#1075）：宁可交还系统自动选择（null），
                // 也不能把 VPN 自己登记成底层网络。
                val safe = network?.takeIf { isUsableUnderlying(it) }
                if (network != null && safe == null) {
                    Log.w("ProxyVpnService", "skip setUnderlyingNetworks: not a physical upstream")
                }
                setUnderlyingNetworks(if (safe == null) null else arrayOf(safe))
            } catch (e: Exception) {
                Log.w("ProxyVpnService", "setUnderlyingNetworks failed", e)
            }
        }
    }

    /** 返回本机代理地址是否实际更新；远程代理地址不随网络变化。 */
    private fun updateLocalProxyAddress(network: Network): Boolean {
        if (!localProxy) return false
        // 仅本机模式固定连接回环地址，不能在切网后替换成新的局域网 IP。
        if (vpnConfig?.proxyHost?.let { InetAddress.getByName(it).isLoopbackAddress } == true) return false
        val newIp = getNetworkIpv4(network)
        if (newIp == null) {
            Log.w("ProxyVpnService", "no IPv4 on new network, keep old proxyAddress")
            return false
        }

        val newAddress = InetSocketAddress(newIp, vpnConfig?.proxyPort ?: port)
        if (ConnectionManager.instance.proxyAddress == newAddress) return false
        ConnectionManager.instance.proxyAddress = newAddress
        Log.i("ProxyVpnService", "proxyAddress updated to $newIp:${newAddress.port}")
        return true
    }

    /** 采集所有非 VPN 网络和上游代理地址，避免 local route 把真实目标识别为本机。 */
    private fun collectPhysicalIpv4Snapshot(proxyHost: String): PhysicalIpv4Snapshot? {
        val cm = connectivityManager ?: return null
        val linkPrefixes = mutableSetOf<Ipv4Prefix>()
        val routes = mutableSetOf<Ipv4Prefix>()
        val exactAddresses = mutableSetOf<Long>()

        try {
            for (address in InetAddress.getAllByName(proxyHost)) {
                if (address is Inet4Address) exactAddresses.add(ipv4Value(address))
            }
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "Failed to resolve upstream proxy $proxyHost", e)
            return null
        }

        return try {
            for (network in cm.allNetworks) {
                val capabilities = cm.getNetworkCapabilities(network)
                if (capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) continue
                val linkProperties = cm.getLinkProperties(network) ?: continue

                for (linkAddress in linkProperties.linkAddresses) {
                    val address = linkAddress.address as? Inet4Address ?: continue
                    if (address.isAnyLocalAddress || address.isLoopbackAddress) continue
                    val value = ipv4Value(address)
                    exactAddresses.add(value)
                    Ipv4Prefix.create(value, linkAddress.prefixLength)?.let(linkPrefixes::add)
                }
                for (address in linkProperties.dnsServers) {
                    if (address is Inet4Address) exactAddresses.add(ipv4Value(address))
                }
                for (route in linkProperties.routes) {
                    val gateway = route.gateway
                    if (gateway is Inet4Address) exactAddresses.add(ipv4Value(gateway))

                    val destination = route.destination
                    val address = destination.address as? Inet4Address ?: continue
                    // 默认路由覆盖所有地址，不能作为前缀冲突；其网关已在上面的精确集合中。
                    if (destination.prefixLength == 0) continue
                    Ipv4Prefix.create(ipv4Value(address), destination.prefixLength)?.let(routes::add)
                }
            }
            PhysicalIpv4Snapshot(linkPrefixes, routes, exactAddresses)
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "Failed to collect physical IPv4 networks", e)
            null
        }
    }

    private fun ipv4Value(address: Inet4Address): Long {
        return address.address.fold(0L) { value, byte ->
            (value shl 8) or (byte.toLong() and 0xff)
        }
    }


    /** 获取指定网络的本机 IPv4 地址（排除回环/通配地址）。 */
    private fun getNetworkIpv4(network: Network): String? {
        return try {
            val lp = connectivityManager?.getLinkProperties(network) ?: return null
            lp.linkAddresses
                .map { it.address }
                .firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isAnyLocalAddress }
                ?.hostAddress
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "getNetworkIpv4 failed", e)
            null
        }
    }

    /**
     * 判断 proxyHost 是否指向本机（本机网卡地址或回环）。启动时调用，用于区分本机/远程代理。
     */
    private fun isLocalProxyHost(proxyHost: String): Boolean {
        return try {
            val target = InetAddress.getByName(proxyHost)
            if (target.isLoopbackAddress || target.isAnyLocalAddress) return true
            NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().any { nif ->
                nif.inetAddresses.toList().any { it == target }
            }
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "isLocalProxyHost failed for $proxyHost", e)
            false
        }
    }

    private fun unregisterNetworkCallback() {
        val callback = networkCallback ?: return
        try {
            connectivityManager?.unregisterNetworkCallback(callback)
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "unregisterNetworkCallback failed", e)
        }
        networkCallback = null
        activeNetwork = null
    }

    private fun showServiceNotification() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            val notificationChannel = NotificationChannel(
                VPN_NOTIFICATION_CHANNEL_ID,
                "VPN Status",
                NotificationManager.IMPORTANCE_LOW
            )
            notificationManager.createNotificationChannel(notificationChannel)
        }

        val pendingActivityIntent: PendingIntent =
            Intent(this, MainActivity::class.java).let { notificationIntent ->
                PendingIntent.getActivity(this, 0, notificationIntent, PendingIntent.FLAG_IMMUTABLE)
            }

        val notification: Notification =
            NotificationCompat.Builder(this, VPN_NOTIFICATION_CHANNEL_ID)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentIntent(pendingActivityIntent)
                .setContentTitle(getString(R.string.vpn_active_notification_title))
                .setContentText(getString(R.string.vpn_active_notification_content))
                .setOngoing(true)
                .build()

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification)
        }
    }


    private fun createVpnInterface(config: VpnConfig, virtualHost: Long): ParcelFileDescriptor? {
        val build = Builder()
            .setMtu(MAX_PACKET_LEN)
            .addAddress(TunAddressSelector.formatIpv4(virtualHost), 32)
            .addRoute("0.0.0.0", 0)
            .setSession(baseContext.applicationInfo.name)
            .setBlocking(true)

        // 处理 proxyPassDomains 中的 CIDR 格式，添加到 excludeRoute
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && config.proxyPassDomains != null) {
            applyExcludeRoutes(build, config.proxyPassDomains)
        }

        val packages = config.allowPackages?.filter { it != baseContext.packageName }
        if (packages?.isNotEmpty() == true) {
            packages.forEach {
                build.addAllowedApplication(it)
            }
        } else {
            build.addDisallowedApplication(baseContext.packageName)
        }

        config.disallowPackages?.forEach {
            if (packages?.contains(it) == true) return@forEach
            build.addDisallowedApplication(it)
        }

        build.setConfigureIntent(
            PendingIntent.getActivity(
                this,
                0,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_IMMUTABLE
            )
        )

        return build.apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                setMetered(false)
            }

            if (config.setSystemProxy && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                Log.d("ProxyVpnService", "set system proxy ${config.proxyHost}:${config.proxyPort}")
                val buildProxy = ProxyInfo.buildDirectProxy(config.proxyHost, config.proxyPort)
                setHttpProxy(buildProxy)
            }
        }.establish()
    }

    /**
     * 应用排除路由规则
     * 根据 proxyPassDomains 列表配置 VPN 的 excludeRoute
     *
     * @param builder VPN Builder 实例
     * @param proxyPassDomains 需要排除的域名/IP列表
     */
    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun applyExcludeRoutes(builder: Builder, proxyPassDomains: ArrayList<String>) {

        proxyPassDomains.forEach { domain ->
            try {
                val trimmedDomain = domain.trim()
                when {
                    // 2. localhost 或 127.0.0.1
                    trimmedDomain == "localhost" || trimmedDomain == "127.0.0.1" -> {
                        Log.d("ProxyVpnService", "Skipped excludeRoute for localhost: $trimmedDomain")
                    }

                    // 1. CIDR 格式：192.168.0.0/16
                    trimmedDomain.contains("/") -> {
                        addCidrExcludeRoute(builder, trimmedDomain)
                    }

                    // 3. 单个 IP 地址（不含通配符）
                    !trimmedDomain.contains("*") && isValidIpAddress(trimmedDomain) -> {
                        addSingleIpExcludeRoute(builder, trimmedDomain)
                    }
                    // 4. 域名和通配符域名会被跳过（不能用于 excludeRoute）
                }
            } catch (e: Exception) {
                Log.w("ProxyVpnService", "Error processing proxyPassDomain: $domain", e)
            }
        }
    }

    /**
     * 添加 CIDR 格式的排除路由
     * @param builder VPN Builder 实例
     * @param cidr CIDR 格式的地址，如 "192.168.0.0/16"
     */
    private fun addCidrExcludeRoute(builder: Builder, cidr: String) {
        try {
            val parts = cidr.split("/")
            if (parts.size != 2) {
                Log.w("ProxyVpnService", "Invalid CIDR format: $cidr")
                return
            }

            val ipAddress = parts[0]
            val prefixLength = parts[1].toIntOrNull()

            if (prefixLength == null || prefixLength !in 0..32) {
                Log.w("ProxyVpnService", "Invalid prefix length in CIDR: $cidr")
                return
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val inetAddress = InetAddress.getByName(ipAddress)
                builder.excludeRoute(IpPrefix(inetAddress, prefixLength))
                Log.d("ProxyVpnService", "Added excludeRoute: $cidr")
            }
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "Failed to add CIDR excludeRoute: $cidr", e)
        }
    }

    /**
     * 添加单个 IP 地址的排除路由
     * @param builder VPN Builder 实例
     * @param ipAddress IP 地址字符串
     */
    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun addSingleIpExcludeRoute(builder: Builder, ipAddress: String) {
        val inetAddress = InetAddress.getByName(ipAddress)
        builder.excludeRoute(IpPrefix(inetAddress, 32))
        Log.d("ProxyVpnService", "Added excludeRoute for single IP: $ipAddress/32")
    }

    /**
     * 检查字符串是否是有效的 IPv4 地址格式
     * @param ip IP 地址字符串
     * @return 是否是有效的 IPv4 地址
     */
    private fun isValidIpAddress(ip: String): Boolean {
        return ip.matches(Regex("\\d+\\.\\d+\\.\\d+\\.\\d+"))
    }


}
