//
//  PacketTunnelProvider.swift
//  ProxyPin
//
//  Created by 汪红恩 on 2023/7/4.
//

import Foundation
import NetworkExtension
import Network
import os.log

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var proxyVpnService: ProxyVpnService?

    private static func isIPv4Address(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        guard parts.count == 4 else {
            return false
        }
        return parts.allSatisfy { part in
            guard let number = Int(part), number >= 0, number <= 255 else {
                return false
            }
            return String(number) == part
        }
    }

    /// 把 `192.168.0.0/16` 解析成 NEIPv4Route（#815 分隧道网段）。
    /// 前缀 0/32 单独处理：Swift 里 `UInt32 << 32` 是未定义行为。
    static func parseIPv4Route(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2 else { return nil }
        let address = String(parts[0])
        guard isIPv4Address(address), let prefix = Int(parts[1]), prefix >= 0, prefix <= 32 else {
            return nil
        }
        if prefix == 32 {
            return NEIPv4Route(destinationAddress: address, subnetMask: "255.255.255.255")
        }
        if prefix == 0 {
            return NEIPv4Route(destinationAddress: address, subnetMask: "0.0.0.0")
        }
        let mask: UInt32 = UInt32.max << (32 - UInt32(prefix))
        let maskString = "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
        return NEIPv4Route(destinationAddress: address, subnetMask: maskString)
    }

    private static func makeError(_ message: String) -> NSError {
        return NSError(domain: "ProxyPin.PacketTunnelProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    override func startTunnel(options: [String : NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        NSLog("startTunnel")

        guard let tunnelProtocol = protocolConfiguration as? NETunnelProviderProtocol else {
            let error = Self.makeError("Invalid tunnel protocol configuration")
            NSLog("[ERROR] \(error.localizedDescription)")
            completionHandler(error)
            return
        }
        guard let conf = tunnelProtocol.providerConfiguration else {
            let error = Self.makeError("No ProtocolConfiguration Found")
            NSLog("[ERROR] \(error.localizedDescription)")
            completionHandler(error)
            return
        }

        guard let host = conf["proxyHost"] as? String, !host.isEmpty else {
            let error = Self.makeError("Missing proxyHost")
            NSLog("[ERROR] \(error.localizedDescription)")
            completionHandler(error)
            return
        }
        guard let proxyPort = conf["proxyPort"] as? Int,
              proxyPort > 0,
              proxyPort <= Int(UInt16.max),
              let nwProxyPort = NWEndpoint.Port(rawValue: UInt16(proxyPort)) else {
            let error = Self.makeError("Invalid proxyPort")
            NSLog("[ERROR] \(error.localizedDescription)")
            completionHandler(error)
            return
        }
        let ipProxy = conf["ipProxy"] as? Bool ?? false

        // iOS 分隧道（上游 #815）：只接管列出的网段，默认路由留给物理网卡。
        // 空 = 抓全量。两者不互斥：分隧道下 NEProxySettings 仍把 HTTP(S) 交给本机代理。
        let splitRoutes: [NEIPv4Route] = {
            guard let raw = conf["splitRoutes"] as? [String] else { return [] }
            return raw.compactMap { Self.parseIPv4Route($0) }
        }()

        // parse proxyPassDomains: accept either [String] or comma-separated String
        var proxyPassDomains: [String]? = nil
        if let arr = conf["proxyPassDomains"] as? [String] {
            proxyPassDomains = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } else if let csv = conf["proxyPassDomains"] as? String {
            let list = csv.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            proxyPassDomains = list.isEmpty ? nil : list
        }

//        let networkSettings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let networkSettings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: host)
        NSLog(conf.debugDescription)

        networkSettings.mtu = 1500

        let ipv4Settings = NEIPv4Settings(addresses: ["10.0.0.2"], subnetMasks: ["255.255.255.255"])

        if (ipProxy){
            if !splitRoutes.isEmpty {
                // 分隧道：只把列出的网段塞进隧道。默认路由仍是物理网卡，
                // 于是「检测到 VPN 占用默认路由就闪退」的 App 不再误判（#815）。
                ipv4Settings.includedRoutes = splitRoutes
                NSLog("[ProxyPin] split tunnel active: \(splitRoutes.count) route(s), default route left to Wi-Fi/cellular")
            } else {
                ipv4Settings.includedRoutes = [NEIPv4Route.default()]
                var excludedRoutes = [
                    NEIPv4Route(destinationAddress: "127.0.0.0", subnetMask: "255.0.0.0"),
                    NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
                    NEIPv4Route(destinationAddress: "224.0.0.0", subnetMask: "240.0.0.0"),
                    NEIPv4Route(destinationAddress: "240.0.0.0", subnetMask: "240.0.0.0"),
                ]
                if Self.isIPv4Address(host) {
                    excludedRoutes.append(NEIPv4Route(destinationAddress: host, subnetMask: "255.255.255.255"))
                } else {
                    NSLog("[WARN] proxyHost is not an IPv4 address, cannot add excluded route: \(host)")
                }
                ipv4Settings.excludedRoutes = excludedRoutes
            }
        }

        //http代理
        let proxySettings = NEProxySettings()
        proxySettings.httpEnabled = true
        proxySettings.httpServer = NEProxyServer(address: host, port: proxyPort)
        proxySettings.httpsEnabled = true
        proxySettings.httpsServer = NEProxyServer(address: host, port: proxyPort)
        // If a proxyPassDomains list was provided, use it as the exceptionList so these domains bypass the proxy.
        if let pass = proxyPassDomains {
            proxySettings.exceptionList = pass
        }

        proxySettings.matchDomains = [""]
        networkSettings.proxySettings =  proxySettings

        networkSettings.ipv4Settings = ipv4Settings

        setTunnelNetworkSettings(networkSettings) { error in
           guard error == nil else {
               NSLog("startTunnel Encountered an error setting up the network: \(error.debugDescription)")
               completionHandler(error)
               return
           }

           if (ipProxy){
             let proxyAddress =  Network.NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwProxyPort)
             self.proxyVpnService = ProxyVpnService(packetFlow: self.packetFlow, proxyAddress: proxyAddress)
             self.proxyVpnService!.start()
           }
           completionHandler(nil)
       }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // 记录断开原因（上游 #970：用户反馈「VPN 自己关了」）。
        // iOS 会在扩展内存超限、provider 异常、系统回收时主动 stopTunnel，
        // App 侧只看到状态变 off；带上 reason 才能在 Console 里区分是手动关闭、
        // provider 失败还是系统资源回收（reason=1 userInitiated / 4 providerFailed …）。
        NSLog("[ProxyPin] stopTunnel reason=%ld", reason.rawValue)
        proxyVpnService?.stop()
        proxyVpnService = nil
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let handler = completionHandler else {
            return
        }
        NSLog("handleAppMessage ", messageData.debugDescription)

        // "memory"：App 主动拉取扩展的内存水位（上游 #903）。
        // 其余消息维持原样回显，兼容既有调用方。
        if String(data: messageData, encoding: .utf8) == "memory" {
            handler(MemoryMonitor.shared.snapshotJson())
        } else {
            handler(messageData)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Add code here to get ready to sleep.
        completionHandler()
    }

    override func wake() {
        // Add code here to wake up.
    }
}
