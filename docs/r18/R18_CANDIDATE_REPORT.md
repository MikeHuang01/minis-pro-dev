# Minis Pro R18 候选交付报告（含 R17.1 反馈修复）

> **历史版本 R18.0（1.8.2 build 10）。** 机主真机确认其他项正常，但新发现点击 Skills 文件 `SKILL.md` 卡死，且诊断包另有 KaTeX 启动预热导致的 9.8s hang；修复、其余未完成项收口与 1.8.3 (11) 的构建阻塞详见 [R18.1 收口报告](R18.1_CANDIDATE_REPORT.md)。在 R18.1 构建/真机通过前，本页 TIPA 不是最终修复包。

> 状态：**R18 候选 TIPA 已由 GitHub Actions 成功构建，最终 source-tests/build 全绿，等待机主真机反馈；但 R18 工单尚未全部完成。** 本文如实区分已集成、已自动验证与未完成项，不把 R18 说成完整关闭。
>
> 版本：**R18 = 1.8.2 (10)**；R17 候选为 1.8.1 (9)。本次将机主 R17 真机反馈的设置/Skills 卡死修复与 R17 剩余项并入同一 R18 源树构建。

## 1. R17 真机反馈与合并修复

机主反馈（设备 iPhone15,3 / iOS 16.0.2，R17 为 1.8.1 (9)）：设置反复关闭/重进 3–5 次、Skills 详情进入/返回会卡死；其他未发现问题。

证据核对：

- 附件 `minis-2026-12-22.log` 415,151 B（SHA-256 `2a66ed32…1490d9`）与诊断包 SHA-256 `ab39fa32…c44ab` 已保存到工作区 `feedback/r17-20261222/`。
- crash-logs 两次均为 `Background Termination (idle app reclaimed — normal)`，不是带栈的 SIGKILL 崩溃；并且日志记录了机主设备加载的 6 个第三方 tweak dylib。不能把它说成已定位到崩溃栈，也不能因此停止修复自有代码缺陷。
- 关键 breadcrumbs 显示每次 Skills 详情 sheet 关闭后 `skills.list.appear n=1` 再次出现并执行 `reload gen=2..6`（说明列表视图状态被重建）；PID 77539 的最后一次进入/返回（20:05:00.451 进入 → 20:05:02.020 `skills.detail.hide`）之后直到 20:05:28 切后台再无 `skills.list.appear`。同时 `MainStall` 记录该窗口最大主线程忙碌仅 42ms，表明主线程不是 CPU 死循环，而是 SwiftUI/UIKit 嵌套 modal 呈现状态卡住。
- 修复（`r17/freeze-fix` e021e63，合入 R18）：移除 Skills 列表内的嵌套 `.sheet(item:)`；详情作为 `SettingsDestination.skillDetail(id:)` 推入 Settings 已有 `Compat14PathStack`，返回走同栈 pop；`SkillDetailView` 仍按需加载快照、保留 Done/文件保存刷新与异步 generation。Settings 顶层呈现门改由根 `.sheet(item:onDismiss:)` 显式调用 `SettingsSheet.endPresentation()` 清理，避免内部 `onDisappear` 在覆盖/导航期间误清或残留；新增防重复层字段。旧 R15/R16 Skills 源码契约同步改为新同栈路由行为。

R17 未闭环项处理：

- D5 其他 JSONL 类别（folders/sessions/compact_markers/skills/thinking_rules/sub_agents/voice_correction）已迁移到有界 `BackupJSONLStreamReader` 批次读取（a8f6eb3，R18 源树）。
- 真实 Simulator/CoreSimulator L2 尝试：已建立并多次修复 `r17-unit-tests.yml`（构造 Minis 模块/TestHost、串行 scheme、LAMÉ/FFmpeg simulator slices、arm64 simulator 运行），但截至交付仍未获得全部 XCTest 通过；最终失败阶段见本报告 §4，因此**真实 XCTest 行为门仍未闭环**。
- D1 独立“保存失败→点击重试保存”UI 未完成（底层返回值/回滚/不自动重发模型已具备）。
- D2 跨进程竞态/整包跨文件系统原子性未证明，保留现有风险说明。

## 2. R18 实现范围与真实完成度

### 已完成并集成（仍需真机/编译验证的部分会注明）

| 工单 | 状态 | 具体改动 |
|---|---|---|
| P1 同步刷新去双读 | 主体完成 | 新增 Foundation-only `SessionRefreshGate` 与 `ChatStore+RefreshFingerprint`；消息写路径递增 store revision，聚合 SQL 只读 COUNT/MAX/SUM(length) 等不取正文；`AIChatViewModel+Persistence.reloadMessagesFromDB` 改为 body-free 指纹门控，无变化不调用 `loadMessages`，有变化最多一次 `loadSession` 解码；`loadSession` 指纹在正文 decode 之前采样，并发写入只会多一次安全 refresh，不漏更新。保留运行中/远端/中断候选保护。 |
| P3 富文本预热预算 | 主体完成 | 新 `RichTextWarmupPolicy` + `AIChatViewModel+RichTextWarmup`；visible→adjacent→idle 顺序，2ms/8块/32KiB 切片预算，超大块分三阶段，热状态暂停、内存告警/换会话取消，缓存键内容/宽/字号/主题/版本；Persistence 尾部预热改调用 coordinator。 |
| P4 流式展示 | 主体完成 | 新 `StreamingDisplayPolicy` + `AIChatViewModel+StreamingDisplay`；单飞解析+最新快照、代次丢弃迟到、思考增量按时间/UTF-16 阈值合并并首段/换块/结束/取消强制 flush、有序延迟更新按 key 合并并保留 final 标志并集；SSE/StreamingUI 接线，最终平滑/分批文本一致性策略验证。 |
| P5 会话缓存成本回收 | 主体完成 | 新 `SessionCacheCostPolicy`（真实 utf8/解析树/图片成本，process footprint 预算，滞回）；在 `ChatLifecycleSupport` 的 ViewModelCache 上限清扫后叠加成本回收：先释放可再生渲染，再淘汰冷闲置；保护 onScreen/running/awaitingAnswer/unsavedDraft/resumableBackground，不取消运行或丢弃草稿。 |
| P6 缩略图请求合并 | 主体完成 | `ThumbnailCache` 新增请求协调器（同键共享一次解码、逐个 waiter、取消、leader 取消转交、generation 失效迟到不回填）；文件版本检查离主线程，内存成本/并发限制/大文件保护；保留图片/PDF/视频缩略图路径。已知未接线处：其它媒体缓存未合并，`noteFileRewritten` 尚无写入方调用。 |
| E1 首帧/启动（部分） | 部分 | KaTeX WebView warmUp 延迟至空闲 2s 且不在启动同步构造，同公式队列合并 completion、缓存 cost limit，保留安全 KVC；SystemResourceMonitor 的幂等实现属于 E2。**未做**：Marketplace stubs 延迟加载、完整 KaTeX 首公式延迟预算/失败回退、StreamingHangLogger 根级持有、设置/Skills 5.6s 首帧专项优化。 |
| E2 诊断/后台定时（部分） | 部分 | SystemResourceMonitor 幂等 start/stop、观察者清理、恢复后重置 CPU 采样基线；**未做**：BackgroundTask 5s timer 状态机/到期摘要、完整监视器幂等覆盖、StreamingHangLogger 全部问题。 |
| E3 重资源调度（部分） | 部分 | 新增 `HeavyResourceScheduler` actor（network/fileDecode/terminal 配额、优先级老化、暂停、lease 释放）与 `HeavyResourceSchedulerTests`；**尚未接入真实网络/文件解码调用点**，当前仅为策略层与单元测试资产，不能宣称全局调度已生效。 |
| E4 终端/多任务（部分） | 部分 | `ISHTerminalView` 输出队列改为主线程按 16KiB 时间片有序 drain，避免一次性 feed 大块阻塞内核回调，保留原始 Data/UTF-8/ANSI；**未统一** ConcurrentTools 多 PID UI 与 Server 端多任务状态，不能宣称多任务隔离/取消完成。 |
| N1 Web Search 去重/预算 | 完成（策略与接线） | 新 `WebSearchAttemptPolicy`（单次调用 dedupe，adapter+configGeneration+route+query+resultCount；大小写/空白语义；注入时钟总预算与每尝试切片、cancellation）；`WebSearchService` 搜索调用内接入 deduper/budget，空结果与失败/取消/超时分开，保留 R16 Anthropic 单次 beta 重试和 401/403/429 不重试。 |
| N2 上下文/费用估算 | **未完成** | `Compaction`/`TokenUsageSheet` 未改；无影子估算/费用快照测试。 |
| N3 模型刷新 | **未完成** | `ProviderConfigStore.refreshAllModelsIfNeeded` 未做单飞/退避/尝试与成功时间分离。 |
| C1 日志/路由/清理 | 主体完成 | AppLogger @autoclosure、白名单 info 折叠摘要（首条留、10s计数、不折 error/warning/notice/debug）、详细日志默认关闭定时失效、URL/path/command/safeDetail 源端脱敏；`VM+ConcurrentTools` 原命令/错误不再全量入日志；新增 `ExternalURLOpenRouter` 统一冷/热/解锁/维护队列与 idempotent replay、重复双投递去重；删除 MinisApp 重复 guard/旧 pending URL 状态与重复维护订阅。`MessageListLayout.setCachedHeight` 死链核查后因无替代行为证据**保留**并记录在 `docs/r18-c1-cleanup-ledger.md`。 |

## 3. 与上一版（R17 1.8.1(9)）对比

以下为实际下载 TIPA 后复算，口径与 R17→R16 对比一致；运行性能数值见文末待真机项。

| 指标 | R17 1.8.1(9) | R18 1.8.2(10) | 变化 |
|---|---:|---:|---:|
| TIPA 字节 | 116,156,187 | **116,467,192** | **+311,005 B（+0.26775%）** |
| 展开文件字节 | 335,034,595 | **335,883,682** | **+849,087 B（+0.25343%）** |
| AOJIT 段字节 | 115,241,820 | **115,241,820** | **0 B（25 镜像保持，ABI c7e70f43）** |
| unsigned IPA 字节 | 112,780,050 | **113,080,203** | +300,153 B（+0.26614%） |
| 冷启动 / 热启动 / 设置首开 / Skills 详情往返 / 内存 footprint / CPU / 发热 / 耗电 / 帧率 | 未采集 | 未采集 | **全部待机主真机验证，不能声称收益** |

## 4. 验证记录与限制

- **交付二进制来源 run**：`51071868086`（`success`；代码提交远端 `315d65ae0123349118a530e358a387715c27d625`，本地 `fcca1c1`）：Source contracts + Build 全部成功；TIPA 116,467,192 B，SHA-256 `b5187d10a57cdcd6e2ae52722eb80256fa2dcc6c432f5e6499c32906b8a2ce4b`；unsigned IPA 113,080,203 B，SHA-256 `5271158725257d1a3da971382ecb49f559d93cceecc309297c3405cf22afb74f`；包体对比与审计 JSON 在同目录 `evidence/`。
- **最终校验 run**：`51077249538`（`success`；远端 `7a5936f9e7c57c589db2bbc63906380bd59f61fb`，与本地最终源树一致）：仅比交付构建提交多测试/文档/发布门脚本变更，生产源码相同；source-tests 于 14:06:40Z 通过，Build 于 14:19:36Z 成功。最终 source-tests 全 PASS 的 7 个 R18 新 harness 为：SessionRefreshGate、RichTextWarmupPolicy、StreamingDisplayPolicy、WebSearchAttemptPolicy、CachePolicy、AppLoggerNoiseAndPrivacy、ExternalURLOpenRouter。
- Source-tests 真实执行的新策略 harness：`R18SessionRefreshGateTests`、`R18RichTextWarmupPolicyTests`、`R18StreamingDisplayPolicyTests`、`R18WebSearchAttemptPolicyTests`、`R18CachePolicyTests`、`AppLoggerNoiseAndPrivacyTests`、`ExternalURLOpenRouterTests`；此前失败项（Swift exclusivity、String.UTF8View 比较、搜索 harness 路径与预期、阈值边界、旧 schema 命名）已修正或记录，不能把未跑过的列出为通过。
- L2 Simulator SQLite XCTest：已实际构建 simulator deps / app module 并运行多轮尝试；但旧 Debug-only 文件存在 iOS15+ API 约束与测试宿主问题，最终仍未得到全量通过结果。该层不能标“已完成”。
- 交付 TIPA 静态审计通过：301 条目 CRC、三扩展均 1.8.2 (10)、六框架、60 命令、29 项 Bonjour、129 本地化文件、rootfs 3,984,116 B、AOJIT 段 115,241,820 B、无 dSYM 混入安装包；主程序 262,837,776 B。未经真机安装，不称升级兼容/性能已验证。
- **已知未完成工单：P2（消息历史/展示分离/分页）、N2、N3、E1/E2 剩余项、E3 真实接线、E4 多任务；D1 UI 重试；R17 XCTest/残留 D2 边界。** 因此本版是 R18 候选，不是“完整 R18 全部完成”。

## 5. 回退

- 来源提交：本地源树 tag `r18-rc1`（待建），上一版 `r17-rc1` / `r17-code-built` 保留；R16 `r16-baseline` 保留。
- 安装回退：覆盖安装保存的 R17 1.8.1(9) TIPA（`deliverables/R17/package/MinisPro-TrollStore.tipa`），不卸载；数据库 schema/身份未改，但仍先保存新数据副本、不要清同步或删除旧包。R18 新增无持久化 schema 迁移（新策略文件只在内存）。
- 真机反馈优先修 R18.x，不进入 R19，直到机主确认继续。
