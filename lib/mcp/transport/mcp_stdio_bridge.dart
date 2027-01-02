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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:proxypin/utils/platform.dart';

import '../protocol/json_rpc.dart';

/// `--mcp-stdio` 瘦转发进程：stdin/stdout 换行分隔 JSON-RPC，透传到 App 内 HTTP bridge。
///
/// 该进程与正在运行的 GUI 不共享内存，因此只做协议转发；App 未运行或未开启 MCP 时
/// 返回友好的 JSON-RPC 错误。bridge 仅绑定 127.0.0.1，本机即信任边界，不做鉴权。
///
/// @author wanghongen
class McpStdioBridge {
  static const String defaultPath = '/mcp';

  /// 兜底端口：与 `McpServer.defaultPort`（9010）保持一致。
  ///
  /// 旧值 9127 是已删除的上游旧协议栈（lib/mcp/mcp_service.dart）的端口，新协议栈
  /// 默认监听 9010 —— 握手文件 / --mcp-port / ui_config.json 都拿不到时，按 9127
  /// 连接必然连不上。
  static const int defaultPort = 9010;

  /// 单次桥接的超时。
  ///
  /// 服务端的 per-tool 超时上限是 McpToolRuntime.defaultTimeoutMs（120 秒），
  /// 旧值 60 秒会把「正在正常执行的长工具」（har / diagnose_capture /
  /// wait_for_flow 用满 120 秒）在中间掐断 —— 客户端看到的是
  /// -32000「连不上服务」，而服务端其实还在跑。这里取 120s + 15s 余量。
  static const Duration forwardTimeout = Duration(seconds: 135);

  final int port;

  HttpClient? _client;
  bool _closed = false;

  McpStdioBridge({required this.port});

  /// 握手文件：App 启动 MCP 服务后写入实际端口，桥进程启动时读取。
  ///
  /// 桌面端放在 `$HOME/.proxypin` 供独立的 stdio 桥进程读取；移动端没有 HOME 环境变量，
  /// 写入 App 沙盒的 Application Support 目录（stdio 桥仅桌面运行，移动端该文件仅供 App 自身使用）。
  static Future<File> handshakeFile() async {
    if (Platforms.isDesktop()) {
      var home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
      return File('$home${Platform.pathSeparator}.proxypin${Platform.pathSeparator}mcp_handshake.json');
    }
    var directory = await getApplicationSupportDirectory();
    return File('${directory.path}${Platform.pathSeparator}mcp_handshake.json');
  }

  /// 从命令行参数、握手文件与 ui_config.json 解析端口并运行（握手文件优先）。
  static Future<void> run(List<String> args) async {
    var config = await _readUiConfig();
    int? port = await _readHandshakePort();
    port ??= int.tryParse(_flagValue(args, '--mcp-port') ?? '');
    port ??= config?['mcpPort'] is int ? config!['mcpPort'] as int : defaultPort;

    final bridge = McpStdioBridge(port: port);
    await bridge.listen();
  }

  static Future<int?> _readHandshakePort() async {
    try {
      var file = await handshakeFile();
      if (!await file.exists()) return null;
      var decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, dynamic> ? decoded['port'] as int? : null;
    } catch (e) {
      stderr.writeln('MCP stdio read handshake failed: $e');
      return null;
    }
  }

  Future<void> listen() async {
    _client = HttpClient()..findProxy = (uri) => 'DIRECT';

    // 背压 + 串行队列：pause(stdin) 期间不再从管道读新行，上一行转发完成后才 resume，
    // 避免高并发批量 RPC 把 stdout/HttpClient 打成乱序或堆爆内存。
    //
    // 解码器必须容忍畸形字节（allowMalformed）：`utf8.decoder` 默认严格模式，
    // 终端里混进一个非 UTF-8 字节（粘贴了二进制/GBK 内容）就会让整条 stdin 流
    // 抛 FormatException 并且**订阅被取消** —— 桥进程从此不再读任何输入，
    // 客户端看到的是「服务端一直不回话」，必须重启 IDE 才能恢复。
    Future<void> chain = Future<void>.value();
    var paused = false;
    late final StreamSubscription<String> sub;
    sub = stdin
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (line.trim().isEmpty) return;
        sub.pause();
        paused = true;
        chain = chain
            .then((_) => _forward(line))
            .catchError((Object e, StackTrace st) {
          stderr.writeln('MCP stdio forward error: $e');
        }).whenComplete(() {
          if (paused) {
            paused = false;
            sub.resume();
          }
        });
      },
      onDone: () {
        // 等队列排空再关闭 client，防止最后一条请求的响应被吞掉
        chain.whenComplete(() {
          _closed = true;
          _client?.close();
        });
      },
      onError: (e) => stderr.writeln('MCP stdio read error: $e'),
    );
  }

  Future<void> _forward(String line) async {
    Object? decoded;
    Object? id;
    var isBatch = false;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      _emit(JsonRpcResponse.error(
          null,
          JsonRpcError(JsonRpcError.parseError,
              'Parse error: expected a JSON-RPC object or a batch array')));
      return;
    }
    if (decoded is Map) {
      id = decoded['id'];
    } else if (decoded is List) {
      // JSON-RPC 批量：整条数组一次转发（服务端本来就按批分派，只读 tools/call
      // 还会并发跑）。旧实现只认单个对象，批量消息直接当 Parse error 丢掉。
      isBatch = true;
      if (decoded.isEmpty) return;
    } else {
      _emit(JsonRpcResponse.error(
          null,
          JsonRpcError(JsonRpcError.parseError,
              'Parse error: expected a JSON-RPC object or a batch array')));
      return;
    }

    HttpClientRequest? request;
    HttpClientResponse? response;
    try {
      final text = await Future<String>.sync(() async {
        request = await _client!.postUrl(Uri.parse('http://127.0.0.1:$port$defaultPath'));
        request!.headers.contentType = ContentType.json;
        request!.headers.set(HttpHeaders.acceptHeader, 'application/json');
        // 服务端据此把取消令牌归到固定的 stdio 前缀（本机端口每次重启都变，
        // 不能拿 peer 当键）
        request!.headers.set('Mcp-Transport', 'stdio');
        // 原样转发：批量就是整条数组，不要拆开
        request!.write(line);
        response = await request!.close();
        return await response!.transform(utf8.decoder).join();
      }).timeout(forwardTimeout);
      if (text.trim().isNotEmpty) {
        stdout.writeln(text);
      }
    } on TimeoutException {
      _abortAndDrain(request, response);
      if (id != null || isBatch) {
        _emit(JsonRpcResponse.error(
            id,
            JsonRpcError(-32000,
                'ProxyPin MCP bridge did not answer within ${forwardTimeout.inSeconds}s '
                '(the tool may still be running server-side).')));
      }
    } catch (e) {
      _abortAndDrain(request, response);
      // 通知（无 id）失败时无需回应
      if (id != null || isBatch) {
        _emit(JsonRpcResponse.error(
            id,
            JsonRpcError(-32000,
                'Cannot reach ProxyPin MCP bridge at 127.0.0.1:$port. Please open the desktop app and enable the MCP service. ($e)')));
      }
    }
  }

  /// 超时/异常后把连接从池子里摘掉并排空响应。
  ///
  /// 只 timeout 不 abort 的话：这条连接仍在 HttpClient 的连接池里、响应体
  /// 没读完，下一次请求复用它会读到上一条的残留，池子也会被这些半截连接占满。
  void _abortAndDrain(HttpClientRequest? request, HttpClientResponse? response) {
    try {
      request?.abort();
    } catch (_) {
      // 已经结束/已被 abort
    }
    try {
      response?.drain<void>().catchError((_) {});
    } catch (_) {
      // 流已经被 join 监听（超时那一刻还在读）：drain 会抛 StateError。
      // 上面的 abort() 已让这条连接不会回到池子，忽略即可。
    }
  }

  void _emit(Map<String, dynamic> payload) {
    if (!_closed) stdout.writeln(jsonEncode(payload));
  }

  static String? _flagValue(List<String> args, String name) {
    var idx = args.indexOf(name);
    if (idx == -1 || idx + 1 >= args.length) return null;
    return args[idx + 1];
  }

  static Future<Map<String, dynamic>?> _readUiConfig() async {
    try {
      var home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      if (home == null) return null;
      var file = File('$home${Platform.pathSeparator}.proxypin${Platform.pathSeparator}ui_config.json');
      if (!await file.exists()) return null;
      var content = await file.readAsString();
      if (content.trim().isEmpty) return null;
      var decoded = jsonDecode(content);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (e) {
      stderr.writeln('MCP stdio read ui_config failed: $e');
      return null;
    }
  }
}
