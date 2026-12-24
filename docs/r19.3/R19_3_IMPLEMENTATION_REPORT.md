# Minis Pro R19.3（1.10.1 build 15）实现记录

> 范围：只处理 R19.2 真机反馈与 R17–R19 欠账复核，不进入 R20。
> 真实编译、XCTest、打包与独立审计证据见 `R19_3_FINAL_BUILD_REPORT.md`；
> 真机步骤见 `R19_3_真机测试步骤.md`。本文件所有“已修复”只代表代码已落盘并
> 通过 source gate/真实编译（以最终报告为准），**不等于真机已通过**。

## 1. 用户 R19.2 真机反馈（18:05–18:26）

### 1.1 AI 服务商定义文件页卡死（1.10.0/14）

- 证据：`crash-20261224-180505.log` 报 `FOREGROUND CRASH (SIGKILL)`；最后
  heartbeat 主线程 HangDetector 连续报 `MAIN HANG 27419ms`（约 27 秒），栈顶在
  SwiftUI 注册通知/布局。`Minis-crash-diagnostics-20261224-182506.zip` 中
  18:04:33 启动、18:05:05 被杀；应用日志无任何 ProviderDefinition 运行记录，
  说明卡在页面构建阶段，不是导入脚本执行。
- 根因（代码级确认）：`ProviderDefinitionViews.swift` 的 `reload()` 同时执行
  `definitions=…; entries=…; refreshId=UUID()`，而视图挂了 `.id(refreshId)`；
  `onAppear { reload() }` → 新 UUID 改变视图身份 → 重建后再次 `onAppear` →
  再生成 UUID … 主线程无限重建循环。新增的页面在真机上一进入即死循环。
- 修复（R19.3）：删除 `refreshId` 与 `.id(refreshId)`，`reload()` 只更新两个
  snapshot 数组，保持视图身份稳定；保留 onAppear 刷新和所有增删启用后的 reload。
  新增 `R193ProviderDefinitionHangTests` 锁住“刷新不得更换 identity”。
- 说明：真实 CI source gate 已运行并通过该回归；最终真机需重测点击进入、返回、
  导入模板/文件/URL/剪贴板、关联、开关等全路径。

### 1.2 Soul「你」界面与 Minis Bot 对齐

- 用户截图：Bot 页面在「标识」卡后，单独一张卡只有“在分享面板中显示为联系人”
  开关，说明文字在卡外；「你」卡内是“头像（右值 未设置）/ 显示名称（右占位 可选）/
  称呼（右占位 可选）”三行，说明在卡外。Pro R19.2 把 Toggle、说明、大号蓝色头像
  按钮、两个 TextField 塞在同一个「你」卡里。
- 逆向证据（`.tmp/minisbot-plan/recon/loc_zh-Hans.json`、`loc_zh-Hant.json`、
  `strings_swift5_reflstr.txt`）：Bot `SoulSettingsView` 字段有 `__userName,
  __userCall, __userIcon, __shareContactOn…`；其本地化键包括 `Identity` 标识、
  `You` 你、`Show as a contact in the share sheet`、`Picture` 头像、`Not Set`
  未设置、`Display Name` 显示名称、`Call Me` 称呼、`Optional` 可选，以及两段
  长说明（见下）和 `Choose Emoji`、`Choose Image…`、`Remove Picture` 等。
- R19.3 改动（`Views/Settings/SoulSettingsView.swift`）：
  - 将分享联系人 Toggle 移到独立的 `shareContactSection` 单行卡片，footer 使用
    Bot 原文：*Your assistant appears at the top of the system share sheet with this
    name and picture. What you share there is only filled into a chat and is not sent
    until you tap Send. After you turn this off, iOS may keep showing it for a while.*
  - 「你」改为三行 `CompatLabeledContent` 卡片：头像行右侧显示缩略图/emoji 或
    `Not Set`（未设置）并保留 chevron；显示名称与称呼各为左侧标签 + 右侧
    `TextField`（占位 `Optional`/可选），不再显示大蓝头像按钮或大段前导文字。
  - 「你」footer 使用 Bot 原文：*Call Me is sent to your chosen model provider
    with every chat so the assistant can address you. Your picture stays on this
    device, in iCloud and in backups, and is never sent to a model.*
  - 头像选择菜单采用 Bot 文案：标题 `Your Picture`、`Choose Emoji…`、
    `Choose Image…`、`Remove Picture`；说明采用 Bot 原文 *Any image works. You
    choose the square to use, and it's shown as a circle.* 保留全部 emoji/照片/移除、
    名称/称呼自动保存、shareSheetContact 写入、脏状态保存草稿和可访问性。
  - 新增 8 个本地化 key（en + zh-Hans + zh-Hant；zh 取自 Bot 本地化表）：
    `Call Me`, `Not Set`, `Picture`, `Your Picture`, `Remove Picture`,
    `Any image works. You choose the square to use, and it's shown as a circle.`，
    以及两段 footer 原文。
- 边界：顶部助手图标/名称预览卡沿用 Pro 现有 `previewCard`（已有圆形图标与铅笔
  徽标、名称/风格），未重写其逻辑；截图对比主要集中在「你」区与说明布局。

### 1.3 环境变量导入文件 / 粘贴（对标 Minis Bot）

- 逆向证据：Bot 类型 `EnvVarImport`, `EnvVarImportPreview`, `EnvVarExport`,
  `EnvVarExportSheet`；`EnvironmentVariablesView` 状态含 `__importPreview,
  __showingImportFile, __importMessage, __showingExport`。本地化键确认：
  `Import Variables`, `Paste .env or JSON text here, or choose a file.`,
  `No variables found. Use one KEY=VALUE per line, or a JSON object.`,
  `Overwriting keeps each variable's note and its on/off switch.`,
  `Some variables were not imported:`, `Imported: %@ added, %@ overwritten, %@ skipped`,
  `Import %lld Variable(s)`, `Overwrite`, `New`, `Invalid name`, `Invalid value`,
  `The file has more than 500 variables.`, `More than 500 variables in one file.`,
  `There is no text to import.` 等。
- 新增纯 Foundation 解析器 `EnvVarImportParser`（位于 `Shared/EnvVarStore.swift`
  的 `// BEGIN EnvVarImport…END`，可独立编译）：
  - 支持 dotenv：每行 `KEY=VALUE`、可选 `export `、`#` 注释/空行、单引号原样、
    双引号与常见转义、未加引号值里的 `#`（仅“空白后 #”视为行尾注释）、值内 `=`。
  - 支持 JSON：对象 map `{"KEY":"value"}`（string/number/bool）、嵌套
    `{"value":…,"note":…}`、包装 `{"variables":[…]} / {"entries":[…]}`、顶层数组
    `[{"key":…,"value":…,"note":…}]`、`{"env":{…}}`。
  - key 去空白并大写（与 EnvVarStore 一致），必须 ASCII 字母开头后接字母/数字/
    下划线；值必须非空且由 EnvVarStore 可保留的 printable ASCII 或 tab 组成
    （避免 Store sanitizer 静默吞掉内容）。无效行不丢弃文件其他行，作为
    `invalidName`/`invalidValue` 返回给预览并计入 skipped。同一输入重复 key 以最后
    一个有效值为准。每份输入上限 500 条（否则 `tooMany`），空输入
    `emptyText`，纯注释/无有效变量 `noVariables`。
- UI（`Views/Settings/EnvironmentVariablesView.swift`）：
  - 顶部栏改为与 Bot 图4一致的 `+`、导入图标 `square.and.arrow.down`；
    点导入弹 Menu：“粘贴”（`doc.on.clipboard`）与“选择文件…”（`doc`）。
  - 粘贴读取 UIPasteboard 文本；选择文件用 `.fileImporter`（支持任意扩展名/.env）
    并正确 start/stopAccessingSecurityScopedResource、逐块读取上限 1 MB（避免
    大文件占用内存）、UTF-8 解码；空/超限/不可读用 “Cannot Import” 弹窗，不写日志。
  - 两者进入同一个 `EnvVarImportSheet` 预览：导航标题“导入变量”，左 Cancel，右
    “导入 N 条”；有效行列出大写 key + 掩码值 + “新增/覆盖”徽标；无效行列入
    “部分变量未能导入：”并标“名称无效/值无效”；footer 说明覆盖保留备注与开关。
    预览阶段不写 Store/Keychain。
  - 点导入后：已存在 key 用 `EnvVarStore.update(id:key:value:note:nil)` 原 id 覆盖，
    保留原备注与启用/停用状态；新 key 用 `add` 走 Keychain→列表→同步 dirty 标记。
    关闭预览后弹结果：“已导入：新增 X，覆盖 Y，跳过 Z”（中文按 Bot 译文）。
- 新增 15 个本地化 key（en + zh-Hans + zh-Hant）。
- 新增 `R193EnvImportTests`：source gate 在 macOS 真实 `swift` 子进程抽取生产
  `EnvVarImportParser` 编译并执行 25+ 条断言（dotenv/JSON/错误/500 上限），已通过。
- **未做**：Bot 的“导出变量/分享导出”功能（本次用户只要求导入文件）。因此 Pro
  顶部没有加入 Bot 截图右侧第三个导出图标；若下轮要求完整导出可另做。

### 1.4 点击深色按压反馈仍“没有”

- 用户给出 12.36s、592×1280、370 帧（29.92fps）新录屏
  `0a4b000c1b12b6d77b2ec6e412d69874.mp4`。逐帧分析（`.tmp/press-new/n001..n370`）：
  视频是 Minis Bot 设置页滚动与进出子页/模态的演示；没有看到原 70a9 视频中
  持续 0.7s 的单行纯色高亮帧。但原视频实测按压反馈确实存在：行背景变为
  ≈RGB(202,201,208)，按下 1 帧内到位、保持，松手约 0.12s 淡出，无缩放/位移。
- Pro 现有实现（R19.2）：`SettingsNavigationRowButtonStyle` 已在 `isPressed`
  时用 `Color.primary.opacity(light 0.20/dark 0.15)`；共享
  `PressHighlightButtonStyle` 用于思考强度/模型胶囊/slash；会话行
  `SessionRowPressStyle` 同样 0.20/0.15。但存在两个可见性问题：
  1. `.animation(.easeOut(duration:0.12), value: isPressed)` 对按下和松手**对称**
     做动画；按下后要 0.12s 才到达全深度，不是 Bot 的 1 帧即到；
  2. 设置根列表 `appendSettingsDestination` 故意禁用推入动画；按钮 action 在松手
     瞬间立即入栈，把按钮连同 `isPressed` 状态一起换掉。普通快速点击时，按下
     高亮刚起步/刚结束就被推页替换，所以肉眼等效“没有深色阴影”。
- R19.3 修复：
  - `PressHighlightButtonStyle`、`SettingsNavigationRowButtonStyle`、
    `SessionRowPressStyle` 的动画改为 `(isPressed || reduceMotion) ? nil :
    .easeOut(duration:0.12)`：按下立即全色、松手 0.12s 淡出（Reduce Motion 仍瞬切）。
  - `SettingsSheet` 新增 `heldSettingsRowID`：点按松手后先将该行保持为深色
    0.20/0.15 持续 0.12s，再 `pushSettings(destination)`；期间拒绝重复点击防止
    双入栈。外部 `.overlay(...).allowsHitTesting(false)` 不抢手势；原有
    `SettingsNavigationRowButtonStyle` 的 isPressed 分支继续负责按住期间的高亮。
  - 保留按钮/胶囊既有布局和 34pt 高度；无缩放、无布局抖动。
- 新增 `R193PressFeedbackTests` 锁住非对称动画、0.12s 保持、防双击和按下时定色。
- 边界：新录屏未显示 Bot 单行高亮帧，以上按压数值以原 70a9 视频像素实测为依据；
  深色模式亮度系数（0.15）与原方案一致；真机仍需肉眼确认反馈强度与时续。

## 2. R17–R19 计划欠账复核（供最终报告整理）

- 已落盘并有真实证据：D1 失败保留/本地重试（含独立 UI）；D5 消息主路径+其余
  JSONL 类别有界 reader；P1 body-free 指纹；P3/P4/P5-P6 策略与接线；N1/N3；
  P2 DB keyset 分页读取 + V3 首屏 boundedFirstScreenStart + 上滚 DB 页（R19.2）；
  N2 持久账本；E1 LaunchTaskBudget 的模型自动刷新/voice 预取/聊天前后台信号；
  E3 网络/文件解码租约扩展；E4 spool；E2 检查点/低耗/通知；C1/C2；以及
  R19.2 新功能（用量/价格、Provider 定义、Soul/导出、文件保护、Widget、按压）。
- 仍不是“全部理想化边界清零”的项目（最终报告须保留诚实披露）：
  1. P2 首屏/模型历史仍未完全分离：`loadSession` 仍先 `loadMessages` 全量给模型
     历史，V3 只把显示窗口有界并上滚读 DB；**首屏解码峰值未真正下降**。
  2. E1/E3/E4 仍是已设计范围覆盖：E1 非所有后台任务都套预算；E3 非所有媒体/
     网络/配额路径都持有租约；E4 terminal spool 是内存上限+临时文件缓冲，不是
     对生产者的严格背压，极端磁盘增长/主线程 I/O 风险仍在。
  3. ProviderDefinition 仅 `onRequest` 请求改写，无宿主 fetch/onResponse/流式
     响应、无 JS 执行硬超时/资源隔离（新发现：定义页卡死不是它，但限制仍在）。
  4. 文件保护预检可被变量/glob 绕过（iSH syscall 拦截仍生效）、不拦原地写入、
     无回收站；Widget running/unfinished/unread 简化；Soul Contact 依赖 Intents
     系统缓存，关闭时 deleteAll；C2 仅最小清理，VAD 保持关闭。
  5. 真机验收（iPhone15,3 / iOS16.0.2）：R19.2 与 R19.3 的新交互/崩溃修复均需
     机主实测，CI/XCTest 不等于真机通过。
