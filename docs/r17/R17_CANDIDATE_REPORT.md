# Minis Pro R17 候选交付报告

> 日期：2026-12-22（Asia/Shanghai）
>
> 状态：**R17 候选已构建，自动/静态门通过，等待机主真机测试；暂停，不进入 R18。**
>
> 版本标识：**1.8.1 (9)**（bundle id 仍为 `com.openminis.app`，最低 iOS 仍为 14.0）。
> 范围：仅 B0 + B1（D1–D5）。未提前制作 R18–R23 的 P/E/N/C2–C4/M 工单。

## 1. 交付物与下载地址

- 私有 GitHub Actions run：<https://github.com/MikeHuang01/minis-pro-dev/actions/runs/51043814754>（`success`，source-tests/build 均成功）。
- 本次被构建的代码提交：`28115fd3a9402d37de8540e1b3152abe47cc3860`（`r17/dev`；本地对应提交 `cc4c011`；私有仓库，不公开）。
- TIPA 下载（需有该私有仓库权限的 GitHub 账号）：<https://github.com/MikeHuang01/minis-pro-dev/actions/runs/51043814754/artifacts/17542285547>。
  - `MinisPro-TrollStore.tipa`：**116,156,187 B**，SHA-256 `2587002a63f2240fbb6d93a8fcf7d097eb808f07875de5d68bcb9b3f369983e9`。
  - 备用 `MinisPro-unsigned.ipa`：112,780,050 B，SHA-256 `5f58da73bb5a1cce0a3413ca04fc0fede041bde3cd4462f4420041220f68c47e`。
  - artifact ZIP（227,619,176 B）SHA-256 / GitHub digest：`0058038de672d1405ba33f13f3fb2703fada26445ac58efc47b463c1bf89881b`；本地下载复算一致。
  - 产物包含 `package-audit.json`、`package-report.json`、`build-metadata.json`、工具链日志、AOJIT 输入记录。
- 本机交接副本：`deliverables/R17/package/`（TIPA、unsigned IPA、报告）；同目录另有源码归档、构建日志、包体对比 JSON。GitHub artifact 保留至 2027-01-21（显示到期日），长期保存请使用本机副本/自行再备份；**没有创建任何 Release，没有公开发布**。
- R16 回退包：`deliverables/r16-baseline/MinisPro-R16-TrollStore.tipa`（从既有 R16 Release 下载复算，SHA-256 `52979024cea06aa2c072a66d2670633d0af58d6a70812349c454b889676d2aa5`）。
- 可回退版本：本地/私有远端 `r16-baseline` tag 指向 `04b1544961d59523de2db8c0d34893aa5c6e87fe`；R17 本候选提交 tag `r17-rc1`；历史逐轮提交保留在 `r17/dev` 上（含失败的 CI 修复提交，未重写历史）。GitHub 远端由 Git Data API 发布的镜像提交 SHA 与本地提交不同，但 `/dev` 与 `main` 最终树相同（除本候选报告/文档的只读补充提交）。

## 2. 实际验证结果（只写已发生的事）

| 层 | 实际结果 | 证据边界 |
|---|---|---|
| 构建/工具链 | run `51043814754`：macOS 15.8.3 arm64、Xcode 26.3 (17C529)、iOS SDK 26.2、Swift 6.2.4、Go 1.25.5；source-tests 1m08s、build 11m59s，`success` | 之前 run `51036056840` 已证明私有新仓库空缓存可完成原生依赖重建；最终 run 使用其缓存。缓存状态不同，不把构建变速当 App 性能提升 |
| 主程序 | Release/iphoneos 完整 `xcodebuild archive`、打入六个 shell 框架、签名/权限断言、unsigned IPA、TrollStore TIPA 全部成功 | 编译/打包通过不等于真机运行通过 |
| 自动策略/契约 | R16 既有 standalone 回归入口全部执行通过；新增 Python helper 自测 6/6 通过；D5 `R17BackupStreamPolicyTests` 用真实生产 `BackupJSONLStreamReader.swift` 编译执行，14 个断言全过 | 多数既有 standalone 是源码契约；D5 策略是纯 Foundation 真实执行，不是 SQLite/UIKit 端到端 |
| 最终 TIPA 静态审计 | `r17-package-audit.json`：301 条目 CRC、301 文件无重复、主程序 261,988,688 B、AOT 段 115,241,820 B、60 命令、29 Bonjour、129 本地化资源、三扩展 1.8.1(9)、无 dSYM 混入 | 不验证 Apple/TrollStore 对签名的设备级接受，也不证明运行时 25 镜像 all used；本轮未重跑真机 `images:` 计数 |
| 包体对比 | 见下表；R16/R17 均本地下载实际 TIPA 并用同一报告脚本复算 | 只代表 ZIP 字节；不能等价为安装后占用或运行性能 |
| 新增真实 XCTest | 已写入 `R17MessageWriteReliabilityTests`、`BackupRestorePermissionTests`、`BackupMessageRoundTripTests`、`BackupJSONLStreamReaderTests` | **未在 iOS Simulator/L2 job 执行**；本机 Windows 无 Swift/Xcode。测试文件通过语法解析/人工审查，不宣称测试通过 |
| 真机 | 未进行（等待机主） | 启动/内存/CPU/发热/耗电/流畅度/真实搜索/Tailscale/终端等全部**待真机验证** |

## 3. 与 R16 的体积/性能对比

| 指标 | R16 | R17 | 变化 |
|---|---:|---:|---:|
| TIPA 文件 | 116,150,680 B | 116,156,187 B | **+5,507 B（+0.00474%）** |
| 归档展开字节 | 335,050,280 B | 335,034,595 B | −15,685 B（−0.00468%） |
| 主程序二进制 | 262,004,368 B | 261,988,688 B | −15,680 B（−0.00599%） |
| `__TEXT,__ish_aot` | 115,241,820 B | 115,241,820 B | 0 B（25 镜像保留，ABI `c7e70f43`） |
| rootfs | 3,984,116 B | 3,984,116 B | 0 B |
| 本地化/命令/Bonjour | 129 文件 / 60 / 29 | 129 / 60 / 29 | 未删减 |
| unsigned IPA | 112,773,533 B | 112,780,050 B | +6,517 B（+0.00578%） |

**性能、内存、CPU、发热、耗电、启动速度、聊天流畅度：本轮没有真机数据，全部待真机验证，不声称任何提升百分比。** R17 是数据正确性与交付安全改动，包体只有几 KiB 的逐文件压缩/编译差异，不是瘦身成果。

## 4. 全部修改清单（相对 R16 `r16-baseline`）

### B0 构建/基线/发布安全

- 从 active Actions 移除 `build-r4.yml` / `r10-record-aot.yml`，原件归档到 `docs/history/`；新增 `.github/workflows/r17-build.yml`：手动、只读、仅 artifacts；新增独立手动审批 `.github/workflows/release.yml`（未派发、未配置/验证环境审批人）。
- 新 `r17_run_standalone_tests.sh` 保留全部 R16 测试入口并留存逐项日志；修正三个旧源码契约对旧工作流路径/硬编码 R16 发布说明及自身 helper 的引用（断言改为跟随新架构/新 runner，历史说明保留在归档中）。
- 新增 `r17_prepare_aot.py`：校验 SHA-256、27 条目、ABI/JIT 版本、25 镜像、安全成员名/CRC 后解包。
- 以 8 个连续分片 `ci-inputs/aojit-images.zip.part-aa…ah` 固定保存原 R16 AOJIT 录制（字节重拼 SHA 与 55,632,003 B 原产物相同），解决大二进制传输不稳定，不改变内容。
- 新增 `r17_package_audit.py` 对最终 TIPA 做身份/扩展/框架/命令字典/rootfs/Bonjour/本地化/AOT 段/无调试符号混入审计；`tools/r17/package_report.py` 做逐项/分组字节账；`r17_tests.py` 测 helper；`r17_verify_release.py` 仅接受审批记录对应的成功同源 run、同 SHA 与摘要。
- 构建只读权限、无 DerivedData 缓存、依赖缓存严格 key（无前缀回退、记录完整输入）、移除 `|| true` 对必需工具的静默吞错、校验并记录实际 Xcode/SDK/Go 版本、dSYM/日志/报告单独保存。
- 主程序/扩展版本从 1.8.0 (8) → **1.8.1 (9)**；bundle id、App Group、entitlement 集合未改。
- 新增构建来源/基线/性能/验收/进度文档与 R16 实际包体证据；本地 Python helper 6/6 通过。

### D1 消息写入可靠性

- `appendMessages/appendMessage` 返回 Bool；先全批 JSON/usage 编码校验；`BEGIN IMMEDIATE`、重复 ID 查验（同会话同内容幂等、不重复写；不同内容/跨会话冲突失败）、事务内 `next_sort_order`、全部 prepare/bind/step/finalize 检查、预览/消息脏标/会话 dirty/touch 同事务、COMMIT 后才 `pendingSyncSessionIds`、cache invalidation、剪枝、post-commit 同步唤醒和 `.sessionDidUpdate`。失败整体 ROLLBACK，无孤立预览/成功事件/内存副作用。
- `updateMessageParts` 返回 Bool；无行/编码/prepare/bind/step/COMMIT 失败不改预览、不标脏、不失效缓存；成功才同步与记录成功日志；删除调用方重复 markDirty。
- `ChatStore+StoredPreview`/`SyncDirty`/`Helpers` 加入 checked 绑定/步骤结果；关键调用方 `persistAgentMessage` 仅成功才返回 raw.id/推进 DB 基线；AgentLoop、HelperRunner、Rerun、UserAsk、Fork、DebugRPC 检查成功再记录/回写。

### D2/D3 恢复许可与真实错误

- 生成 `allowedSessionIds` 恢复许可；运行中/缺父会话在消息、marker、附件目录全链跳过；本地头较新仍允许逐消息 LWW 合并；每层写前再次检查 `SessionActivityTracker` 线程安全镜像；store 的 session/message/marker 入口均拒绝运行中会话。
- `restoreSessionWithTombstoneClear` 在同步事务内清理墓碑+upsert session，成功提交才报告；其余查询区分 ROW/DONE/错误；`RestoreOutcome` 增 `skippedRunning`/`failed(String)`，不再把 prepare/step 失败归为缺父/成功；成功消息/marker 才标 dirty。
- 文件树返回写失败、路径越界、许可跳过、缺 blob 各自计数，附件对未许可 sid 不落盘；会话 message/marker 权限跳过计入报告。
- 僵尸 V1 脏行清理仅在 V2 活跃且迁移非 failed 时运行；新版本键 V2，只在实际 SQL 成功后置位，失败下次重试，不触碰 V2/其他记录。

### D4 备份往返

- 新 `BackupMessageRecord`（版本化 DTO）：与旧 `RawMessage` 字段兼容，唯一新增可选 `updatedAtMicros` 整数微秒；旧包缺失才回退 createdAt；导出专用查询 `loadMessagesForBackup` 读取真实 `messages.updated_at`。
- 恢复补齐 `reasoning_echo` 等列、使用真正 UPSERT 保留 `error_info`、echo COALESCE 保留本地有效值；含 encrypted_content/encryptedContent 或未知协议的 echo 被拒；错误信息不随包导出；parts/createdAt 缺字段的坏行不再伪装合法。
- tokenUsage（含估计器字段）、attribution 四列、reasoningContent、tool/media parts、sortOrder、streamInterrupt 等保真；旧读取器忽略新可选键的设计保留，未改 `BackupFormat.current`。

### D5 有界 JSONL

- 新 Foundation-only `BackupJSONLStreamReader`：按数字分片顺序、64 KiB 块读取、字节级重组 UTF-8 跨块、8 MiB 单行硬上限并丢弃余量、逐行 `Task.checkCancellation`、坏行/超长行只记录分片/行号/类别不存正文、I/O 错误抛出、可选缺失空/必需缺失抛错。
- `BackupJSONLStreamReader.nextBatch` 以 128 条或 2 MiB 先到为准，逐批交给 `importChatMessagesStreaming`；每批后释放，不累计全历史；空 `messages.jsonl` 合法（writer 对空流不建文件），空目录/读失败仍显式错误；结果并入 `CategoryReport` 的 scanned shards/lines/badLines/warnings 与权限/不可读数。
- 新 `ChatMessagesImportResult`；D4/D2 的统一恢复路径和 debug 测试缝；新真实 XCTest 2 份 + 1 份可执行 standalone 策略 harness。

> 说明：`docs/r17/R17_WORK_PLAN.md` 中早先“4 个分片”草稿已在落盘前更新为实际 8 分片；个别 Git 提交说明沿用了早期“four”措辞，实际文件与 CI/文档均为 8 片，以 SHA 校验为准。

## 5. 尚未完成、尚未验证、暂时问题（必须看）

1. **D5 非全类别完成**：只有 messages 流已改为有界增量逐批；folders/sessions/markers/skills/thinking_rules/sub_agents/voice/providers 等仍用旧 `readJSONL` 整文件累计与 `try?` 跳过。超大这些类别仍可能有峰值/静默坏行（已有小类别多已计数，但非流式）。本版不能宣称 D5 全量完成。
2. **D1 UI 重试未实现**：底层返回失败、调用方不推进 DB 基线且保留内存消息、不自动重发模型；但尚无独立“保存失败，点击重试保存”的 UI/错误条。不可编码 ContentPart 的入口注入未测，编码契约仅通过抽出的 helper 验证。
3. **新 XCTest 未运行/L2 未建立**：4 个新 XCTest 文件仅静态/语法审查；需要在 macOS 模拟器或可用测试宿主上实际运行。没有把源码检查称作它们通过。真实 SQLite 行为仍需补跑；D4/D5 的 XCTest 还可能发现签名/编译问题。
4. **D2 边界**：运行中/许可检查是进程内、同一 store actor 顺序+瞬时镜像复检，不是跨进程/系统级锁。导入前/中/重启竞态、附件目录部分失败补偿仅部分覆盖；整包不是跨 SQLite/文件系统的原子事务，个别文件级失败会体现在计数/报告而非假成功。未做 keep-both 另存副本。
5. **D4 语义取舍**：导出快照仍按 `createdAt <= snapshotAt` 过滤；同秒内对旧消息的编辑若 createdAt 早于 cutoff 可能仍入包（但保留真实 updatedAt）。是否改为按 updatedAt 是后续产品决策；真实续聊协议载荷未采集。
6. **设备验证全部未做**：未安装 TIPA、未做真实覆盖升级/旧包往返/长会话/终端/网络/Tailscale/搜索/分享/Widget/诊断包；不提供虚构真机性能数字。新 DTO 的新可选键在 R16/R17 之间理论向后兼容，但未真机验证用 R16 恢复 R17 新包。
7. **发布门未启用/未演练**：`release.yml` 存在但未派发；私有仓库未设置实际 required reviewer/环境审批人，不宣称发布流程已验证；R17 未创建 Release。
8. **R18–R23 全部未开始**：P/E/N/C2–C4/M0–M4 均在路线表中登记，遵守暂停约定；不存在任何后续版本包。

## 6. 回退/恢复

- 发现安装后数据异常：立即停止写入、不要清理同步/卸载；先保存现有数据容器或至少当前 App 完整备份。
- 普通回退：用保存的 R16 TIPA 覆盖安装（同 bundle id，不卸载）。R17 没有新增数据库列/表，恢复写仍使用原有列；但**未做真机降级测试**，先保存 R17 数据副本。若 R16 打不开数据库/显示空，不要继续操作，保留容器并回传。
- 源码回退：`git checkout r16-baseline`（或回退到 R17 candidate 之前对应提交）；每个修复均为独立可 revert 提交。
- R17 内部修复：若底层/UI 有问题，优先在 `r17/dev` 追加修复提交并产出 R17.x，不进入 R18。

## 7. 机主下一步

请按 [`R17_真机测试步骤.md`](R17_真机测试步骤.md) 安装并分阶段反馈；只有你明确回复“R17 测试通过，可以继续”后才开始 R18。若发现任何数据/闪退/签名问题，回复“先修 R17.x”并附脱敏现象，我们继续停在 R17。
