# Minis Pro R19.6（1.10.4 build 18）最终构建报告

> 本报告只记录真实 CI/本机独立审计结果；**真机验收由机主完成**，AI 不替代真机结论，不进入 R20。

## 1. 最终候选包

- TIPA：`deliverables/R19.6/MinisPro-R19.6-1.10.4-18-TrollStore.tipa`
- 大小 / SHA-256：**124,799,500 B**；**SHA-256 `546a0558b086d253cc1390b1f5e1fd3d8a0828febb14e39220e5045112a3661c`**
- unsigned IPA：MinisPro-R19.6-1.10.4-18-unsigned.ipa，**121,387,321 B**，SHA-256 `2ce23e8aefc351553b5c913e498755f0da352fd1dcf7728b481243f3f1cd84ce`
- bundle `com.openminis.app`；主程序 / Share / FileProvider / AgentWidget 版本均 **1.10.4 (18)**；minOS 主/Share/FileProvider 16.0、AgentWidget 16.2。
- 展开 `.app` 351,784,723 B；AOJIT 25 images 115,241,820 B、rootfs 3,984,116 B。
- 本地独立审计 `scripts/r17_package_audit.py --expected-version 1.10.4 --expected-build 18 --expected-min-ios 16.0 --min-aot-bytes 100000000` exit 0：版本 1.10.4 build 18 minOS 16.0；四 target 版本一致（AgentWidget minOS 16.2，Share/FileProvider 16.0）；AOJIT 115,241,820 B / rootfs 3,984,116 B 不变；展开 351,784,723 B；archive entries 305；localized resources 129；dSYMsInsideArchive=[]；主 Mach-O minOS 16.0.0；mainBinary 264,011,072 B。

## 2. 真实构建来源与证据

- GitHub Actions **run `51800659486`**，`r18-build.yml` workflow_dispatch，ref `r19.2/dev`。
- 编译源远端 commit **`353a3666a4a06f4c45e3a4410b4757fbce1d217a`**（对应本地代码提交 `a2250c2`；之后的 docs 提交不参与编译）。
- runner **1000000843** label `macos-26`；macOS **26.7.3 (25G342)** arm64；Xcode **26.3 (17C529)**、SDK 26.2、Swift 6.2.4、Go 1.25.5；native deps cache 精确命中（相同 HEAD deps），复用前次同代码依赖构建后重新编译/归档。。
- 端到端：Checkout → standalone gate **PASS（95 个日志全通过）** → 原生依赖缓存 exact hit/验证 → Release `ARCHIVE SUCCEEDED`（`xcodebuild.log` 2,829,285 B，`: error:` 0，`: warning:` 1412；warning 不写作 0）→ unsigned/TIPA 打包 → 静态核验 → 包审计 → 上传 artifacts 全部 success。
- `deliverables/R19.6/final-standalone-test-logs/`（COMMIT的完整95日志）：`SUMMARY.txt`: **Standalone gate aggregate result: PASS**，Timestamp (UTC): 2026-12-25T14:49:22Z；95 个 `.log` 全通过；Node: source contracts and pure-logic checks only; no device claim.
- harness 重点：R195ProviderDefinitionRuntimeTests（真实 JavaScriptCore；Bot fields/models/rules、配置持久化、rules/实例 hooks/超时/流式全 PASS）、R196TTYOutputQueueTests（宿主 C 真实编译执行有界队列）、R196N2WidgetSoulTests（提取发货代码真实 swift 执行）、VADBackendTests（Silero 定位/回退/构建接线 PASS）、R195FileGuardTests、FileGuardCoreTests、ProviderQuotaTests 等。
- test 日志源：run artifact digest 见 §6。

## 3. 本轮实现摘要（详细见 `R19_6_IMPLEMENTATION_REPORT.md`）

1. 新反馈①：Bot-parity 持久按压高亮（SettingsNavigationButtonStyle/Plain、settingsRowPressFeedback、destinations settingsNavigationResponse）；Background 行整行可点且高亮保持到 sheet 出现。
2. 新反馈②：AI 服务商底部定义入口从私有 value route 统一为根 `SettingsDestination.providerDefinitions` + `NavigationPath`，可直接推入；Bot 定义卡片/配置 UI 补齐。
3. Bot 完整定义引擎：fields/models/rules 字面量抽取、配置表单与持久化、typed ctx.config、models 注入 ProviderConfigStore、rules 原生应用、实例 headers/onRequest/onResponse/onStreamEvent；worker 硬超时隔离；中文错误。
4. 设置按压/本地化：剩余模型行/More Models/目的页审计；catalog 4588 三语，扫描 code_missing=0、interpolated_missing=0。
5. FileGuard：mmap/mprotect 共享写映射审查、硬链接 inode 别名、虚拟 fd 反查、unlinked fail-closed、device 预检展开加固、回收站限额/异步/事务恢复、edit 预检；C 设备库实际编译通过。
6. E1/E3/E4：有界 TTY 环形队列（2MiB/1MiB 高水位、主线程不阻塞、accepted 计数准确、C harness）；off-pool+lease 覆盖 rclone/Rootfs/backup；启动恢复/迁移预算 gate。
7. P2/P6/N2/VAD：远端分页与完整持久化消费者、稳定 compact anchor、deferred 加载顺序审计修复、搜索去重不再误吞合法同文消息；共享字节图片缓存/占位/事件刷新/导出/QuickTest/Soul/ShareExt off-main；用量账本 schema2 与递归子树、Widget actor/gate 隐私、Soul 稳定 hash 账本精准撤回；真实 RealTimeCutVADLibrary 包接入。

## 4. 测试与验证

macos-26（runner 1000000846）真实运行 `r17-unit-tests.yml` run `51806537721`（代码注意：该 run head `353a3666` 对应本地代码 `a2250c2`；之后 `018f749`/`0b1bb83` 仅修改 XCTest 文件，不改变 app 二进制）。xcodebuild 实际编译并运行 8 个选定套件：原有 7 套 **80 tests 0 failures**（R19DisplayHistoryPagingTests 10、BackupRestorePermissionTests 18、BackupJSONLStreamReaderTests 13、BackupMessageRoundTripTests 5、R17MessageWriteReliabilityTests 9、CommandTaskRegistryTests 10、HeavyResourceSchedulerTests 15）。新增 `VADBackendSelectionTests`：真实模型资源定位测试通过、缺资源回退 Energy 测试通过；`testFactorySelectsRealSileroBackendWhenLinked` 在模拟器因 MinisTests 与宿主模块重复静态链接 VADWrapper 实例化崩溃（ObjC duplicate class），已改为 `#if targetEnvironment(simulator)` 明确 XCTSkip 并保留真机分支；最终测试代码 `0b1bb83`（只改 XCTest，不改 app 二进制；资源从测试 bundle 定位、ObjC 重复静态链接的 Wrapper 实例化仅真机运行）随后 macos-26 run **`51818222582`**（查出的 remote head `241e1328` 仅含 docs，测试代码 `0b1bb83`）**SUCCESS：`Executed 83 tests, with 1 test skipped and 0 failures (0 unexpected)`；`** TEST SUCCEEDED **`**。原有7套80 tests全通过；VADBackendSelectionTests 3 tests中模型资源打包通过、缺资源回退 Energy 通过、真 Wrapper 实例化模拟器明确 skipped（device-only）。**2026-12-25T15:53:05–15:53:37 的 80 tests 全部通过是真实模拟器结果；VAD Wrapper 真机运行仍待验收。**

## 5. 仍未清零/未验证边界（必须如实）

- **真机未验收**：两条新视频对应交互、Bot 配置、FileGuard syscall/trash/mmap、P2 长会话、P6 滚动/刷新/完整性、Widget/Soul/真实 VAD 识别——均待机主按 `R19_6_真机测试步骤.md` 验证；CI/模拟器≠真机。
- **CloudKit `CKSyncEngine` 系统托管传输**尚未统一包 HeavyResourceScheduler 租约（系统拥有传输调度；手写 rclone/Rootfs/backup 已接）。
- **远程视频**仍整段下载后 AVAssetImageGenerator 取帧，未做 HTTP 范围/流式 poster。
- **图片预处理旧管线**：`AnthropicAgentProvider.downscaleForAnthropic` 私有缓存与部分 Agent 模型图片预处理未迁统一 NativeMediaImageCache（显示/预览/导出/QuickTest/Soul/ShareExt 已迁或等价收敛）。
- **单 assistant 行内混模型 token**无法拆分；按持久化行 modelId+tokenUsage 归因，混合不猜；需逐请求 usage 持久化才能彻底。
- **Bot 仅静态字面量** fields/models/rules；动态计算定义与第三方私有 API 不能保证原样执行；JS 极端动态代码对超时隔离有理论上限。
- **FileGuard 边界**：设备文本预检无法穷尽任意脚本/运行时构造，依赖 fakefs 兜底；硬链接别名需 fakefs link 或 invalidate 才可见；部分 App 内部非 assistant 写不归 FileGuard；回收站事务/异步已改但仍需真机大文件验证。
- WidgetKit/Intents 真机刷新与隐私、真实 VAD 模型加载质量、真机性能收益需实测；Android/跨端未改；未发布 GitHub Release。

## 6. 产物与校验

GitHub artifact digest（下载校验一致）：packages `sha256:a273a05aa0802e6cb9484967105fff8e45e02d56ccc4f3c3e21e3f481c2d777a`（244,674,299 B）；dSYMs `sha256:85c819687fbf9fe25fd3e22913c794adf8e71d3fbca330302a3e31e22be996e8`（46,829,203 B）；xcodebuild-log `sha256:6bf67a06a6713e62480185bce699876ad500d71cbad33998c0d0b4427b8dc8ed`（177,783 B）；standalone logs `sha256:6c7399687180a5d338a8df560cbb3b5a2fb1449d97a1b4ca223eb2918c73fa57`（98,922 B）。

交付目录 `deliverables/R19.6/`：TIPA、unsigned IPA、package/、dSYMs(.zip+目录)、xcodebuild-log、final-standalone-test-logs(95)、independent-audit.json/.stdout.txt、github-packages.zip、全源码/轻量源码 zip、README.txt。

对比 R19.5 TIPA 114,397,088 B：+10,402,412 B（约 +9.09%），主要来自真实 RealTimeCutVADLibrary/ONNX 资源与 VAD 后端；AOJIT/rootfs 不变。不是性能收益指标。

## 7. 回退

- 新包 1.10.4(18) 同 bundle `com.openminis.app`，可用 R19.5 1.10.3(17) 或更早同 bundle TIPA 覆盖（数据先备份）；不要用其它 bundle/未签名包覆盖。
- 代码：R19.6 代码提交 `a2250c2`（本报告 docs 提交随后）；R19.5 tag `r19.5-rc1`/代码 `ee4af29`；R19.4 `r19.4-rc1`=535bf21。
- 未进入 R20；未发布 Release。
