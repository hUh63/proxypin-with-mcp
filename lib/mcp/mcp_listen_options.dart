/*
 * Copyright 2026 Hongen Wang All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/// MCP 绑定地址的取值与归一化（配置项 `mcpBindAddress` 用）。
///
/// 这里只负责「配置层」的取值合法性；具体监听策略（桌面恒回环、移动端可局域网、
/// 未鉴权时收回回环）由 `lib/network/mcp/mcp_server.dart` 自己决定。
class McpListenOptions {
  McpListenOptions._();

  static const String loopbackAddress = '127.0.0.1';
  static const String anyAddress = '0.0.0.0';

  /// 只认 loopback；旧配置与非法值保持原有局域网监听行为。
  static String normalizeAddress(Object? configuredAddress) {
    return configuredAddress == loopbackAddress ? loopbackAddress : anyAddress;
  }
}
