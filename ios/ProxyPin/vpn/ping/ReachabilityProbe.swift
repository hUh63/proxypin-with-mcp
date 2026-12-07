//
//  ReachabilityProbe.swift
//  ProxyPin
//
//  真实可达性探测（替换 ConnectionHandler 里写死的 `return true`）。
//
//  设计原则：**探测本身绝不能给抓包链路增加任何时延**。
//    - `isReachable` 是同步、非阻塞的：只读缓存，缓存没有就返回乐观值 true
//      并在后台发起一次探测；
//    - 探测跑在独立的并发队列上，不占 QueueFactory 那条串行队列（那条队列
//      还负责转发 ICMP 应答），一次 0.8s 的探测不会顶住别人的包；
//    - 结果写回缓存：成功 60s、失败 10s（失败短 TTL 让「短暂抖动」能自愈，
//      又不会对禁 ping 的主机反复发探测）。
//
//  为什么不是「同步等 ping 结果」：ICMP 分支拿到的是一次 ping 请求，
//  等 1s 才回 reply 会让设备端 ping 命令体感变差，且首次连接就会慢半拍。
//  乐观返回 + 后台校正，行为上等价于原来的 `return true`，但第二次以后的
//  判定用的是真实网络事实。
//
//  安全边界：任何异常（socket 失败、权限、超时、解析失败）一律视为**可达**。
//  探测失败不等于不可达 —— 大量服务器禁 ICMP，误判成不可达会让正常请求被丢掉。
//

import Darwin
import Foundation
import os

final class ReachabilityProbe {
    static let shared = ReachabilityProbe()

    private struct Entry {
        let ok: Bool
        let at: Date
    }

    /// 成功结果的有效期。
    private let okTTL: TimeInterval = 60
    /// 失败结果的有效期（短一点，允许短暂抖动后自愈）。
    private let failTTL: TimeInterval = 10
    /// 单次探测的接收超时。
    private let probeTimeout: TimeInterval = 0.8

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]
    private var inflight = Set<String>()

    /// 探测专用队列：并发，不和转发队列抢。
    private let queue = DispatchQueue(label: "com.network.ProxyPin.reachability",
                                     qos: .utility,
                                     attributes: .concurrent)

    private let log = OSLog(subsystem: "com.network.ProxyPin", category: "reachability")

    private init() {}

    /// 同步、非阻塞：缓存命中返回真实结果；否则返回乐观 true 并在后台探测。
    func isReachable(_ ip: String) -> Bool {
        guard let addr = Self.ipv4ToUInt32(ip) else { return true }
        if Self.isLocalAddress(addr) { return true }

        lock.lock()
        let entry = cache[ip]
        let busy = inflight.contains(ip)
        lock.unlock()

        if let e = entry {
            let ttl = e.ok ? okTTL : failTTL
            if Date().timeIntervalSince(e.at) < ttl {
                return e.ok
            }
        }
        if !busy {
            startProbe(ip, addr)
        }
        // 过期缓存仍比「无条件 true」有信息量，但没有就直接乐观放行。
        return entry?.ok ?? true
    }

    // MARK: - 后台探测

    private func startProbe(_ ip: String, _ addr: UInt32) {
        lock.lock()
        inflight.insert(ip)
        lock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            let started = Date()
            let ok = self.pingOnce(addr)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            self.lock.lock()
            self.cache[ip] = Entry(ok: ok, at: Date())
            self.inflight.remove(ip)
            self.lock.unlock()
            self.report(ip: ip, ok: ok, latencyMs: ms)
            os_log("reachability %{public}s -> %{public}s", log: self.log, type: .debug,
                   ip, ok ? "reachable" : "no-reply")
        }
    }

    /// App Group：VPN 扩展与主 App 是两个进程，只能靠共享 UserDefaults 传数据。
    private static let sharedSuite = "group.com.proxy.pin"
    private static let logKey = "reachabilityProbeLog"

    /// 把探测结果写进共享的环形日志（最多 100 条），主 App 的「ICMP 探测」
    /// 页面读它展示真实历史。扩展进程里**不能**直接用 Flutter 的 channel
    /// （MethodHandler 在主 App target 里，扩展看不到）。
    private func report(ip: String, ok: Bool, latencyMs: Int) {
        guard let defaults = UserDefaults(suiteName: Self.sharedSuite) else { return }
        var list = (defaults.array(forKey: Self.logKey) as? [[String: Any]]) ?? []
        list.insert([
            "ip": ip,
            "ok": ok,
            "latencyMs": latencyMs,
            "at": Date().timeIntervalSince1970 * 1000,
        ], at: 0)
        if list.count > 100 {
            list.removeLast(list.count - 100)
        }
        defaults.set(list, forKey: Self.logKey)
        defaults.synchronize()
    }

    /// 一次 ICMP echo。返回 true 表示「收到 reply」或「无法判定」（fail-open）。
    private func pingOnce(_ addr: UInt32) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        if fd < 0 {
            // SOCK_DGRAM + ICMP 在极少数平台/配置下不可用 —— 不判定为不可达。
            return true
        }
        defer { close(fd) }

        // 关键：绑定到物理接口。不绑的话探测包会进自己的 TUN，
        // 又落到 handleICMPPacket -> isReachable，形成递归（且永远探不到真实结果）。
        if let index = Self.physicalInterfaceIndex() {
            var idx = index
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx,
                       socklen_t(MemoryLayout<UInt32>.size))
        }

        var tv = timeval(tv_sec: 0, tv_usec: __darwin_suseconds_t(probeTimeout * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))

        var packet = [UInt8](repeating: 0, count: 16)
        packet[0] = 8 // echo request
        packet[1] = 0 // code
        let ident = UInt16.random(in: 1...UInt16.max)
        packet[4] = UInt8(ident >> 8)
        packet[5] = UInt8(ident & 0xff)
        packet[6] = 0
        packet[7] = 1
        let sum = Self.icmpChecksum(packet)
        packet[2] = UInt8(sum >> 8)
        packet[3] = UInt8(sum & 0xff)

        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = 0
        sa.sin_addr.s_addr = addr.bigEndian

        let sent: Int = packet.withUnsafeBytes { raw in
            withUnsafePointer(to: &sa) { sp in
                sp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                    sendto(fd, raw.baseAddress, raw.count, 0, sap,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent <= 0 { return true }

        var buf = [UInt8](repeating: 0, count: 128)
        let n: Int = buf.withUnsafeMutableBytes { raw in
            recv(fd, raw.baseAddress, raw.count, 0)
        }
        if n <= 0 { return false } // 真的超时了：这一轮算不可达（下次 10s 后再试）
        return buf[0] == 0 // 0 = echo reply
    }

    // MARK: - 工具

    private static func icmpChecksum(_ data: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < data.count {
            sum += (UInt32(data[i]) << 8) | UInt32(data[i + 1])
            i += 2
        }
        if i < data.count { sum += UInt32(data[i]) << 8 }
        while (sum >> 16) != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return UInt16(~sum & 0xffff)
    }

    /// 取第一个非隧道 IPv4 接口（en0 / pdp_ip0 …）的索引。
    private static func physicalInterfaceIndex() -> UInt32? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(first) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let name = String(cString: p.pointee.ifa_name)
            if let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               !name.hasPrefix("utun"), !name.hasPrefix("ipsec") {
                let idx = if_nametoindex(p.pointee.ifa_name)
                if idx > 0 { return idx }
            }
            cur = p.pointee.ifa_next
        }
        return nil
    }

    /// 127/8、10/8、172.16/12、192.168/16、169.254/16 直接视为可达（不走物理网卡）。
    private static func isLocalAddress(_ addr: UInt32) -> Bool {
        if addr == 0 { return true }
        let b0 = (addr >> 24) & 0xff
        let b1 = (addr >> 16) & 0xff
        if b0 == 127 || b0 == 10 { return true }
        if b0 == 172, b1 >= 16, b1 <= 31 { return true }
        if b0 == 192, b1 == 168 { return true }
        if b0 == 169, b1 == 254 { return true }
        return false
    }

    private static func ipv4ToUInt32(_ ip: String) -> UInt32? {
        var parts: [UInt32] = []
        var value: UInt32 = 0
        var digits = 0
        for ch in ip {
            if ch == "." {
                if digits == 0 { return nil }
                parts.append(value)
                value = 0
                digits = 0
            } else if let d = ch.wholeNumberValue, d >= 0, d <= 9 {
                value = value * 10 + UInt32(d)
                if value > 255 { return nil }
                digits += 1
            } else {
                return nil
            }
        }
        if digits == 0 { return nil }
        parts.append(value)
        if parts.count != 4 { return nil }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }
}
