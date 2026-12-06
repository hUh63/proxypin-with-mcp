//
//  ProxyPin-Bridging-Header.h
//  Runner
//
//  Created by wanghongen on 2025/5/28.
//

// ObjC 版 ping 实现（vpn/ping/GBPing*、ICMPHeader.h）：vpn/ping 下的 Swift 封装
// GBPingHelper 直接用到 GBPing / GBPingSummary 这两个 ObjC 类型，Swift 同 module
// 内也必须有 bridging header 才能看见，所以这里重新引入。
//
// 注意：目前**没有任何调用点** —— ConnectionHandler.isReachable 写死返回 true，
// ICMP echo 回包由 vpn/transport/protocol/ICMPPacket.swift 处理。这些文件参与编译
// 只是为了不再留「源码在仓库里但不在工程里」的半成品状态；真要做可达性探测时，
// 在 ConnectionHandler 里接 GBPingHelper.start(withHost:...) 即可。
#import "GBPing.h"

