# Minis Pro R19.6（1.10.4 build 18）最终构建报告

> 真实 CI Release/独立审计/模拟器 XCTest 均成功；**真机验收由机主完成**，AI 不替代真机结论，不进入 R20。本包是在 R19.6 内整合独立审计修复和残余边界后的最终重建候选。

## 1. 最终候选包（重建后，取代较早候选）

- TIPA：`deliverables/R19.6/MinisPro-R19.6-1.10.4-18-TrollStore.tipa`
- 大小 / SHA-256：**124,810,445 B**；**SHA-256 `e6857f26d611a4e732e9c75cd6efefdce558699e71bdea427f0eb0c72a683e82`**
- unsigned IPA：`MinisPro-R19.6-1.10.4-18-unsigned.ipa` **121,397,528 B**，SHA-256 `788eaacc12c5b6c09bf7b6d6140e7658c44aec877e209a939a9e3c06f863ebef`
- bundle `com.openminis.app`；主程序 / Share / FileProvider / AgentWidget **1.10.4 (18)**；minOS 主/Share/FileProvider 16.0、AgentWidget 16.2。
- 展开 `.app` **351,800,965 B**；AOJIT 25 images **115,241,820 B**、rootfs **3,984,116 B**；archive entries 305，localized resources 129，mainBinary 264,027,312 B，dSYM 不在包内。
- 本地独立审计 `scripts/r17_package_audit.py --expected-version 1.10.4 --expected-build 18 --expected-min-ios 16.0 --min-aot-bytes 100000000` **exit 0**（independent-audit.json/stdout）；四 target 版本一致，AOJIT/rootfs 不变。

## 2. 真实构建来源

- GitHub Actions **run `51853880910`**（`r18-build.yml` workflow_dispatch，ref `r19.2/dev`）**SUCCESS**。
- 编译代码 remote commit **`a732c78f5f20666fa7caf712f698a7c41863136d`**（对应本地代码提交 `66778b6`；其后仅 docs）。
- runner **1000000863**，`macos-26`，macOS 26.7.3 (25G342) arm64 / Xcode 26.3 (17C529) / SDK 26.2 / Swift 6.2.4 / Go 1.25.5。
- `deps/ish/fs/fake.c` 的硬链接锁审计修复改变依赖哈希，native deps 实际重建（LAME/FFmpeg/iSH/rootfs/Rclone/AOJIT 全部成功）→ Release 编译/归档。
- standalone gate **PASS，95 个日志全通过**（SUMMARY UTC 2026-12-25T22:00:18Z）：真实 JavaScriptCore Bot 全功能 harness、真实 C 编译运行 TTY 队列、N2 单 turn 跨模型用量可执行场景、FileGuard/ProviderQuota/VAD 等。
- Xcode **`** ARCHIVE SUCCEEDED **`**，`xcodebuild.log` **2,831,305 B**，`: error:` **0**，`: warning:` **1417**（不称 0 warning）；unsigned/TIPA 打包、静态核验、包审计、上传全部 success。

## 3. 真实模拟器 XCTest

- 与最终构建并行：run **`51852130377`**（macos-26，runner 1000000896，测试代码 a732c78f 同最终代码）**SUCCESS**。
- 日志实测：`Executed 83 tests, with 1 test skipped and 0 failures (0 unexpected)`；`** TEST SUCCEEDED **`。
- 原有 7 套 **80 tests 全通过**；`VADBackendSelectionTests`：资源在测试 bundle 定位通过、缺资源回退 Energy 通过；`testFactorySelectsRealSileroBackendWhenLinked` 在模拟器 **明确 XCTSkip**（RealTimeCutVADLibrary 静态产物同时链入 Minis host 模块和 XCTest 以解析模块；重复 ObjC/C++ 类实例化仅在模拟器会 abort，真机保留运行分支）。真 VAD 模型推理质量仍待真机。
- 此前最终验证 run `51818222582` 在旧二进制 a2250c2 也 **SUCCESS 83 tests / 1 skipped / 0 failures**；重建后的 run `51833655358` 再次全通过。

## 4. 相对较早候选追加的独立审计与残余修复

1. **TTY 写入报告真实接受字节**：`ISHKernel.m` `ish_tty_write` 返回有界环实际 `accepted`（>2MiB 截断时不再虚报 len），日志带 dropped 计数。
2. **P2 加载顺序竞态**：deferred ensure 轮询不再 400×25ms 超时抢跑仍在 Phase A 的 `loadSession`；绑定捕获 session id 等 Phase A 完成，切换会话取消唤醒。搜索/历史合并 live-only 行只按稳定 id 去重，不再用 role/content/block 数误吞合法重复消息；R194 harness 更新。
3. **FileGuard 硬链接锁**：alias rebuild 先锁内快照 roots，host 遍历/反向 hook 在 alias mutex 外写入临时表，独立 rebuild mutex+TLS 防重入，完成后锁内 generation 校验再 swap；失败保留旧完整表；set/invalidate 正确换代释放。
4. **CloudKit App 发起路径租约**：CloudSyncEngine 手动/周期 CKSyncEngine send/fetch、zone 查询/删除；ICloudSharedZoneTransport 启动/force fetch/分页 query/zone CRUD/CKModifyRecordsOperation 回调期持有；MigrationEngine safeguard query/fetcher/zone 查询删除均包 background network lease。明确边界：CKSyncEngine 内部后续系统后台调度不能被 scheduler 取消/计量，delegate callback 不持租约。
5. **逐请求逐模型用量持久化**：`StoredTokenUsage` 新增可选 `modelId`/`requestScoped`（随既有 token_usage JSON，无新 DB 列/迁移爆炸）；AgentLoop 每工具迭代把该次 `streamResult.turnUsage` 写到该请求自己的 assistant 行（真实 activeEntryId 模型，含 group fallback）；UsageLedgerAssistantRow 读取 in-blob `requestModelId`，优先级 in-blob requestModelId→消息 model_id 行快照→仅 run 单一已知模型，requestScoped 但无模型 id 记 unattributed 不猜；稳定 message id 幂等、旧数据兼容。N196 N2 harness 增单 turn 跨模型精确分桶场景，source gate 真跑 PASS。仍不能拆分旧式单个 aggregate 行的历史混合模型数据。
6. **P6 非显示图片路径迁移**：AnthropicAgentProvider downscale 去私有 NSCache 改共享 `NativeMediaImageCache.loadSharedDecodedImageSync`/bounded decode+lease；`AIChatViewModel.resizedImageData` 走共享缓存 content fingerprint；ImagePipelineRepro/ImageRealIosD harness 同步适配并通过 gate。远程视频在最终代码中默认先走 `AVURLAsset`/`AVAssetImageGenerator` 尝试按需 Range 取帧（HEAD 条件验证和取帧均持 `.network` 租约），失败才回退 URLSession 整段下载。该路径未在真机/真实服务器验证，不能保证所有服务器只读取所需区间。

## 5. 仍如实保留的边界

- **真机全部未验收**：两条视频按压持续/定义文件 push、Background 行、Bot 配置、FileGuard syscall/mmap/回收站、P2 长会话、P6 刷新/导出、Widget/Soul、真实 VAD 推理与性能。请按 `R19_6_真机测试步骤.md`。
- CloudKit 只能包 App 发起操作，系统内部调度不能取消/计量；远程视频默认尝试 Range，但服务器不支持或请求失败时仍回退整段下载，真机行为待验；Bot 仅静态字面量 fields/models/rules；JS 对极端动态代码有理论绕过；FileGuard 文本预检不能穷尽任意脚本，内核兜底为主；旧式单行混合模型 aggregate 不能回溯拆分；Widget/Soul/Intent真机待验；Android 未改；未发布 Release、不进入 R20。

## 6. 交付与校验

- artifact digests（下载校验一致）：packages `sha256:78adcee40dd837bab1ab0b47ee4cd0d062bc76407926d8858dee02305ad4f817`（244,693,802 B）；dSYMs `sha256:13bdfcdf5dfcf6f107b2ce296c4e67fe65d136eb279488b8b1c0beb11e53d261`（46,851,535 B）；xcode log `sha256:412a162cb6e51db7fea8b75add69374bb42e47620cba81ee1dbe1a7816c6aa45`（176,241 B）；standalone logs `sha256:7e7165ee0f34c62e913b1072a17a6851695bf86a94ef791a3261674d2e678946`（99,274 B）。
- 目录 `deliverables/R19.6/`：TIPA/unsigned、package/、dSYMs(.zip+解压)、xcodebuild-log、final-standalone-test-logs(95)、independent-audit.json/.stdout.txt、github-packages.zip、全/轻量源码 zip（最终 docs 后生成）、README.txt。
- 回退：同 bundle 可用 R19.5 1.10.3(17) 或更早 TIPA 覆盖；代码回退 R19.5 tag `r19.5-rc1`/`ee4af29`；最终代码 `66778b6`（a732c78f remote）。


## 7. 真机新反馈修复：左上角设置闪退（最终包已并入）

- 用户真机 `.ips`（iPhone15,3 / iOS **16.0.2 (20A380)** / 1.10.4(18)，2026-12-26 04:40:48）：main thread `EXC_BAD_ACCESS / SIGSEGV / KERN_PROTECTION_FAILURE`，栈在 libswiftCore `_gatherGenericParameterCounts`、`_gatherGenericParameters`、`decodeMangledType`、`decodeGenericArgs` 递归，经 SwiftUI/AttributeGraph update 触发。
- 根因：R19.6 将设置根行改为 closure `NavigationLink { settingsDestination(destination) }`，使每行 Destination 泛型等于整个嵌套条件 switch 的巨型视图；iOS16 运行时在打开设置解构泛型元数据时递归耗尽栈。并非数据/业务逻辑崩溃。
- 修复（`66778b6`）：根列表完整回归 R19.4 同一台 iOS16.0.2 已实际打开使用过的同形结构——`@State var navPath: [SettingsDestination]` + `Compat14PathStack(path:) { List... } destination: { settingsDestination($0) }`；`settingsNavigationRow` 回归原生 `NavigationLink(value: destination)`，不再有 closure Destination；定义管理器仍是同一 `SettingsDestination.providerDefinitions` case，所以不需要第二 value 类型，仍可 push 且整行原生按压持续。R193/SkillNavigation source contracts 更新并 gate PASS。
- 验证：最终崩溃修复+远程视频代码 run **51853880910** gate95 PASS → ARCHIVE SUCCEEDED errors0 warnings1417 → 打包/审计/上传；模拟器 run **51852130377** SUCCESS `83 tests, 1 skipped, 0 failures`。真机需安装本最终包复测左上角设置连开/滚动/进入各子页。
