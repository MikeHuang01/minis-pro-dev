# Minis Pro R19.2（1.10.0 build 14）最终构建报告

> **结论：真实 macOS CI 已成功产出可安装候选 TIPA（1.10.0 / 14），source gate
> 全部通过、Xcode Release `ARCHIVE SUCCEEDED`、独立本地包审计通过。仍待机主在同一台
> iPhone 上真机验收；存在明确实现边界（§6），不能把 CI/静态审计写成真机通过。**
> 本轮未进入 R20，也未发布 GitHub Release。

## 1. 最终候选包

- 文件：`deliverables/R19.2/MinisPro-R19.2-1.10.0-14-TrollStore.tipa`
  （与 `package/MinisPro-TrollStore.tipa` 字节一致）
- 大小：**114,313,181 B**
- SHA-256：`efaca6fa4ed4e2683d756b5c92b0b0d5fc9f881ecd10d8eda1e8ea7919988006`
- bundle：`com.openminis.app`；`CFBundleName = Minis Pro`
- 版本：**1.10.0 (build 14)** 主程序 / Share / FileProvider / AgentWidget 全部一致
- 最低系统：主程序 / Share / FileProvider **16.0**；AgentWidget **16.2**
- 主 Mach-O LC_BUILD_VERSION：minos 16.0.0，sdk 26.2.0，platform 2 (iOS)
- `dsymInsideArchive = []`；dSYM 单独留存，不混入安装包。
- unsigned IPA：`MinisPro-R19.2-1.10.0-14-unsigned.ipa`，110,913,002 B，
  SHA-256 `f7358f7667107e15f2e2479aa9cd669b9be62330efc8fc983b3411bfc0093d3f`。

## 2. 构建与验证来源

- GitHub Actions **run `51547328516`**（`r18-build.yml`，workflow_dispatch，
  ref `r19.2/dev`），云端 head_sha **`650dd9c342baefa2c78a39e9c5c6a356d8b32a12`**
  （本地提交 `89e839f` 的内容；含 16:24 闪退修复。其后 `c4049a63` 仅修正两条
  XCTest 旧断言/文档，app 源码与本包相同）。
- runner **`1000000701`**，`macos-15`（macOS 15.8.3 arm64）；Xcode **26.3 (17C529)**，
  SDK **26.2**，Swift **6.2.4**，Go **1.25.5**。
- 作业步骤全部成功：standalone source gate **PASS** → Xcode Release
  **`** ARCHIVE SUCCEEDED **`**（xcodebuild.log 2,752,816 B，`: error:` 计数 0）
  → unsigned IPA/TIPA 打包 → 静态验证/审计 → 上传成功。
- 本地独立审计（`scripts/r17_package_audit.py --expected-version 1.10.0
  --expected-build 14 --expected-min-ios 16.0 --min-aot-bytes 100000000`）exit 0，
  结果见 `deliverables/R19.2/independent-audit.json`：
  - AOJIT ABI `c7e70f43` / 25 images / 段 **115,241,820 B** 完整；
    rootfs **3,984,116 B**；`dsymInsideArchive=[]`；展开 **328,891,680 B**。
  - 299 文件条目、70 sections、60 commands、29 Bonjour、129 localizations；
    6 shell frameworks / FFmpeg / Rclone 保留。
- 最终源码在 R19 `d45c29d` 之上共 113+ 文件改动（含新增 28 个文件）；新增/变更
  文件与 pbxproj 已随提交入库。版本号全部改为 1.10.0 / 14，source gate 与审计
  期望同步。

### GitHub artifact digest 与本地 SHA-256 核对

| artifact | GitHub artifact id | 大小 (B) | SHA-256（本地下载 = API digest） |
|---|---:|---:|---|
| packages（含最终 TIPA/unsigned/audit/metadata） | 17754537032 | 223,906,989 | `8699158c9b37fc457a69f9619900ab0de1a6833d62edcdd6c5c29cc767c6c415` |
| dSYMs | 17753199347 | 46,228,295 | `2f95e742b2fc4843f0792be854b325185d806fc53d84fe9791aa06f69c6c872c` |
| xcodebuild-log | 17753603789 | 172,477 | `b3d4adebdb1396af8e22fae8d11df5c5e38e7f1dd2c623362add5cdf81ee3777` |
| standalone-test-logs | 17751189417 | 76,700 | `145b04f8e3eebe3046690699b39eae092bcff9328d5f94c4e9a1a9d99fed5b69` |

以上 zip 与解压目录保存在 `deliverables/R19.2/`；`ZipFile.testzip()=None`。

源码分发包（本地提交 `9bd976b`，tag `r19.2-rc1`）：

- `MinisPro-R19.2-1.10.0-14-source.zip`：129,455,551 B，5,578 条目，
  SHA-256 `25df0f266094daedc84c221d239cce612ecb4439713df8fce8d71809fdcd7fce`。
- `MinisPro-R19.2-1.10.0-14-source-iOS-light.zip`：108,324,799 B，4,385 条目，
  SHA-256 `428dbc93e541f3dc743bdfda71f4153d14cc15511d36a70a251bb612bf9c4363`。
- 两者 ZIP CRC `None`；轻量包排除 `ci-source/feature.patch` 与 `src/android`，
  保留设计源/iOS 源码/模型/tokenizer/本地化/扩展。

### 独立静态/纯逻辑验证

- source gate 汇总 `SUMMARY.txt`：**Standalone gate aggregate result: PASS**
  （2026-12-24T08:41:14Z），81 个日志中失败计数 0；新增
  `R192QuickLookShareCrashTests` 5 条契约全部 PASS。
- 重点通过：`PriceCatalogTests`、`UsageMetricsVectorTests`（1685 断言）、
  `R192UsageLedgerTests`、`R192LaunchBudgetTests`、`R192SchedulerFairnessTests`、
  `R192SkillFilePagingTests`、`R19DisplayPagingWiringTests`、
  `R19MessagePartsUpdateRetryTests`、`ContextUsageHintTests`、
  `FileGuardCoreTests`（57 checks）、`R15UIFixesTests`、`R15HistorySummaryTests`、
  `R18BackgroundStatusPolicyTests`、`SkillSettingsNavigationInvariantTests`、
  `ComposerThinkingControlTests`。
- **XCTest（模拟器）**：macos-26 **run `51558532825`（head `c4049a63`）SUCCESS**：
  **Executed 80 tests, with 0 failures (0 unexpected); `** TEST SUCCEEDED **`**
  （1.496 s）。7 套件：BackupJSONLStreamReader 18、BackupMessageRoundTrip 13、
  BackupRestorePermission 5、CommandTaskRegistry 9、HeavyResourceScheduler 10、
  R17MessageWriteReliability 15、R19DisplayHistoryPaging 10，共 **80 项全通过**。
  artifact `17758608013`，678,799 B，SHA-256 `3986e19ec275092c8ffab68cf5a1e3c74c9566473f4828c3e8a13be9017eed9a`；
  保存为 `deliverables/R19.2/final-xctest-51558532825.zip`（内部 `xcodebuild-unit-tests.log`）。
- 过程说明：macos-15 首跑 `51538416870` 因该 runner 模拟器运行库缺
  `libswiftWebKit.dylib`，测试宿主未加载（不是断言失败）；改 macos-26 后首跑
  `51544827609` 实际执行 80 项、78 项通过，2 项是 R19.2 新加入、此前从未运行过的
  XCTest 旧断言/实现不一致（`belongsToJob("job-abc-next-123", jobId:"abc-next")`
  实际是该 job 的合法 slot；`testReleaseIsIdempotent` 在 limit=2、只持有 1 个 lease
  时错误期待第三个 acquire 排队）。已在 `c4049a63` 修正为正确语义并加入 release b
  后 c 仍占一格的断言；未删测试、未放宽生产逻辑，最终重跑全绿。
- 另：首次 macos-15 run `51538416870` 因该 runner 的模拟器运行库缺
  `libswiftWebKit.dylib`，测试宿主未加载（不是断言失败），故 XCTest 以
  macos-26 为准。

## 3. 本版改动摘要

完整实现记录见 `R19_2_IMPLEMENTATION_REPORT.md`。核心：

1. **Skills `SKILL.md` 闪退**：独立 UIKit 只读分页（2000 字符/页，首次
   `viewDidAppear` 后渲染），>100,000 UTF-16 只读；≤100,000 才进入受控
   `UITextView` 编辑器（脏状态/Save/错误 alert/返回确认）；面包屑与回归契约同步。
2. **全局 Token 用量**：今天/7天/30天/全部，总 Token/不含缓存/日均/活跃天数、四桶、
   命中率、纯 SwiftUI 柱图、按服务商/模型/Top8+Other；会话 `TokenUsageSheet`
   保留 Pro 详情并全部本地化；`PriceCatalogStore` 自定义 > live(models.dev) > seed，
   last-good 缓存/TTL/刷新/脱敏；价格设置页。
3. **AI 服务商定义文件（自研 JS 运行时）**：`onRequest` 请求改写（url/method/headers/
   body）、日志/trace/脱敏、导入/URL/剪贴板/模板/启用/关联/删除；接入 OpenAI
   Chat/Responses、Gemini、Anthropic OAuth/EagerStreaming。**仅 onRequest，无
   fetch/onResponse/流式响应、无执行硬超时**。
4. **Soul「你」/分享联系人/导出**：显示名/称呼/头像、分享面板联系人 donation；
   聊天右上 Export JSON/Plain text，复用现有导出与 Minis Bot 样例血统。
5. **文件删除保护**：iSH syscall 级 unlink/rmdir/rename-over 拦截 + 设备 shell
   预检 + 主线程确认 + 记住命令 + 设置；默认保护 shared/memory/skills/mcpServers，
   workspace 默认关，挂载默认开。**无回收站，不拦原地写入**。
6. **主屏对话小组件**：新增 ChatsWidget（small/medium），默认隐藏正文；
   snapshot 管线/隐私 scrub/代际防旧写/15s 限频/原子写。
7. **点击反馈与胶囊**：设置/侧栏行、胶囊、slash 菜单按压态只改透明度不缩放；
   「最大」胶囊高度 34pt、文字图标不变。
   8. **R17–R19 欠账**：D1 失败保留/重试、P2 DB keyset 分页与 V3 首屏/上滚接线、
   E1 预算接线、E3 租约扩展、N2 持久账本、E4 spool、E2 检查点/恢复/低耗、通知取消、
   C1/C2 最小清理。边界见 §6。
9. **16:24 新闪退（1.9.0 build 13 用户日志）**：诊断 ZIP 中多次崩溃均为系统
   ShareSheet 的 AirDrop 活动图标在 SharingUI→MobileIcons/CoreImage 渲染时
   EXC_BAD_ACCESS；日志显示当时正在 SwiftUI Quick Look 预览（QLRemotePreviewCollection），
   其系统 Share 按钮绕过 R19 的 `MinisSharePolicy` AirDrop 排除。本版 iOS<16.4
   改为自托管 `QLPreviewController` + 自有 Done/Share（Share 走 MinisSharePolicy），
   iOS>=16.4 保持原生 `.quickLookPreview`；新增 `R192QuickLookShareCrashTests`。
   崩溃日志同时记录设备注入了第三方 tweak dylibs；此修复仅覆盖 Minis 内预览。

## 4. 本地化

- 73 个 usage/price 新键（en + zh-Hans）已追加；新增文件保护/Widget/Soul/导出/
  Provider 定义等中文源串及英文、繁体补齐；`Plain text`、`File Deletion Protection`
  等已入 catalog。会话 Token 页原英文硬编码已替换为 `LKey/AppLocalized`。
- 动态状态/错误描述仍有部分未全量本地化（见实现记录 §4），需真机逐页核对。

## 5. 真机验收

见 `R19_2_真机测试步骤.md`。最高优先级：大 `SKILL.md` 打开/编辑/保存不崩；
随后是全局/会话用量、价格刷新、Provider 定义、Soul 联系人/导出、删除保护、
Widget 隐藏正文、按压反馈/胶囊、D1/P2/E1/E3/N2/E4 回归。

## 6. 仍未清零的实现边界（诚实披露）

- **真机未验收**：CI 成功 ≠ 真机通过；R19 旧包与 R19.2 新包均需机主验证。
- **ProviderDefinition**：仅 `onRequest` 请求改写；无宿主 fetch/onResponse/流式
  响应；无 JS 执行硬超时/资源隔离；安装语法验证会执行顶层代码；一个 provider
  只走第一个 enabled 关联定义；脱敏仅覆盖原始 credential 值；不能原样兼容 Bot 全部定义。
- **P2**：DB keyset 读层/V3 首屏有界/上滚 DB 页已接，`vm.messages` 与 `loadSession`
  仍保留全量模型历史；首屏**解码**峰值未完全下降；stream/compact 重载清页重读。
- **E1/E3**：Marketplace 按需加载未改启动预取；非全部媒体解码/配额刷新/备份上传
  下载网络层套租约；核心聊天/恢复/迁移不套预算。
- **E4**：spool 保留字节/内存上限，但不是严格生产者背压；同步 I/O 与极端磁盘增长
  风险仍在。
- **N2**：从未有快照的 run 无账本行；不随父 session 删除；跨模型 run 只记一个 model id。
- **E2**：无新交互恢复 UI；低电量以 LPM/thermal 为准，不读具体电池百分比。
- **FileGuard**：device/builtin 文本预检可被变量/glob 间接绕过（iSH syscall 拦截
  仍生效）；不拦 `>`/truncate/cp over/dd/file_write/file_edit；无回收站。
- **Widget**：running/unfinished/unread 状态简化；无真机 WidgetKit 验证；snapshot
  写入有 actor/主线程开销待测。
- **Soul**：分享面板联系人实际显示受系统缓存影响；关闭时 `INInteraction.deleteAll`
  清除 App 全部 donated interactions（当前仅此一处 donation）。
- **C1/C2**：仅最小安全清理；VAD 仍关闭；Compat 未全量删除；`setCachedHeight` 等保留。
- **旧 standalone**：`ProviderQuotaTests` 独立 harness 原本缺
  `NetworkSessionFactory`/旧 UI 断言，未放入新 gate 列表，未声称通过；不把它当作
  R19.2 回归失败或已修复。
- 价格/费用仅估算显示，不改变计费/上下文/压缩；未知价显示 `—`。

## 7. 回退

- 新包版本 1.10.0 (14)，bundle 与 R19 相同；回退可在机主真机用已保留的 R19
  1.9.0 (13) TIPA 覆盖安装（旧数据备份自行保留）。不要用未签名/不同 bundle
  的包覆盖。
- 代码回退点：R19 本地 tag/提交 `d45c29d`；R19.2 新 tag `r19.2-rc1` 指向最终提交。
- 本轮未发布 GitHub Release，无线上用户影响。

## 8. 结论

R19.2 已产出可安装候选包并通过真实 macOS Release 构建、source gate 与独立静态
审计；未进入 R20。请机主按真机测试步骤验收；§6 边界不得在后续汇报中省略。
