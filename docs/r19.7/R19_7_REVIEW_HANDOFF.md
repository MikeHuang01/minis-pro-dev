# Minis Pro R19.7 外部 AI 审阅交接作业

> 审阅对象：Minis Pro R19.7 最终候选 **1.10.5 (19)**。
> 编写者：本轮实现/核查 AI（lead）。编写目的：让另一位 AI 不依赖原会话上下文，也能判断**做了什么、怎么做的、证据有多强、哪些没有完成及为什么**，并直接检查附件源码。
> 本文件是“实现者提交给审阅者”的说明，不是真机验收结论，也不要求审阅者替机主确认 iOS 设备体验。

## 0. 先给审阅者的结论与提醒

1. **最终包已真实构建并可安装候选，不是仅源码改动**：`deliverables/R19.7/MinisPro-R19.7-1.10.5-19-TrollStore.tipa` 124,861,621 B，SHA-256 `4ebd18b08063bcbd79f6d796613ef251db8a53ca54ecc8a4e7ff2ebd4ac8ab50`。
2. **不能说 R17–R19 所有理想边界清零。** 本轮完成了可确认的代码缺口、用户新要求和自检，但仍有真机未验、第三方适配器未实现、平台不可控边界和少数设计上限；本文件 §5 全部列出，不藏。
3. **不能把 CI/模拟器说成真机通过。** 两份设置闪退 `.ips` 均来自旧候选 `a8d94aaf…`，不是 R19.6 最终包；R19.7 最终候选仍等待机主在 iPhone15,3 / iOS16.0.2 上打开设置确认。
4. **审阅源码的基准 commit**：真实编译的是 remote `1b7d10edfb0184fe08425ca0e65fea8df8f26396`（本地代码提交 `ab332dd`）。其后只有 docs 提交（`e5fb94b` 和本交接文档），不再改变 App 二进制。源码 zip 还包含这些 docs。
5. 审阅时请重点挑战：①设置分层擦除是否足够/门禁阈值是否合理；②官方 Bot JS 兼容层的生产接线是否完整；③是否有把“源码契约”说成“行为验证”的地方；④未实现项是否与最终口径一致。

## 1. 交付物 / 证据入口

均在 `deliverables/R19.7/`：

| 交付物 | 用途 / 证据级别 |
|---|---|
| `MinisPro-R19.7-1.10.5-19-TrollStore.tipa` | 最终候选安装包；大小 124,861,621 B，SHA-256 `4ebd18b0…ac8ab50` |
| `MinisPro-R19.7-1.10.5-19-unsigned.ipa` | unsigned 包，121,448,036 B，SHA-256 `e6075b85…e058e58` |
| `MinisPro-R19.7-1.10.5-19-source.zip` | **完整源码附件**，从最终 tracked tree 生成；哈希见 README（归档内部不能写自身哈希） |
| `MinisPro-R19.7-1.10.5-19-source-iOS-light.zip` | 去掉 Android/大补丁的轻量源码，方便 iOS 审阅 |
| `final-standalone-test-logs/` | 真实 CI 的 99 个 standalone 日志 + SUMMARY（最终 run 51915198827） |
| `independent-audit.json` / `.stdout.txt` | 本机独立重跑包审计，exit0 |
| `r197-settings-metadata-gate.json` | 从最终包 dSYM 实测 Settings 符号复杂度门禁输出 |
| `dSYMs/` + `dSYMs.zip` | 与最终包同 UUID 的调试符号 |
| `xcodebuild-log/xcodebuild.log` + zip | 最终归档日志：`ARCHIVE SUCCEEDED`，0 error，1417 warning |
| `package/` / `github-packages.zip` | CI 原始产物副本：TIPA、unsigned、audit、metadata、gate report |
| `README.txt` | 给机主的简短说明与最终哈希 |
| `R19.7_审阅资料/`（若存在） | 本交接说明、FINAL/ROOT_CAUSE/PERF/真机步骤、两份独立审计、最终 gate 日志和源码附件的汇总副本，便于整包转交 |

项目源码文档（也在源码 zip 中）：`MinisPro-Dev/docs/r19.7/`：
- `R19_7_FINAL_BUILD_REPORT.md`：最终结果、功能与边界。
- `R19_7_SETTINGS_CRASH_ROOT_CAUSE.md`：两份 `.ips` 的真实身份、二进制/栈证据、修复迭代与 dSYM 实测。
- `R197_CHAT_PERF_REPORT.md`：长会话性能改动、量化、未验证边界。
- `R19_7_真机测试步骤.md`：给机主的验收步骤（不是 AI 已验收记录）。

## 2. 证据口径（请按这个分级审阅）

| 标签 | 含义 | 例子 |
|---|---|---|
| **E1 真实构建/归档** | macOS GitHub Actions 实际编译、归档、产物哈希 | run `51915198827` SUCCESS；`ARCHIVE SUCCEEDED`；TIPA 本机重算哈希一致 |
| **E2 行为 harness** | 编译/运行真实生产纯逻辑或真实 JavaScriptCore/C/Swift 测试 | R197BotOfficialCompat 52 checks（真实 JavaScriptCore）；R197ChatPerformance 25 checks；既有 R195/TTY C/N2 等 |
| **E3 源码契约** | 读取源码字符串/结构断言，只防特定写法回退，不等于运行时行为 | R193PressFeedback、R197ProviderDefinitionAlignment、R197ProviderWebSearch 的部分断言 |
| **E4 模拟器 XCTest** | iOS Simulator 真实宿主执行；不等同 iOS16 真机 | run `51915249406` SUCCESS；含新增 `R197SettingsSheetHostingTests` |
| **E5 真机** | 机主真实设备与账号/网络/触感/帧率 | **本轮未取得任何 R19.7 真机通过记录**；所有 UI/体验/硬件项待机主验收 |

注意：一个功能可以同时是 E1/E2/E3 通过、E5 待验；不能因 E3 通过就称行为已证。最终门禁为 **99 个日志**，旧阶段 95/92/89 等数字是历史快照，不是当前总数。

## 3. 我是怎么完成这轮工作的（方法、顺序和失败修正）

### 3.1 先冻结基线，识别“装错候选”的根因

- 读原交接、最终报告、README、git 状态、TIPA 哈希；确认 R19.6 交付目录、dSYM、工作树的关系。
- 解析新 `.ips`（12:56:36）并对照旧 `.ips`（04:40:48）：两者主程序 UUID 都是 `c10019c5…`、同 138 帧，匹配 `.tmp/r197-final-download/` 中旧候选 `a8d94aaf…` 的包与 dSYM；**最终 R19.6 包/dSYM UUID 是 `e38b1788…`，从未被这两份日志执行**。
- 使用 LIEF/capstone、自制 Mach-O/DWARF 行号解析，将旧二进制偏移映到 `SettingsSheet`；调用点寄存器参数指向巨型 `_ConditionalContent` metadata pattern。最终 R19.6 的 dSYM 亦显示同类极深 `settingsDestination`/TupleView 泛型。结论：根因是 SwiftUI 视图泛型元数据解码递归溢出，不是 SQLite/数据/业务异常。
- R19.7 升为 **1.10.5 (19)**，避免再以 1.10.4(18) 混淆旧候选与最终包。

### 3.2 设置修复做了三次构建实证，不是一次猜中

1. 第一次重构：typed `Compat14PathStack` 保留，但 wrapper 内容/目标改为 `AnyView`；`settingsDestination` 普通 switch→AnyView；根行、反馈按钮/弹窗擦除。CI compile/archive 成功，但新增元数据门禁失败：destination 930→126 B，**body 仍 950 B**。
2. 第二次只把外层 `AnyView(root)` before appearance modifiers：CI archive 成功；body 符号仍 950 B，因为 8 个 opaque section 仍在编译期展开。因此没有直接放宽阈值，而是继续改代码。
3. 第三次把 8 个根 section 本体改返回 `AnyView(Section…)`；最终 CI dSYM 实测 **body 950→675 B、destination 930→126 B**，门禁阈值 800 B PASS。该阈值不是装饰性数字：能拒绝旧崩溃二进制/最终 R19.6/只擦外层的中间 R19.7。

### 3.3 Bot 对照：视频、已安装官方 Bot bundle、二进制内嵌 recipe

- 用 ffprobe/ffmpeg 抽帧（16 秒、592×1280、关键帧原尺寸）逐帧读 UI，记录顺序/文案/状态/适配器列表；**不把视频没出现的 RESPONSES 独立菜单臆造出来**。
- 查官方 Bot 本地化、Swift 反射类型、cstrings：确认 `Responses API` 与 `OpenAIResponsesSearch` 是 API 格式/搜索适配器；定义页有风险说明/日志/追踪等真实能力。
- 从 Bot 二进制 `__TEXT,__cstring` 提取内嵌 `recipes/write-model-provider.md` 与 JS 示例（保留原始字节偏移/提取方法，见交付审阅资料内 `audit`/recipe 摘录，或 `.tmp/r197/bot-recipes/` 过程证据）。这证明官方契约不是旧 Pro 自造的 `onRequest/onResponse/onStreamEvent/fetch`，而是 `Provider/...` 类、`async models(ctx)`、`async *send(req,ctx)`、实例方法、`host.fetch` 等。照此新增兼容层并保留旧契约。
- 网页搜索：UI 按视频做服务商详情内开关/适配器/动态说明；后半部分做真实 gating 与路由，不把未实现后端列成可选项。

### 3.4 R17–R19 审计与冗余清理

- 两个只读审计分别覆盖 R17–R18.2 和 R19–R19.6 的计划/债务/报告，再对当前代码核验：区分旧阶段快照与当前状态、源码契约与行为测试、伪完成风险。
- 结果：多数 R17/R18 核心实现已延续，无需重写；真正要做的是修正不正确“修复结论”、补门禁、补齐用户新要求、清可确认的过时注释/冗余状态/无效说明。审计原文作为过程证据随审阅包提供，其中对它当时看到的 commit 的描述是历史快照，最终状态以本文件和 FINAL 为准。

### 3.5 长会话卡顿

- 沿真实调用路径找出：V3 消息快照 `applySnapshot` 的 footer/seed O(N²)，以及每 body pass 多次全扫 `messages×blocks` 的悬浮工具预览。
- 用结构 revision/缓存与一次字典构建消除重复扫描；同时考虑 in-place `isCompactedHistory`、toolStatus nil↔non-nil、blocks 写入、messages 数组身份等失效点，不牺牲正确性。
- 量化先在可执行 Python 计数模型复算，再由 Swift 独立 harness 编译执行。发现 footer no-trailing 模型口径不公平时主动修正报告，不保留对自己有利的错误数字。

### 3.6 自检与 CI 失败闭环

- 真实 CI 首轮/new gate 的失败都保留在日志证据中并修复，不把旧失败 run 说成通过：①源码契约因结构改名失配；②Body 元数据门禁两次失败；③模拟器首次编译发现 `Section(header:footer:)` 不合法；④官方兼容 harness 发现 capabilities 对象被硬编码 `[ ]` 定界符漏读、per-model caps 未赋值；⑤旧 WebSearchR16/性能/定义契约锚点过时。修完后最终 run `51915198827` 成功、模拟器 run `51915249406` 成功。
- 最终日志：99 standalone PASS；Release `ARCHIVE SUCCEEDED` 0 error/1417 warning；独立本机 TIPA 审计 exit0；最终 dSYM gate PASS。

## 4. 完成情况总表

### 4.1 R17–R18.2（当前树核对）

|阶段/项|状态|完成内容 / 未完成原因|
|---|---|---|
|R17 B0 交付基线|✅|只读构建、TIPA审计、固定版本/输入；R19.7 再次真实构建+独立审计。|
|R17 D1 消息落库/重试|✅ 代码+最终模拟器回归；⚠️额外故障注入未补|事务写入、副作用提交后、逐条失败队列重试在树中；最终套件含 `R17MessageWriteReliabilityTests`。多失败/切会话/SQLite不可写专项没有全补，不能声称穷尽。|
|R17 D2/D3 权限/迁移/恢复保护|⚠️ 部分|许可、运行中保护、恢复结果、迁移状态有实现；文件系统/SQLite 跨进程原子性受平台限制，未新增跨进程故障证明。|
|R17 D4 消息保真/版本往返|✅|版本化 `updatedAtMicros`、导出/恢复门禁；最终备份往返/权限/JSONL 套件通过。|
|R17 D5 有界 JSONL 所有类别|✅代码；⚠️设备大包压力未测|通用流式批量 reader 已用；大包峰值、坏行、取消后的磁盘状态缺真机压力数据。|
|R17.1→R18 反馈并入|✅ 已并入；待真机|随 R18 交付，设备回归仍未逐项复验。|
|R18 P1 同步刷新去双读|✅·待真机|指纹门控、正文无关指纹、最多一次 load；不同机型/大 DB 的真机时延仍未知。|
|R18 P2 首屏/模型历史|✅ 已从旧降级升级；⚠️真机未测|有界首屏、延迟完整 raw、远端分页、竞态修复；完整 raw 模型请求前必须加载；首屏耗时/内存 A/B 未测。|
|R18 P3 富文本预热预算|✅·待真机|visible→adjacent→idle、分片预算、告警取消；真实滚动/首公式未 A/B。|
|R18 P4 流式展示|✅|单飞解析、最新快照、思考合批、迟到丢弃、final 一致性；行为 harness。|
|R18 P5 会话缓存成本回收|✅·待真机|预算滞留/成本清扫，保护运行中/草稿；真机内存/发热未测。|
|R18 P6 缩略图/共享媒体|✅ 主体；⚠️边界|请求合并、失效、共享解码、多处接入；不同缓存/ShareExt 等价实现仍并存；远程视频 range-first 失败回退整段，真服务器未测。|
|R18 E1 启动/首帧|⚠️ 部分|启动预算/gate/延后预热已做；KaTeX warm-up 是安全 no-op，不是完整预热；Marketplace/stubs 等所有启动工作未全预算；无设备指标。|
|R18 E2 诊断/后台监视|⚠️ 部分|幂等监视/基线重置/诊断增强；完整后台状态机与全部监控覆盖未证明。|
|R18 E3 租约/调度|⚠️ 部分但大幅接线|network/file/terminal/priority/off-pool/CloudKit App 发起操作；cgo 不可中断、CKSyncEngine 系统调度不可控、底层永不回调可能占租约；非全进程所有 I/O。|
|R18 E4 终端/多任务/背压|⚠️ 部分|有界TTY环、任务面板/停止、主线程 drain；真机高吞吐、PID竞态、timeout/abandon全清未验。|
|R18 N1 WebSearch 去重预算|✅|单调用去重/预算/取消/retry规则接线并有 harness；真实各付费 provider 未逐一网络验证。|
|R18 N2 上下文/用量/费用|⚠️ 部分|有限离线价表、schema2账本、Widget/Soul、R19.6逐请求模型归因；旧聚合行混模型不可追溯拆，非DeepSeek/搜索费率不全，未知必须显示未知。|
|R18 N3 模型刷新|⚠️ 有代码，时序未全验证|持久 attempt/success、failureCount、指数退避、config/auth revision；真实网络时序/离线/删除/旧 flight 未穷尽。|
|R18 C1 日志脱敏/URL路由/清理|✅ 主体|@autoclosure低噪声、摘要折叠、源端脱敏、URL路由器、重复状态清理；保守保留无替代证据代码，非全仓死代码净空。|
|R18.1 Skills文件、KaTeX回归及追加|✅ 并入；部分边界延续|UIKit文件编辑器、KaTeX no-op、D1/P2/E1–E4/N2/N3 增强；设备行为与未清边界同各自条目。|
|R18.2 MinisDev导入/受管/能力发现|✅源码+自动门禁；待真机|legacy/V3/错误包与刷新时序仍需真机。|

### 4.2 R19–R19.7

|阶段/项|状态|完成内容 / 未完成原因|
|---|---|---|
|R19 Skills文件卡死、上下文百分比|✅ 代码+历史自动测试；待真机|当时 CI/51项通过；未取得真机通过记录。|
|R19.2 N2/E3/E1/C1/C2 债务收尾|✅ 主体；平台边界延续|历史80项通过；保守保留无证据死代码候选；平台/硬件边界见 E1/E3/N2。|
|R19.3 定义页卡死/Soul对齐/Env文件导入粘贴/深色按压|✅ 代码；该阶段未跑完整 XCTest；待真机|已交付并保留；真实观感/页面行为未验。|
|R19.4 定义页偶发卡顿/Env导出/按压再对齐/MinisDev重扫/QuickLook|✅ 代码；待真机|后续在树中；该阶段无 XCTest；真实边界未验。|
|R19.4 P2/P6/E3/FileGuard/N2/Widget/Soul追加|⚠️ 部分|首屏/缩略图生产接线/原地写与回收站/账本增强已做；其余边界并入后续。|
|R19.5 新反馈：白卡/子页按压/Background、定义/Responses/Env导出卡死、Soul、Rootfs|✅ 代码；待真机|当阶段未跑 XCTest；R19.6/R19.7 又修导航、按压、定义页。|
|R19.5 全量剩余计划|⚠️ 部分|任务/Bot/FileGuard/E4/TTY等推进；FileGuard真机、TTY压力、全CloudKit租约、旧混合账本、媒体远程等未全清零。|
|R19.6 新视频：按压持续/定义入口 push|✅ 代码；最终真机未证|最终包未被 `.ips` 执行；R19.7继续根修。|
|R19.6 设置闪退|❌ 作为R19.6交付未通过；R19.7重做|两次 `.ips` 都是旧候选；R19.6最终仍有巨型泛型，不能算真机已修。|
|R19.6 Bot引擎/FileGuard/E4/E3/P2/P6/N2/VAD|⚠️自动门禁+真实构建；多项真机边界|95日志/83tests1skip审计；真实VAD包装器skip，FileGuard/TTY/CloudKit/媒体/Widget/Soul无真机证据。|
|R19.7 设置根修与自动门禁|✅ 自动验证；**真机待验**|最终 CI真实dSYM：body950→675B、destination930→126B；gate PASS；hosting smoke SUCCESS。最终判据仍是机主设置实测。|
|R19.7 Bot UI/网页搜索/官方JS兼容/长会话性能|✅ 代码+自动测试；⚠️有边界；待真机|99日志PASS；R197BotOfficialCompat真实JSC 52checks；性能25checks；详见§6。|
|Android/跨端、GitHub Release、R20|❌ 未做|未获本轮授权/未到条件，不自动进入。|

## 5. 明确未完成和原因（审阅者请勿把这些当完成）

### 5.1 未实现的功能（不是只缺真机）
- **网页搜索 10 类后端未实现**：ChatGPT/Codex account search、GitHub Copilot、Kimi Code、GLM Coding Plan、Zhipu/Z.ai、Volcengine Ark、DeepSeek Search API、Qwen/Bailian、Moonshot、WorkBuddy。本轮只给已有真实后端做 UI 与路由，不为凑清单造假选项；缺可核验请求契约/账号联调。
- **官方 Provider 高级能力**：`host.browser/static browser` 未实现（`host.supports('browser')===false`）；`ctx.signal` 是占位对象，实际取消靠 worker deadline；`ctx.thinking/sessionId` 在 HTTP 请求层拿不到，不注入；`auth.expiresAt` 只透传不自动调度刷新；`host.store` 是 UserDefaults 命名空间且逐条64KB截断，无全局64KB配额；自定义 send 仅支持 `openai-chat` 文本/usage/finish，tool_calls 明确报错，其他格式明确报错；自定义 send 先收集全部 chunk 再回放，不是逐 token 实时；多 send 定义只首个作答（官方多定义语义未证实）。
- **全仓零死代码**：没有宣称全仓彻底清除；只清可确认的冗余/过时声明，保守保留无替代证据的历史兼容代码与测试资产，避免未验证删除引入回归。

### 5.2 已实现但未达到理想化边界/未验证
- **真机全部未验收**：R19.7 无任何真实设备通过记录；尤其 iOS16.0.2 设置打开。
- **FileGuard**：text预检无法穷尽任意 shell 特性；内核兜底依赖 fakefs hook/硬链接失效机制；真实 kernel syscall/mmap/mprotect/硬链接并发/大文件 trash 未真机压力；非 assistant 内部写不属于该防护范围。
- **E4 TTY**：guest阻塞生产者有界，但主线程/非阻塞 drop-oldest 是设计选择，非严格无损；真机 `yes/cat` 长压测未做。
- **E3/CloudKit**：系统内部继续调度不可取消/计量；cgo阻塞不可中断；非全进程所有 I/O 有租约。
- **P2/N2/P6 等上限**：完整 raw 必须后台加载；旧聚合历史无法拆；远程视频服务器不支持时回退整段；ShareExt/不同缓存是等价实现不是同一对象。
- **R17 D1/D2/D3/D4/D5 额外故障与压力**：既有测试在，但跨进程/跨文件系统原子性、不可写 SQLite、多失败切会话、超大包/取消/坏行全矩阵没有全部新增证明。
- **R18 E1/E2/N3 等**：KaTeX 是安全降级；没有完整设备指标/真实 provider 时序矩阵。
- **性能**：本轮消除的是已定位算法重复扫描；不保证没有其他 UI/渲染/网络/数据库卡顿来源，真机帧率/CPU/内存/发热仍未知。

### 5.3 为什么不能说“全都做完”
这些不是一句“已清零”能覆盖：有些是硬件/系统/平台不可控（CloudKit 内部调度、跨进程文件系统原子性、真机触感与性能）；有些是第三方真实契约和账号缺失（网页搜索后端）；有些是明确缩小范围的兼容子集（官方 JS 高级能力）；有些平台未做（Android/Release/R20）。本轮选择把它们明确写出、给证据边界，而不是包装成完成。

## 6. 本轮用户中途追加的修改与优化（时间线）

|用户新增要求|类型|完成状态|落地位置 / 证据|
|---|---|---|---|
|“设置点击闪退，我进不去，你必须修” + 新 `.ips`|修复|✅根修+门禁；真机待验|UUID匹配旧包，修巨型泛型；SettingsSheet/Compat14UI/R197 gate/hosting smoke；见 ROOT_CAUSE。|
|“分析这个 Bot 视频，AI 服务商定义文件点进去是这样的，Pro 照着它来”|UI/交互对齐|✅页面重排/三语；待真机|ProviderDefinitionViews、ProviderInstancesView、Localizable.xcstrings；帧证据在审阅资料/`.tmp/r197/video-analysis.md`。|
|“上面 RESPONSES 点进去的定义文件和网页搜索也照着 Bot”|确认+对齐|✅Responses实例覆盖；⚠️独立RESPONSES菜单未能证实|视频/二进制只证Responses API与OpenAIResponsesSearch；不虚构入口；详情定义Picker/网页搜索对openAIResponses同样生效。|
|“网页搜索之前移植有差别，照 Bot 做”|功能/后端对齐|⚠️部分|真实已有后端&gating完成；10类未实现后端留清单，不造菜单。|
|“之前移植 Bot 功能与他有差别”|官方JS兼容|⚠️核心子集完成，有边界|官方recipe为据的类/registerProvider/models/send/host.*/实例方法/rules/capabilities；生产接模型刷新、OpenAI发送、工具schema；52 JSC checks。高级边界见§5.1。|
|“检查 R17–R19 规划与我要的修改全部做完”|审计/收尾|✅审计完毕+可做改动落地；❌理想边界非全清|两份只读审计，逐项当前核验；保持诚实边界。|
|“不要再留欠账、自检、不要冗余无效代码”|质量|✅一轮清理+多层自检；不能保证零bug|修复旧结论/注释/Inline日志状态/重复箭头/计数口径；真实CI失败逐项修正。|
|“会话上下文多、做项目时卡顿，尤其会话界面，纳入优化”|性能|✅算法优化+自动测试；真机待验|ToolPreviewStructure/Memo、V3快照footer/seed、多文件；量化与边界见PERF报告。|

## 7. 源码地图（审阅优先看）

|主题|关键生产文件|关键测试/门禁|
|---|---|---|
|设置根修|`src/ios/Views/Settings/SettingsSheet.swift`, `src/ios/Shared/Compat14/Compat14UI.swift`|`MinisTests/Standalone/SkillSettingsNavigationInvariantTests.swift`, `R193PressFeedbackTests.swift`, `MinisTests/R197SettingsSheetHostingTests.swift`, `scripts/r197_settings_metadata_gate.py`|
|定义文件页/详情|`Views/Providers/ProviderDefinitionViews.swift`, `ProviderInstancesView.swift`, `ProviderInstanceDetailView.swift`, `Localizable.xcstrings`|`R193ProviderDefinitionHangTests`, `R197ProviderDefinitionAlignmentTests`, `R197ProviderWebSearchTests`|
|网页搜索|`Agent/WebSearch/WebSearchPolicy.swift`, `WebSearchService.swift`, `Views/Providers/ProviderInstanceDetailView.swift`|`WebSearchHardeningTests`, `WebSearchR16HardeningTests`, `R197ProviderWebSearchTests`|
|官方Bot JS|`Providers/ProviderDefinitionRuntime.swift`（预置 JS preamble、原生桥、静态/动态元数据、规则、能力、send）|`R195ProviderDefinitionRuntimeTests`, `R197BotOfficialCompatTests`（真实 JavaScriptCore）|
|官方API生产接线|`Providers/ProviderConfigStore.swift`（动态models刷新/缓存注入）、`Providers/OpenAI/OpenAIProvider.swift`（非流/流send拦截）、`Agent/Chat/AIChatViewModel+ToolDefinitions.swift`（工具能力降级）|R197Bot/wiring契约、Release真实编译|
|聊天性能|`Agent/Chat/ChatModels.swift`, `AIChatViewModel.swift`, `Agent/MessageList/.../Coordinator/MessageListV3Coordinator+Snapshot.swift`, `Views/Chat/AIChatView/AIChatView.swift`, `AIChatView+MessagesArea.swift`|`R197ChatPerformanceTests`, `tools/r197_chat_perf_bench.py`|
|历史证据|`docs/r19.7/*`, `docs/r19.6/*`, `docs/r17~r19.x/*`|两份审计原文作为审阅资料附件（只读分析，不是产品依赖）|

## 8. 建议审阅步骤 / 复现命令

1. 校验最终 TIPA：`Get-FileHash -Algorithm SHA256 deliverables\R19.7\MinisPro-R19.7-1.10.5-19-TrollStore.tipa`，应为 §0 哈希；查看 `independent-audit.json` 的 version/build/UUID 对应。
2. 解压完整源码 zip，`git` 信息可能随归档保留；直接按上表查代码。真实编译源码对应 remote `1b7d10ed…`/本地 `ab332dd`，文档后续提交不改二进制。
3. 检查最终门禁：`python worktrees\r19.6\scripts\r197_settings_metadata_gate.py <解压出的 Minis.app.dSYM/.../Minis>`；或看 `r197-settings-metadata-gate.json`（body 675 B/destination126 B/limit800）。
4. 看 `final-standalone-test-logs/SUMMARY.txt` 与 `R197BotOfficialCompatTests.log`、`R197ChatPerformanceTests.log`、R197 Provider 两日志；以日志实际 PASS 为准。
5. 复算性能计数（Python，仅模型非真机）：`python worktrees\r19.6\tools\r197_chat_perf_bench.py`；预期预览 46,800,000→2,340、seed1,000,000→2,000、footer带40尾部40,180→41。
6. 对照 `R19_7_真机测试步骤.md` 列出仍需机主执行的项；审阅意见请区分“代码缺陷/证据不足/真机未验/明确未实现”，不要把设计边界误判为已清零，也不要把源码契约误判成设备通过。

## 9. 建议审阅者重点提问

- `Compat14PathStack`/sections AnyView 是否还有巨型元数据死角？门禁只检查直接 body/destination 符号长度是否足够作为防回归代理（已用真实三个失败版本标定，但不是形式化证明）？hosting smoke 是否可能漏测 sheet 转场层问题？
- 官方 JS 兼容层：自定义 `Provider.send` 只挂 OpenAIProvider 主路径且仅openai-chat是否满足声明的范围？动态 models 的缓存/刷新/失败保留是否会在禁用/解绑时保留旧模型？能力降级是否真正覆盖实际请求所用模型/工具？
- 网页搜索：OpenRouter/xAI 新显式 alias 的 host/auth/正文是否影响旧 `openaiChat` 自动路径？未实现列表是否与UI一致？
- 性能缓存失效是否漏了 in-place mutation 入口导致工具条成员陈旧？测试模型是否真对应生产循环？
- 最终文档是否还有把历史计划当现状、把CI当设备通过、或把未实现说成已完成之处？

---

**提交者自我评价**：这是一份可构建、可安装、经真实CI/独立审计/多层自动门禁的候选；有明确的根因证据、生产接线和诚实边界。它不是“R17–R19 所有理想目标已经真机验收清零”的完工证明，剩余事项及原因已在本文件和审阅资料中明确列出，供下一位AI独立判断与提出整改。
