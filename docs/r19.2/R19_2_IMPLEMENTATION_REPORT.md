# Minis Pro R19.2 实现记录（1.10.0 build 14）

> 范围：在 R19 `d45c29d` 之上完成 R19.2，不进入 R20。本文记录**实际写入源码的
> 实现**与**仍然存在的边界**；真实编译、XCTest、打包和审计结果见
> `R19_2_FINAL_BUILD_REPORT.md`。真机验收步骤见 `R19_2_真机测试步骤.md`。

## 1. 用户真机反馈修复

### 1.1 Skills 文件页（SKILL.md）闪退

- 重写 `Views/Skills/SkillFileEditorView.swift`：
  - 预览是独立 UIKit `SkillFilePreviewViewController`（`UINavigationController`
    `.fullScreen` 呈现），不再把可编辑 `UITextView` 放进 SwiftUI 导航目标。
  - 只读分页：`UILabel` + `UIScrollView`，每页 `pageCharBudget = 2000`；
    首次布局不计算文本，`viewDidAppear` 后才渲染当前页，避免无界 TextKit 测量。
  - Edit 只在 UTF-16 长度不超过 `100_000` 时 push 受控
    `SkillFileEditorViewController`；右下 Save、脏状态、错误 alert、未保存返回确认。
  - 面包屑 `skills.file.load.start/end/didAppear/page/layout/memory/edit.open/edit.first/discard/saved/save.failed/disappear`。
- `SkillsManagementView.swift` 改为 Button 呈现，避免 NavigationLink 目标内嵌 UIKit。
- 新增 `MinisTests/Standalone/R192SkillFilePagingTests.swift`；更新
  `R15SkillsFreezeTests`、`R16SkillsStabilityTests`、`SkillSettingsNavigationInvariantTests`。
- **待真机**：需要机主复测大文件打开、分页、编辑/保存/返回确认和内存曲线。

### 1.2 上下文用量提示一致性

- 旧 `ContextUsageHintTests` 的遗留源码断言已按 R19/R19.2 实际实现更新（单次
  debounced `showTransientHint` 路径、`.compatOverlay`、低功耗/Reduce Motion
  呼吸门控、workspace root 安全取值）；测试不再引用已移除的旧变量。
- 本轮只修正测试与文档，不改变 R19 的实时百分比行为。

### 1.3 用户 16:24 新闪退（R19 1.9.0 build 13，iPhone15,3 / iOS 16.0.2）

- 用户提供的 `Minis-2026-12-24-162450.ips`、`crash-20261224-162451.log` 与诊断 ZIP
  显示 16:20:36、16:24:43、16:24:51 多次崩溃均为 **系统 ShareSheet 的 AirDrop
  活动图标**：faulting queue `com.apple.SharingUI.SFUIImageProvider.fetchQueue`，
  `UIAirDropActivity _activityImage` → `SharingUI` → `MobileIcons` →
  `CIContext`/CoreImage 创建 GLContext 时 `EXC_BAD_ACCESS at 0`；主线程停在
  `_UIActivityContentCollectionView layoutSubviews`。崩溃日志同时记录设备注入了
  第三方 tweak dylibs（0HBIDHook/0hello120hz/ActionBarReborn/FiveGAStatusBar/
  FloatingViewKeyboard/NoAds），系统分享面板本身也可能受影响。
- App 日志在 16:24:38 的 `[FGTouch]` 记录 `firstResponder=QLRemotePreviewCollection,
  presented=PresentationHostingController<AnyView>`：当时正在显示 **SwiftUI
  `.quickLookPreview`** 的 Quick Look 文档预览。R19 已有的 `MinisSharePolicy`
  会让 App 自己创建的 `UIActivityViewController` 在 iOS <16.4 排除 AirDrop，
  但 Quick Look 系统工具栏自带的 Share 按钮绕过该策略，仍把 AirDrop 放进系统
  ShareSheet，从而触发图标渲染崩溃（随后连续重启/再分享形成 crash loop）。
- R19.2 修复（`Views/Chat/MinisShareSheet.swift`、`AIChatView.swift`）：
  - 新增 `MinisDocumentPreviewPresenter`：iOS **16.4+** 保留原生
    `.quickLookPreview`；iOS **<16.4** 改为 `fullScreenCover` 自托管
    `SafeDocumentPreviewController`。
  - 自托管容器把 `QLPreviewController` 作为 child（不装系统工具栏），顶部用
    自有 `UINavigationBar` 提供 Done 与 Share；Share 始终通过
    `MinisSharePolicy.controller(items:)`，在受影响系统排除 AirDrop。
  - 新增 standalone `R192QuickLookShareCrashTests` 锁住上述源码契约。
- **待真机确认**：机主需在 iOS 16.0.2 上重开聊天里的 office 文档预览、点我们新的
  Share 按钮，确认不再闪退；此修复只作用于 Minis 内的 Quick Look 预览，无法改变
  系统其它 App 的分享面板或设备注入的 tweak。

## 2. 并入的 Minis Bot 功能（7 项）

### 2.1 全局 Token 用量与价格（只改设置全局页）

- `Views/Chat/UsageStatsView.swift` 重做：今天/7 天/30 天/全部；总 Token、
  不含缓存读取、自然日日均、活跃天数；四桶堆叠条；命中率；纯 SwiftUI 柱图；
  按服务商/模型分组（精确 ID 开关）；Top 8 + Other；空态。
- `Agent/Chat/ChatStore+UsageStats.swift`：保留 `UsageRecord/fetchUsageStats()/fetchMostUsedModelId`，
  新增 `fetchUsageRows(since:)`、`usageReport(_:)` 和 Foundation-only
  `UsageReport/UsageAggregator/UsageQuery`。Pro 全局页 `countsLegacyTurnFinalRows=false`
  （每轮 iteration 独立 raw row）。
- `Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift`：保留 R19 会话内成本/上下文/
  速度/Agent Loop/压缩详情；全部文案走 `LKey`/`AppLocalized`，价格走统一
  `PriceCatalogStore`。**不把全局页统计规则套到单会话详情。**
- `Agent/Chat/PriceCatalogStore.swift`：优先级 自定义 > 实时（models.dev）> 内置 seed；
  自定义 provider/model/币种/四项单价，通配 `*`、校验；`Application Support/PriceCatalog/live-prices.json`
  保存 last-good，24h TTL，失败 15 分钟重试；`didBecomeActive`、配置变化、视图与手动刷新；
  models.dev cost `input/output/cache_read/cache_write`；未知价显示 `—`，不猜价。
- `Views/Chat/AIChatView/Sheets/PriceSettingsSheet.swift`：公开目录状态/刷新/自定义价
  表单/列表/删除。入口在会话 Token 用量页。
- **边界**：价格是展示估算，不参与计费；models.dev 不可达时回退 last-good/seed；
  不保证所有服务商都有公开价。

### 2.2 AI 服务商定义文件（JS）

- 新增 `Providers/ProviderDefinitionRuntime.swift`：
  - JavaScriptCore 串行队列；`Application Support/ProviderDefinitions` 保存定义副本与
    `state.json`；sha256 前 20 位为 id；总开关
    `modelProviderDefinitions.enabled` 默认开启。
  - 宿主契约 `onRequest({url,method,headers,body,providerId})` 返回部分对象可改
    url/method/headers/body；`console.log/warn/error` 与 trace 日志（120 条上限）；
    日志对原始 credential 值脱敏；错误 abort 请求而非静默绕过。
  - 文件名校验 basename，拒绝路径穿越；`entries` 按最新在前返回。
- 新增 `Views/Providers/ProviderDefinitionViews.swift`：总开关、安全提示、文件导入、
  HTTPS URL（1 MB 上限）、剪贴板、模板、已安装列表/删除/启用、关联 provider、
  日志列表/清除；入口在服务商实例列表底部和实例详情。
- 接入 `OpenAIProvider`（Chat Completions/Responses）、`GeminiProvider`、
  `LLMProviderFactory`、Anthropic OAuth/EagerStreaming URLProtocol（按实例 id 关联）。
- **明确边界（未完成到理想化 Bot 兼容）**：
  - 只支持 `onRequest` 请求改写；没有宿主 `fetch`、`onResponse`、流式响应改写。
  - 无 JS 执行硬超时/资源隔离；死循环可能卡住串行队列（建议只导入可信定义）。
  - 安装时用 `evaluateScript` 做语法验证会执行顶层代码。
  - 一个 provider 当前只选第一个 enabled 且关联的定义；日志脱敏只覆盖原始 credential
    字符串，不能覆盖脚本自行编码后的密钥。
  - 不能把 Minis Bot 的全部 ProviderDefinition 原样兼容；这是自研的受限运行时。

### 2.3 Soul「你」、分享面板联系人与聊天导出

- `Agent/Session/SoulStore.swift`：`SoulUserProfile(shareSheetContact,userName,userCall,userIcon)`；
  App Group 键 `soul.shareSheetContact`（默认 true）/`soul.userName/userCall/userIcon`；
  `updateUserProfile` 通知并触发 donate。
- `Views/Settings/SoulSettingsView.swift`：新增「你」区块、分享联系人 toggle/说明、
  头像选择（emoji/照片，96px 中心裁剪 PNG、圆形预览）、显示名/称呼输入；
  称呼过滤控制字符并截 40 字。
- `AIChatViewModel+SystemPrompt.swift`：`userCallPromptFragment()`（空则 userName）
  注入 system prompt；头像和显示名不发给模型。
- 新增 `Agent/Session/ShareContactDonationCenter.swift`：`INPerson` +
  `INSendMessageIntent` + `INInteraction.donate()`；App active 与 profile 更新触发；
  signature 防止每次 active 重复 donate；关闭时删除 donation。主 App 与
  ShareExtension Info.plist 补 Intents 声明。
- 聊天右上导出：`AIChatView+TrailingMenu.swift`、`Toolbar/ChatToolbarHost.swift`
  增加 Export JSON/Plain text 菜单（空消息禁用），经 Notification 复用
  `ContentView+Export.swift` 的 `exportSessions(ids:format:)` 流式 zip/预览；与
  用户提供的 Minis Bot 导出样例同血统，默认建议 JSON。
- **边界**：分享联系人实际系统缓存/头像展示需真机验证；关闭时
  `INInteraction.deleteAll` 会清除 App 的全部 donated interactions（当前本项目只此
  一处 donation）。导出无导入解码器。

### 2.4 文件删除保护

- 原生 iSH syscall 拦截：`deps/ish/fs/fake.h/.c` 新增
  `FAKEFS_GUARD_UNLINK/RMDIR/REPLACE`、`fakefs_set_file_guard_hook()`；
  `unlink/rmdir/rename` 的 src hook 前拦截，rename 仅目标已存在且非自身时拦截，
  返回 `EPERM`。覆盖 rm/rmdir/mv-onto/Python/git 等原生 syscall 路径。
- `Agent/FileGuard/`：`FileGuardCore.swift`（纯规则、路径规范化/包含判断/分类/
  排除/审计 tally/设置、device/builtin shell 文本预检）、`FileDeletionGuard.swift`
  （运行时配置、阻塞等待、命令去重、fsContext→session/command、审计）、
  `FileGuardPromptPresenter.swift`（主线程 UIAlertController：Don't Allow/Allow Once/
  Always Allow This Command）、`FileGuardSettingsView.swift`、`FileGuardHook.swift`、
  `FileGuardBridge.h/.m`。
- 默认保护 `shared/memory/skills/mcpServers`；workspace 默认 OFF；外部挂载
  `files.protect.mount.<name>` 默认 ON；设置页入口在 设置 > 存储。
- 安装点：聊天 boot、iSH AOJIT/设置 boot、`ISHExecutionCoordinator` 的 fsContext
  commandJobId、`AIChatViewModel+ISHCommand.swift` runRaw 结束追加拒绝说明；
  device/builtin/hybrid 文本预检。
- **边界**：device/builtin 文本预检可被变量/glob/间接脚本绕过（iSH 内 syscall 级拦截
  仍生效）；不拦原地写入 `>`/truncate/cp over/dd/file_write/file_edit；**没有回收站**
  （Bot 的 files.trash.* 未实现）。

### 2.5 主屏对话小组件与隐藏正文

- 新增 `Shared/WidgetSnapshot.swift`（app + widget target）：App Group
  `group.com.openminis.app`、`widgetHideContent` 默认 true、snapshot 文件名/kind、
  `redacted()` 第二道隐私边界。
- 新增 `Agent/WidgetSnapshotWriter.swift` 与 `AgentWidget/ChatsWidget.swift`：
  WidgetKit small/medium，标题 + 可选 preview；`AgentWidgetBundle` 注册
  `ChatsWidget()`；session Link `minis://sessions/<id>`（percent-encoded）。
- `WidgetSnapshotCoordinator` 在 `MinisApp.onAppear` 启动；监听
  `.sessionDidUpdate/.sessionDidCreate/.sessionDidLoopEnd`、ProtectedDataGate、
  15s 流式限频、代际防旧写、SQL 可用性 guard、原子写、
  completeFileProtectionUntilFirstUserAuthentication；隐藏时 scrub 旧 snapshot 且不编码
  preview，随后 reload timelines。
- `EnhancedBackgroundSettingsView`：`Hide Chat Content in Widgets` 开关默认 ON +
  footer 说明，onChange 调 `privacyDidChange`。
- **边界**：主屏 Widget 的 running/unfinished/unread 状态基于现有活动跟踪器，
  部分状态简化；无真机 WidgetKit 验证；snapshot 写入可能有 actor/主线程开销。

### 2.6 点击反馈

- 新增 `Views/Shared/PressHighlightButtonStyle.swift`：overlay
  `Color.primary.opacity(isPressed ? 0.20 : 0)`（dark 0.15），瞬入、easeOut 0.12s 消退，
  Reduce Motion 适配，clipped shape，不拦截 hit test；不缩放、不改布局。
- 用于设置导航行（`SettingsNavigationRowButtonStyle` 0.07→0.20）、侧栏会话行
  （约 0.20/0.15 overlay）、思考强度/模型胶囊（Capsule）、slash 菜单（Circle）；
  Mic 已有 scaleEffect 保留；Menu/附件/发送不套。
- `ComposerThinkingControlTests` 更新到新按压样式/高度断言。
- **边界**：只按用户提供的 Minis Bot 视频对齐设置列表整行深灰按压；其他控件不冒称
  1:1 对标。

### 2.7 「最大」思考强度胶囊

- `ThinkingStrengthButton.swift`：高度 28→34（与周围气泡上下高度一致）；
  spacing 3→2、horizontal padding 6→4、icon 12、text 11pt、maxWidth 72 保留；
  文案/图标不变；`PressHighlightButtonStyle(Capsule())`。
- `AIChatView+ComposerControls.swift` 的 `modelCapsuleButton` 同高度/按压风格。

## 3. R17–R19 计划性代码/测试欠账

| 项 | R19.2 落盘 | 仍存边界 |
|---|---|---|
| D1 parts 更新失败保留/重试 | `ChatStore+Messages` `MessagePartsUpdateError` + `updateMessagePartsReportingFailure -> Result`；旧 Bool 薄封装；`AIChatViewModel` pending 按 messageId 合并/cap 24/单飞；Persistence 复核 session+generation；banner 本地 Retry Save；不重发模型。`Result.isSuccess` 提供在 app target。 | 无 |
| P2 历史真分页 | DB keyset `(sort_order,created_at,id)` 读取 `loadDisplayTailPage/loadDisplayPageBefore`；V3 Coordinator 首屏 `boundedFirstScreenStart`、上滚 `requestOlderDisplayPageFromDB` 单飞+generation/session 守卫+viewport anchor；`buildDisplayMessages` 同一合并；`vm.messages`/模型历史/搜索/导出仍全量。 | `loadSession` 仍 `loadMessages` 全量（模型历史必须全量）；首屏**解码**峰值尚未完全下降；stream/compact 重载清页重读；XCTest 需 Debug seam。 |
| E1 启动任务预算 | `LaunchTaskBudget` actor：foreground>background>prefetch、总并发默认2/prefetch1、前台让后台/prefetch让出、thermal serious/critical 仅暂停新 prefetch、取消无泄漏；模型自动发现/voice 后台刷新 `.background`、语音目录 `.prefetch`、聊天 `begin/endForegroundWork`；`injectedThermalLevel` 测试钩子不被 ProcessInfo 轮询覆盖。 | Marketplace 是按需加载未改启动预取；恢复/迁移/核心聊天不套预算。 |
| E3 资源租约 | `HeavyResourceScheduler` background 配额/aging/取消幂等；模型列表 API、models.dev 刷新、quota transport、WebSearch HTTP、Backup export/import 串行体包 `.network/.fileDecode`。 | 非全部媒体解码/配额刷新/备份上传下载网络层覆盖；不冒称全量。 |
| N2 子代理用量持久账本 | `UsageLedgerStore`（@MainActor）JSON 账本 cap 2000；runSessionId upsert；终态幂等、晚到 running 不降级且桶只增、首终态/结束时间保留；observer 终态即写 + sessionDidUpdate 300ms 防抖；`MinisApp` 安装 observers；`sessionTokenStats` 驻留 child 与账本互斥防重复。 | 从未有快照的 run 无账本行；不随父 session 删除；一个 run 跨模型只记一个 model id。 |
| E4 终端输出缓冲 | `HeavyResourceScheduler.swift` `TerminalOutputStagingBuffer`：内存 cap 256KiB，超出同步分片写 temporary spool；drain 16KiB 优先 memory；保原始字节/ANSI/emoji；spill I/O 失败 fallback 内存不丢字节；`ISHTerminalView` 接入。 | **不是严格生产者背压**；主线程同步 I/O 风险；极端磁盘可增长。 |
| E2 检查点/恢复/低耗 | `TaskCheckpointStore` cap 32 按 timestamp 淘汰（tie-break）；`AIChatViewModel.resume()` 消费 resumeDecision（终态阻断/后台留挂/非幂等显式 Continue/幂等前台可继续）；呼吸动画按 LowPowerTierPolicy+reduceMotion；移除 battery<10% 死分支；scenePhase active reassess lease；通知按完整 job slot 取消（pending+delivered）。 | 无新交互恢复 UI；不读具体电池百分比（以 LPM/thermal 为准）。 |
| C1/C2 清理 | 仅删除 `Compat14UI.swift` 中纯 iOS14/15 的 bordered button 分支/只被其用的 body；其余 Compat/VAD stub 保留；`docs/r19.2/R19_2_DEBT_CLOSEOUT.md` 记录未删候选。 | 未全量删除 Compat；VAD 仍关闭；`setCachedHeight` 等保留待证据。 |

## 4. 本地化

- `Localizable.xcstrings` 新增 73 个 usage/price 键（en + zh-Hans，经
  `.tmp/r192-tools/apply_l10n.py` 幂等追加），并补齐 provider 定义/文件保护/Widget/
  Soul/导出等新增中文源串的英文与繁体；`Plain text`、`File Deletion Protection` 等已入。
- 全局 Token 用量页、会话 `TokenUsageSheet` 新文案全部 `LKey/AppLocalized`；
  会话页原有英文硬编码按 R19.2 审计替换，不再只翻新增键。
- **边界**：动态拼接字符串（如 provider 状态、部分错误描述）与新增 JS 运行时
  错误文案仍有部分英文源，未做全 catalog 全量审校；需后续真机逐页核对。

## 5. 验证方法（静态/CI）

- Windows 无 Swift/Xcode：只做 tree-sitter 语法、Python 源码契约复算、JSON/plist/
  YAML/shell 校验；**不能替代真实编译**。
- 真实编译/测试证据见最终构建报告；本文不声称已真机通过。
- 新增/更新 standalone 入口：`R19MessagePartsUpdateRetryTests`、
  `R19DisplayPagingWiringTests`、`R192SkillFilePagingTests`、`R192UsageLedgerTests`、
  `R192LaunchBudgetTests`、`R192SchedulerFairnessTests`、`UsageMetricsVectorTests`、
  `PriceCatalogTests`、`ContextUsageHintTests`；另有 FileGuardCore 与
  DisplayHistoryPagePolicy 独立 swiftc 块。
- 新增模拟器 XCTest `MinisTests/R19DisplayHistoryPagingTests`（真实临时 SQLite），
  已加入 r17-unit-tests 的 `-only-testing`。

## 6. 明确没有做的事

- 没有进入 R20，也没有开始 R20 的功能/设计。
- 没有声称“R17–R19 所有理想化边界 100% 清零”：上表列出仍存边界，最终报告再次
  汇总；不得把 CI 通过写成真机通过或全部产品边界消失。
- 旧 standalone `ProviderQuotaTests` 的独立 harness 原本缺
  `NetworkSessionFactory`/旧 UI 断言，本轮未把它放进新 gate 列表，未冒称其通过。
