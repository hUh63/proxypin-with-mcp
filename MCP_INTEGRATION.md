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

## v1.69.203 整合 / 性能 / 正确性（MCP 模块）

### 三条 POST 分派合成一条

`/messages`、legacy `/mcp`、Streamable HTTP `/mcp` 三处 POST 分派此前是**三份逐行拷贝**，
各自漂移出了实打实的差异。现在只有一个实现 `_handleRpcPost(request, {streamable, sessionId})`，
`/messages` 与 legacy `/mcp` 都直接调它，`_handleMcp` 的 GET 与 `/sse` 也合成了同一个
`_handleSse(endpoint:, label:)`。差异项（都是旧拷贝留下的 bug）：

| 差异 | 影响 | 现在 |
|------|------|------|
| 只有 Streamable 那条用 `_setCorsHeaders`，另两条只 `add('Access-Control-Allow-Origin', '*')` | 缺 `Allow-Methods` / `Allow-Headers` / `Expose-Headers`，浏览器来源的客户端预检过不去、读不到 `Mcp-Session-Id` | 三个入口统一 `_setCorsHeaders`（含 SSE GET） |
| Streamable 那条**没有**「body 既不是对象也不是数组」校验 | 传 `123` 会回 `200 + -32600`，另两条回 `400 + -32600` | 统一 `400 + -32600` |
| `_handleSse` / legacy GET 各写一份 SSE 建连 + 清理（`response.done` 回收） | 一处改了心跳/清理，另一处不会跟着改 | 只有一份实现，`endpoint` 与日志标签作为参数 |

### 热路径

| 位置 | 原来 | 现在 | 收益 |
|------|------|------|------|
| `mcp_server.dart` `tools/call` 结果体 | `jsonEncode(result)` 产出 N 字符 → 外层响应 `jsonEncode` 再把这段文本逐字符转义一遍（JSON 引号密度约 1/3，输出再涨 ~35%） | `McpServer.toolCallResultBytes()`：内层 JSON 编码与外层字符串转义**合成一遍**写出（`"`→`\\\"`、`\`→`\\\\`、控制字符→`\\u00XX`），外层 `_encodeJsonCached` 遇到 `_PreEncodedJson` 直接按字节拼信封 | 大结果少一次全量扫描 + 少一份 N 字符临时串（约 -25~35% 编码耗时 / 内存） |
| 同上 `_encodeJsonCached` 批量分支 | 整批 `jsonEncode(data)`：批量里的 `tools/list`（120KB schema）每次重编码，`_cacheKey` 只能靠剥离 | 逐条走单条编码再拼数组：批量中的 `tools/list` 现在**命中结果缓存**，`tools/call` 也走预编码快路径 | 批量重复拉工具表从「每次全编码」变成命中缓存 |
| `_isReadOnlyToolName` | 按前缀猜只读（`get_` / `list_` / `find_` …）。工具整合后读工具改叫 `flows` / `flow` / `stats` / `inspect` / `compare`，前缀全对不上 → 批量里最该并发的读工具退化成**串行** | 显式只读白名单 `_readOnlyTools`（含 `artex_*` 查询类），前缀只作兜底 | 8 条 read 的批量从 8 个串行往返变成 `width` 路并发 |
| `mcp_runtime.dart` `McpAuditLog.recent` | v1.69.202 说「从队尾往前取够 limit 就停」，但代码里仍是 `_records.toList()` 复制整条 500 条缓冲 + `reversed` 再出一个列表 | 正序遍历 Queue（零拷贝）+ 定长环形收集，只留 `limit` 个槽位 | 每次 `get_mcp_audit` 省一次 500 元素复制 + 一次结果复制 |
| `mcp_bridge.dart` `_decodedBody` | `identityHashCode` 合成的 30bit key 直接当缓存键，碰撞就返回**另一个请求的 body**；且只在插入时摘掉一条，不是真 LRU | 缓存条目里存 message/body 引用，命中后 `identical` 复核（不一致按未命中），命中时 `remove + put` 挪到队尾（真 LRU）；`McpBridge.clear()` 一并清空（此前清空抓包后仍钉住最多 8MB 解码结果） | 消除跨请求 body 串味的正确性 bug + 清空后不再漏内存 |

### 正确性

| 文件 | 问题 | 修法 |
|------|------|------|
| `mcp_h2_server.dart` `_onData` | 畸形帧（bad padding / 优先级字段越界 / HPACK 解码失败）只 `destroy()`：对端只看到「连接被重置」，分不清是自己发了坏帧还是服务端崩了 | `_failConnection(sid)`：先回 `RST_STREAM(PROTOCOL_ERROR)`（流级）+ `GOAWAY(last-stream-id, PROTOCOL_ERROR)`，flush 完再关；期间 `_closing` 置位拒绝后续帧（否则剩余的 buffer 会在下一次 `_onData` 里接着被解析） |
| 同上 `_onContinuation` | 未知流的 CONTINUATION 回 `RST_STREAM 0x0b`（ENHANCE_YOUR_CALM，那是资源耗尽用的码） | 改回 `0x01` PROTOCOL_ERROR |
| `mcp_bridge.dart` `_bodyCache` | 见上表 | 引用复核 + 真 LRU + 显式清空接口 |

### 新工具 / 新参数

| 工具 | 说明 |
|------|------|
| `rewrite`（rules 组，**新增**） | Mock / 重写规则（`request_rewrite.json`）的读写 + 命中调试。此前 MCP 里完全没有入口：模型读得到流量、能重放，却回答不了「这个响应为什么没被重写」「把这条 mock 打开」 |

`rewrite` 的 action：`list`（默认；`include_items` 带 items、`filter_scenario` 过滤）、
`match`（给一条 URL，回报按顺序命中的所有规则与 `first`——**第一条命中即生效**；
完整 URL 与 `host+path` 两种形态都会试，规则里存的是后者）、`add` / `update` / `remove` /
`toggle`、`enable_all` / `disable_all`、`scenarios`（场景 + 组内条数/启用数）、
`scenario`（`enabled` 整组启停 / `solo` 只启用该组 / `clear` 把规则移出分组）。

- `add` 支持 `body` 快捷方式：只给替换文本即可，工具按规则类型自动生成
  `replaceResponseBody`（或 request 系的 `replaceRequestBody`）item —— 一条命令 mock 一个响应。
- `update` 的 `items` 不传就传 null（保留原 items 文件），传空数组才会清空；
  `rewritePath` 强制继承，否则规则会「看起来还在、其实什么都不改」。
- 每个写操作都 `flushRequestRewriteConfig()` 落盘并广播 `config_changed`（category=rewrite）。

### 测试

| 文件 | 覆盖 |
|------|------|
| `test/mcp/mcp_tool_result_encoding_test.dart`（新） | `toolCallResultBytes` 与「两次 jsonEncode」逐值等价（引号 / 反斜杠 / 控制字符 / Unicode / 嵌套 / 标量 / `isError`）、`\u00XX` 是合成转义；`tools/call` 经 `/mcp` 与**批量**都能还原成结果对象；非对象 body 两条入口都 `400 + -32600`；`/messages` 带齐 CORS 头；两条入口非 POST 都 405 |
| `test/mcp/mcp_runtime_hotpath_test.dart`（新） | `McpAuditLog.recent` 的顺序 / 工具过滤 / `onlyFailed` / `limit` 边界 / 环形裁剪（换算法后语义必须与旧实现一致） |
| `test/mcp/mcp_tools_test.dart`（追加） | `rewrite` 的 `list` / `match` / `scenarios` 结构，以及 `add` 缺 url、缺 type、items 类型不认识、`update|remove|toggle` 越界 index、`scenario` 缺名这些**错误路径** |

## v1.69.204 性能 / 正确性 / 工具深化（MCP 模块）

### 热路径

| 位置 | 原来 | 现在 | 收益 |
|------|------|------|------|
| `mcp_server.dart` `resources/read` | `'text': jsonEncode(content)` 后整棵树再 `jsonEncode` 一次（内层 JSON + 外层字符串转义两遍）。`proxypin://requests/latest` 是 50 条完整请求（几百 KB） | `McpServer.resourceContentsBytes()`：与 `toolCallResultBytes` 同一条路子，`writeEscapedJson` 把两层转义合成一遍写出，结果体走 `_PreEncodedJson` 直接拼信封 | 大资源少一次全量扫描 + 少一份 N 字符临时串（约 -25~30% 编码耗时与峰值内存） |
| `mcp_runtime.dart` `McpToolRuntime._utf8Length` | 先 `RegExp(r'[^\x00-\x7F]')` 扫一遍，命中再 `utf8.encode(s)` **分配一整份字节数组**只为取 `.length`（审计是每次工具调用都跑的） | 改走 `utf8LengthOf`（`lib/utils/text_stats.dart`：Rust 内核一趟 u16 扫描、零分配，内核不可用时回退同样零分配的 Dart 实现） | 一次 2MB 中文 body 的审计从「分配 2MB + 扫两遍」降到「扫一遍、零分配」 |
| 同上 `McpToolRuntime.run` / `_audit` | 耗时用 `DateTime.now()` 相减（墙上时钟），`_audit` 里还额外取两次 `now` | `Stopwatch` 单调计时，耗时由调用方一次算好传进 `_audit` | 系统时间被 NTP / 用户回拨不再算出**负耗时**（旧实现会把 avg / p95 / 审计里的 duration_ms 直接带偏） |
| `mcp_server.dart` `invalidateToolCaches` | 只清 instructions / catalog / brief；`_toolsListCache`、`_toolIndex`、`_schemaIndexCache` 与 `_resultJsonCache`（已编码的 tools/list 字节）都不清 | 一并清掉 | 官方工具源重建 / 启用集合变化后不再拿旧 schema 校验、不再把上一份 tools/list JSON 字节原样发出去（此前只有「重启 App」才会好） |

### 正确性

| 文件 | 问题 | 修法 |
|------|------|------|
| `mcp_runtime.dart` 文件末尾 | 上一批编辑留下了**重复残片**（`ogger.w('MCP tool failed in ...')` + 一个孤立的 `}`），整个文件编译不过（括号不平衡） | 删掉残片 |
| `mcp_server.dart` `_parseTimeArg`（现 `parseTimeArg`） | schema 里 `since_time` / `end_time` 写着「ISO time or epoch ms」，实现只有 `DateTime.tryParse`：纯数字串（`1700000000000`）返回 null → **过滤条件被静默忽略**，调用方以为筛掉了旧流量其实拿到全量 | 数字串按 epoch 解析（13 位毫秒；10 位按秒兼容 ×1000），其余仍走 `DateTime.tryParse` |
| 同上 `flows` 的 `since_ms` | 只有 `history_id`（历史会话）分支读 `since_ms`，实时缓冲分支只认 `since_time`；而 schema 里 `since_ms` 根本没声明（读了不声明） | 时间窗在 `flows` 开头统一解析一次（`since_time` → `since_ms` 兜底），两条分支共用；schema 补上 `since_ms`（integer，since_time 的 epoch 别名）并把 `since_time` 描述改成「ISO 或 epoch ms」 |
| `mcp_server.dart` `virtual_display` `tap/longpress/double_tap/swipe/key/text` | `mcpAsInt(args['x']) ?? 0`：模型漏传 x/y 时**不报错**，静默点在 (0,0)（虚拟屏左上角），调用方只看到 `success: true` | 缺参直接回 `{'error': 'x and y are required for tap (…)'}`；`key` 缺 `keycode`、`text` 空串同样报错；失败时把 `VirtualDisplay.lastCommandError`（宿主 `INJECT_SKIP …` / shell 写失败）放进 `error`，不再只回一个 `success:false` |
| 同上 `device` 工具 `tap_screen/long_press/swipe_screen/key_event` | 同一类 `?? 0` 静默默认（`device action=tap` 走的就是这里） | 新增 `mcpRequireInt()`（与既有 `mcpRequireString` 同风格），四个工具改成必填校验 |
| `mcp_server.dart` `_handleCompletion` | 资源 URI 补全是**第四份**手写清单（与 `_resourceCatalog` 漂移：新加资源在补全里看不到） | 直接用 `resourceUris`（`_resourceCatalog` 派生） |
| 同上 `initialize` / `tools/call` / `resources/read` / `prompts/get` / `completion/complete` | `request['params'] as Map<String, dynamic>?` 遇到非对象 params（数组 / 字符串）抛 TypeError，被兜底 catch 收成 `-32603 Internal error` —— 一次普通参数错误看起来像服务端崩了 | 新增 `_paramsOf()`，非对象一律按「没有 params」回 `-32602`；`completion/complete` 的 `ref`/`argument`、`_handleCompletion` 里的 `inputSchema`/`properties` 也改成 `is Map` 判断 |
| `mcp_server.dart` `rewrite action=update` | 显式传 `url: ""`（LLM 从模板带出）会写出一个 url 为空串的规则 → `updatePathReg` 编译出的正则匹配一切，等于把这条规则悄悄变成「改写全部流量」 | 空 url 直接报错（`url cannot be empty`），与 `add` 的语义对齐 |

### 工具深化

- `rewrite action=match`：命中为空但**存在被禁用的同名规则**时，新增 `disabled_matches`（规则下标）+ `hint`
  （`rewrite action=toggle {index}`）。`match()` 对禁用规则一律返回 false，这类规则此前在
  `matched` 里根本不出现 —— 而这正是「这个响应为什么没被改写？」最常见的答案。
- `virtual_display` 工具描述补上「tap / double_tap / longpress 需 x,y；swipe 需 x1,y1,x2,y2；
  key 需 keycode；text 需非空串；缺参报错而不是静默点 (0,0)」，失败时 `error` 带宿主原因。

### 测试

| 文件 | 覆盖 |
|------|------|
| `test/mcp/mcp_resource_and_time_args_test.dart`（新） | `resourceContentsBytes` 与「jsonEncode 两遍」逐值等价（引号 / 反斜杠 / 控制字符 / Unicode / 嵌套 / 标量 / 列表型资源 / URI 里的引号），`resources/read` 经 `/mcp` 回来仍是合法 JSON-RPC（`_PreEncodedJson` 接线）；`parseTimeArg` 认 ISO、13 位 epoch 毫秒、10 位 epoch 秒，非法输入返回 null；`flows` 的 schema 声明了 `since_ms` 且 `since_time` 写明 epoch；`flows` 带 `since_ms` / `since_time`（数字与字符串两种）调用不被参数校验拒掉 |

## v1.69.205 事件驱动等待 / 传输层加固（MCP 模块）

### 热路径与等待模型

| 位置 | 原来 | 现在 | 收益 |
|------|------|------|------|
| `mcp_server.dart` `_handleWaitForFlow` | `while (!matched.isCompleted && elapsed < timeoutMs) { if (cancelled) ...; await Future.delayed(20ms); }` —— 每 20ms 醒一次：默认 10s = 500 次唤醒，最长 120s = 6000 次唤醒，纯忙等；并发闸允许多个调用同时在跑时这些短定时器会一直占着事件循环 | 新增 `lib/network/mcp/mcp_wait_gate.dart` 的 `mcpAwaitOnce()`：命中（监听回调 complete）/ 超时（**单个** `Timer`）/ 取消（cancel token 的 `signal`）三路竞争，等待期间零唤醒，返回时定时器一定被 `cancel` | 一次 120s 等待的唤醒次数 6000 → 0（只留 1 个 Timer） |
| `mcp_event_automation.dart` `_countCapture` | 每条被抓到的请求都跑 `_captureThresholds.where(...).toList()`：一次全量扫描 + 每次分配一个 `List` | `Set.contains(_captureCount)` 判命中，命中才触发 | 一条请求一次 List 分配 → 0；判定 O(n) → O(1) |

### 正确性

| 文件 | 问题 | 修法 |
|------|------|------|
| `mcp_h2_server.dart` `_literal` | HPACK 字符串长度写成 `len & 0x7f`：长度 ≥128 时被截断（最高位还是 Huffman 标志位），对端按声明的长度读走的字节数与实际写入的对不上 → 整块 HPACK 错位，该连接上后续响应全部解不出来 | 按 RFC 7541 §5.1 写 `_hpackInt()`：前缀全 1 + 多字节续位 |
| 同上 `_onHeaders` / `_onContinuation` | 头部块（HEADERS + CONTINUATION）无上限：只发续片不给 `END_HEADERS` 就能把连接变成内存无底洞（CONTINUATION flood）；半成品流也不限量 | 头部块 64KB、单流请求体 16MB、单连接 128 个并发流，超限一律 `RST_STREAM(ENHANCE_YOUR_CALM)` 并丢弃该流状态 |
| 同上 `_awaitWindow` | 兜底 `Timer(30s)` 从不 cancel：对端正常回 WINDOW_UPDATE 后定时器仍挂着，每个被流控卡过的流留一个 30 秒悬挂 Timer（闭包还钉住连接对象） | waiter 与 Timer 一一对应登记，完成/`RST_STREAM`/`destroy` 三条路径都 `cancel` |
| `mcp_task_executor.dart` `_postWebhook` | `res.drain()` 没有超时：对端回 chunked 又不结束时永远挂着；而 `McpScheduler._checkTasks` 有防重入标记 `_checking`，卡一次之后**所有定时任务永久不再触发**（只能重启 App） | `postUrl` / `close` / `drain` 每段都加超时 | 
| `mcp_scheduler.dart` `_checkTimer` | 10 秒周期定时器一旦启动就永不停止：任务全部跑完/取消后仍每 10 秒醒一次；`_tasks` 也没有条数上限（整表 JSON 每次全量落盘） | 空表时 `_stopCheckTimerIfIdle()` 取消定时器（`scheduleTask` / `loadTasks` 再拉起）；新增 `maxTasks = 200` 上限 |
| `mcp_rule_engine.dart` `_executeWebhook` | `payload = params?['payload'] as Map<String, dynamic>? ?? {}` 之后原地 `payload['timestamp'] = ...`：**把运行时数据写回规则自己的定义**（`saveRules()` 时跟着落盘，每次评估再长一层），若那份是 const/不可改 Map 则直接抛 `UnsupportedError`，webhook 一次都发不出去 | 先 `Map.from` 拷贝一份再补字段；`headers` 同样宽容解析 |
| `mcp_automation_manager.dart` `_modifyResponse` | `params['body'] as String`：body 写成数字/对象时抛 `TypeError`，被 `_executeTask` 的兜底 catch 吞成一条日志 —— 动作静默失效 | 与 `_modifyRequest` 同口径宽容转换（非 String 走 `'$raw'`） |
| 同上 `_callWebhook` | 只有 `body is Map` 才发 body：`body` 配成字符串（模板报文）时**整段被丢掉**且没有任何日志；`Content-Type` 也一律硬标 JSON | 字符串 / 其它标量也按原文发送；`Content-Type` 仅对 Map 体默认 JSON（`headers` 仍可覆盖） |
| 同上 `dispose` | 只取消 `_intervalTimer`，`_saveTasksDebounce` 还挂着（页面关掉后再触发一次写盘） | 一并取消 |
| `mcp_server.dart` `_stopNow` | `await conn.close()`（SSE 连接）与 `await server.close()` 都没有上限：一条不读数据的 SSE 连接或一个长调用（`wait_for_flow` 上限 120s）就能让 `stop()` 永远不返回；而 start/stop/restart 全串在 `_synchronized` 那把锁上 → 之后任何启停都排队等死 | SSE `close()` 加 2s 超时；新增 `_closeServerGracefully()`：先优雅关，2s 没关干净就 `close(force: true)` |
| 同上 `initialize` / `prompts/get` | `params?['protocolVersion'] as String?`、`params['name'] as String?` 遇到非字符串值抛 `TypeError` → 兜底 catch 收成 `-32603 Internal error`（普通参数错误看起来像服务端崩了） | 用 `mcpAsString()` 宽容取，`prompts/get` 空名同样按 `-32602` 处理 |

### 测试

| 文件 | 覆盖 |
|------|------|
| `test/mcp/mcp_wait_gate_test.dart`（新） | `mcpAwaitOnce` 三种结束原因（命中/超时/取消）与返回结构、进入等待前已取消、无取消信号、超时或取消之后才命中（不抛错不改变结果）、命中抛错原样传播、已完成 matched 直接取值、命中与取消同时就绪时命中优先、单个 Timer 的超时精度、50 路并发互不串台 |
| `test/mcp/h2_server_test.dart`（增） | 响应头值 300 字节（>127）时 HPACK 仍能完整解出（`_hpackInt` 回归）；CONTINUATION 洪水（累计 80KB > 64KB）回 `RST_STREAM(ENHANCE_YOUR_CALM)` |

## v1.69.205 续 · 遗留点收尾（MCP 模块）

上一版报告里「遗留未做」逐条清掉。

### 工作流校验：O(V²) → O(V+E)，递归 → 显式栈

| 位置 | 问题 | 修法 |
|------|------|------|
| `script_workflow_engine.dart` `ScriptWorkflow.validate()` | ① DFS 里每遇到一个节点就 `nodes.where((n) => n.id == nodeId)` 扫全表 → 每节点一次全表扫描，整体 O(V×E)（2000 节点图约 400 万次 id 比较）；② 递归 DFS，依赖链上万级就把 Dart 调用栈打爆（`StackOverflowError` 是 Error，`registerWorkflow` 外面没有 catch，直接崩前台） | 新增 `ScriptWorkflow.nodeIndex`（按 id 建 Map，重复 id 先出现者为准，与旧 `where(...).first` 一致）；DFS 改成三色 + 显式栈迭代（`_DfsFrame{id,index}`），只用堆内存。判定逻辑与旧实现等价：白=未访问 / 灰=在栈上（遇灰=回边=有环）/ 黑=已查完 |
| 同上 `_executeNodeWithRetry` | 遇到「依赖失败但声明了 continueOnError」时，为找那个依赖节点的 `continueOnError` 线性扫 `workflow.nodes` → V 节点 × E 依赖 = O(V×E) | `_executeNodesTopologically` 建一次 `workflow.nodeIndex` 传下去，查表 O(1)（不传时保留旧的线性兜底，供其它调用点/单测） |

诊断结果不变：缺失依赖仍**先**判 false（在判环之前），环检测顺序仍是「按 `nodes` 顺序取根、依赖按声明顺序深入」。

### `enableRule` / `disableRule` 语义统一

| 位置 | 问题 | 修法 |
|------|------|------|
| `mcp_rule_engine.dart` `enableRule` | 找不到规则时 `_rules.firstWhere(..., orElse: () => throw Exception('Rule not found'))`，而结构完全对称的 `disableRule` 是静默跳过 —— 两种失败语义并存。UI 的 `_toggleRule` 直接调用、外面没有 try/catch（点到一条刚被异步删掉的规则就是一次未捕获异常） | 两个方法都改成返回 `bool`（有没有真的改到那条规则），找不到时记一条 `logger.w` 并返回 false。**不抛异常** |

全仓 grep 调用点：`lib/ui/mobile/setting/mcp_automation.dart` 的 `_toggleRule`（不看返回值、不 try/catch）与两个测试（`mcp_rule_engine_test.dart` / `mcp_state_refresh_test.dart`，同样不看返回值），**没有任何地方依赖这个 throw**（无 `on Exception` / `catch` 分支），所以 `void → bool` 是源码兼容改动，UI 无需修改。

### h2c：RFC 9113 细化

| 位置 | 问题 | 修法 |
|------|------|------|
| `mcp_h2_server.dart` 首帧 SETTINGS | 只发空 SETTINGS，对端不知道我们的头部上限（发完 1MB 头部才吃一发 RST_STREAM） | 首帧通告 `SETTINGS_MAX_HEADER_LIST_SIZE(0x6) = 65536`（与本地 64KB 头部上限取同一数值，保守口径） |
| 同上 SETTINGS 分支 `SETTINGS_INITIAL_WINDOW_SIZE` | delta 被加到**连接级** `_connSendWindow` 上：① 改错对象（连接窗口只由 WINDOW_UPDATE 调整）；② 流级 `sendWindow` 恒为常量 65535 → 对端把初始窗口调小（如 64KB→16KB）时我们照样按 65535 灌，直接违反流控；调大时又白白少发 | 新增 `_peerInitialWindowSize`：差值 `新值-旧值` 按 RFC 9113 §6.9.2 加到**每条已存在流**的 `sendWindow`；新流初值也取它（`_Stream(sid)..sendWindow = _peerInitialWindowSize`）；连接窗口不再被该 SETTINGS 触碰 |
| 同上 下溢 | — | **保留负窗口**（不 clamp 到 0）：RFC 要求发送方跟踪负窗口，收到 WINDOW_UPDATE 补回正值前不得再发流控帧 —— clamp 到 0 反而会让我们多发对方装不下的数据。`_sendResponse` 用 `sendWindow <= 0` 判定禁发，负值天然被挡住 |
| 同上 非法值 / 非法帧 | `SETTINGS_INITIAL_WINDOW_SIZE > 2^31-1` 被静默接受；SETTINGS 挂在非 0 stream / 长度非 6 倍数也被接受 | 前者按连接错误 `FLOW_CONTROL_ERROR(0x3)`、后者按 `PROTOCOL_ERROR(0x1)` 回 GOAWAY 再断（`_failConnection(sid, code: …)` 新增错误码参数） |

### `virtual_display` 固定 sleep → 条件等待

grep `Duration(milliseconds:` 全量核对后只剩 3 处阻塞等待，全部在 `virtual_display` 里，且**都没有可订阅的事件源**（原生 MethodChannel 只提供拉取，虚拟屏的视图树也只能靠 `dumpUi` 主动取），因此**不能**做成 `addFlowListener` 那种事件驱动。改成「条件满足就早退 + 取消/超时事件化」：

| action | 原来 | 现在 | 收益 |
|--------|------|------|------|
| `unlock` | `await Future.delayed(300ms)` 无条件睡满再读 status | 轮询 `status` 直到 `locked == false` 或 300ms 上限（间隔 50ms） | 宿主几十毫秒就写完 state：典型 300ms → ~50ms；最坏不变 |
| `resize` | `await Future.delayed(600ms)` 无条件睡满 | 先记状态指纹（`displayId/宽x高@dpi`），`resize` 后轮询到指纹变化或 600ms 上限 | 典型 600ms → ~50ms；返回结构不变（`stateJson + cmdResult`） |
| `wait_change` | `while (elapsed < timeout) { if (cancelled) return; await 250ms; dumpUi; }` | 每次「睡着等下一轮」换成 `mcpAwaitOnce(matched: 250ms, timeoutMs: 剩余时间, cancelSignal)` | 取消**立刻**生效（旧实现最多多等 250ms 才轮到下一圈检查）；剩余时间不足 250ms 时如实超时返回，不再「已超时还多 dump 一次报 changed:true」；轮询间隔与 `dumpUi` 调用次数不变 |

三者的返回结构（`{'changed':…,'elapsedMs'/'timeoutMs'/'cancelled':true}`、`{'success':…, …stateJson}`）与原来逐字段一致。

### 测试

| 文件 | 覆盖 |
|------|------|
| `test/mcp/script_workflow_validate_test.dart`（新） | 环的形态（自环 / 两节点互依赖 / 长链尾部回边 / 单分量有环）、菱形与重复依赖不误判、缺失依赖优先判 false 且不抛异常、空工作流；**2000 节点宽图**（正确性 + <2s 的宽松耗时上限，用来卡住「退化成平方级」）、2000 节点含环、**5000 层深链**不爆栈 + 深链末端回边、`nodeIndex` 重复 id 取先出现者、`entryNodes`/`getSuccessors` 不变；**与逐行复刻的旧实现随机对拍** 200+200 张图（固定种子，含缺失引用） |
| `test/mcp/mcp_rule_engine_test.dart`（增） | `enableRule`/`disableRule` 返回 bool、规则不存在时返回 false 且不抛、已有规则不被改坏 |
| `test/mcp/h2_server_test.dart`（增 3 个） | 服务端首帧 SETTINGS 通告 `MAX_HEADER_LIST_SIZE=65536`；`SETTINGS_INITIAL_WINDOW_SIZE=1000` 时**两条流各发 1000**（合计 2000，旧实现下连接窗口被压到 1000、合计只能 1000）+ 再给一条流 WINDOW_UPDATE 能继续发；`INITIAL_WINDOW_SIZE > 2^31-1` 回 `GOAWAY(FLOW_CONTROL_ERROR)` |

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

### 入口型工具

| 工具名 | 作用 |
|--------|------|
| `config_transaction` | 把一批配置改动当成**一笔事务**：`ops` 顺序执行，任一失败回滚到快照，成功路径只 `flushConfig` 一次。`dry_run: true` 只校验并回报 before/after；`ops: []` 返回可写键清单。值会归一到与当前值同型（`"true"` → true、`"50"` → 50）。**不做**系统代理 / VPN 副作用 —— 那是 `set_config` 的活 |
| `replay_matrix` | 同一条抓到的请求 + 多个 `variants` 一次重放完，返回每个变体的 status / 耗时 / 字节数 / 响应 `sha256`，以及相对 baseline 的 unified diff。并发有上限（默认 4，最大 8），避免把目标服务打挂 |
| `rewrite` | Mock / 重写规则的读写与命中调试（`list` / `match` / `add` / `update` / `remove` / `toggle` / `enable_all` / `disable_all` / `scenarios` / `scenario`）。`match` 回答「这条 URL 会被哪条规则改写」，`add` + `body` 一条命令 mock 一个响应。详见 v1.69.203 一节 |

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
33. **等待型工具不轮询**: `wait_for_flow` 的等待循环改为 `mcpAwaitOnce()`（命中 / 单个 Timer 超时 /
    取消信号三路竞争），不再每 20ms 醒一次；语义（`matched` / `timeout_ms` / `cancelled` 三种返回、
    `waited_ms`、`json_path`、`finally` 里 `remove()` 一定执行）逐项保持
34. **h2c 传输层设上限**: 头部块 64KB / 单流请求体 16MB / 单连接 128 并发流，超限回
    `RST_STREAM(ENHANCE_YOUR_CALM)`；HPACK 响应头长度按 RFC 7541 §5.1 多字节编码（≥128 不再截断）
35. **h2c 流控按 RFC 9113 §6.9.2**: `SETTINGS_INITIAL_WINDOW_SIZE` 的差值作用于**每条流的**发送窗口
    （旧实现错加在连接窗口上），负窗口按规范保留跟踪；首帧 SETTINGS 通告
    `SETTINGS_MAX_HEADER_LIST_SIZE=65536`；非法值 → `GOAWAY(FLOW_CONTROL_ERROR)`
36. **工作流校验 O(V+E) 且不递归**: `ScriptWorkflow.validate()` 改用 `nodeIndex` 查表 + 三色显式栈迭代
    （旧实现每节点扫全表 O(V×E)、递归 DFS 在长链上会 StackOverflowError）；
    `enableRule`/`disableRule` 统一为返回 bool、不抛异常
37. **虚拟屏等待不傻睡**: `virtual_display` 的 `unlock`/`resize` 从固定 300/600ms 睡眠改成
    「轮询到条件成立就早退」（上限不变）；`wait_change` 的每一轮睡眠换成 `mcpAwaitOnce`，
    取消即时生效、超时精确。这三处没有事件源，仍是拉取式（原因见 v1.69.205 章）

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
