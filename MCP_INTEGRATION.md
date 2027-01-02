# ProxyPin MCP 1.3.1 - 完整源码说明

## 概述

本源码基于 ProxyPin 1.3.1 原版，集成了 MCP (Model Context Protocol) 功能，使 AI 代理能够：
- 控制 ProxyPin 代理服务器（启停、配置）
- 搜索和查看捕获的 HTTP 请求
- 重放请求、生成代码
- 添加请求重写、URL 屏蔽、Hosts 映射等规则
- 管理 JavaScript 脚本
- 导入/导出 HAR 文件
- 在 Android 设备上执行 UI 自动化（需无障碍服务或 Root）

ProxyPin 1.3.1 新增功能（已包含在本源码中）：
- 请求断点调试（Breakpoint）
- 弱网络模拟（Weak Network）
- 环境变量管理（Environment Variables）
- 网络条件管理（Network Condition）
- 多语言支持（西班牙语、印尼语、葡萄牙语、泰语、越南语）
- UI 性能优化（虚拟化高亮文本）
- XML/HTML/CSS/JS 格式化工具
- 文本差异对比工具

## 两套 MCP 已合流，旧协议栈已删除（v1.69.201）

历史上本仓库有两套 MCP：本 fork 自建的 `lib/network/mcp/**`，与上游 v1.3.2 官方新增的 `lib/mcp/**`。
v1.24.5 起合流为一套；**v1.69.201 起不再兼容旧版：上游那套协议栈已整体删除**
（`lib/mcp/mcp_service.dart`、`lib/mcp/transport/mcp_http_server.dart`、`lib/mcp/protocol/mcp_server.dart`
以及 `Configuration.mcpLegacyStackEnabled` 开关 / 端口 9127 的另一条监听），对外只剩自建的 `McpServer`：

- **服务与协议**：对外服务只用自建的 `McpServer`（协议 `2026-07-28`，支持 Streamable HTTP / SSE / h2c /
  stateless，自带自动化、规则引擎、调度器与设备自动化）。
- **工具**：官方那套的工具实现在 `lib/mcp/protocol/mcp_actions.dart`（`McpTool` 列表），作为「官方工具源」
  注册进自建服务，与自有工具合成同一张 `tools/list`。同名工具以自有实现为准。
- **配置**：唯一真源是 network 层 `Configuration`（`mcpPort` / `mcpEnabled` / `mcpAutoStart` / `mcpAllowLan` /
  `mcpToolsEnabled` / `mcpRedactEnabled` / `mcpToken`）。
- **保留的官方组件**：`mcp/capture/*`（FlowStore / FlowView / CurlBuilder / CertStatus / SensitiveData）、
  `mcp/transport/mcp_stdio_bridge.dart`（stdio 桥）、`mcp/transport/setup_script.dart`（客户端配置脚本）、
  `mcp/mcp_names.dart`（客户端注册名）、`mcp/protocol/json_rpc.dart`（stdio 桥用到的错误类型）。

### 设置入口

桌面与移动端各只有一个 MCP 设置页：

- 桌面：设置页「MCP 服务」→ `DesktopMcpConnection`（服务开关 / 端口 / 自动启动 / 局域网与鉴权开关 / 工具开关），
  右上角按钮进入客户端接入向导（`McpServiceDialog`，Claude Code / Codex / Cursor 一键注册）。
- 移动：`McpConnectionPage`（服务开关 / 端口 / 自动启动 / 局域网与鉴权开关 / 访问令牌 / 客户端接入命令 /
  工具开关 / 设备信息）。

局域网访问默认关闭；开启后**默认要求 Bearer token**（`mcpAuthEnabled`，可关但 UI 会红字警示）。

### 工具分组（`get_tool_catalog` 可自助查询）

capture / rules / breakpoint / scripts / ssl / environment / network_condition / websocket / quic /
device / security / runtime / server / meta / analyze / mutate / history / diagnose / artex / other

分组清单不再手写进 `initialize.instructions`：图例由当前**启用工具**现算（`_groupLegend()`，
按启用指纹缓存），`initialize.instructions` 与 `get_tool_catalog` 的 `group_notes` 同源。
手写过的那份只有 10 个组（少了 analyze / mutate / history / diagnose / security /
network_condition / websocket / quic / artex），模型看到的组名和 tools/list 描述前缀
`[group]` 对不上，也没法先判断某组值不值得拉 schema。

## v1.69.202 性能与正确性（MCP 模块）

### 热路径（每次工具调用 / 每次 tools/list 都会走的地方）

| 位置 | 原来 | 现在 | 收益 |
|------|------|------|------|
| `lib/mcp/capture/flow_view.dart` `_truncateToBytes` | 每个字符 `String.fromCharCode(rune)` + `utf8.encode(...)` 各分配一次对象，最后再 `runes.take(end)` 重扫两遍 | 按 UTF-16 码元一趟算 UTF-8 字节数（代理对 4 / 孤立代理 3），零分配、只切一刀 `substring`，顺带返回字节数 | 一段 1.2MB 中文 WS 帧从 120 万次分配降到 0 |
| 同上 `messages()` | 每帧 `utf8.encode(text).length` 求预算（1MB 上限的帧表 = 每次最多 1MB 临时垃圾），截断时再算一遍 | `utf8LengthOf()`（`lib/utils/text_stats.dart`，零分配）；截断后不再重算 | 每帧 1~2 次全量编码分配 → 0 |
| 同上 `messages()` | 循环里 `items.insert(0, item)`（200 帧 = 约 2 万元素搬移，O(n²)） | 倒序 `add` + 结尾 `reversed` | O(n²) → O(n) |
| `lib/network/mcp/mcp_bridge.dart` `_decodedBodyUncached` | `utf8.encode(text).length >= 64KB` 只为比一个阈值，每次读 body 白分配最多 64KB | `utf8LengthOf(text)` | 每次 `flow(part=body)` 省一次 64KB 分配 |
| `lib/network/mcp/mcp_runtime.dart` `McpAuditLog.recent` | 先 `toList()` 整张过滤结果（环形缓冲满 = 500 条）再 `sublist` 砍掉前面 | 从队尾往前取够 `limit` 就停 | `get_mcp_audit` 少复制 500 个记录对象 |
| 同上 `McpGate.run` | 「先 `_running--` 再唤醒等待者」，等待者要到下一个 microtask 才 `_running++` —— 空档里新任务会再抢一个名额，在飞并发瞬时超上限 | 槽位**直接交接**（`_handOffSlot()`：有等待者就不减 `_running`，没人排队才归还） | 在飞数恒 ≤ `maxConcurrent`，峰值指标可信 |
| `lib/network/mcp/mcp_server.dart` `_serverInstructions()` / `get_tool_catalog` | instructions 是编译期常量；catalog 每次重建分组 | 分组图例按启用指纹缓存（`_instructionsCache`），失效点在 `invalidateToolCaches()` | 反复 initialize / catalog 不再重复拼串、重复分组 |

### 正确性

| 文件 | 问题 | 修法 |
|------|------|------|
| `mcp_server.dart` `_handleStreamableHttpGet` | `Mcp-Session-Id` 头存在但**为空串**时，`if (sessionId != null)` 成立 → `_streamSessions['']!` 空值断言抛错；该入口是 fire-and-forget 调用、外面没有 try，异常变成未捕获异步错误，且 `response` 永不 close（连接挂到超时） | 空串归一成「没带会话」；`_streamSessions[sessionId]` 用空安全访问；整个 GET 入口包 try/catch，异常时回 500 并 close |
| `mcp_runtime.dart` `McpGate` | 槽位交接存在「额度真空」窗口（见上表） | 交接式释放 |
| `lib/mcp/transport/mcp_stdio_bridge.dart` | stdin 用严格模式 `utf8.decoder`：混进一个非 UTF-8 字节就抛 FormatException 并**取消订阅** —— 桥进程从此不再读任何输入，客户端表现为「服务端一直不回话」，只能重启 IDE | 改用 `Utf8Decoder(allowMalformed: true)` |

### 工具元信息

- `get_tool_catalog` 新增 `group_notes`：每个分组一句话说明（与 `initialize.instructions`
  的分组图例同源），模型先看目录就能判断该拉哪一组 schema，不必把 20 个组全拉一遍。
- `initialize.instructions` 的分组图例现在由**启用工具现算**，与 `tools/list` 描述前缀
  `[group]`、`get_tool_catalog.groups` 永远一致（此前手写 10 组，实际 20 组）。
- 全仓对账（`mcp_tools_defs.dart` / `mcp_actions.dart` 的 `inputSchema.properties`
  ↔ `args['...']` 的读取）无「声明了但从不读」或「读了但没声明」的工具参数；
  `calculator` 的 `algorithm/precision/widthBytes/...` 由 `lib/network/util/calc_engine.dart` 读取。

## MCP 架构

```
┌──────────────┐     JSON-RPC      ┌──────────────────┐     MethodChannel     ┌─────────────────┐
│  Python MCP  │ ◄──────────────► │  Dart MCP Server │ ◄──────────────────► │  Android Native │
│   Server     │    HTTP/SSE       │  (mcp_server.dart)│   (com.proxy/mcpScreen)│  (McpPlugin.kt) │
└──────────────┘                   └──────────────────┘                       └─────────────────┘
                                          │                                          │
                                          ▼                                          ▼
                                   ┌──────────────┐                        ┌──────────────────────┐
                                   │  McpBridge   │                        │ McpAccessibilitySvc  │
                                   │ (流量桥接)    │                        │ (无障碍服务)          │
                                   └──────────────┘                        └──────────────────────┘
```

## 新增/修改文件清单

### Android 原生层 (Kotlin)

| 文件 | 说明 |
|------|------|
| `android/.../plugin/McpPlugin.kt` | **新增** Flutter 插件，桥接 MCP 命令到 Android 无障碍/Shell |
| `android/.../plugin/McpAccessibilityService.kt` | **新增** 无障碍服务，提供 UI 自动化能力 |
| `android/.../MainActivity.kt` | **修改** 注册 McpPlugin |
| `android/.../AndroidManifest.xml` | **修改** 声明无障碍服务 |
| `android/.../res/xml/mcp_accessibility_config.xml` | **新增** 无障碍服务配置 |
| `android/.../res/values/mcp_strings.xml` | **新增** MCP 字符串资源 |

### Dart 层

| 文件 | 说明 |
|------|------|
| `lib/network/mcp/mcp_server.dart` | MCP Server（对外唯一服务主体），实现 JSON-RPC 协议；工具表由 `mcp_tools_defs.dart`（自有）+ 官方工具源合并而成，**具体条数以 `get_tool_catalog` / `tools/list` 的自描述为准**（不要在此处写死数字） |
| `lib/network/mcp/mcp_bridge.dart` | **新增** 流量桥接器，连接 ProxyServer 和 McpServer |
| `lib/native/mcp_screen.dart` | **新增** Dart 端 MethodChannel 桥接，封装设备控制 API |
| `lib/network/bin/configuration.dart` | **修改** 添加 mcpPort 配置（默认 9010） |
| `lib/ui/desktop/desktop.dart` | **修改** 桌面端 MCP 初始化和清理 |
| `lib/ui/mobile/mobile.dart` | **修改** 移动端 MCP 初始化和清理 |

### Python MCP Server（已不随仓库提供）

历史文档提到的 `mcp-server/proxypin_mcp_server.py` 在当前仓库里**不存在**（`mcp-server/` 目录也没有）。
要接外部 AI 客户端，走 Streamable HTTP（`/mcp`）或 `--mcp-stdio` 桥，见上面的「设置入口」。

## MCP Server 工具列表（自描述，不在此处维护清单）

工具表已经长到一百多个，逐条写在这里一定会和代码走偏 —— 以前的这份清单里
`search_requests` / `get_recent_requests` / `get_curl` / `compare_requests` / `find_similar_requests`
等十来个工具**早就被合并掉了**（现在是 `flows` / `flow` / `inspect` / `compare` / `batch` 等入口 +
`action` 参数），清单里却还列着。

唯一真源是代码里的 `lib/network/mcp/mcp_tools_defs.dart`（自有工具）与
`lib/mcp/protocol/mcp_actions.dart`（官方工具源），对外这样查：

| 想干什么 | 怎么查 |
|----------|--------|
| 看有哪些工具、分几组 | `tools/call` → `get_tool_catalog`（返回 `groups`：capture / rules / breakpoint / scripts / ssl / environment / network_condition / websocket / quic / device / security / runtime / server / meta / analyze / mutate / history / diagnose / artex / other，以及每组一句话说明 `group_notes`） |
| 看某一组工具 | `tools/list` 带 `{"group": "<name>"}` |
| 只看名字 + 一句话摘要 | `tools/list` 带 `{"compact": true}` |
| 精确 schema | `tools/list` 带 `{"names": [...]}` |
| 全量 schema | `tools/list` |

每条工具的 `description` 都以 `[<分组>]` 开头；旧名字（`list_flows` / `search_flows` /
`get_flow_detail` / `batch_call` / `diff_flows` …）一律不再暴露，调用会直接报 `Unknown tool`。

### 两个入口型工具（v1.4.x 新增）

| 工具名 | 作用 |
|--------|------|
| `config_transaction` | 把一批配置改动当成**一笔事务**：`ops` 顺序执行，任一失败回滚到快照，成功路径只 `flushConfig` 一次。`dry_run: true` 只校验并回报 before/after；`ops: []` 返回可写键清单。值会归一到与当前值同型（`"true"` → true、`"50"` → 50）。**不做**系统代理 / VPN 副作用 —— 那是 `set_config` 的活 |
| `replay_matrix` | 同一条抓到的请求 + 多个 `variants` 一次重放完，返回每个变体的 status / 耗时 / 字节数 / 响应 `sha256`，以及相对 baseline 的 unified diff。并发有上限（默认 4，最大 8），避免把目标服务打挂 |

## Android 无障碍服务 MethodChannel 方法

| 方法 | 功能 |
|------|------|
| `getDeviceInfo` | 获取设备信息 |
| `getCurrentActivity` | 获取当前前台 Activity |
| `dumpUi` | 导出 UI 层级 |
| `tap` | 点击坐标 |
| `click` | 长按坐标 |
| `swipe` | 滑动手势 |
| `keyEvent` | 按键事件 (HOME/BACK/RECENTS/POWER/MENU) |
| `inputText` | 输入文本 |
| `screenshot` | 截屏 (需 Root) |
| `openAccessibilitySettings` | 打开无障碍设置 |
| `shell` | 执行 Shell 命令 |

## 编译和运行

### Flutter 应用

```bash
cd proxypin-1.3.1
flutter pub get
flutter build apk --release
```

### Python MCP Server

```bash
pip install fastmcp requests
cd mcp-server
python proxypin_mcp_server.py
```

### 配置

MCP Server 默认仅监听 `127.0.0.1:9010`（`mcpAllowLan=false`）。端口可在 `Configuration` 中修改 `mcpPort`。

局域网（`mcpAllowLan=true`）鉴权的当前口径：

- 监听 `0.0.0.0` 时**默认要求 Bearer token**：`Authorization: Bearer <token>` 或 `?token=<token>`，
  token 由 `mcpToken` 提供，缺失时启动自动生成并回写配置（`McpServer.generateToken()`，48 位 hex）。
- `mcpAuthEnabled=false` 可以关掉鉴权（UI 会红字警示「同网段任何人都能读流量」）；
  若同时 `mcpAuthFallback=true`（默认），则**自动收回回环监听**，不会「无鉴权的 0.0.0.0」裸奔。
- 免鉴权白名单只有探活端点：`/health` 与 `/healthz`（同一判断 `McpServer.isPublicEndpoint`），
  `/metrics`、`/mcp`、`/messages`、`/sse`、`/mcp/setup.sh` 都要 token。

Python Server 通过环境变量配置：
- `PROXYPIN_HOST`: ProxyPin 主机 (默认 127.0.0.1)
- `PROXYPIN_PORT`: MCP 端口 (默认 9010)

## 技术要点

1. **无协程依赖**: McpPlugin.kt 使用 `CountDownLatch` 替代 `kotlinx.coroutines`，避免额外依赖
2. **UI 层解耦**: McpBridge 提供抽象接口，McpServer 不直接依赖 UI 组件
3. **双模式支持**: Android 端支持无障碍服务和 Root 两种模式
4. **SSE 推送**: 支持 Server-Sent Events 实时推送请求变更
5. **SSE 心跳保活**: 每 30 秒发送 ping 事件，防止连接超时
6. **SSE 死连接清理**: 广播失败时自动移除无效连接
7. **Body 编码**: 自动检测 UTF-8/Base64 编码，正确处理二进制数据
8. **JSON-RPC 通知处理**: 正确处理 `notifications/initialized` 和 `notifications/cancelled`，返回 202 Accepted
9. **类型安全**: 所有 JSON-RPC 参数使用 `num.toInt()` 转换，避免 double/int 类型不匹配
10. **Null 安全**: 对 `params` 字段进行 null 检查，防止 NoSuchMethodError
11. **资源清理**: MCP Server 停止时正确关闭所有 SSE 连接、取消心跳定时器、清除回调
12. **动态超时**: Python 服务器 `shell` 命令根据 `timeout_ms` 动态调整 HTTP 超时
13. **RuleType 匹配**: 根据 RewriteType 自动选择正确的 RuleType（替换 vs 修改），确保重写规则正确生效
14. **SSE 即时刷新**: 广播事件后调用 `flush()` 确保数据立即发送，避免缓冲延迟
15. **进程清理**: Shell 命令超时后调用 `destroyForcibly()` 防止僵尸进程
16. **Root 状态缓存**: `hasRoot()` 结果缓存，避免每次调用都 fork su 进程
17. **命令注入防护**: `inputText` root 路径完整转义特殊字符，防止命令注入
18. **错误信息透明**: `dumpUiViaRoot`/`screenshotViaRoot` 失败时读取 stderr 并抛出详细错误
19. **SSE 线程安全**: SSE 连接列表使用快照遍历模式，避免遍历期间被并发修改导致 ConcurrentModificationError
20. **移动端 system_proxy 适配**: `set_config` 在移动端检测 VPN 运行状态，自动重启 VPN 以应用 system_proxy 变更
21. **断点调试 MCP 适配**: 新增 4 个断点调试工具，支持通过 MCP 添加/移除/列出断点规则和全局开关
22. **弱网络模拟 MCP 适配**: 新增 5 个弱网络工具，支持内置预设(2G/3G/4G/5G/WiFi)和自定义参数
23. **环境变量 MCP 适配**: 新增 6 个环境变量工具，支持环境管理、变量 CRUD、激活切换和全局开关
24. **资源 URI 扩展**: MCP 资源共 5 条（`McpServer.resourceUris`：requests/latest, config/current,
    breakpoints/rules, network/conditions, environments/list），`resources/list`、`server/discover` 与
    `resources/subscribe` 的校验共用这一份常量；`capabilities.resources.subscribe = true`，
    命中时向订阅会话推 `notifications/resources/updated`，断连 / 会话过期时清理订阅
25. **重写规则持久化**: `add_response_rewrite` 和 `add_request_rewrite` 添加 `flushRequestRewriteConfig()` 确保规则持久化
26. **SSE 配置变更通知**: 1.3.1 新功能工具（断点/弱网络/环境变量）在配置变更后广播 `config_changed` SSE 事件，通知连接的 MCP 客户端刷新资源视图
27. **环境变量安全校验**: `set_environment_variable` 在指定 `environment_id` 时严格校验环境是否存在，不存在时返回错误而非静默回退到 Global
28. **畸形请求体 = 400 + -32700**: `/mcp`、`/messages`、Streamable HTTP 与 h2c 四个入口都由
    `decodeRpcPayload` 严格解码（非法 UTF-8 与 JSON 语法错误都归一成 `McpBodyParseException`），
    返回 `400 + JSON-RPC -32700`，而不是让 `FormatException` 掉进外层 catch 变成 500
29. **取消令牌按作用域隔离**: 取消登记表的键是 `t:<传输>|s:<sessionId>|p:<peer>|id:<id>`（无 session 时
    `s:-`，stdio 用固定前缀 `t:stdio`，进程内直调退化为裸 id）。旧实现用裸 JSON-RPC id 做全局键，
    两个客户端都从 id=1 开始时，一方的 `notifications/cancelled` 会掐掉另一方的 `tools/call`
30. **strictValidation 与宽容解析同口径**: `integer` / `number` / `boolean` 校验前先按
    `mcpAsInt` / `mcpAsDouble` / `mcpAsBool` 的同一规则归一（`"50"` → 50、`"true"` → true），
    enum 与区间判断都基于归一后的值 —— 以前「实现能吃下、校验先拒了」
31. **观测**: `/health`（与 `/healthz`）新增 `sse_connections` / `sessions` / `gate.saturated`；
    `/metrics?format=prometheus` 直接输出 Prometheus text 0.0.4（`proxypin_mcp_*`）
32. **会话与开销**: 会话过期从「每会话一个 1h Timer、每请求重建」改成单周期清理 + 每会话 `lastUsed`；
    SSE 广播的帧体在循环外编码一次；`_ToolStat` 的分位排序结果缓存（record 时失效）；
    审计的 UTF-8 长度用纯 ASCII 快路径 + `utf8.encode` 取代 Dart 逐码元循环；
    tools/list 的分组结果与官方工具 `toJson` 清单按启用指纹缓存

## 1.3.1 合并说明

本版本将 MCP 功能从 ProxyPin 1.2.5 合并到 1.3.1，主要变更：

1. **configuration.dart**: 添加 `mcpPort` 字段及序列化/反序列化
2. **AndroidManifest.xml**: 添加 McpAccessibilityService 声明
3. **MainActivity.kt**: 注册 McpPlugin（1.3.1 插件目录结构已调整到 `plugin/` 子目录）
4. **desktop.dart**: 添加 MCP 初始化（McpBridge 容器绑定、UI 清除回调、ProxyServer 监听器）和清理
5. **mobile.dart**: 同上，使用 `MobileApp.container` 和 `MobileApp.requestStateKey`
6. **API 适配**: 1.3.1 中 `RequestRewriteRule` 使用 `UrlPattern.toRegExp()` 替代手动 RegExp 构造，`RequestBlockItem.match` 使用 `UrlPattern.toHostRegExp()`，`ScriptItem` 新增 `remoteUrl` 字段 — 所有这些变更与 MCP 代码完全兼容，无需修改
7. **清理方法适配**: 1.3.1 中请求列表清理方法从 `clearAll()` 改为 `clean()`，已适配
8. **断点调试适配**: 新增 `add_breakpoint_rule`/`remove_breakpoint_rule`/`list_breakpoint_rules`/`toggle_breakpoint` 四个工具，直接操作 `RequestBreakpointManager`
9. **弱网络适配**: 新增 `add_weak_network_rule`/`add_custom_network_profile`/`list_weak_network_rules`/`remove_weak_network_rule`/`toggle_weak_network` 五个工具，操作 `NetworkConditionManager`
10. **环境变量适配**: 新增 `list_environments`/`set_environment_variable`/`create_environment`/`set_active_environment`/`remove_environment`/`toggle_environment_variables` 六个工具，操作 `EnvironmentManager`
11. **set_config 移动端修复**: 1.3.1 中 `setSystemProxyEnable` 仅在桌面端生效，移动端通过 `Vpn.restartVpn` 重启 VPN 应用变更
12. **SSE 线程安全增强**: SSE 连接列表所有遍历操作改用快照模式，避免 `ConcurrentModificationError`
13. **isNotification 清理**: 移除 `_processJsonRpc` 中未使用的 `isNotification` 变量
14. **McpBridge 重注册**: `start_proxy` 工具在新创建 `ProxyServer` 后重新注册 `McpBridge` 监听器
15. **重写规则持久化修复**: `add_response_rewrite`/`add_request_rewrite` 添加 `flushRequestRewriteConfig()` 调用确保规则持久化
16. **SSE 配置变更通知**: 新增 `_notifyConfigChanged` 方法，1.3.1 新功能工具在配置变更后广播 `config_changed` 事件
17. **环境变量安全校验**: `set_environment_variable` 指定 `environment_id` 时校验环境存在性，避免静默回退
18. **工具实现完整性**: 修复 15 个新工具定义在 `_getToolsList` 中声明但未在 `_executeTool` 中实现的问题
