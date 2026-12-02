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
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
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

/**
 * VPN服务
 * @author wanghongen
 */
class ProxyVpnService : VpnService(), ProtectSocket {
    private var vpnInterface: ParcelFileDescriptor? = null
    private var vpnThread: ProxyVpnThread? = null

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
            blockQuic: Boolean = this.blockQuic,
            quicProbeEnabled: Boolean = this.quicProbeEnabled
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
        closeQuicProbeSocket()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            return START_NOT_STICKY
        }

        return if (intent.action == ACTION_DISCONNECT) {
            disconnect()
            // 旧实现只停止线程/关闭接口，Service 仍处于 started 状态 →
            // 进程一直不被回收，再次启动复用的是同一个旧实例。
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
        unregisterNetworkCallback()
        vpnThread?.run { stopThread() }
        vpnInterface?.close()
        stopForeground(STOP_FOREGROUND_REMOVE)
        vpnInterface = null
        // 必须置空：否则重新 connect 时旧线程引用被覆盖，stop/join 再也拿不到它，
        // 「是否已在运行」也无从判断。
        vpnThread = null
        isRunning = false
    }

    private fun connect(
        proxyHost: String,
        proxyPort: Int,
        allowPackages: ArrayList<String>?,
        disallowPackages: ArrayList<String>?,
        setSystemProxy: Boolean = true,
        proxyPassDomains: ArrayList<String>? = null
    ) {
        // 幂等：onStartCommand 每次收到非 DISCONNECT 的 intent（重复点「开启」、
        // 冷启动重放 start、系统 START_STICKY 重投递）都会走到这里。不先停掉旧的
        // 线程/tun，就会出现两条线程读同一个 VPN 接口、旧 ParcelFileDescriptor
        // 被新值覆盖后再也关不掉（fd 泄漏），表现为流量重复上报、停止后仍抓流。
        if (vpnThread != null || vpnInterface != null) {
            disconnect()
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
        vpnInterface = createVpnInterface(
            proxyHost,
            proxyPort,
            allowPackages,
            disallowPackages,
            setSystemProxy,
            proxyPassDomains
        )
        if (vpnInterface == null) {
            val alertDialog = Intent(applicationContext, VpnAlertDialog::class.java)
                .setAction("com.network.proxy.ProxyVpnService")
            alertDialog.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            startActivity(alertDialog)
            return
        }

        ProtectSocketHolder.setProtectSocket(this)
        showServiceNotification()
        vpnThread = ProxyVpnThread(
            vpnInterface!!,
            proxyHost,
            proxyPort,
            proxyPassDomains
        )
        vpnThread!!.start()
        registerNetworkCallback()
        isRunning = true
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
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        connectivityManager = cm
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                onDefaultNetworkChanged(network)
            }
            // 不覆写 onLost：清空 activeNetwork 会在 break-before-make（先 onLost 再 onAvailable）
            // 的回调顺序下把 previous 置 null，导致该次切网被误判为首次注册而跳过重置。
        }
        networkCallback = callback
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                cm.registerDefaultNetworkCallback(callback)
            } else {
                val request = NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build()
                cm.registerNetworkCallback(request, callback)
            }
        } catch (e: Exception) {
            Log.w("ProxyVpnService", "registerNetworkCallback failed", e)
            networkCallback = null
        }
    }

    private fun onDefaultNetworkChanged(network: Network) {
        val previous = activeNetwork
        activeNetwork = network

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP_MR1) {
            try {
                setUnderlyingNetworks(arrayOf(network))
            } catch (e: Exception) {
                Log.w("ProxyVpnService", "setUnderlyingNetworks failed", e)
            }
        }

        // 首次注册回调 previous 为 null；同一网络重复回调也跳过。仅真正切换网络时重置连接。
        if (previous == null || previous == network) return

        Log.i("ProxyVpnService", "default network changed, reset connections (issue #864)")

        // 本机代理：转发地址绑定的是旧网络的本地 IP，切网后失效，需刷新为新网络的本地 IP。
        // 远程代理：地址在其它设备，不随本机网络变化，跳过。
        if (localProxy) {
            val newIp = getNetworkIpv4(network)
            if (newIp != null) {
                ConnectionManager.instance.proxyAddress = InetSocketAddress(newIp, port)
                Log.i("ProxyVpnService", "proxyAddress updated to $newIp:$port")
            } else {
                Log.w("ProxyVpnService", "no IPv4 on new network, keep old proxyAddress")
            }
        }

        // 关闭旧连接，使其在新网络/新转发地址上重建。
        ConnectionManager.instance.closeAll()
    }

    /**
     * 获取指定网络的本机 IPv4 地址（排除回环/通配地址）。
     */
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


    /** 把一个 IPv4 地址转成无符号 32 位 Long（与 TunAddressSelector 同一表示）。 */
    private fun ipv4Value(address: Inet4Address): Long {
        val b = address.address
        return ((b[0].toLong() and 0xff) shl 24) or
            ((b[1].toLong() and 0xff) shl 16) or
            ((b[2].toLong() and 0xff) shl 8) or
            (b[3].toLong() and 0xff)
    }

    /**
     * 采集「除 VPN 之外」的所有 IPv4 信息：接口网段、静态路由网段、精确地址（网关/DNS/本机）。
     *
     * 任一环节失败都返回 null（调用方回退默认 TUN 地址），绝不因为采集失败而不建 VPN。
     */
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
                    // 默认路由覆盖所有地址，不能当作前缀冲突；它的网关已记进精确集合。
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

    private fun createVpnInterface(
        proxyHost: String,
        proxyPort: Int,
        allowPackages: List<String>?,
        disallowApps: ArrayList<String>?,
        setSystemProxy: Boolean = true,
        proxyPassDomains: ArrayList<String>? = null
    ):
            ParcelFileDescriptor? {
        // TUN 的 /32 主机地址一旦与物理网络网段重叠（企业网 10.0.0.0/8、家用
        // 192.168.0.0/16 都很常见），那部分目的地址就会被错误地送进 tun 黑洞。
        // 这里先采集当前物理网络的网段/地址，挑一个不冲突的候选；采不到就回退默认。
        val snapshot = collectPhysicalIpv4Snapshot(proxyHost)
        val virtualHost = (snapshot?.let { TunAddressSelector.select(it) })
            ?: TunAddressSelector.parseIpv4(VIRTUAL_HOST)!!
        Log.i("ProxyVpnService", "TUN address ${TunAddressSelector.formatIpv4(virtualHost)}/32")

        val build = Builder()
            .setMtu(MAX_PACKET_LEN)
            .addAddress(TunAddressSelector.formatIpv4(virtualHost), 32)
            .addRoute("0.0.0.0", 0)
            .setSession(baseContext.applicationInfo.name)
            .setBlocking(true)

        // 处理 proxyPassDomains 中的 CIDR 格式，添加到 excludeRoute
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && proxyPassDomains != null) {
            applyExcludeRoutes(build, proxyPassDomains)
        }

        val packages = allowPackages?.filter { it != baseContext.packageName }
        if (packages?.isNotEmpty() == true) {
            packages.forEach {
                build.addAllowedApplication(it)
            }
        } else {
            build.addDisallowedApplication(baseContext.packageName)
        }

        disallowApps?.forEach {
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

            if (setSystemProxy && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                Log.d("ProxyVpnService", "set system proxy $proxyHost:$proxyPort")
                val buildProxy = ProxyInfo.buildDirectProxy(proxyHost, proxyPort)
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
