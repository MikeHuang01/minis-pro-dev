# Minis Pro R19.4（1.10.2 build 16）实现报告

> 范围：处理用户 2026-12-24 晚 R19.3 真机反馈 6 项，并尽量清零 R17–R19 计划/接线欠账。
> 本报告“已修复/已实现”指代码已落盘并通过本地静态检查或 CI（以最终构建报告为准），
> **不等于真机验收通过**。最终构建证据见 `R19_4_FINAL_BUILD_REPORT.md`，真机步骤见
> `R19_4_真机测试步骤.md`，欠账审计见 `R19_4_DEBT_AUDIT.md`。

## 1. 用户 R19.3 真机反馈

### 1.1 AI 服务商定义页依旧卡死 + 偶发卡顿

**证据与更正**

- 日志 `minis-2026-12-24(2).log`：21:48:10.903 `SettingsSheet present took 3164 ms`；
  21:48:13.118 `[ModelRank] release index built: full=4302 tail=2876` 紧邻 504 ms 主线程忙；
  21:48:17.586 首次 `MAIN HANG 2074ms`（即约 21:48:15.512 开始），到 21:48:31.579
  达 `16070ms`，内存约 120→352 MB 后 SIGKILL（`crash-20261224-214809.log`）。
- 重要更正：日志中 `entries=83` 是 **83 条模型 entries**，实际 provider 实例只有
  **7 个**（7 个不同 instanceId 的 `[Provider] appPhase` 行）。此前“83 个实例 × D 个
  定义”的规模论证不成立，已撤回。
- R19.2 的 `refreshId = UUID()` + `.id(refreshId)` 在 D=0 时也会 `onAppear → reload →
  新 identity → onAppear` 无限循环，解释 18:05 旧崩溃（27s，旧栈 CFXNotification 注册）。
  R19.3 去掉后仍挂起；R19.3 的 16s 挂起没有决定性业务栈，诊断包不含
  `ProviderDefinitions/state.json`，**无法唯一证明 D=0 或具体循环点**。

**R19.4 修复/收敛**

1. `Views/Providers/ProviderDefinitionViews.swift` 主页面重写为紧凑 `List`，移除
   `@ObservedObject providers = ProviderConfigStore.shared`（避免 store 发布重算整页与
   eager destination 订阅放大）；定义卡片只显示元数据、启用 Toggle、已关联数量、
   “关联服务商”入口、删除；定义每次显示 10 个、日志每次 20 条，“显示更多”分页。
2. 关联管理拆为同文件私有 `ProviderDefinitionAssociationsView`：独立 pushed 页面，
   只在可见时观察 store；搜索名称/类型/rawValue；每页最多 20 个 Toggle；切换后回调
   刷新主页面计数。保留全部功能：全局开关、文件/URL/剪贴板/模板安装、语法错误提示、
   每定义启用/停用、关联/取消关联、删除、服务商页日志/追踪开关、日志清除。
3. 空态幂等：`reload()` 比较 `snapshot()` 与现有 `@State`，相等则不写（D=0/entries=0
   时 onAppear 不触发任何二次 body）；无 `.id`/identity churn/递归 onChange。
4. `Providers/ProviderDefinitionRuntime.swift`：`NSLock` 只保护内存 `state` 与一次性
   `loadLocked`；`snapshot()/definition(id:)` 提供短锁快照；所有修改在锁内更新内存后
   快照入 `saveQueue.async` 异步入盘（锁不跨编码/写盘/JS）。`prepare` 仅在查定义/读
   标志/追加日志时短锁，脚本读取、JSContext 创建/evaluate/onRequest 全在锁外；并发
   remove 后不活跃则跳过、仍活跃但脚本缺失仍抛 code 2。
5. 诊断面包屑（`ProviderDefinitionDiagnostics`，NSLock + 事件名 1s 节流，不每 body
   打印）：`[ProviderDefinitionDiag] providersList.appear instances=…`、
   `definition.init route constructed`、`definition.appear definitions=… entries=… providers=…`、
   `associations.appear providers=… matched=… definitionLoaded=…`。若 R19.4 仍复现，
   可据“哪条日志缺失”区分：未进 Provider 列表 / 未构造目标 / 卡在首次 body 到 onAppear /
   reload 完成后的 SwiftUI 更新。
6. PROV-SAFETY 已做部分：`install` 语法校验改为在独立 JSContext `new Function(jsStringLiteral(source))`
   纯编译函数体，不执行顶层代码；合法 `function onRequest(...)` 仍通过，语法错仍抛
   code 1。一个 provider 多个 enabled+关联定义按安装顺序链式执行 `onRequest`，前一
   结果作为后一输入，任一抛错中止整链；console 每次最多 64 条×500 字符合计 8000；
   日志/追踪脱敏覆盖更多敏感 header 与 URL query 参数。明确未做：`onResponse`、宿主
   `fetch`、流式响应改写与 **JS 硬超时/可终止 worker**：`onRequest` 中 `while(true)`
   仍会占用该请求线程（锁不跨 JS，故不会串行卡其他请求/主线程，但 CPU/内存不回收）。
   安装侧顶层代码执行风险已消除。

**相关性能修复（偶发卡顿）**

- `Providers/ModelsDevAPI.swift` 用 `NSRecursiveLock` 保护 `cachedRegistry/cacheTimestamp/
  cachedReleaseIndex/cachedStage2Index/cachedAggregateIndex/isRefreshing` 全部静态缓存
  与发布；网络 await/parse/写缓存不在锁内。新增 `prewarmReleaseIndex()`，`MinisApp.swift`
  首次 `onAppear` 后 `Task.detached(.utility)` 延迟 300 ms 低优先级预热，不进入 init/首帧。
- `Providers/ProviderConfigStore.swift` 新增 `visibleEntryCount(for:)`（与 visibleEntries 相同
  `!isHidden` 过滤但不排序）；`Views/Providers/ProviderInstancesView.swift` 的 InstanceRow
  徽标改用它，不再为取数量在行内首次触发全量 release index 构建 + 排序（日志 504ms）。
- 核实：前台 `handleScenePhaseChange` 的 Keychain 读取本来就在 `Task.detached(.utility)`，
  不是 300–400ms 停顿来源；`337/402/341ms` 停顿发生在 `→ Background`/iSH Governor 启动
  附近，属于后台切换路径，本轮未改、需真机继续定位。
- 未宣称已解决 Settings 根页 3–6.6s 首次展示全部成本；定义页主体已从 store 订阅与重
  视图链路解耦，仍需 R19.4 真机日志确认。

### 1.2 环境变量增加导出功能

- Bot 证据：iOS Minis Bot 1.17.26 二进制字符串 `# minis-env-export v1 values=`、
  `base64 (Default)`、`Export Usable Secrets?`、`Copy to Clipboard`、`Save to File`、
  `Format`、`Template`、`The clipboard copy stays on this device and is cleared after 2 minutes.`
  等；`EnvVarExport`/`EnvVarExportSheet`/`EnvVarExportDocument` 类型字段；公开 OpenMinis
  v1.16 `src/shared/envvars/import-spec.md §8` 与 12 条 export-cases 向量交叉确认。
- `Shared/EnvVarStore.swift` 新增 `// BEGIN EnvVarExport…END` 纯 Foundation block：
  `EnvVarExportMode`（base64 默认 / plain / template）、header `# minis-env-export v1 values=<base64|plain|none>`、
  `EnvVarExportEntry`、`header/serialize/isBareSafe/oneLine/usableSecretCount`、
  `defaultFileName = minis.env`、`clipboardClearSeconds = 120`。严格 v1 格式：备注在 KEY
  上一行 `# note`、保持 store 顺序、disabled 变量照常导出且不写开关、空值恒 `KEY=`、
  末尾一个换行；base64/plain 下特殊值（非 bare-safe）以 `base64:` 前缀编码；template 只写
  名称/备注不写值。`EnvVarImportParser` 最小增补：`decodeEnvValue` 支持 `base64:` 解码
  （padding 可省，非法 payload/UTF-8 判 invalidValue 不回退字面量）；`validValue` 对
  `MINIS_SHORTCUT_OPT_*` 允许换行/Unicode，普通 key 仍 printable ASCII+tab。
- `Views/Settings/EnvironmentVariablesView.swift` 顶部原 `+` 和导入 Menu 后新增导出按钮
  `square.and.arrow.up`（`Export Variables`）：快照 `store.entries` 全部条目（含 disabled）
  读值/note 打开 `EnvVarExportSheet`。Sheet：变量计数与空态 `No variables to export.`、
  `Format` 三项、模式说明、`Copy to Clipboard` / `Save to File`、取消；base64/plain 走
  `Export Usable Secrets?` 确认并报可用密钥数（非空值数），template 直接导出；
  剪贴板 `UIPasteboard.setItems(..., expirationDate: +120s)` 且 120s 后仍等于本次文本才
  清空；`Save to File` 用内存 `EnvVarExportDocument: FileDocument` + `.fileExporter(.plainText,
  defaultFilename: "minis.env")`，不写 app 容器、不经 Quick Look/UIActivityViewController；
  成功/失败/取消/空 store 均有提示，全程不打印 secret。
- `Localizable.xcstrings` 新增 16 个 key（en/zh-Hans/zh-Hant；13 个取自 Bot 本地化，3 个
  Bot 缺的按 Android v1.16/术语补齐）。新增 `R194EnvExportTests.swift`（12 条 Bot 向量、
  bare-safe、CRLF note、disabled 计数、特殊字符/Unicode Shortcut roundtrip、空值/template/
  非法 base64、view 源码契约）。
- 边界：Pro 导入对普通 key 仍严格（PEM 换行/`café` 普通值在导出文本中与 Bot 向量一致，
  但整文件重新 parse 可能标 invalidValue；Shortcut key 可无损）；note 在导入端作为注释
  跳过（新建空、已有保留原 note）；disabled 状态不进文件；`fileExporter` 是否改 `.env`
  后缀/剪贴板过期行为需真机确认。

### 1.3 深色按压反馈与 Minis Bot 差别过大

- 新视频 `03c285b5f0be3654ce2c84556ea267dc.mp4`（592×1280 HEVC 29.97fps 312 帧 10.4166s）
  逐帧定量：全程浅色模式；用户“深色”指按压时深灰高亮块。
  - Pro f024–f030 / f089–f092：填充中位 **(195,195,195)** 中性灰，只覆盖按钮 label 内嵌
    区域 **x=55–535 (481px) × y=495–528 (34px)**（卡片 x≈28–563、行高≈59px，仅约 52% 面积），
    圆角约 8px，推页首帧消失。
  - Bot f178–f182 / f225–f229：填充 **(202,201,208)**（B−R=+6 冷调淡紫灰，与旧视频一致），
    覆盖 **卡片全宽 x=27–563 (537px) × 整行高 62px**（100% 行面积），圆角约 10px，含图标/
    文字/chevron/分隔区；推页期间仍保持并随退场页滑出。两者均按下 1 帧瞬入、无缩放/位移/
    阴影/全屏 dim。
- 根因：`SettingsNavigationRowButtonStyle.background` 与 `heldSettingsRowID.overlay` 都只画
  在 Button label 边界；旧 `Color.primary` 中性黑 tint 也偏深偏中性。
- 修复：
  - `Views/Shared/PressHighlightButtonStyle.swift` 新增 `PressFeedback.overlayTint(scheme)`
    （浅色 `#00001F` 20% → 白卡上约 (202,202,208)；深色冷灰提亮）与 `rowFill(scheme)`
    （浅色 `#CAC9D0` 实色；深色自适应深灰蓝）；`PressHighlightButtonStyle` 改用该 tint
    （保留 `.clipShape(shape)`、`.allowsHitTesting(false)`、按下即时/松手 0.12s easeOut）。
    新增 `SettingsRowPressTracker: ObservableObject`（`pressedID`）。
  - `Views/Settings/SettingsSheet.swift`  `settingsNavigationRow` 去掉旧 ButtonStyle background
    与 label overlay；改为 `SettingsNavigationRowButtonStyle(id:tracker:)` 仅通过
    `.onChange(of: configuration.isPressed)` 报告按下状态；行加 `.listRowBackground(
    pressed || held ? PressFeedback.rowFill(settingsColorScheme) : Color.clear)`，由原生 List
    整行绘制（含全宽/整行高并随 section 圆角裁切），不改变行布局/分隔线/文字图标位置。
    `heldSettingsRowID` 0.12s 保持与双击防护保留，在推页前提供可见持色。
  - `Views/ContentView/Sidebar/SessionListRows.swift` 的 `SessionRowPressStyle` 同步改用
    `PressFeedback.overlayTint`（该行此前已 `.listRowInsets(EdgeInsets())` 满宽）。
  - 同步更新 `R193PressFeedbackTests`、`ComposerThinkingControlTests`、
    `SkillSettingsNavigationInvariantTests` 中锁定旧常量的断言为 palette/整行背景/pressed-only
    不变量（未弱化防双推/无缩放/可访问性）。
- 边界：真机需确认 insetGrouped 首尾行圆角裁切、分隔线、推页观感与深色对比度；本轮未
  实测深色模式 Bot 像素（视频无深色片段，深色 palette 为对称推断）。

### 1.4 rootfs 里 MinisDev 部署每次进入都重新扫描

- 原因：`RootfsManagementView` 每次进入新建 `@StateObject RootfsManagementViewModel`，
  `.onAppear`/回前台都 `refresh()`；`cachedRootHideStateAndPlan()` 原先只有进程内内存
  缓存，无持久化、无单飞、无指纹；`rootHideStateAndPlan` 对标记/legacy 副本会 SHA-256
  115 MB `v2/toolchain.tar.gz`；`getRootfsSize()` 每次 refresh 又全量枚举 rootfs。
- 修复（`iSH/RootfsManager.swift`）：
  - `MinisDevScanCachePolicy` 纯 Foundation block（schema/appVersion/fingerprint envelope、
    `Flight` generation+ticket 状态机、encode/decode/verdict）。
  - 持久缓存 `Application Support/MinisDevCache/RootHideScan-v1.json`（`StoredRootHideScan`），
    读取上限 64KB，JSON/schema/版本不匹配或损坏→回退真实扫描，绝不把 miss 当 deployed。
  - 廉价元数据指纹（不读内容/不枚举）：RootFS 路径 + data/.arch dev/ino/size/mtime/ctime、
    canonical `/root/MinisDev` 与 marker/关键目录/toolchain 元数据、app shortVersion/build
    + bundle/executable、RootHide 相关父目录/`/var/mobile/Documents` 身份、隐藏副本/目标/
    symlink 元数据等；扫描前后指纹不一致不写缓存。
  - 串行 producer（utility 队列）去重并发/重复 refresh；只有当前 generation/ticket 可发布；
    `invalidateRootHideDocumentsScan()` 清内存/删磁盘/推进 generation；显式接入
    MinisDev install/remove/generic install 的 defer、`installIfNeeded` 实际安装路径、
    rootfs reset/restore/discardOldRootfs、视图 finish 的 forceRefresh；app 升级由版本+
    executable/bundle+schema 触发重扫；损坏安全回退。
  - `getRootfsSize()` 加内存+UserDefaults 300s 缓存（按 rootfs 路径隔离，同一失效入口清除，
    producer 队列单飞防旧结果写回）。`RootfsManagementView.swift` 在 `isCheckingMinisDevState`
    时返回既有 “Checking RootHide Documents for an existing build environment…” 文案，
    冷缓存不先显示 “Not Deployed”，也不乐观显示已部署；canonical `/root/MinisDev` 状态仍
    后台实时 `state()`。
  - 新增 `R194MinisDevScanCacheTests.swift`（source 契约 + 提取纯策略）。
- 边界：体积显示最长滞后 300s（显式部署/删除/重置/恢复立即失效）；指纹是元数据级，若外部
  以极小概率保留全部元数据篡改内容不会发现（正常写入/替换/删除改 ctime/inode 会重扫）；
  无本地 Swift 编译/真机，需 CI/真机首验。

### 1.5 Quick Look 文档预览顶栏突兀分界

- 截图（已提取 `.tmp/r194-input/attachment-b3ae.png`，1280×2774）红圈为文档预览顶栏：
  状态栏区域 #FFFFFF；导航栏带 y176–302 整条均匀 #F7F7F7（默认半透明 systemChromeMaterial
  在纯白容器上变灰）；底缘 y303–309 hairline #F6F6F6→#FEFEFE 阴影渐变；y310 起 QL 页面
  #FFFFFF，形成“白 → 灰带 → hairline → 白”。
- 根因：iOS<16.4 自托管 `SafeDocumentPreviewController` 手动添加的 `UINavigationBar` 未配置
  appearance 且无滚动视图，一直处于 scrolled 态 → 默认毛玻璃 + 底部 hairline/阴影；QL child
  钉在栏下，栏后无可透内容，灰带悬空。
- 修复（`Views/Chat/MinisShareSheet.swift`）：新增 `configureNavigationBarAppearance()`：
  `UINavigationBarAppearance()` + `configureWithOpaqueBackground()` +
  `backgroundColor = .systemBackground` + `shadowColor = .clear`；同时设置
  `standardAppearance/compactAppearance/scrollEdgeAppearance/compactScrollEdgeAppearance`；
  `navigationBar.isTranslucent = false`；`viewDidLoad` 调用。状态栏+导航栏+静止纸张统一
  systemBackground，无灰带/hairline/阴影；QL child 仍 `topAnchor = navigationBar.bottomAnchor`，
  不遮挡正文/按钮；Done/Share、`MinisSharePolicy`（排除 AirDrop）、iOS16.4+ 原生
  `.quickLookPreview` 分支与 `MinisPDFPreviewSheet` 均未动。
- 更新 `R192QuickLookShareCrashTests.swift` 保留原 5 条并新增 3 条（8 条）：外观 opaque/无阴影/
  非半透明、四种 bar 状态全覆盖、QL 仍从栏底开始不进入按钮下方。
- 边界：深色模式/某些文档自带灰底可能仍有正常内容边界，待真机确认；仅 iOS<16.4 分支受影响。

## 2. R17–R19 计划/接线欠账清零（R19.4）

详见 `R19_4_DEBT_AUDIT.md`（审计基于 HEAD 7122277 + 并行工作树快照；审计认为原计划
真正未完成/接线缺口包括 P6-WIRING/E3-MEDIA、PROV-SAFETY、L10N-NEW、QUOTA-TEST 与 P2 部分；
其余多为超出原计划的理想化边界，报告全部披露）。本轮实施如下：

### 2.1 P2 首屏解码/显示与模型历史分离（部分显著改善，非完全清零）

- `AIChatViewModel+Persistence.swift` `loadSession()` 同一次调用内两阶段：
  - **Phase A 首屏（本地会话）**：`sessionMessageFingerprint` 基线 → `ChatStore.loadDisplayTailPage`
    真 SQL keyset LIMIT，turn-aligned（默认 90 raw 行；对齐回看硬上限 600）→
    `DisplayHistoryPreparer.prepareDisplayDraftsOffMain`（Task.detached userInitiated，仅该页
    display drafts，不建 AgentMessage）→ 复读 fingerprint + 共享 `DisplayHistoryCommitPolicy`
    （generation/session/fingerprint/processing/compacting/truncating）→ 仅该页
    `buildDisplayMessages` + `finalizeOrphanedToolBlocks` + `collectToolSnapshots` →
    `DisplayFirstScreenPreviewTracker` 标记 → 提交 `messages/toolSnapshots/loadedDisplayRowIds`；
    `await Task.yield()` 让主循环先画首屏。
  - **Phase B（loadSession 返回前完成）**：完整 `loadMessages/loadRemoteMessages` → 若
    `boundedWindow` 且无 latest compact marker 走 model-only：`preparedModelHistoryIfStillCurrent`
    → `prepareModelHistoryOffMain`（utility，每行只转 AgentMessage+dbMessageId，不建全量
    displayDrafts/ChatMessage）；有 compact marker/远端/尾页为空/指纹不可用保留旧完整
    `preparedDisplayHistoryIfStillCurrent` 路径。完整 `loadedHistory`（agentHistory）/
    token sums（全 raw assistant）/toolSnapshots/pendingThoughtSignatures/canResume/context
    校准均全量就绪；无 marker 时复用 Phase A 同一批 ChatMessage 对象并原位回填
    `historyAnchorId`，不二次 diff；有 marker 时旧 Phase 2.5 全量分栏/graying 后按
    `DisplayHistoryPagePolicy.windowStartIndex/windowIncludesLeadingDivider` 切片回窗口。
  - Coordinator（`MessageListV3Coordinator+Snapshot/Bindings`）：仅当
    `vm.hasCommittedDisplayPreview`（`isLoadingSession` + sessionId + generation + weak vm
    校验，begin/invalidate/forget 清除）时允许 loading 期间 applySnapshot；首次预览
    apply(oldCount==0) 补与 bind3 相同 autoScrolling + 8s clamp 保证落底；其余 isLoadingSession
    门未放宽。DB 上滚 `loadOlderDisplayPageFromDB` 仍 keyset + 同 buildDisplayMessages，并补
    `finalizeOrphanedToolBlocks` + `UserAskNotSentGrouping.annotate`。
- 新增 `R194DisplayP2FirstScreenTests.swift`（纯策略 windowStartIndex/windowIncludesLeadingDivider +
  commit gate + source 契约；需与 DisplayHistoryPolicy.swift 一起 swiftc 编译）。
- **保留边界（必须如实披露）**：Phase A 真正只解码/构建有界显示页，但 `loadSession` 返回前
  Phase B 仍会全量 `loadMessages` 并构建完整 `agentHistory`（模型历史/用量/快照必需），
  所以整个打开过程的内存峰值仍包含全量 raw+agentHistory，首屏**之前**的显示解码峰值已下降、
  UI 不再保留全量 ChatMessage；含 compact marker 的会话 Phase B 仍构建一次全量展示数组再
  切片；远端/尾页空/指纹不可用走旧路径；窗口级消费者（in-chat search、自动标题、部分
  子代理统计）只看已加载窗口；单轮 >600 行/页首不可见行时折叠边界可能与全量略不同；
  `loadSession` 期间 composer 未禁用的既有竞态仍在（总工作量不大于旧路径，gate 会丢弃过期
  提交并重载）。不能宣称“完全清零/性能已实测”。

### 2.2 P6/E3 媒体缩略图真实生产接线（审计 P0）

- 审计发现 `ThumbnailCache` 全仓无生产调用方（仅自身/测试/注释），真实缩略图在
  `MinisMediaViews`、`ImageAttachment`、`VideoAttachment` 直接 `Task.detached` 解码；
  `.fileDecode` 租约与请求合并在主路径未生效；`noteFileRewritten` 无生产调用。
- 已接线：
  - `Shared/ThumbnailCache.swift`：新增指纹重载 `cachedThumbnail(for:fingerprint:maxSize:)`、
    `loadThumbnail(for:fingerprint:maxSize:completion:)`、`thumbnail(for:fingerprint:maxSize:) async`；
    旧签名保留；cacheKey `thumb:<max>:<fingerprint>:<path>`（无指纹保持旧格式），coordinator
    join 按含指纹 key（旧版在途解码不会被新版误 join）；store 清理同名路径旧版本；写
    generation + `noteFileRewritten` 删旧条目失效 coordinator（重写前在途结果只投递不落
    cache）；公开 `writeGeneration(for:)`。decode 路径 `.fileDecode` lease 保留且真实被主路径使用。
  - `ImageAttachment.swift`：minis://、file://、相对路径本地图片经离主线程解析/probe 后走
    `ThumbnailCache.shared.loadThumbnail(for:fileURL, fingerprint:maxSize:)`；maxSize 用新
    `displayTargetPixels(forFileAt:screenScale:)` 从文件头计算保持原显示分辨率/EXIF 规则；
    回调 generation 防陈旧、fingerprint 前后校验、占位/尺寸/圆角/失败重试保留；
    `invalidateLoadedImage` 取消 waiter。HTTP(S) 分支仍原 fetch+downsample。
  - `VideoAttachment.swift`：保留轨道元数据 probe；poster 改 `ThumbnailCache.shared.loadThumbnail(
    for:fileURL, fingerprint:maxSize:400)`（缓存内 AVFoundation `videoPoster` 分支，参数同原
    AVAssetImageGenerator），移除直接 generator/`Compat14MediaLoading.image(at:)`；保留
    onLoad/size 通知/占位。
  - `MinisMediaViews.swift`：`AsyncImageTile/AsyncVideoTile/AsyncCacheURLImageTile` 改
    `@MainActor private func loadThumbnail() async` + `await ThumbnailCache.shared.thumbnail(
    for:path, fingerprint:, maxSize:256)`；`.compatTask(id:)` 取消移除 waiter，取消后不写
    @State；保留 truncate/size/圆角/占位；旧 `NativeMediaImageCache.attach:` 中间层不再用于
    这些 tile。`minisMediaCacheKey(for:)` 对本地/minis 路径追加 `|g<writeGeneration>`；
    新增 `mediaFileVersionFingerprint(at:)`（size|mtime.ns|gN）。
  - `NativeMediaImageCache.swift`：定位为同步指纹镜像 + 持久像素尺寸 + 负缓存 + 辅助消费者
    缓存（同一 UIImage 对象被两 cache 引用，无二次解码）；新增同 `displayTargetPixels`，
    与原 Data 版共用 cap 逻辑；头注释说明 ThumbnailCache 为主路径唯一 decode owner。
  - `Agent/Chat/AIChatViewModel+FileTools.swift`：`executeFileWrite` 成功（含 append）与
    `executeFileEdit` 成功（.edited）后调用
    `ThumbnailCache.shared.noteFileRewritten(at: hostURL.path)` +
    `MinisMediaCache.shared.invalidateFingerprint(for: hostURL.path)`；失败分支不调用。
  - 更新 `R18CachePolicyTests`/`R181E3E4TaskSchedulerTests` 增量断言。
- 边界：未迁移 `ImageAttachment` 的 HTTP(S) 分支、`MinisImageView` 大图、全屏预览、
  ChatInputBar gallery、ToolLiveSheet/AIChatView+LinkAndDrop gallery 等（仍直接解码，
  多数不在授权范围）；`VideoAttachment` 已缓存旧对象不会自动重建（既有行为）；取消
  waiter 级不中止共享中的 decode；无本地 Swift 编译，需 CI/真机验证。

### 2.3 FileGuard 原地写保护 + 可恢复回收站

- `deps/ish/fs/fake.h/.c`：新增 `FAKEFS_GUARD_WRITE=4`、`FAKEFS_GUARD_TRUNCATE=5`。
  - `fakefs_open`：对 `/var/minis` 下**已存在且 S_ISREG** 的文件、flags 含
    O_WRONLY/O_RDWR/O_TRUNC/O_APPEND 且非 O_CREAT|O_EXCL 时，在 open/truncate 之前调
    host hook(WRITE)；拒绝返回 `ERR_PTR(_EPERM)`。覆盖 `> file`、`>>`、cp 覆盖、dd of=、
    python open('w'/'r+')、O_TRUNC。
  - `fakefs_setattr` attr_size 对已存在 regular 文件先 hook(TRUNCATE)，拒绝返回 `_EPERM`；
    覆盖 truncate/truncate64。
  - 只读 open/新建文件/目录或特殊文件/只读绑定挂载（EROFS）不走弹窗；非写意图 open 只多
    hook-null + flags 测试，不 stat、不进 db 锁。`fakefs_file_guard_path_is_monitored`
    `/var/minis` 前缀校验，bind/path-translate hook 解析 host_abs。
- Swift `Agent/FileGuard/FileGuardCore.swift`：`FileGuardOperation` 增 `.overwrite=4`/
  `.truncate=5`、isWrite；`FileGuardRefusal .trashFailed`；同一 Allow Once/Always/Don't
  Allow/重复拒绝/超时/tally 复用；git 内部对 isWrite 豁免避免 commit 刷弹窗；prompt 文案。
- 回收站（`FileGuardTrashStore`，@unchecked Sendable + NSLock）：
  `<Application Support>/MinisFileGuard/Trash/manifest.json` + `items/<uuid>/payload`；
  用户允许后 `commitAllowed → trashStore.stash(...)` 先复制再返回 true 让原 syscall 删除；
  unlink 文件/rename 替换目标：regular 存原字节、symlink 存链接目标字符串不跟随、空目录
  manifest-only；对 overwrite/truncate 若 hostPath 为 symlink 则 realpath 后保存目标字节；
  非空目录/unlink 目录/rmdir 普通文件/socket/FIFO/device 返回 nil 不生 ghost。stash 抛错
  → 返回 EPERM + tally `.trashFailed`（fail-closed，原文件不动）；`files.trash.enabled`
  默认 true 可关；hostPath 空（纯虚拟）仍确认但不入 trash。API `list()/statistics()/
  restore(id:allowedRoots:)/empty()`、`FileDeletionGuard.restoreTrashItem/trashItems`；
  id `[A-Za-z0-9-]` 仅 UUID；原路径绝对/无 NUL/无 `..`；restore 用 `canonicalAllowingMissing`
  验证目标严格在 allowedRoots 内且拒绝已存在目标（含悬空 symlink）；只在
  `items/<id>/payload` 取数据；父目录缺失时在 root 内重建；empty 只清 items 子项写回 []。
- `FileGuardSettingsView.swift` 新增 Recovery Trash Section：开关、条目数/占用、Empty
  Recovery Trash 按钮；新增英文 key 已在本地化任务补齐 17 个。`FileGuardBridge.m` 仅注释/日志。
- 新增 `R194FileGuardTrashTests.swift`（约 70 checks：rawValue 4/5、git 写豁免、安全 id/
  canonical、复制后删恢复、overwrite 保留旧内容、拒绝已存在目标、symlink/写穿 symlink、
  空/非空目录、多级父目录、allowedRoots/`..`/symlink 逃逸、损坏 manifest fail-closed 等）。
- **明确边界**：`ftruncate(2)` 本身未挂钩但需先成功可写 open（由 open guard 覆盖）；mmap
  MAP_SHARED 写/已打开 fd 后续 write/pwrite/ftruncate 不再复查；文件夹保护开启前已打开
  的可写 fd、SCM_RIGHTS 传入 fd、硬链接别名写入、`file_write`/`file_edit` 的 host
  FileManager 写入（绕过 fakefs，未接同一 confirm+trash，需另做）、`@device`/builtin
  `ios_system` 的写入/截断（文本预检也未扩展）均不经过此 hook；O_RDWR 只读用途可能保守
  弹窗；同一命令同一文件夹删除与写入共用 allow 键，prompt 显示首个请求类型；回收站
  只对 hook 解析 hostPath 的路径有效（shared/memory/skills/mcpServers/外部挂载/workspace
  都有；纯虚拟不能回收）；rm -rf 树是逐文件/空目录条目，恢复需逐项/组合，无事务性整树
  还原；无自动淘汰/上限（用户点 Empty）；payload 写好但 manifest 未写崩溃会留下未引用
  `items/<id>`（empty 可清但不计统计）；restore 校验→copy 有同沙箱 TOCTOU 理论窗口；
  硬链接别名写入时 trash 可能保存被改后内容；未做逐条恢复 UI（仅 API）；无本地
  Swift/C 编译，需 macOS CI 首验（C 新增约 100 行）。

### 2.4 N2 / Widget / Soul 及其他边界

- **N2 UsageLedgerStore**（`Agent/Usage/UsageLedgerStore.swift`）：
  - 新增 `.sessionAgentLoopDidEnd` observer，终态前补一次 running 快照；Combine 订阅
    `SessionActivityTracker.shared.$activeSessions/$delegatingSessions`，`markRunning`
    使父 delegating/子 active 时 `captureLiveJobs()` 从 `AgentJobRegistry.shared.jobs` 找
    live run 落占位行；晚安装接收当前值补抓。child VM 不在 ViewModelCache 时写占位行：
    `hasUsageSample=false`、桶 0 但标记未采样（不冒充真实 0）；`UsageLedgerPolicy.upsert`
    只允许 false→true，晚占位不清真实样本/桶。
  - 去掉 evicted VM 直改行，统一 `UsageLedgerPolicy.upsert`；首次终态 status/finishedAt
    保留，晚到 running/占位不降级，桶只升不降；终态从未采样也保留一行 hasUsageSample=false。
  - `UsageLedgerPolicy.removeSession` 固定点级联 parent/child/grandchild…删除；`Store.removeSession
    (sessionId:)` 删 `parentSessionId==id` 或 `runSessionId==id` 全部行并立即 flush；lead 已挂接
    `ChatStore+SessionDeletion.swift deleteSessionLocalRowsOnly` 同 Task（所有删除 funnel 汇合点）。
  - `UsageLedgerEntry` 新增 `modelIds:[String]`（first-seen 去重）与 `hasUsageSample:Bool=true`；
    保留 `model` 最新 primary；`upsert` 合并 allModelIds；仅记 id 集合不拆 per-model 桶；
    显式 `init(from:)` 兼容旧 JSON（缺 modelIds→从 model 推导，缺 hasUsageSample→true）。
- **Widget**（`WidgetSnapshotWriter.swift`、`Shared/WidgetSnapshot.swift`、`AgentWidget/ChatsWidget.swift`）：
  - running = activeSessions 或 delegatingSessions（仅 scheduled 等待不算）；unread =
    SessionBadgeStore.unreadSessionIds；unfinished = `.paused` 徽标中断/待恢复会话，排除
    running，写 `WidgetUnfinished(reason:.reasonPaused)`，只含 id/标题/时间不含预览。
  - ChatsWidget 行内展示运行图标/未完成橙暂停/未读红点+加粗标题；头部运行数/未完成总数/
    可见未读数图标计数与无障碍标签；保持 hideContent 时 preview=""、previewLines=[]；
    redacted 保留状态去正文；scrubExistingSnapshot 保留；Snapshot/WidgetChat/WidgetUnfinished
    增补 Equatable，不改 Codable 线格式（currentVersion 仍 1）。
  - 保留 5s/15s 节流，新增 SessionBadgeStore.$badgeStates 与 SessionActivityTracker.$busySessions
    sink 同一调度器；lastPublishedSnapshot 等价去重（忽略 generatedAt 且文件仍在）跳过编码/
    原子写/reloadTimelines；编码/写文件仍主线程（保持隐私 scrub/代际原子性，未异步重构）。
- **Soul**（`Agent/Session/ShareContactDonationCenter.swift`）：
  - 每次 donation 设 `interaction.identifier = "minis.soul.share-contact."+UUID`，先持久化
    到 App Group defaults `identifiers.v1` 数组，再 donate；关闭 `revokeOwnDonations` 优先
    用 `INInteraction.delete(with: trackedIdentifiers) { … }` 逐个撤回本中心 identifiers；
    删除成功才清对应 id/signature，失败保留重试；身份变更先撤旧 tracked 再捐新 id；donate
    失败清新 id+signature 允许重试（旧 id 留待重试）。已核对 Apple Developer Documentation
    JSON：Swift 精确签名 `class func delete(with: [String], completion: (((any Error)?) -> Void)?)`。
  - 保留 INPerson/INSendMessageIntent/conversationIdentifier/name|icon.prefix(48)/SoulIconImage
    .decode PNG/emoji UIGraphicsImageRenderer 全不变。旧版升级且先改名字/头像再关闭时，
    旧的无 id donation 无系统枚举 API，迁移分支保留一次性 deleteAll；新版本捐款均按 id。
- **本地化**（`Localizable.xcstrings` 仅此文件）：新增 25 个 key（三语 75 值）；既有 129 key
  只原位补缺失语言（zh-Hant +123、en +12；合计新增 210 语言值）；catalog 4467→4492 唯一键
  （raw 4475 含 8 个既有重复 key）；覆盖 22 个新功能文件 502 个可提取位置，脚本 issues 167→0；
  保留所有旧 key/既有译文；备份 `.tmp/r194-l10n-backup`、报告 `.tmp/r194-l10n-report.md`。
  边界：ProviderDefinitionRuntime 错误仍英文 NSError；ProviderDefinitionViews 的 status
  普通 String 未走 AppLocalized；`%@%@` 纯插值含中文“已停用”未本地化；既有 zh-Hans
  “A shell command wants…” 占位符顺序问题未改；Widget extension 是否携带 xcatalog 未验证；
  历史 catalog 全量缺口范围外未动。

### 2.5 未做/保留的欠账

- **QUOTA-TEST**：`ProviderQuotaTests.swift` 仍缺 `NetworkSessionFactory` 编译桩且 UI 断言
  过期，未纳入 gate；未修未弱化，不声称通过。
- **ProviderDefinition**：JS 硬超时/资源隔离、fetch/onResponse/流式响应改写、完整 Bot 兼容
  仍未做；R19.3 定义页挂起根因无决定性证据，R19.4 为防御性重写+诊断，需真机复现验证。
- **FileGuard**：见 2.3 边界（host FileTools/device 路由未接、回收站 UI 无逐条恢复等）。
- **P2**：见 2.1 边界（完整 raw/agentHistory 仍 loadSession 返回前全量解码；compact 会话
  仍构建全量展示再切片；窗口级消费者限制）。
- **E1/E3/E4**：E3 媒体真实接线已补（P6）；E1 全后台任务预算/E4 严格生产者背压/spool 磁盘
  上限等仍为超出原计划的加固项，未改；审计详情见 `R19_4_DEBT_AUDIT.md`。
- **C1/C2**：未进一步删除 Compat/VAD/setCachedHeight（需真机/Xcode 证据）。
- **测试**：R19.4 模拟器 XCTest 是否运行以最终报告为准；此前仅 R19.2 80/80 是真实通过，
  R19.3 从未跑出结果，不能引用为 R19.4 通过。全部真机/性能/A-B 数据待机主验收。

## 3. 测试精简与验证

- 减少不必要测试：删除 standalone gate 中重复的 `MinisDevRootfsInstallerTests` 第二次调用
  （第一处保留，覆盖零损失）；新增行为/策略 harness：R194EnvExportTests、
  R194MinisDevScanCacheTests、R194DebtGuardTests 进入普通 `swift` 列表；
  R194DisplayP2FirstScreenTests 与 DisplayHistoryPolicy.swift 共同 `swiftc`；
  R194FileGuardTrashTests 与 FileGuardCore.swift 共同 `swiftc`；`R194PerfStallTests`
  仅源码审计辅助，不纳入必需 gate。旧真实行为测试、XCTest 文件、构建安全契约保留，
  未大规模删旧源码契约（审计认为它们不是 runner 分钟主因）。
- 本地（Windows）只做：`.tools\check_swift_syntax.py` 全部改动+新 Swift tree-sitter 语法
  （49 文件 bad=0，仅语法非类型）；`git diff --check`；`json.load` catalog 4492 键；
  Python 对既有/新源码契约复算；按钮视频 PIL 像素定量；无 Swift/Xcode/clang，未运行
  Swift 测试、C 编译、Xcode 编译或真机。
- 真实 CI 证据（source gate/archive/审计/TIPA hash）见 `R19_4_FINAL_BUILD_REPORT.md`。
