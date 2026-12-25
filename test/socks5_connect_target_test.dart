import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/host_port.dart';
import 'package:proxypin/network/util/attribute_keys.dart';

/// 上游 306d1e0236：所有上游连接路径（TLS 转发 / HTTP 代理 / MQTT 嗅探）都要把
/// TCP 落点解析为 SOCKS5 CONNECT 指定的目标，SNI / HTTP Host 只作为逻辑标识。
void main() {
  test('resolveConnectTarget：SOCKS5 CONNECT 目标是真实 TCP 落点', () {
    final ctx = ChannelContext();
    final logical = HostAndPort.host('sni.invalid', 443, scheme: HostAndPort.httpsScheme);

    // 没有 SOCKS5 属性：原样返回
    expect(ctx.resolveConnectTarget(logical), logical);

    ctx.putAttribute(AttributeKeys.socks5Proxy, ProxyInfo.of('127.0.0.1', 1080));
    final target = ctx.resolveConnectTarget(logical);
    expect(target.host, '127.0.0.1');
    expect(target.port, 1080);
    expect(target.scheme, logical.scheme);

    // 端口缺省时回退逻辑端口
    ctx.putAttribute(AttributeKeys.socks5Proxy, ProxyInfo.of('10.0.0.1', null));
    final fallback = ctx.resolveConnectTarget(logical);
    expect(fallback.host, '10.0.0.1');
    expect(fallback.port, 443);
  });
}
