## v1.69.189 (1.4.2+710)

### #1077「暂停功能失效」排查与修复
- 停止抓包改为**确认式**：`Vpn.stopVpn()` 等待原生停止并轮询 `isRunning` 确认（最多约 1.2s，查询失败不误判），返回是否真的停止；`SocketLaunch` 只在确认停止后才切到「已停止」，失败保持运行中并提示，不再出现「界面已停、后台还在抓」
- Android `VpnServicePlugin.stopVpn` / 画中画按钮的 `startService` 在后台受限场景加 try/catch，失败回退 `stopService`（触发 onDestroy → disconnect）
- `ProxyVpnService.disconnectLocked()` 停止时调用 `ConnectionManager.closeAll()`，把已建立的上游 socket 一并关闭（避免停止后旧连接继续收发包/占 fd）
- 画中画里点暂停后返回 App：已有生命周期刷新会同步真实 VPN 状态

### #843 搜索结果顺序
- 核对确认默认 `sortBy == SortBy.original`，移动/桌面搜索结果保持原始顺序且 `#N` 序号取未搜索前的全局序号；补充回归测试 `test/search_order_test.dart`（默认原始顺序、显式排序才重排）

### JavaScript 工具页
- **警告/错误具体内容可见**：工具栏徽标可点，点击跳到第一处问题；编辑器下方新增问题栏（一行一条，显示消息 + 行号，可点跳转、可一键修复单条、可切换上/下一处）
- **实用功能菜单**（⋮）：立即语法检查（提示结果条数/无问题）、美化格式化（js-beautify）、压缩（内置编译器，失败给出说明）、复制全部代码、清空输出、另存为 .js
- 修复：复制输出原来是 `List<Text>.join` 得到 `Instance of 'Text'` 垃圾 → 改为保存原始输出文本；脚本返回值 `=> value` 也会显示；`consoleLog` 空参数/非 List 参数不再抛异常；输出自动滚到底；超时提示接入 l10n

### 哈希审计页
- 第 1 步输入提示补全为完整格式说明（user:hash、pwdump、SHA-base64、bcrypt `$2b$/$2y$/$2a$`、crypt `$1$/$5$/$6$`、NTLM/LM、SSHA），不再是截断的 `$2b$…`；`hintMaxLines` 放宽到 8 行并缩小行高，所有文字完整换行显示（9 语言）

### Rust 内核（测试验证收益）
- 新增 `pp_ntlm_hex`（纯 Rust MD4 over UTF-16LE；NTLM 字典/掩码破解每候选一次）并绑定 `RustDiff.ntlmHex`，`HashAudit.ntlm` 优先 Rust、失败回退 pointycastle
- 新增 NTLM 向量对拍与 10000 次候选基准（结果见 CI Unit tests 日志）

