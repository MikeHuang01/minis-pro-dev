# Minis Pro R19.6（1.10.4 build 18）实现报告

> **范围**：用户两条新反馈视频（设置行按压持续、Bot 后台行 → AI 服务商定义文件行点不进）
> 的实现修复 + 对 R19.5 遗留 Bot 完整定义引擎的补齐 + FileGuard 新内核/C/Swift 加固 +
> E1/E3/E4 全路径收敛 + P2/P6/N2/VAD 的收尾与测试 + 设置按压/本地化统一。
>
> **诚实声明**：本报告区分「代码已实现 / CI source gate 已验证（运行）」「仅本地静态核对」
> 「真实设备尚未验收」三档，**不写入未经运行的结果，不写最终归档 SHA**（归档 SHA、XCTest
> 最终结果、Release 归档由最终构建/最终报告记录）。本报告主体记录到审计修复提交 `a2250c2`；最终冻结代码为 `66778b6`（§11/§12 及 FINAL 报告）。`0c74052..a2250c2` 区间
> 共 **16 个提交、116 个文件、+18287/−1849 行**；基线 `0c74052` 为
> R19.5 最终 docs 提交。CI 版本门槛已由 `1.10.3(17)` 抬到 **`1.10.4(18)`**。

## 0. 本轮改动地图（116 文件）

- 内核/C：`deps/ish/fs/fake.c`(+611)/`fake.h`(+89)、`deps/ish/kernel/mmap.c`(+31)、
  `kernel/memory.c`(+20)、`src/ios/iSH/ISHKernel.m`(+172)、新增 `src/ios/iSH/ISHTTYOutputQueue.h`(334)。
- Provider/Bot：`Providers/ProviderDefinitionRuntime.swift`(+1203)、`ProviderConfigStore.swift`(+92)、
  `Views/Providers/ProviderDefinitionViews.swift`(+349)、`PressHighlightButtonStyle.swift`(新增 245)。
- FileGuard：`FileGuard/FileGuardCore.swift`(+1018)、`FileDeletionGuard.swift`(+118)、
  `FileGuardBridge.{h,m}`、`FileGuardSettingsView.swift`(+157)、`Chat/FileToolIO.swift`(+91)。
- 聊天/P2：`AIChatViewModel+Persistence.swift`(+318)、`ChatStore+SyncRemoteSessions.swift`(+261)、
  `ChatStore+Messages.swift`(+171)、`DisplayHistoryPolicy.swift`(+70)、`AIChatViewModel+DisplayHistory.swift`(+113)。
- 媒体/P6：`Shared/ThumbnailCache.swift`(+132)、新增 `NativeMediaImageCache.swift`(283)、
  `ImageAttachment.swift`(+52)、`VideoAttachment.swift`(+47)、`SoulStore.swift`(+113)。
- 记账/Widget：`Usage/UsageLedgerStore.swift`(+795)、`WidgetSnapshotWriter.swift`(+214)、
  `ShareContactDonationCenter.swift`(+475)。
- 调度/预算：`Jobs/HeavyResourceScheduler.swift`(+94)、`Runtime/LaunchTaskBudget.swift`(+112)、
  `MinisApp.swift`(+143)、`Views/Rootfs/RootfsManagementView.swift`(+149)。
- 语音/VAD：`Providers/Voice/VoiceActivityDetector.swift`(+74)、`Shared/Compat14/Compat14VAD.swift`(+314)。
- 测试/门禁：新增 `R196TTYOutputQueueTests.c`(235)/`R196N2WidgetSoulTests.swift`(858)/
  `VADBackendTests.swift`(262)/`VADBackendSelectionTests.swift`(77)；`Localizable.xcstrings`(+7932/−353 行)；
  `.github/workflows/r17-unit-tests.yml`+`r18-build.yml`。

## 1. 用户两条新反馈视频：逐帧定位 / 根因 / 修复

两条视频分别是「设置里点一行，行只闪一下就灭，页面还没出来」与「Bot 后台点
『AI 服务商定义文件』行高亮了却不跳转」。两者表面都是「按压不持续」，但根因不同，
R19.6 分两处独立修复。

### 1.1 反馈 A——设置行按压「只是闪了一下」（逐帧 2 帧 vs 整段过渡）

- **逐帧观察**：Pro 视频里，行背景在**touch-up 后约 2 帧**就消失，而此时目标页仍在
  构建；对照官方 Minis Bot 录屏，同一操作下行的选中填充**从按下一直保持到被新页面覆盖**。
  结论：Pro 的填充只跟 `isPressed`（手指是否按下）走，手指一抬即灭，早于页面出现。
- **根因**：R19.4 曾用「全局 tracker + `.listRowBackground`」自绘按压，既破坏白卡背景，
  又在 touch-up 立刻撤填充。R19.5 把根列表改回原生 `NavigationLink`，但纯 `Button` 行
  （打开 sheet / 推送的整行）仍只有 `isPressed` 瞬时反馈。
- **修复**：`Views/Shared/PressHighlightButtonStyle.swift` 新增三套「持续填充」样式，全部
  **行内局部 `@State`、不动全局 tracker、不用 `.listRowBackground`**：
  1. `SettingsNavigationButtonStyle`：触碰抬起后 `isHolding=true` 保持满行填充，直到①目标页
     `.settingsNavigationResponse()` 回调 `SettingsRowPressSignal.resolve()`（`NotificationCenter`
     纯 post，非 ObservableObject，杜绝 R19.4 的重建风暴回流）②行离开层级 ③3s 安全兜底。
  2. `SettingsNavigationPlainButtonStyle`：给自带 padding 的行（如 SessionModelPicker
     “More Models”圆角卡）用，行为同上。
  3. `settingsRowPressFeedback(holdsUntilResponse:)`：给必须保留嵌套按钮的 `onTapGesture`
     行（模型选择 group/entry row、服务商模型行）用 0 距离 `simultaneousGesture(DragGesture)`，
     位移 >10pt 视为滚动即取消、不 arm 保持。
  - 系统/UIKit 呈现无 SwiftUI `onAppear` 的场景（fileImporter/fileExporter/文档选择器）
    用 `resolveAfterPresentation()`（0.45s 释放）；`SettingsRowButtonStyle` 仍用于就地动作
    （toggle/picker/Probe again）保持即时反馈。
  - 复用 R19.4 实测调色：满行填充浅色 ≈ RGB(202,201,208)（`PressFeedback.rowFill`），
    深色 (0.22,0.22,0.26)；overlay 用 20% 半透明保证文字/箭头可读。
  - 覆盖：`git grep` 命中 `SettingsNavigationButtonStyle` 20 个源码文件、约 40 处
    `.buttonStyle(SettingsNavigationButtonStyle())`（另加 4 个源码断言测试），`settingsRowPressFeedback` 覆盖
    UnifiedModelPicker 3 处、ProviderInstanceDetailView 1 处，`SettingsNavigationPlainButtonStyle`
    覆盖 SessionModelPicker。
- **验证档**：代码已实现；`R193PressFeedbackTests`/`R9BackupNavigationTests`/
  `BackgroundSettingsReachabilityTests`/`SkillSettingsNavigationInvariantTests` 源码契约已同步。
  **真机行高/对齐/选中观感待机主目检**（见 §8）。

### 1.2 反馈 B——Bot 后台「AI 服务商定义文件」行点不进（typed 栈 vs 独立 value 类型）

- **逐帧观察**：视频 `6effc7f8…mp4` 中，该行出现高亮，但**页面始终未推入**，高亮随后回落。
- **根因（本地 value route 与根 typed 栈不匹配）**：`SettingsSheet` 的栈路径绑定是
  `[SettingsDestination]`（typed 数组），而 `ProviderInstancesView` 的定义入口单独用了
  另一套值类型 `ProviderDefinitionsRoute.manager`（并在自身 `.navigationDestination(for:
  ProviderDefinitionsRoute.self)` 上注册）。当这条 `NavigationLink(value:)` 位于被 push
  进来的设置子页时，值进入了父 `NavigationStack` 的 `navigationDestination` 解析链，而该栈
  只能表示 `SettingsDestination`——UIKit 完成了行选中高亮，但栈无法表示这个值，
  **push 静默不发生**。R19.5 只把「根列表」改成原生 value 路由，没有覆盖「子页里的定义入口」。
- **修复**：**统一到 `SettingsDestination.providerDefinitions` + `NavigationPath`**：
  1. `SettingsSheet` 把 `SettingsDestination` 从 `private` 放开为 `internal`，新增
     `case providerDefinitions`；根列表 `Compat14PathStack(path:[SettingsDestination])`
     改为**类型擦除 `NavigationPath`**（与官方 Bot 设置栈同形），根 `.navigationDestination(for:
     SettingsDestination.self)` 统一解析所有设置路由。
  2. `ProviderInstancesView` 删除私有 `ProviderDefinitionsRoute`，入口改为
     `NavigationLink(value: SettingsDestination.providerDefinitions)`；`ProviderDefinitionViews()`
     仍只在被 push 时构造（值路由惰性，避免 R19.4 每秒重建 `definition.init`）。
  3. 目标页统一挂 `.settingsNavigationResponse()`，使 §1.1 的持续填充在页面出现后释放。
- **结果**：两条视频反馈的路径（设置行按压持续；定义入口 push）在代码层同时收敛到「原生
  `NavigationStack(path: NavigationPath)` + value/closure 行共存 + 响应式持续填充」。
- **验证档**：代码已实现；`ProviderDefinitionViews`/`ProviderInstancesView` 改动由 CI 编译与
  源码契约覆盖。**真实设备点击是否就跳转，仍需机主复验**（§8）。

## 2. Bot 完整定义引擎（R19.6 重点补齐）

R19.5 只做了 Bot 的 `headers(headers,ctx)` + static 元数据 + flat hooks；R19.6 补齐
`fields`/`models`/`rules`/实例方法，形成可配置、可持久化、可运行的完整引擎。**安装仍绝不
执行用户代码**：`install` 只做 `new Function(jsStringLiteral(source))` 纯语法编译 + 静态
文本抽取。

### 2.1 静态结构抽取（fields / models / rules / methods）

- `ProviderDefinitionRuntime.swift` 新增 `BotValue`（Codable 六型：string/number/bool/null/
  array/object，含 `anyValue` 桥接 NSNumber/CFBoolean 判别）、`BotField`/`BotFieldOption`、
  `BotModel`、`BotRule`。
- 手写 `JSLiteralReader` 词法解析器（跳过空白/`//`/`/* */` 注释、支持 `'` `"` ``` ` ``` 字符串与
  转义、数组/对象/数字/布尔），`extractBotValue(in:propertyPattern:)` 按 `static|instance
  fields|models|rules = [` 抓取字面量并解析；`extractHookNames` 正则抽 `headers/onRequest/
  onResponse/onStreamEvent` 实例方法名。
- 结果写入 `Definition` 的新可选字段（`botFields/botModels/botRules/botMethods` +
  摘要 `botFieldsSummary/botModelsSummary/botRulesCount/botProviderId/botBaseClass/
  botAPIVersion`）。**全部可选 → R19.4/R19.5 旧 `state.json` 原样解码**；旧记录缺结构化
  元数据时按需从安装脚本重新抽取（`botFields(for:)/botRules(for:)/botModels(for:)`）。
- **边界**：只覆盖**字面量**声明；计算型（动态表达式）fields/models/rules 不在静态契约内。

### 2.2 配置 UI + 持久化

- 新增 `ProviderDefinitionBotView`（sheet，`ProviderDefinitionViews` 卡片出现「配置 Bot 定义、
  字段、模型与规则」按钮时惰性弹出）：分组展示 Bot 定义/字段配置/模型/请求规则。
- `fieldRow` 按 `BotField` 类型渲染：boolean→`Toggle`、select→`Picker`（无默认值给「未选择」，
  非法值回落首项）、secret→`SecureField`、number→decimalPad、url→URL 键盘；required 加 `*`，
  带 help 文案。仅**已声明**字段可编辑并保存。
- 持久化：`saveBotConfig(_:for:fields:)` 只写已声明 key（未知 key 丢弃、未声明的历史 key 保留），
  以 JSON Data 存到 `modelProviderDefinition.config.<definition.id>`，并镜像到
  `…config.<botProviderId>`；`botConfig(for:fields:)` 按「字段默认值 → 旧 `providerDefinition.
  config.*` → `modelProviderDefinition.config.<botId>` → 自身 definition.id」优先级叠加并**按声明
  类型强转**（number→Double、boolean→Bool），得到供脚本读的 `ctx.config`。
- 定义安装/关联/启停/删除/导入（文件/剪贴板/URL/模板）后统一调
  `ProviderConfigStore.shared.syncDefinitionModels()`。

### 2.3 models 注册（进入模型列表/选择器/路由）

- `ProviderConfigStore` 新增 `reconcileDefinitionModels(for:persist:)` /
  `syncDefinitionModels()`：把某实例下所有启用定义声明的 `models` 合成普通 `ModelEntry`
  （`definitionLLMModel(from:instance:)` 转 `LLMModel`，含 modality/context/maxOutput/reasoning）。
- 刷新模型时把这些 definition 模型**排除在 vendor `/models` 差异/grease 之外**再 reconcile 重挂，
  避免被标 unavailable/重复/误删；用 `modelProviderDefinition.appliedModels.<id>` 记录本功能
  加过的 id，定义不再提供时仅移除「未被用户自定义/覆盖/隐藏」的条目。无 schema 变更。
- 启动/重载（V3 DB、JSON、迁移完成）内存态 reconcile，不额外落盘。

### 2.4 rules 应用（声明式请求改写）

- `applyRules(_:to:providerId:)`：对 JSON 对象体支持 `set`（总覆盖，点路径）、`default`
  （缺失/null 才写）、`remove`（删除点路径）；`headers`（name→值，null 删头，大小写不敏感）；
  `stop:true` 终止后续规则。
- `ruleMatches(_:model:request:headers:body:providerId:)`：`when` 支持 `model`(glob/数组)、
  `providerId`、`url`(glob)、`method`、`stream`(bool)、`headers`(name→glob)、`body`(点路径→值/glob)，
  所有出现键须同时匹配，空 `when` 匹配全部；未知键忽略（向前兼容）；`globMatch` 支持通配。
- 执行顺序（`runRequestHook`）：①flat `onRequest` → ②Bot `rules`（原生，无额外 JSContext 开销）
  → ③Bot 实例 `onRequest(request,ctx)` → ④Bot 实例 `headers(headers,ctx)`（看到前三步后的请求）。

### 2.5 headers / onRequest / onResponse / onStreamEvent

- flat hooks 与 Bot 实例 hooks **共存**，均按安装顺序链式传递；`headers` 返回/原地替换头，
  `onRequest` 可 `url/method/headers/body` 改写；`onResponse` 非流式改写 `status(100…599)/
  headers/body`；`onStreamEvent` 逐 SSE 行返回替换字符串或 `{line}`（null 保持/删除）。
- Bot 实例 hooks 收到 payload 额外含 `config`（与 `ctx.config` 同源）与 `model`；构造失败/超时
  抛 code 3/7，不静默丢弃逻辑。`fetch(url,options)` 宿主桥（http/https、ephemeral URLSession、
  响应上限 2MB、超时 reject、`runtime.fetchHandler` CI 注入）支持 `await`。

### 2.6 超时隔离（沿用并强化 R19.5 机制）

- 每 hook 独立 worker 线程 + 独占 `JSContext`（条件变量串行 job，锁不跨 JS）；两层超时：
  `instrumentLoopConditions` 把 `while/for/do-while` 条件重写为 deadline tick（`__minisPdTick`
  返回 false 非抛异常，用户 try/catch 吞不掉），到点 native timedOut → 抛 `NSError(domain:
  "ProviderDefinition", code:7)`，worker 退出不占 CPU；调用方 `DispatchSemaphore` 后备
  （deadline + 0.35s 超时即抛 code7 并 `close()` worker）。单 hook 上限 2s；禁用 eval/Function/
  async/generator 构造器防绕过插桩。
- **边界**：极端动态代码（未匹配的构造、for-of 深递归）仍有理论绕过可能，由 worker 超时兜底。

### 2.7 本地化

- 提交 `fec8c68`（+736 行 catalog）与 `26cfe2f`（+7549 行）把 Bot 配置 UI 全部中文本地化；
  Bot 配置界面文案纳入 catalog 三语条目；runtime 错误文案改经 `pdLocalized`/`pdLocalizedFormat`
  走 AppLocalized（仍为英文源 key，但可随 catalog 翻译）。**`ProviderDefinitionViews` 仍混有
  少量硬编码中文/英文旁注**（沿用
  R19.4 边界，见 §8）。

### 2.8 测试

- `R195ProviderDefinitionRuntimeTests` 扩到 **26 条 check**（真实 `@main` harness + 真实
  JavaScriptCore 编译运行）：新增 8c 段「Full Bot」验证结构化 fields/models/rules/hook 抽取、
  `saveBotConfig` 只存声明 key 且镜像 provider id、`ctx.config` 类型化读、rules 应用、实例
  `headers/onRequest/onResponse/onStreamEvent` 与流式改写；连同 R19.5 的 install 顶层不执行、
  while(true)+try/catch 超时 code7、超时后恢复、多定义链、脱敏等。
- **档位**：该 harness 在 CI source gate 真实 `swiftc` + 运行（见 §7）。**真机 Bot 定义**（复杂
  rules/models/fields 与真实服务商交互）**未验收**。

## 3. 设置按压 / 本地化

- **按压**：见 §1.1，新增 `PressHighlightButtonStyle.swift`（三类持续填充 + `PressFeedback`
  调色 + 持久/就近动作区分），20 个源码文件引用，源码契约测试同步。
- **本地化 catalog**：唯一键 **4588**（本轮 `+7932/−353` 行）。对 catalog 逐键核验 en/zh-Hans/
  zh-Hant 三语齐全（含复数 `variations` 条目）——唯一 `Question not sent (%lld times)` 也三语齐备，
  **全表 0 缺语**。运行 `tools/scan_strings.py` 对 **R19.6 改动/新增的 UI 文件**（Bot 配置、
  FileGuard 设置、SettingsSheet、按压样式、备份各页）扫描：`distinct keys=69 ok=69
  missing_entry=0 no_zh=0`，即**本轮新增界面 0 missing**。
- **诚实校正（全仓扫描的假阳性）**：若对**整个** iOS 视图树全量扫描（602 文件、241 个不同字面量键），
  脚本报 5 条，经逐条核对**均为假阳性**：4 条是扫描器未把源码里的转义引号 `\"` 还原成 `"`、与
  catalog 实际键对不上（`AppearanceSettingsView` 3 条、`NetworkSettingsView` 1 条，catalog 中实际
  存在且三语齐全），第 5 条 `'· '` 只是列表分隔符字面量（非需翻译的用户文案）。故**不存在真实
  catalog 缺口**，此处如实说明以免误读为「有 5 条历史欠账」。

## 4. FileGuard 新内核 / C / Swift

### 4.1 内核（C）— `deps/ish/fs/fake.{c,h}` + `kernel/{mmap,memory}.c`

- **mmap（`MAP_SHARED|PROT_WRITE`）预检 + 竞态复检**：`kernel/mmap.c` 在 `do_mmap` 前（锁外，
  因 hook 可能弹窗）`mmap_file_guard_precheck`，并在 `do_mmap` 内装映射前（持写锁）再复检一次，
  防「预检后另一任务把文件链入受保护目录」。`MAP_PRIVATE`/匿名映射不拦。
- **mprotect 升级拦截**：`kernel/memory.c` 的 `pt_set_flags` 在把 `P_SHARED` 文件页升级为
  `P_WRITE` 前逐页 `fakefs_file_guard_shared_write_check`，拒绝则整段不动（返回 EPERM）。
- **虚拟 fd 反查**：`fake.c` 对 plain fakefs 虚拟 fd（rootfs data/…）用 `F_GETPATH` 取真实宿主
  文件、`generic_getpath()` 取 guest 路径，使 Swift 侧能 stash 字节；`via_hook` fd 改用
  fakefs write/pwrite/mmap 包装（此前走 realfs 跳过首次写复查）。
- **硬链接别名**：新增 `fakefs_file_guard_set_protected_roots()` /
  `fakefs_file_guard_invalidate_aliases()`；懒扫描受保护宿主根，收集 `st_nlink>1` 的正则文件建
  `(st_dev,st_ino)` inode 集合；在 open-for-write / truncate / fd 首写 / mmap 时，即便经由
  **未受保护的 guest 路径**到达，只要 inode 在集合中即按受保护处理（用受保护根的代表 guest 路径
  + 真实宿主路径调 hook）；fakefs link/unlink/rmdir/rename/bind-mount 成功后自动失效重建。
  上限 `FAKEFS_GUARD_MAX_PROTECTED_ROOTS=512`，注入点 `FileDeletionGuard.protectedHostRoots`
  → `FileGuardBridge.setProtectedRoots`。
- **device 预检 + unlinked 失败闭合**：`st_nlink==0`（unlinked）或宿主/guest 路径无法解析的
  未结算 fd → fail-closed 返回 EPERM 且不调 hook（避免 Swift「无可备份」被误放行）。
- **首次写/截断复查**（R19.5 机制延续）：未结算 fd 在 `write/pwrite/pwritev/ftruncate` 及
  `MAP_SHARED+PROT_WRITE` 时复查；已结算则仅一次 relaxed atomic load。
- **仍存边界（诚实）**：仅在 fakefs `link/linkat` 内联的别名会在下次 invalidate 后可见；hook
  安装前已建立的可写共享映射不追溯重映射（后续 mprotect 升级才拦）；PATH_MAX 超长/不可读根
  在别名扫描时跳过并记日志（部分建成则下次重试）；**非经 fakefs 的宿主侧写入（Foundation/
  FileManager）在 C hook 之外**，由 Swift 层兜底。

### 4.2 Swift — `FileGuardCore.swift`(+1018) / `FileDeletionGuard.swift` / `FileToolIO.swift`

- **回收站限额/超限**：`FileGuardTrashLimits`（默认 512MB/200 条）、`FileGuardTrashUsage`
  （`overBytes/overItems/isOverLimit/overLimitBytes` 显式超限状态）、`FileGuardTrashItem`
  （size/rootHostPath）。每次允许后先淘汰最旧「其它」条目，**刚确认的新条目始终保留**（单条可
  超上限，日志明示不再静默超限）。
- **事务化恢复/校验**：`restoreTrashItem` 先 `verifyPayload`（size/类型），再暂存校验
  `verifyStaged`，`destinationExists` 用 `lstat` 拒绝覆盖；`FileGuardRestorePolicy.allowedRoots`
  计算可恢复根（受保护静态根 + plain-fakefs shadow + workspace 宿主根），每候选仍过
  `placeForHostChange` 与 store 规范化包含检查。损坏 manifest → 空列表、stash fail-closed。
- **异步 UI**：`FileGuardSettingsView` 的 restore/empty 走 `Task.detached(priority:.userInitiated)`
  + `await MainActor.run` 回填，`isBusy` 期间禁用；显示「Using X of Y · N item(s)」真实用量与
  超限提示。
- **edit 预检**：`FileToolIO.preflightEdit` 共享 `prepareEdit` 的 strict/fuzzy 匹配，写入前
  先判 size cap / 非 UTF-8 / old_string 未命中或不唯一 → `executeFileEdit` 在请求 FileGuard
  确认或存恢复副本**之前**即失败，避免「未改也弹一次并留副本」。
- **测试**：`FileGuardCoreTests` 57 条、`R195FileGuardTests` 75 条（真实 `swiftc` + 运行，
  入 gate）；`R194FileGuardTrashTests` 保留。**档位**：内核 C 改动由 CI `Build iSH static
  libraries` 编译 + 真机 XCTest 运行；**真机 syscall 弹窗/trash/恢复未验收**。

## 5. E1 / E3 / E4

### 5.1 E1（预算 + 启动维护 gate）

- `LaunchTaskBudget` 增加 `LaunchRecoveryGate`：启动时**同步注册** `registerLaunchMaintenance()`，
  维护任务经 `runLaunchMaintenance{…}` 走 `.background` 预算类（让位于前台聊天/工具）并在
  最后一个任务结束（成功/失败/被拒均）开门；用户发起的备份/恢复/导出在取自身活动锁前
  `await waitForLaunchMaintenance()`。`MinisApp` 把 chatstore 迁移、恢复 reconcile、
  备份 journal 清扫、中断历史 reconcile、provider 迁移/刷新等从主线程 inline 改为 `.background`
  预算 + gate 串行（保证用户恢复不与之并发、也不越过 reconcile）。
- 预算覆盖延续 R19.5：models.dev 预热/刷新、启动密钥诊断、技能下载、缓存 warmup、价格自动刷新、
  镜像探测等。

### 5.2 E3（租约 + off-pool）

- `HeavyResourceScheduler` 新增 `withLeaseOffloading`（把阻塞体派到 `DispatchQueue.global`
  再持租约，避免占用 Swift 并发协作线程池；成功/抛错/取消均释放）与同步桥
  `acquireBlocking/releaseBlocking`（断言不得在主线程，供 iSH 启动线程/GCD worker 用）。
- `RcloneBridge.rpcLeased`（一条阻塞 RPC 在后台线程持 `.network` 后台租约）；`RcloneRemoteStore`/
  `BackupDestinations` 的 upload/sync 改 `withLeaseOffloading(.network, background:true)`；
  `RootfsManagementView` 的归档 copy/解包/安装/size 扫描改 `holdRootfsFileLease()`
  (`.fileDecode background`) + URLSession 委托下载全程持 `.network` 后台租约。
- **边界**：阻塞 cgo 调用本身不可中断（依赖 rclone 自身超时）；系统托管传输（CloudKit/
  部分 BrowserUse legacy 下载）**仍无统一租约**（见 §8）。

### 5.3 E4（有界 TTY 生产者背压）

- 新增 header-only `ISHTTYOutputQueue.h`：定容字节环（默认 2MiB 环 / 1MiB 高水位），
  `mayBlock==true`（guest 写者自身 worker 线程）在高水位等待条件变量，消费端 pop 唤醒；
  `mayBlock==false`（主线程/echo/O_NONBLOCK）**永不等待**，满则丢最旧并计数；`interrupt/
  cancel/reopen/reset`；`pop_utf8` 不跨多字节序列切分。
- `ISHKernel.m`：`ish_tty_write` 从「每写一次 `dispatch_async` 到主队列」改为推入有界队列，
  guest 写者在自身线程按 `blocking` 阻塞；单块主队列 drain（每轮 ≤256KiB、chunk 64KiB，让出
  UI 输入），pop 释放空间唤醒写者；`g_tty_output_drain_scheduled` CAS 保证单 drain 且无字节滞留。
  下游 staging buffer 的 64MiB spool + 丢最旧作为第二层硬边界。
- **C harness**：`R196TTYOutputQueueTests.c`（235 行、**59 条 check**）编译**与 ISHKernel.m 同一
  header**，覆盖 FIFO 跨环回绕、上限丢最旧计数、高水位阻塞/唤醒、interrupt/cancel/reopen/reset、
  UTF-8 安全 pop、主线程满不等待。**已在 CI source gate 由宿主 C 编译器 `-Wall -Wextra
  -Werror` 真实编译运行**（见 §7）。
- **边界**：`ish_tty_write` 驱动层的严格「背压」现由有界环在 guest 写者线程真阻塞实现；但
  非经此队列直接 append 的其它生产者仍走 staging 的丢最旧兜底；**真机高吞吐（yes/cat 大文件）
  行为待验**。

## 6. P2 / P6 / N2 / VAD

### 6.1 P2（有界首屏 + 按需完整历史；本轮新增「远端也走有界」）

- `DisplayHistoryPolicy` 新增 `isInvisibleReminder`（`<system-reminder>` 行不渲染也不作可见边界）、
  `PageEnd`（`isMidTurnSlice` 用最老行稳定游标 id 而非窗口行数）、`remoteSegmentBudget`
  （默认 120、上限 400；`defaultRemoteSegmentRows`）。`InterruptedTailPolicy` 用**最后一条持久化
  行**判定中断，而非 UI 窗口/半载 agentHistory。
- `ChatStore+SyncRemoteSessions` 新增 `loadRemoteDisplayTailPage/loadRemoteDisplayPageBefore`
  （`remote_messages` keyset 尾页）、`loadAllRemoteMessagesSegmented`（按段拼接，替代一次性全量）、
  `remoteMessageOrderCursor`/`lastRemoteMessageRow`（canonical 尾行判中断）。
- `AIChatViewModel+Persistence`：`loadSession` 对**远端只读会话也走同一有界首屏**（单尾页，
  不再同步全量 `loadRemoteMessages`），完整模型历史改 `ensureModelHistoryLoaded()` 有界分段按需读；
  `recheckCanResumeFromPersistedTail` 从持久化尾行派生 `canResume`。
- **边界**：完整 raw 解码仍在后台 ensure 发生（必要）；窗口级消费者（in-chat 搜索/部分自动标题/
  helper runSummary）仍只看已加载窗口；程序化 submit 失败场景仍返回 `.sent` 未启动；
  `messageSortOrder` 仍假定 messages(id) 主键。**远端「仍整段下载」的旧限制在本轮由分段读取
  缓解首屏，但完整会话仍需最终遍历全部远端行**（见 §8）。

### 6.2 P6（共享媒体缓存 / 占位 / 失效）

- `ThumbnailCache`：新增 `didChangeNotification`（主队列 post，object=nil 不持缓存）、
  `remoteRevalidationMinInterval=2` 合并重验证、前台 epoch 触发远程条件重验证、
  `anyCachedThumbnail`（任意尺寸缓存只读命中）、`completedTicket`（字节解码缓存已完成的凭据），
  远程下载只 `.network`、解码只 `.fileDecode`（不嵌套）。
- `NativeMediaImageCache`（新增 283 行）统一 `loadSharedThumbnail/FullImage/Image` 入
  口（`@MainActor`）。
- `ImageAttachment`/`VideoAttachment`：远程走共享缩略图；`VideoAttachment` 观察
  `didChangeNotification`，已显示 poster 在文件/URL 变化时重建（此前需等下次 render）；
  `SelectableMarkdownTextView+AttachmentViews` 同步失效。
- `SoulStore` 图标改 `cachedDecode`（body 内只读不解码）/`loadShared`（合并异步共享解码）+
  失效转发；`ShareViewModel` 图像解码 off-main + gate 异步等待（提交 `7c5b7d8`/`097f21c`）。
- `ChatExportRenderer` 长图合成迁租约/detached；`MinisMediaViews`/`ToolLiveSheet` 等门面迁移。
- **边界**：远程视频仍**先整段下载再取帧**；`Provider test base64`/图标/Agent 模型图片预处理
  等**非显示路径**未全迁；远程更新为事件驱动 + 60s 条件重验证（非推送）；已显示静态视图需下次
  render 刷新；**真机滚动/同名覆盖刷新/内存未测**。

### 6.3 N2 / Widget / Soul

- `UsageLedgerStore`：新增 `attributionVersion`（1=legacy 子树继承，2=按持久化 assistant 行的
  own buckets）+ `ownModelBuckets/ownHasUsageSample`；`UsageLedgerAssistantRow`（按 `messageId`
  稳定身份幂等）+ `persistedUsage`（**只有一个 modelId 才安全归因，多个 id 即 split 不可知 →
  记 unattributed(nil) 而不是错记**），`mergeSummedBuckets` 校正替换而非叠加。`AgentJobRegistry`
  增加 `recordRunStart/recordRunFinish`。
- Widget：`WidgetSnapshotWriter` 的 encode/写盘/reload 全在串行 disk actor；`writeGate.advance()`
  代际互斥；隐私擦除（scrub）在 disk actor 同 gate 下先于写；app-start 入队 scrub 再写。
- Soul：`ShareContactDonationCenter` 抽出 `ShareContactDonationPolicy`（纯 Foundation）：只持久
  **不透明 owned interaction id** + SHA-256 身份哈希，`isOwnedIdentifier/ownedIdentifiers` 严格
  过滤，**无全量删除**，旧明文 marker 迁移清除；关闭/改身份按 tracked ids `INInteraction.delete`。
- **测试**：`R196N2WidgetSoulTests`（**21 条 check**，真实运行纯 block：UsageLedgerPolicy/
  WidgetSnapshot/ShareContactDonationPolicy + 生产 wiring 固定）已入 gate。
- **边界**：单条 assistant 行内若混多模型 token，**无法可靠拆分**（安全地记 unattributed，不猜）；
  child aggregate 含孙归 child 当前 model；**Widget 真机未验**；旧无 id donation 不误删但也无法
  按 id 撤回。

### 6.4 VAD（真实 Silero + 运行时回退）

- `Compat14VAD.swift` 重写为双后端：`SileroVADBackend`（`#if !IOS14_NO_VAD`，Xcode 链接
  `RealTimeCutVADLibrary` @1.0.14，`setSileroModel(.v5)` + 采样率/阈值 + `processAudioData`）与
  `EnergyVADBackend`（纯 Swift 32ms 能量检测，Theos 唯一后端）；`VoiceVADBackendFactory.
  makeConfigured` 仅在 **linked 且** `SileroVADModelLocator` 在
  `RealTimeCutVADLibrary_RealTimeCutVADLibrary.bundle/silero_vad_v5.onnx` 找到非空模型时选 Silero，
  否则 `noff_try_objc` 内失败/缺模型回退 Energy 并 `AppLogger("VAD")` 记录原因。
- `VoiceActivityDetector` 后端生命周期串行化：`installVAD/detachVAD/process` 全在 `vadQueue`
  （主线程 `sync`、回调只 `async` 到主，不死锁），`detach` 释放 ONNX session。`IOS14_NO_VAD`
  仅存 Theos；Xcode Debug/Release 已移除。
- **测试**：`VADBackendTests`（**37 条 check**，用 `-DIOS14_NO_VAD` 编译发货文件 + AppLogger shim：
  工厂回退日志、能量起止、模型定位、wiring）入 gate；`VADBackendSelectionTests`（8 条，模拟器
  XCTest，已加入 `r17-unit-tests.yml`）。
- **边界**：ONNX Runtime 内 C++ abort 无法从 Swift 捕获（缺模型/NSException 可回退，损坏模型
  abort 不可）；**真实 VAD 模型加载与识别质量真机未验**。

## 7. 本地静态验证与真实 CI 阶段进展

### 7.1 本地（Windows，无 Swift/Clang/Xcode）

- 目录/文件核对、`git show`(16 提交)、`git diff`(116 文件)。**工作树状态如实**：截至 `a2250c2` 的已提交改动；独立只读审计后由 lead 集成提交 `a2250c2`（后续最终冻结见 §11/§12）：`ISHKernel.m` 有界 TTY
  写入返回实际接受的 `accepted` 字节并记录截断（E4 审计修复）；P2 的 deferred 唤醒不再使用
  固定 400 次超时越过仍在执行的 `loadSession`，改为等待绑定 session 的 Phase A 完成；
  search/history 对 live-only 行只按稳定 id 去重，不再用 role/content/block 数误吞合法重复
  消息；`project.pbxproj` 仅补齐 `RealTimeCutVADLibrary` 到 `MinisTests` 测试目标的链接，
  以便真实模拟器 XCTest 能解析 Minis 模块依赖。本报告仅新增文件
  `docs/r19.6/R19_6_IMPLEMENTATION_REPORT.md`，未回滚任何改动。
- catalog 解析：`json` 唯一键 **4588**，en/zh-Hans/zh-Hant 三语逐键齐备（含复数 variations，
  **0 缺语**）。
- `tools/scan_strings.py`：R19.6 改动 UI 文件 `69/69 ok, missing 0`；全仓 241 个不同字面量键
  报 5 条，经核对全为转义引号假阳性 + 1 个分隔符（非真实缺口，§3）。
- 静态核对任务要求的关键边界代码均在，且未见与「已实现」相矛盾的占位。
- **本机不能编译 Swift/C、不能跑 XCTest、不能出包**，故不对「运行通过」下结论。

### 7.2 真实 CI 阶段进展（脚本/工作流已就位，结果以 CI 运行与最终报告为准）

- `r17-unit-tests.yml`：新增 `-only-testing:MinisTests/VADBackendSelectionTests`；native deps
  缓存改「精确 key 或最新兼容前缀 seed」（因 `deps/ish/fs/fake.*` 变更使精确 key 变化，模拟器
  iSH 仍从 HEAD 重建）。
- `r18-build.yml`：版本门槛 `1.10.3(17)→1.10.4(18)`，审计 `--expected-version 1.10.4
  --expected-build 18`，标题/元数据同步。
- source gate（`scripts/r17_run_standalone_tests.sh`）在 R19.5 基础上**新增**：
  `R196TTYOutputQueueTests`（宿主 C 编译器真实编译运行，59 check）、`R196N2WidgetSoulTests`
  （21 check）、`VADBackendTests`（37 check）；`R195ProviderDefinitionRuntimeTests`（26 check，
  真实 JavaScriptCore）、`R195FileGuardTests`（75 check）、`FileGuardCoreTests`（57 check）、
  `ProviderQuotaTests` 等持续在 gate 内真实运行。gate 脚本现含 **17 个 `PASS` 组 + 8 次
  `run_swift`** 的显式块。
- **已验证的真实 CI 里程碑**：run `51782718770` @ 代码提交 `c296bf8e` 的 standalone gate
  `SUMMARY.txt` 为 **PASS，95 个日志全通过**（含真实 Swift/JavaScriptCore、宿主 C 编译运行、
  Python/pbxproj 源契约）；同一 run 随后 Release `ARCHIVE SUCCEEDED`、打包/静态审计/上传成功。
  这证明代码主干的 harness 与 Release 构建链路可运行；候选 `a2250c2` 又在独立审计后
  追加了少量修复并重跑（最终 SHA-256、归档与 XCTest 以 `R19_6_FINAL_BUILD_REPORT.md` 为准）。
  本实现报告不写最终 TIPA/unsigned 的 SHA-256；模拟器 XCTest（含 VADBackendSelectionTests）
  最终结果由最终构建报告记录。

## 8. 仍未清零 / 未验证边界（AI 必须如实）

- **真机未验收（全部）**：设置行按压持续与定义入口 push（两条视频）、Bot 配置页、FileGuard
  syscall 弹窗/回收站恢复/超限提示、P2 长会话首屏/发送/压缩/上滚/远端只读、P6 滚动/同名覆盖
  刷新/内存、Widget、Soul 分享、VAD 识别——均需机主实测；**CI/harness ≠ 真机通过**。
- **CloudKit 系统托管传输仍无统一租约**：`CloudSyncEngine` 等系统托管传输未纳入
  `HeavyResourceScheduler` 统一租约（grep 未见 CloudKit lease 接线）。
- **远程视频仍整段下载**：P6 远程视频先下载整段再取帧，未做流式分片取帧。
- **图片预处理仍走旧管线**：`AnthropicAgentProvider.downscaleForAnthropic`（1568px/2000px，带
  NSCache）未迁到统一 `NativeMediaImageCache`；部分 Agent 模型图片预处理仍为旧实现。
- **单 assistant 行内混模型 token 无法拆分**：UsageLedger 对多 modelId 行安全记 unattributed，
  **不能**把一行内多模型用量准确拆开。
- **Widget / Soul 真机待验**：WidgetKit 刷新/去重/隐私擦除、Soul 联系人捐赠撤回均无真机证据。
- **XCTest 最终结果 / Release 归档由最终报告记录**：本报告不写 XCTest 全绿、不写 archive 结果、
  不写最终包 SHA。
- **其它已知**：`ProviderDefinitionViews` 仍混少量硬编码中/英旁注；Bot 仅支持**字面量**
  fields/models/rules（计算型不覆盖）；JS 超时对极端动态代码有理论绕过；内核硬链接别名依赖
  fakefs link 或下次 invalidate 才可见；系统托管传输/部分 App 内部写（恢复/undo/sync/skills/
  Soul/MCP/浏览器缓存）不走 assistant 文件工具故不拦；回收站单条超上限保留、大文件恢复在后台
  worker（不再同步主线程但耗时可见）；全表 catalog 三语齐备（不符的仅扫描器转义假阳性）；
  Android/跨端未改；未进入 R20；未发布 GitHub Release。

## 9. 回退与版本

- 版本 **1.10.4 (18)**，bundle `com.openminis.app`；可用 R19.5 1.10.3(17) 及更早 TIPA 覆盖
  （同 bundle，数据自行备份）；不要用其它 bundle/未签名包覆盖。
- 代码回退点：R19.5 `r19.5-rc1`/`ee4af29`；R19.4 `r19.4-rc1`=535bf21；R19.3=7122277。
  R19.6 起点 `0c74052`，最终代码 HEAD `66778b6`（remote a732c78f；后续 docs/最终构建提交不参与编译）。
- 未发布 GitHub Release，无线上用户影响。


## 10. 中间候选记录（已被 §11 最终重建取代；以下保留为过程证据）

- 逐请求用量：AgentLoop 每个工具迭代把该次 `streamResult.turnUsage` 写到自己的 assistant raw（真实 activeEntryId 模型）；`StoredTokenUsage` 新增可选 `modelId`/`requestScoped`，`UsageLedgerAssistantRow` 读取并优先 in-blob 归因；N196 harness 增加单 turn 跨模型精确分桶/幂等/legacy 场景，source gate 真跑 PASS。旧式单行 aggregate 历史仍不可回溯拆。
- Anthropic `downscaleForAnthropic` 与 Agent `resizedImageData` 迁共享 NativeMediaImageCache bounded decode+lease（同步兼容入口），ImagePipelineRepro/ImageRealIosD harness 适配 gate PASS；远程视频当时 Range 未证明；后续最终代码已改 AVURLAsset/AVAssetImageGenerator 优先按需 range，见 §12。
- CloudKit App 发起手动/周期 send/fetch、zone CRUD、transport operations、MigrationEngine 查询/分页/fetcher 包 background network lease；CKSyncEngine 内部系统调度明确不可取消/计量。
- FileGuard hard-link alias：锁内 roots snapshot，host scan/reverse hook 在 alias 锁外用临时表，独立 rebuild mutex+TLS 防重入，generation 校验锁内 swap；失败保留旧表。
- P2 最终审计修复：deferred wakeup 不超时越过 Phase A，捕获 session 取消；搜索/历史只按稳定 id 去重不按内容误吞重复。
- **中间候选（非最终包）** run51829726296 SUCCESS：TIPA124,809,818 B SHA256 a8d94aaf…d8c840；随后又被设置闪退修复与远程视频最终代码取代，最终指标以 §11/§12/FINAL 为准。


## 11. 最终真机反馈：iOS16.0.2 左上角设置闪退（最终修复取代 §1 的根 closure 实现）

- 真机 `.ips`（1.10.4(18)/iPhone15,3/iOS16.0.2）主线程 EXC_BAD_ACCESS SIGSEGV，Swift libswiftCore `_gatherGenericParameterCounts`/`decodeGenericArgs` 递归至栈保护失败，触发在 SwiftUI AttributeGraph 更新。
- 根因：R19.6 的 `settingsNavigationRow` 用 `NavigationLink { settingsDestination(destination) }`，每行 Destination 泛型是整个嵌套设置 switch 巨型视图；iOS16 runtime 解构元数据递归溢出。早先"closure NavigationLink 持续高亮"实现不能用此方式。
- 最终修复 `66778b6`：根完全回归 R19.4 同一台 iPhone15,3/iOS16.0.2 已实际打开使用过的同形结构（非仅 R19.5 验收） `@State var navPath: [SettingsDestination]` + `Compat14PathStack(path:) { List ... } destination: { settingsDestination($0) }`；根行 `NavigationLink(value: destination)`，原生整行按压/高亮持续到 push；定义管理器已并入同一 `SettingsDestination.providerDefinitions` 枚举，无需第二 value 类型。
- 最终验证：run51853880910 Release SUCCESS（95 gate PASS，ARCHIVE SUCCEEDED errors0 warnings1417，audit exit0）；模拟器 run51852130377 SUCCESS 83 tests/1 device-only skipped/0 failures；TIPA124,810,445B SHA256 e6857f26…683e82。真机需最终复测。

## 12. 最终冻结版补充（R201 独立只读审计）

- 最终代码 `66778b6`（remote `a732c78f`）：设置根 `[SettingsDestination]` + `Compat14PathStack` 单例 destination 闭包，根行 `NavigationLink(value:)`；无 `NavigationPath()`/AnyHashable 运行路径，巨型 switch 不再逐行实例化。R19.6 内续作的逐请求用量、共享图片缩放、CloudKit App 调用租约、FileGuard alias 锁全部保留。
- 远程视频默认 `AVURLAsset`/`AVAssetImageGenerator` 在 `.network` lease 内按需 range；HEAD 条件验证也持租约，30s watchdog/取消 `cancelAllCGImageGeneration`；失败才兼容回退旧 URLSession 完整读取与临时本地取帧。
- R201 独立审计：全 Views closure NavigationLink 目标均为具体有限类型，无其它巨型/递归条件 switch 风险；按压样式/定义页 push/Background 行未见高置信回归；代码冻结，唯一未决为机主 iOS16.0.2 真机复测。
- 最终有效包：TIPA124,810,445 B SHA256 `e6857f26d611a4e732e9c75cd6efefdce558699e71bdea427f0eb0c72a683e82`；run51853880910 Release SUCCESS（95 gate PASS/errors0 warnings1417/audit exit0）；run51852130377 XCTest SUCCESS 83 tests/1 skipped(device-only)/0 failures。
