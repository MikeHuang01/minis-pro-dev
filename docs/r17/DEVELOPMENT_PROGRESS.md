# Minis Pro R17–R23 持续开发进度清单

> 维护规则：每个版本开始时更新本表；只有源码、代码审查、自动化测试、CI 产物、包体对比、安装说明和回退方式都完成后，才可把该版本标为“待机主验收”。**“CI 通过/静态检查通过”不等于真机验证通过。**
>
> 当前在制版本：**R19（1.9.0 build 13）**。真实 CI run `51358919567` 已构建成功：source gate PASS、Xcode Release ARCHIVE SUCCEEDED（0 error）、TIPA 静态审计通过。新 TIPA `deliverables/R19/MinisPro-R19-1.9.0-13-TrollStore.tipa`（113,909,305 B，SHA-256 `3ce57cb9…ae37f7`）。本版修 R18.2 唯一真机反馈 Skills `SKILL.md` 文件页卡死；纳入用户20:21新反馈上下文百分比一致性修复；主程序/Share/FileProvider最低iOS16.0（Widget保持16.2）；并实现 P2 UI分页、D1多槽、E1/N3、E2深层、E3/E4、N2价格/搜索归因、存储预览与真实包体缩小。**待机主真机验收，不自动进入 R20。** 详见 `docs/r19/R19_FINAL_BUILD_REPORT.md`；实现边界见其§6。

## 1. 基线、规则与当前状态

- 基线：OpenMinis 1.15 + build60 二改 + R4–R16；R16 源码包 `SHA-256 71d8c4025e346aa453ee75726327f52b0a1c403766cbd01d05bb9c41e95c59b2`。
- R16 历史提交：`04b1544961d59523de2db8c0d34893aa5c6e87fe`（本地历史 `d2b641bb7936bc80052ef59c41742f0a66474bab`）；R17 私有开发基线标签 `r16-baseline`。
- 私有开发/构建仓库：`MikeHuang01/minis-pro-dev`（private；不得公开发布测试版本）。
- 最低系统：R17–R18 保持 iOS14兼容面；**R19起主程序/Share/FileProvider最低iOS16.0，AgentWidget保持16.2**；Compat层保留iOS16.x/17/26兼容与VAD stub（边界见R19报告）。
- 保留 AOJIT/JIT、Linux 环境、网络、工具、Skills、MCP、原始 bundle ID `com.openminis.app`、App Group、数据容器和覆盖升级路径。
- 真机已知环境（仅来自历史证据）：iPhone15,3 / iOS 16.0.2；本轮交付前须请机主确认当前机型、系统版本及已有 R16 TIPA。

状态图例：`完成`（有仓库证据）；`进行中`；`待验证`（代码/自动测试已有，待 CI 或真机）；`待开始`；`阻塞`。

## 2. R17：数据可靠性、数据库、备份恢复、构建流程与性能基准

目标范围：**B0 + B1（D1–D5）**。P/E/N/C 与插件工单是后续版本范围，不在 R17 偷跑。R17 的性能工作只建立可复现基准和包体对照，不声称优化收益。

| 工单 | 内容 | 状态 | 交付/证据 | 待验证与边界 |
|---|---|---|---|---|
| B0-1 | 复现 R16、保留源码/指纹/提交/tag | 完成 | 附件与 5,450 文件核对；`r16-baseline`；`docs/history/` 保留旧工作流 | 旧 Actions 历史产物只作 R16 历史证据，不冒充新包 |
| B0-2 | 试包与正式发布隔离 | 完成（自动验证） | 新 `r17-build.yml` 仅手动触发、`contents: read`、只上传 artifacts；旧可发布工作流移出 active；`release.yml` 独立审批门（未派发） | 未配置环境审批人前不得派发发布工作流；R17 无 GitHub Release/公开发布 |
| B0-3 | 固定构建工具、依赖、AOJIT 输入 | 完成（自动验证） | CI 记录 macOS 15.8.3 arm64 / Xcode 26.3 (17C529) / SDK 26.2 / Swift 6.2.4 / Go 1.25.5；8 个分片拼回的 AOJIT 录制 SHA-256 一致、25 镜像 / ABI `c7e70f43` / JIT code version 11；严格缓存键，无前缀回退、无 DerivedData 缓存 | 首次私有缓存构建也成功（run 51036056840）；不是历史旧缓存 |
| B0-4 | 最终 TIPA 完整性/元数据/权限检查 | 完成（静态自动验证） | `r17_package_audit.py` 对最终 TIPA 通过：1.8.1 (9) 主程序/三扩展、无 dSYM 混入、六个框架、60 命令、29 Bonjour、301 条目 CRC、AOJIT 段 115,241,820 B、rootfs 3,984,116 B、129 本地化资源；保留既有 ldid 权限逐键断言与最终打包检查 | 静态检查不能证明设备接受签名或实际运行；待真机 |
| B0-5 | 自动化测试可执行、日志留存 | 部分完成 | 最终 run 的 R16 全部既有 standalone 测试 + Python 工具测试 + **实际编译执行**的 `R17BackupStreamPolicyTests` 全通过；另新增 4 个真实 SQLite XCTest 文件 | 新 XCTest 未在模拟器/L2 执行，是本版未完成验证项；不能写成全部自动测试通过 |
| B0-6 | 性能/包体基线 | 完成（包体/CI）；真机待测 | R16 历史 TIPA 与 R17 最终 TIPA 均本地复算 SHA；116,150,680→116,156,187 B（+5,507 B / +0.00474%），展开字节 −15,685 B；AOT/rootfs 不变；详见 `PERFORMANCE_BASELINE.md` | 启动、热启动、聊天延迟、内存、CPU、发热、耗电、帧率均无真机数据，标“待真机验证” |
| D1 | 消息写入与 `updateMessageParts` 原子化 | 已实现并随最终包编译；待真机 | 主分支提交 `5cf280b`：全批编码预检、BEGIN IMMEDIATE、重复 ID 同内容幂等/异内容冲突、prepare/bind/step/COMMIT 检查、失败回滚且延迟内存/通知，更新无行/触发器失败不改预览/不标脏；`R17MessageWriteReliabilityTests.swift` 真实临时 SQLite 约 796 行 | XCTest 未运行；调用方已保留内存消息并停止推进 DB 基线，但**尚无独立“重试保存”UI**；编码失败只通过抽出 helper 测试，未从入口注入不可编码 ContentPart |
| D2 | 运行中/未获准会话拒绝所有子数据；逐消息合并 | 已实现并随最终包编译；待真机 | 提交 `672a732`/`e7d5b53`/`6854b48`：`allowedSessionIds` 按会话许可建计划，运行中/缺父行跳过全部消息/标记/附件；本地头较新仍可按消息 LWW 合并；每个 store 写前复检忙状态；文件树拒绝计数独立；版本升级后恢复内容改用受检 UPSERT | 这是**进程内协作不变量**；未证明多进程/极端竞态或整包跨文件系统原子回滚；`skippedLocalNewer` 回滚保留墓碑；真实集成 XCTest 仅覆盖核心，尚待 L2/真机 |
| D3 | 恢复结果真实上报、一次性迁移成功才置位 | 已实现并随最终包编译；待真机 | 提交 `672a732`/`e7d5b53`/`6854b48`：`RestoreOutcome.failed(String)` 区分查询/写失败、`skippedRunning`；会话+清墓碑使用 BEGIN IMMEDIATE/ROLLBACK/COMMIT；消息 UPSERT 与 marker 插入核实 step，成功才 markDirty；V1 僵尸清理仅 V2 启用且迁移非 failed，新键 V2、sqlite3_exec 成功后才置位 | 不误报的旧触发器/只读库真机恢复日志尚未采集；需要 L2 运行新增 XCTest；历史误置旧标志的升级行为未在真实设备库验证 |
| D4 | 备份往返保真（修改时间、错误/回放字段政策） | 已实现并随最终包编译；待真机 | 提交 `8a142cb`：版本化 `BackupMessageRecord`（旧读取器兼容，增加可选 `updatedAtMicros`）；旧包缺失才回退 createdAt；导出走专用查询取真实 updated_at；错误信息显式不携带且恢复不覆盖；echo 经协议/加密载荷门禁并以 COALESCE 保留本机有效值；统一 UPSERT 写全部字段；新增往返 XCTest | 未运行 XCTest；快照截断仍按 createdAt 过滤同秒编辑旧行这一语义保留；真实续聊首请求载荷无设备证据；包含加密字段的 echo 被拒是保守策略 |
| D5 | 大备份 JSONL 有界增量读取、坏行可见 | **消息主路径已实现并执行策略门；其余类别待迁移** | `BackupJSONLStreamReader` 64 KiB 块/字节级 UTF-8 重组/8 MiB 单行上限/128 条或 2 MiB 批次/取消/按数字分片序/坏行位置无正文；最终 CI 实际编译并运行 `R17BackupStreamPolicyTests` 全 PASS；`BackupMessageRecord` 缺 parts/createdAt 不再伪装合法；空消息流合法（writer 不创建空文件），目录/读错仍抛错 | 仅 messages 使用流式读取；folders/sessions/skills/providers/voice 等仍走旧 `readJSONL` 累计，属未完成项；未测真实 1/10/100 大包峰值/取消后磁盘状态；新增 XCTest 未运行；**不能宣称 D5 全类别完成** |

## 3. 后续版本完整工单覆盖表（仅登记，未开工）

### R18 — 性能、内存、CPU、发热、启动、聊天流畅度及日志（待开始）

对应 00 的 **B2（低风险减负）+ B4（深层优化）**；仍须同机 A/B、旧功能不退、失败仅关闭对应策略且保留数据修复。

| 工单 | 范围摘要 | 验收边界 |
|---|---|---|
| P1 | 同步刷新去双读/轻量变更探测 | 无变更正文解码 0 批；不牺牲上下文、排序、未落盘草稿 |
| P2 | 展示与模型历史分离、分页游标 | 模型历史完整、工具配对/思考/压缩标记不丢；先 P1 后 P2，过大则先交无分页 P1+P3+P4 |
| P3 | 富文本预算与预热 | 可见→相邻→空闲；测量 79/80/81、长块、旋转；不退化为预尺寸布局 |
| P4 | 流式合并/暂停/代次与恢复 | 最终文本逐字一致、不漏字乱序、不强制滚底；与 P3 分开测 |
| P5 | 会话缓存按成本回收 | 现有 LRU 不另造；先释放可再生资源；草稿/运行/查看中保护 |
| P6 | 图片/文件缩略图请求合并与失效 | 慢图共享解码、同名覆盖、后台/内存告警不快回填 |
| E1 | 启动、设置首帧、KaTeX/技能/市场延迟加载 | 启动顺序与升级/恢复安全不被破坏；首次复杂公式不能明显变慢 |
| E2 | 诊断/后台定时/监视器幂等与恢复 | 重复 start/stop 无泄漏；空窗不落盘；保留到期/故障捕获 |
| E3 | 并发重资源调度（保留逻辑上限） | 父子/工具/许可等待不死锁，取消/超时释放，前后台公平 |
| E4 | 终端有界输出与多会话/任务状态 | 中文/emoji/颜色/输入不乱码，仅停目标任务，容量释放 |
| N1 | Web Search 单次调用去重与预算/取消 | 不同模型/供给方不去重；保留 R16 单次 beta 重试，不竞速付费源 |
| N2 | 上下文/费用估算与快照 | 按实际渲染估计和真实窗口；未知价不记零；不虚报节省、不改模型/上下文 |
| N3 | 模型列表刷新单飞、退避与来源时间 | 离线恢复/失败/禁用/覆盖值保护；手动刷新不重复下载 |
| C1 | 日志与过时逻辑、死分支台账 | 保留错误/迁移/诊断/崩溃线索；删除需引用证据和行为替代测试；不破坏脱敏/延迟日志 |

### R19 — 最低 iOS 16.0、兼容层精简与包体/存储（待开始）

对应 **B3（C2–C4）**。主程序先提 16.0 并验证，再拆兼容层；不删 16.x 特殊路径、不删语言/离线数据/25 镜像/扩展来换包体。

| 工单 | 范围摘要 | 关键门槛 |
|---|---|---|
| C2 | 工程/目标/依赖最低版本提升；兼容层分三批迁移 | 12 处 14.0 目标按范围核对；Widget 保持 16.2；Compat14Core 流式传输先抽离/回放等价再决定替换 |
| C3 | 源码分发/资源/重复模型分账 | `feature.patch` 仅从轻量源码分发排除；保留离线模型/tokenizer/语言与设计源，Release 资源需查实际消费者 |
| C4 | TIPA 最终包体和使用后存储 | 按实际资产出包对比，保留 AOT 完整、dSYM 单独留存；新增“空间占用”预览/确认，不自动删活动备份/用户文件/有效回滚 |

### R20–R23 — 插件能力（待开始）

对应 **M0–M4**；不把桌面 DSH/npm/动态库/任意 Swift 源码直接搬入；MCP、Skills 原配置不变。

| 版本 | 工单 | 范围 |
|---|---|---|
| R20 | M0 + M1 | 契约/两代样包/校验器；本地 `.miniplugin` 导入、预览权限、安装、启用/禁用/卸载、版本升级与回退、救援/事务；只读统计 UI，无额外模型请求/外传 |
| R21 | M2 | GitHub 在线市场、投稿/受信检查、不可变内容寻址目录、下载更新差异、回退/撤回、离线快照；与本地共用安装器；不用短期 artifacts 当长期目录 |
| R22 | M3 | 插件 UI 扩展、原生表单/列表/面板、受控动作与工具扩展、AI 工具/网络服务/自动化扩展；授权/撤销/取消/审计，不默认继承前台许可 |
| R23 | M4 | 可编程插件、开发规范、配额/超时/内存/取消和稳定恢复验证、全功能整合与最终稳定性；无法证明可控则停在 M3 并交机主决策 |

## 4. 持续记录区（每轮追加）

- 2026-12-22：完成全部交接资料研读、原件核对与私有仓库创建；确定 R17 仅做 B0+B1；明确不将插件 M0–M4 提前到 R17（遵循用户“暂不要制作 R18–R23”的指令）。
- 2026-12-22：初始 B0 run `51034983132` 因测试入口文件名重复失败；run `51035584817` 因三个旧契约与新 runner 的路径/helper 不匹配失败；均修复测试入口（未放宽断言）。run `51036056840`（仅 B0+D2/D3 的中间构建）首次全绿，用于验证冷缓存/构建链，**不是交付包**。
- 2026-12-22：D4/D5 合并初版 run `51039624766` 因 Xcode PBX 文件引用重复路径失败（源码未编过，未发布）；修复后 run `51041136366` 的 standalone 测试暴露泛型静态存储不允许问题；run `51041672954` 暴露测试 harness 参数顺序；run `51042246942` 编译暴露 D5 泛型推断和 enum 穷尽问题。逐个修复源码/测试，无跳过失败步骤。
- 2026-12-22：最终候选 run **`51043814754`**（code SHA `28115fd3a9402d37de8540e1b3152abe47cc3860`）：source-tests `success`，build `success`，TIPA 最终审计/上传 `success`；本地下载 artifact（227,619,176 B，GitHub digest `0058038de672d1405ba33f13f3fb2703fada26445ac58efc47b463c1bf89881b`）并复算 TIPA SHA-256 `2587002a63f2240fbb6d93a8fcf7d097eb808f07875de5d68bcb9b3f369983e9`。没有启动 release workflow、没有公开测试版本。
- 当前决定：**只交付 R17 候选并暂停**；未解决/未验证项见上表与交付说明。D5 其余类别流式化、D1 保存失败独立重试 UI、真实 XCTest L2 执行、全量真机验收仍是后续工作，不得在进度表上改为已通过。

## 5. R18（含 R17.1 反馈修复）持续进度

> 机主 2026-12-22 真机反馈：R17 除“设置来回关闭/重进 3–5 次，Skills 详情进入/返回卡死”外无其他问题；并明确要求修复后合并继续 R18，未完成 R17 项一起做。正式流程仍为 R18 交付后暂停等真机，再到 R19–R23。

### 本轮已集成并进入最终 R18 源树

| 项目 | 状态 | 说明 |
|---|---|---|
| R17.1 卡死定位/修复 | 已实现，待真机 | 诊断显示最后第6次 Skills 返回后 `skills.list.appear` 不再发生且主线程最大忙 42ms；改同栈路由取代嵌套 sheet，移除旧 Skills 模态 state；顶层 Settings gate 改由根 sheet onDismiss 清理。日志/附件归档 `feedback/r17-20261222/`。 |
| D5 剩余候选 | 已集成，source-tests 过 | 其余 JSONL 类别迁移有界流式 reader；保留消息、版本与权限语义；真实大包/设备仍待测。 |
| P1 | 主体完成 | body-free 指纹 + message revision 取代同步刷新重复 loadMessages；读基线防竞态；独立 gate harness 已过。P2（展示/模型历史分页与主线程外解码）未完成。 |
| P3 | 主体完成 | 可见→相邻→空闲预算预热/大块分阶段/热状态暂停/cancel；策略 harness 已实际 exec 通过。visible 分类是启发式，未接真实 cell 几何与旋转重排。 |
| P4 | 主体完成 | 流式单飞解析、思考增量合并、有序延迟更新、final 并集与精确文本策略 harness 已通过；真实 UI 滚动/旋转/长文待真机。 |
| P5/P6 | 主体完成 | 预算缓存回收与保护集合、同键缩略图共享/取消/失效；策略与协调器 harness 实际 exec 通过；未统一其它媒体缓存、noteFileRewritten 未接写入方。 |
| N1 | 完成策略/接线 | 搜索尝试 key 去重、预算/取消/空结果/超时分离，保留 R16 beta 单次重试；真实 harness 已过；真实 provider HTTP 待机主愿意时验证。 |
| C1 | 主体完成 | AppLogger 惰性/白名单折叠、默认详细关闭定时、源端脱敏、URL 根路由幂等队列；privacy/router harness 实际 exec 通过；`setCachedHeight` 无替代证据保留并记录。 |

### 仍未完成 / 未验证（不得标为已完成）

- P2（展示与模型历史分离/分页）、N2（压缩估算/费用快照）、N3（模型刷新单飞/退避/尝试-成功时间）：未实现。
- E1/E2 剩余：Marketplace 按需加载、完整 KaTeX 预算、StreamingHangLogger 根级持有、BackgroundTask timer 状态机、全监视器幂等；仅完成 KaTeX warmup/queued coalescing 与 SystemResourceMonitor 幂等/生命周期。
- E3：`HeavyResourceScheduler` 仅为独立策略+测试，未接真实调用点；E4 多 PID UI 未统一。
- D1 独立“保存失败点击重试保存”UI 未实现。
- 真实 XCTest/L2：多轮尝试修复 scheme module/Frameworks/LAME/FFmpeg/相称 Debug API 后仍未全绿，不能标完成；实际通过的是 source standalone/策略门、生产构建、TIPA 静态审计。
- R18 真机安装/升级/卡死复测、备份往返、启动/内存/CPU/发热/耗电/帧率均未由机主验证；不以构建时间或包体差值冒充运行性能。

### R18.1（1.8.3 / 11）追加状态（2026-12-23）

- 已源码修复新两处回归：SkillFileDetailView 的 SwiftUI TextEditor/onChange 状态反馈循环改为 UIKit SkillFileEditorView；KaTeX 后台 warmup 禁用，仅真实公式按需延后创建（不 attach 空后台 WebView）。
- 已收口：D1 本地重试保存 UI；P2 展示草稿/模型历史离主线程准备与代际提交门（无 UI 分页，按工单安全降级）；E1 Marketplace 首次选中懒加载；E2 BackgroundTask 定时器状态驱动/前台立即取消/详情门控/单次到期警告与摘要、StreamingHangLogger 根所有权幂等；E3 fileDecode 真实接入与取消安全调度；E4 per-job registry/真实 shell 接线；N2 影子估算/费用 snapshot 未知价；N3 单飞/尝试成功分离/退避/持久跨启动窗口；修正 L2 DebugJSONRPC/目标依赖/simulator boot/async XCTest 及 P2 Draft 可变编译错。
- L2 与 R18.1 最终 source-tests 尚待 runner 恢复后验证；目前不能把新增 harness、完整 Xcode 编译或真机结果标为通过。详见 `docs/r18/R18.1_CANDIDATE_REPORT.md`。
- 后续每轮记录：提交 SHA、CI run/结论、代码审查发现、真机反馈、是否进入下一版本。

### R18.1 最终构建记录（2026-12-23 03:12 +08）
- 真实 CI run `51129946438`（`r18-build.yml`，`r18.1/dev`，head `70dc1054`）success；runner `1000000554`，`macos-26` 镜像（macOS 26.7.3 arm64），Xcode 26.3/SDK 26.2/Go 1.25.5。单 job 内 source gate PASS → Release archive 成功 → 打包/审计/上传成功。
- 产物：TIPA `116,513,529 B`，SHA-256 `d945dfa1848003b1312280b2f1c2cacb0483d9ba3b46e7ef3509fdfc654f4701`；unsigned IPA `113,125,205 B`；dSYMs/logs/packages 已下载并核对 GitHub artifact digest。
- 包体：vs R17 TIPA +357,342 B（+0.30764%），展开 +967,588 B；vs R18.0 +46,337 B；AOJIT 段与 rootfs 不变。包体略增，无真机性能数据。
- 构建环境说明：macOS 15 arm64 hosted runner 排队 15 分钟被取消（annotation: not acquired by Runner / capacity constraints），改为可选 `runner_label=macos-26`，仍强制同一 Xcode 26.3/SDK 26.2；并将 source gate 并入 build job 以减少 runner 获取次数。
- L2 模拟器 XCTest 本次已实际启动（run `51142742769`），结果以 `R18.1_FINAL_BUILD_REPORT.md` 为准；真机验收前不标最终完成。

### R18.2（1.8.4 / 12）最终构建记录（2026-12-23 18:35 +08）
- 真实 CI run `51288705180`（`r18-build.yml`，`r18.1/dev`，head `693b122a`）success；runner `1000000587`，`macos-26` arm64，Xcode 26.3/SDK 26.2/Swift 6.2.4/Go 1.25.5。
- 产物：TIPA 116,538,439 B，SHA-256 `d0514f1d7e2ae6e88abcd7d99797eecb0472db869de416a11a7b433b9a879ce3`；unsigned IPA 113,149,931 B；dSYMs/logs/packages 均下载且 SHA-256 与 GitHub artifact digest 一致。
- 包体：vs R17 +382,252 B（+0.32908%），vs R18.0 +71,247 B，vs R18.1 +24,910 B；AOJIT 段 115,241,820 B 与 rootfs 3,984,116 B 不变。
- MinisDev：exact legacy/v3 digest 路由、legacy SHA256SUMS/inner tar 校验、generic allowlist receipt+结构校验、部署真实 state 检查、Agent 能力片段注入与 revision 冻结键；补齐 23 个本地化 key。
- R17 D1：fresh SQLite createTables 建表后补列修复并加回归 XCTest；R18.1 UTF8View 测试编译错误改为 elementsEqual。
- 模拟器 XCTest：run `51295365829` 真实执行 51 tests/1 个测试隔离失败（dirty 残留），仅在冲突子用例前清理 dirty 后重跑 run `51306135736` **SUCCESS**：`Executed 51 tests, with 0 failures`、`** TEST SUCCEEDED **`；artifact `17653830684` 601,989 B digest `50a6db6d…58193` 已下载。真机验收前不标最终完成。

### R19（1.9.0 / 13）最终构建记录（2026-12-24 00:24 +08）
- 真实 CI run **`51358919567`**（`r18-build.yml`，ref `r19/dev`，head `f28b2470`）**success**；runner `1000000635`，macos-26，macOS26.7.3 arm64，Xcode26.3(17C529)/SDK26.2/Swift6.2.4/Go1.25.5；source gate PASS → `** ARCHIVE SUCCEEDED **` → 包/审计/上传成功。此前5次排队未取 runner 的取消不交付；smoke3 `51328790709` 暴露的D1/E1类型错误已在ceb2747修复，最终编译通过。
- 产物：TIPA **113,909,305 B**，SHA-256 `3ce57cb9869b7cb16f975d82bae883067ba9ff92cb52c9b2b72fb55835ae37f7`；主1.9.0(13)，三扩展同版本；minOS主/Share/FileProvider16.0，Widget16.2；AOJIT段115,241,820 B、25镜像、rootfs3,984,116 B不变；ArchiveEntries299文件/418 ZIP，CRC None，dSYM未混入。unsigned IPA110,522,129 B sha`5cb88614…9f9dda`；packages/dSYMs/xcodebuild/standalone artifacts下载SHA均=GitHub digest。
- 包体：vs R18.2 -2,629,134 B / **-2.256%**（展开.app -8,081,681/-2.405%）；vs R18.1 -2,604,224；vs R18.0 -2,557,887；vs R17 -2,246,882。压缩主要来源：不再嵌入 libswift_Concurrency.dylib -2,521,475 compressed/-7,723,792 raw；主程序-103,144 compressed/-351,888 raw；assets raw0（图标移动仅源码树）；AOJIT/rootfs/功能框架保持。无真机安装后存储/性能收益数据。
- R18.2唯一反馈 Skills `SKILL.md` 文件页卡死：用户日志/诊断确认UITextView被量成414×10000000，AG/SwiftUI循环内存76→245.8MB(前次301MB)后SIGKILL；改全UIKit UIViewControllerRepresentable+有限约束+独立dirty/Save/alert与skills.file.*面包屑；最终编译通过、等待真机复测。
- 用户20:21新反馈上下文24% vs33%：下方遥测实时值是当时准确值，上方hint是上一回合残留；ead7807改为每次contextUsage变化同步hint（同源实时）+已显示提示立即更新+统一取整/0–100钳制；纳入最终TIPA并补真机复测步骤。
- R17/R18/R19实现一并进入包：D1多pending队列(4c6329e/ceb2747)、P2 V3尾部轮次对齐分页/上滚旧页/全item锚点(c43447b)、E1只读隔离连接异步读+首公式8s预算+模型发现让出/N3凭据SHA256域+指数退避(7d3eefb)、E2检查点/通知jobId+plannedAt去重/低耗/租约台账(cc0b9e9/808ff73/2b30b9a)、E3 .network/.terminal真实租约+E4 per-job abandon/统一运行任务UI(7eb47ad)、N2已核验DeepSeek峰时价表/搜索归因/子代理usage/缓存分桶(7c84f95)、C4存储Details/预览确认/真实释放量(81a0e34)、C3设计源归档(cbbdd38)；主程序iOS16(360d605)。明确边界保留：P2 DB仍全量读取后窗口、E1无全启动统一配额、E2部分策略未全交互/动画接线、N2仅已核实价/独立搜索未知/子代理缓存内、Compat未全删/VAD仍关；详见R19_FINAL_BUILD_REPORT §6。
- 模拟器 XCTest：重跑 run **`51373806831`**（head f28b2470，runner1000000637）**SUCCESS**，`Executed 51 tests, with 0 failures (0 unexpected)`、`** TEST SUCCEEDED **`，artifact17681894696 611,846 B digest `7bbd1ff9…26e6b911`；执行原有选择4套件（BackupJSONL18/RoundTrip13/Permission5/MessageWriteReliability15）。首次run51338800071因恢复原生依赖缓存基础设施失败未执行测试、不计通过。R19新增XCTest源由target编译，纯策略由source gate执行，不宣称所有XCTest全量通过或真机验收。
- 交付：`deliverables/R19/README.txt`、最终TIPA与unsigned、4 artifacts、独立审计、包体对比、真机步骤 `docs/r19/R19_真机测试步骤.md`、最终报告 `docs/r19/R19_FINAL_BUILD_REPORT.md`。**R19待机主真机验收，不自动进入R20。**

### R19.2（1.10.0 / 14）最终记录（2026-12-24）

- 真实 CI run **51547328516**（head 650dd9c3，macos-26，runner 1000000701）success：source gate 81 日志全 PASS → `** ARCHIVE SUCCEEDED **`（2,752,816 B，errors 0）→ 打包/审计成功。TIPA **114,313,181 B**，SHA-256 `efaca6fa4ed4e2683d756b5c92b0b0d5fc9f881ecd10d8eda1e8ea7919988006`；1.10.0(14)，minOS 主/Share/FileProvider16.0，Widget16.2。证据与包在 `deliverables/R19.2/`，tag `r19.2-rc1`（9bd976b）。
- 修复：Skills `SKILL.md` 分页/受控编辑；16:24 新闪退（iOS<16.4 Quick Look 系统 Share 按钮绕过 AirDrop 排除导致 CoreImage/MobileIcons 崩溃）改自托管 Quick Look+MinisSharePolicy；R17–R19 欠账与 7 项 Bot 功能按 `docs/r19.2/R19_2_IMPLEMENTATION_REPORT.md`。**仍有 §6 性能/产品边界未清零，详见最终报告。**
- 模拟器 XCTest run **51558532825**（head c4049a63，macos-26）SUCCESS：**80 tests，0 failures，TEST SUCCEEDED**（7 套件，artifact 17758608013，678,799 B，sha256 `3986e19e…be9017eed9a`）。首跑 macos-15 因缺 libswiftWebKit 未加载测试（不算通过）；macos-26 首跑 80 中 78 通过，2 个新增 XCTest 旧断言在 c4049a63 改为正确语义后全绿，未删测试/未放宽生产逻辑。
- 仍待机主真机验收，不进入 R20。

### R19.3（1.10.1 / 15）最终记录（2026-12-24）

- 用户 18:05–18:26 新反馈四项：① 点击 AI 服务商定义文件页卡死（1.10.0/14，18:05 日志 SIGKILL，HangDetector 27s；根因 ProviderDefinitionViews `reload()` 同时换 `.id(refreshId)` 造成 onAppear 无限重建）；② Soul「你」界面要对齐 Bot 图3；③ 环境变量要移植 Bot 导入文件/粘贴；④ 点击深色按压反馈仍看不到。
- 修复：ProviderDefinitionViews 去掉 identity churn；Soul 改为独立分享 Toggle 卡 + 三行 LabeledContent「你」并用 Bot 文案/localization；新增 EnvVarImportParser（.env/JSON、500上限、invalid行、覆盖保备注开关）+ 顶部导入 Menu（粘贴/选择文件…）+ 预览/结果 sheet；按压样式改为按下立即全色、松手0.12s淡出，设置根行保持0.12s深色再推页防双击。
- 真实 CI run **51575945298**（remote head ab3f014c，本地5408cd0树；macos-26 runner1000000724）success：source gate **84 日志全 PASS**（含 R193ProviderDefinitionHangTests / R193EnvImportTests（真实 swift 执行 parser25+断言）/ R193PressFeedbackTests）→ `ARCHIVE SUCCEEDED`（2,752,817 B，errors0）→ 独立审计 exit0。TIPA **114,343,715 B**，SHA-256 `c7cdf613db1d84ab56b65ba258885b8b5322400c8c0386010bf4a12873eb9254`；1.10.1(15)，minOS主/Share/FileProvider16.0、Widget16.2；AOJIT115,241,820 B/rootfs3,984,116 B 不变；tag `r19.3-rc1`；交付 `deliverables/R19.3/`、`docs/r19.3/`。
- R19.3 模拟器 XCTest（同一 7 套件）排队中；R19.2 的 80/80 证据保留在 deliverables/R19.2。R17–R19 欠账复核：已落实项见 R19_3_FINAL_BUILD_REPORT §4，**仍未清零边界见 §5，不能宣称全部理想化边界 100% 完成**。四项新修复全部待机主真机验收；不进入 R20。


### R19.4（1.10.2 / 16）最终记录（2026-12-25）

- 用户 R19.3 真机反馈 6 项：① AI 服务商定义页仍卡死 + 偶发卡顿；② 环境变量增加导出；③ 深色按压块与 Minis Bot 差别大（新视频实测 Bot 整行冷调浅灰 (202,201,208) 537×62px，Pro 内嵌中性深灰 (195,195,195) 481×34px）；④ rootfs 内 MinisDev 每次进入重扫；⑤ 文档预览顶栏突兀分界（截图 #F7F7F7 灰带+hairline）；⑥ 继续清零 R17–R19 计划未完成项、减少不必要测试并构建 R19.4。
- 实现（详细见 `docs/r19.4/R19_4_IMPLEMENTATION_REPORT.md`）：ProviderDefinitionViews 紧凑 List+独立搜索分页关联子页+空态幂等 reload+里程碑诊断 `[ProviderDefinitionDiag]`；runtime NSLock 短锁快照/异步入盘/锁外 JS、install 纯编译不执行顶层、多定义链、脱敏增强；ModelsDevAPI 锁+延迟 300ms 预热、行计数不排序。环境变量 Bot v1 三模式导出（base64 默认/plain/template）+剪贴板 2min 过期+FileDocument 系统保存。PressFeedback palette + Settings `.listRowBackground` 整行填充 + SettingsRowPressTracker（0.12s 保持/防双击保留）。RootHide 扫描持久缓存（schema/appVersion/元数据指纹/generation-ticket/显式失效/损坏回退）+ rootfs 体积 300s 缓存。Quick Look 自托管栏 opaque systemBackground+shadow clear+四态。R17–R19：P2 两阶段有界首屏（Phase A 仅 DB keyset 显示页解码/预览，Phase B 返回前完整 agentHistory/用量/快照，vm.messages 有界）；P6/E3 ThumbnailCache 指纹重载接入 Image/Video/MinisMediaViews 三主路径+file_write/file_edit 后 noteFileRewritten；FileGuard open/truncate syscall 原地写保护+复制型 Recovery Trash（fail-closed、restore/empty API、设置 UI）；N2 UsageLedger 占位 hasUsageSample=false/跨模型 modelIds/父删级联并挂接 ChatStore 删除 funnel；Widget 真实 running/unfinished/unread+等价去重；Soul 记录 identifier 精准 `INInteraction.delete(with:)`；Localizable +25 key/129 key 补缺语言（4467→4492，issues 167→0）。仍未做：JS 硬超时/终止 worker、Provider fetch/onResponse/流式、FileGuard host file_write/device 预检/逐条恢复 UI、P2 完整 raw/agentHistory 延迟加载、E1/E4 理想化边界、C1/C2 全量删、ProviderQuotaTests 旧 harness 未修未纳入 gate、全量历史 catalog 未审校。
- 测试精简：standalone gate 去掉重复 MinisDevRootfsInstallerTests 第二次调用；新增 5 个 R194 harness（EnvExport、MinisDevScanCache、DebtGuard、DisplayP2、FileGuardTrash）共 **89 日志全 PASS**（基线 84+5）；R194PerfStallTests 仅审计辅助不入 gate；未运行模拟器 XCTest（本轮以 source gate+Xcode archive+独立审计为准，不声称 XCTest 全绿）。
- 真实 CI run **`51633666193`**（`r18-build.yml`，ref `r19.2/dev`，remote head **`ebe02e023346389f08a999e7347487d647356031`** 对应本地代码 `82011c9`；macos-15，runner 1000000772，macOS 15.8.3 24H241 arm64，Xcode 26.3 17C529/SDK26.2/Swift6.2.4/Go1.25.5）**success**：source gate PASS（SUMMARY timestamp 2026-12-24T17:25:18Z）→ `ARCHIVE SUCCEEDED`（xcodebuild.log 2,756,540 B，`: error:` 0，`: warning:` 1381）→ 打包/审计/上传 success。此后仅本地 docs commit，不参与编译。
- 产物：TIPA **114,506,195 B**，SHA-256 **`27f626fd8f161b208e7c894d4eb93f1991225632264f41093228ff9768d46938`**；unsigned IPA **111,102,703 B**，SHA-256 `e1f310f13fa56c419ac05ccee3fdb111a2b6ab76f3e7f1b1b97aa1d2388aa69b`；1.10.2(16)，minOS 主/Share/FileProvider 16.0、Widget16.2；AOJIT 115,241,820 B/rootfs 3,984,116 B 不变；展开 329,317,764 B/archive entries 299/localized resources 129/dSYMsInsideArchive=[]；独立审计 exit0。vs R19.3 TIPA +162,480 B（+0.1421%），展开 +349,878 B（+0.1064%）；静态包体非性能收益。
- 交付：`deliverables/R19.4/`、`docs/r19.4/`；tag `r19.4-rc1`（最终 docs 提交）。**R19.4 待机主真机验收；Provider 定义页原挂起无唯一根因铁证，需按 `R19_4_真机测试步骤.md` 复测并保留 `ProviderDefinitionDiag` 日志；不进入 R20。**


### R19.5（1.10.3 / 17）最终记录（2026-12-25 早晨）

- 用户 2026-12-25 凌晨 R19.4 新真机反馈：①设置白卡片被去除/下滚恢复、仅根行有按压反馈、工具子页市场/软件包/设备文件等无深色阴影、权限顶部 Background 行中间无响应、Env 搜索英文；②AI 服务商定义页仍卡死、RESPONSES API 服务商偶发卡死、环境变量导出后返回卡死（疑似设置页）；③Soul 左上多出取消；④Rootfs MinisDev 部署状态冷启动要等一会才显示、维护启动移至操作区、文案改为从文件中选择 MinisDev/MinDev远程链接；⑤明确要求 R17–R19 全部完成不留欠账，真机测没问题才进 R20。附带 R19.4 诊断 zip/log 与 Bot Provider 定义截图（class MyProvider extends OpenAIResponsesProvider / registerProvider / headers）。
- 诊断：R19.4 日志卡死期间 `[ProviderDefinitionDiag] definition.init route constructed`/`providersList.appear instances=6` 每秒反复重建，SettingsSheet present 12–55s；根因为 R19.4 根设置自定义 Button+延迟 push+全局 SettingsRowPressTracker+每行 listRowBackground 与 SwiftUI 导航/观察链叠加（白卡消失亦为 Color.clear 覆盖默认背景）。官方 OpenMinis main 用原生 NavigationStack+NavigationLink。
- R19.5 修复/实现：SettingsSheet 根行回原生 NavigationLink(value:)、删 tracker/heldSettingsRowID/listRowBackground/异步 push；ProviderInstancesView 定义入口改 value 路由惰性 destination；新增 SettingsRowButtonStyle 并在 24 文件约 82 个设置子页行级 Button 统一整行可点+Bot冷灰反馈（Tools runtime 行/搜索API/计划任务/工具加载/JIT引导/系统变更、Permissions Background整行/三审批模式/Probe Again、Helper/Appearance/Backup*/Rclone/Mounted/Storage/AddProvider/ProviderInsp/ModelGroup/SessionModelPicker/UnifiedModelPicker(创建组)/Quota/ThinkingRules/Network/Skills/CloudSync/SyncMigration/MCP/Browser 等）；Env 搜索/表单本地化；Soul 删主页面 Cancel 仅 dirty 时自定义返回确认；Rootfs 冷启动先同步读持久缓存立即显示已部署（stale-while-revalidate，不伪造 miss）+维护启动移 Actions+新两 key 文案。ProviderDefinition：独立 worker+JS循环插桩硬超时(2s code7)+semaphore 后备、禁 eval/Function/async/generator、flat onRequest/onResponse/onStreamEvent/fetch(Promise/await) 多定义链、OpenAI/Gemini/Anthropic 三路径响应/流式接线+DualAuth prepare、install 纯编译、Bot class 最小兼容(shim/registerProvider/headers(ctx.config)/static 元数据摘要；fields UI/models/rules 未实现)。P2：loadSession 返回前不再 loadMessages/agentHistory/全量展示，只要有界 tail page+轻量状态，后台/按需 ensureModelHistoryLoaded 单飞补全模型历史/用量/快照，所有消费者 gate，compact marker 单行 sort_order 投影+orphan 自愈。FileGuard：host file_write/file_edit/memory_write 同确认+先 trash，device 预检增 >/>>/truncate/dd/cp/tee/@device，回收站 512MB/200条自动淘汰+逐条恢复/清空 UI+旧 manifest 兼容+recorded root 校验，fakefs fd 首次 write/pwrite/ftruncate 复查（int 0/1/2 verdict + file_guard_checked），R195FileGuardTests 75 checks PASS。E1 预算覆盖 models.dev 预热/刷新/凭证诊断/Skill 兄弟下载/cache warmup/价格自动刷新/镜像探测；E3 租约补 OAuth 全提供商/OpenAI 非流式与图片/Voice含WS/MCP/Skill/Soul/Shell/Price/Marketplace/Mirror/Quota/备份复制与rclone上传下载/SkillZip；E4 环形 spool 64MiB 硬上限/后台 ioQueue/主线程零磁盘IO/超限丢最旧计数/非主线程 backpressure/旧 API 兼容；清理 Compat14 死代码约2440行，低版本 availability 119→3分支/58→1属性，Providers3处保留，VAD 核实为活跃能量兜底保留，setCachedHeight 死链删；P6 媒体显示路径全迁 ThumbnailCache（本地/远程指纹/尺寸/请求合并/60s条件重验证/失败回退/写后失效/视频renderer重建）及租约；N2 per-model buckets/显式 run hooks/tombstone、Widget actor 后台写盘+真去重、Soul 源码无 deleteAll；ProviderQuotaTests 修复 shim/契约更新并纳入 gate PASS，新增 R195 两个真实运行 harness 入 gate。
- 真实 CI 最终 run **`51678862572`** success（remote head f154f08bbfc09aa7eba47099245c3c4d51dee903 = 本地代码 ee4af29；runner1000000782 macos-15 macOS15.8.3/Xcode26.3 17C529/SDK26.2/Swift6.2.4/Go1.25.5）：source gate **92 日志全 PASS**（timestamp 2026-12-24T22:34:24Z）→ `ARCHIVE SUCCEEDED`（xcodebuild.log 2,766,327 B，errors0，warnings1407）→ 打包/审计/上传 success；独立审计 exit0。中间失败/取消：51669232038（E4 hasSpoolWorkLocked 漏()/provider self-assign/DebtGuard 参数序）、51670875472（provider harness main.swift @main 冲突）、51671524882（Xcode 13 错：MirrorSpeedTest actor/no? OAuthURLResponse??/Persistence loadStart 缺失/resolver @escaping/ToolLiveSheet mediaRef??/ViewBuilder _=ref）、51675884395（ProviderQuota single-flight 竞态测试，已确定化修复）、51676761589（capacity 取消 runner0 未执行）；均修正后最终成功。
- 产物：TIPA **114,397,088 B** SHA-256 **`b8689fd72d99c140790c6286c938e2510a6faa9fbe2436e36a979b415e5ccf39`**；unsigned **110,997,638 B** SHA `35b9500d7353263c1af8e3031fc9748829d967431c54e66916290cabcdc10c04`；1.10.3(17)，minOS 主/Share/FileProvider16.0、Widget16.2；AOJIT115,241,820/rootfs3,984,116 不变；展开328,979,017 B；entries299/localized129/dsymsInside=[]；vs R19.4 TIPA -109,107 B(-0.0953%)，展开 -338,747 B(-0.1029%)；静态包体非性能收益。交付 `deliverables/R19.5/`、`docs/r19.5/`；tag `r19.5-rc1`（最终 docs commit）。
- 残余（不得宣称全清零）：设置 4 个 onTapGesture 模型行/More Models/少数设置目的页未统一或未审计；定义页/Responses 服务商/Env导出返回卡死已按证据重写导航但仍需真机确认；ProviderDefinition Bot models/rules/fields 表单/其它实例方法未实现；P2 远端同步全量/窗口级消费者/后台raw decode必然/失败场景程序化.sent；FileGuard mmap/硬链接别名/虚拟fakefs fd/非assistant内部写/device预检绕过/无事务整树恢复/大文件主线程同步/新英文key未入catalog；E4 严格TTY生产者背压需内核驱动改造；E3 系统托管传输/rclone RPC/Rootfs批量解包未租约；C1/C2 Providers3处/真实VAD未接；P6非显示路径/远程非推送；N2归因限制；未运行模拟器XCTest；全部真机与性能待机主验收；不进入 R20。

### R19.6（1.10.4 / 18）最终交付记录（2026-12-26 凌晨）
- 新反馈视频逐帧分析：Bot 行高亮持续整段转场；AI 服务商底部定义文件行高亮约0.2s后不 push，根因第二value类型与根typed stack不匹配。修复 durable 按压样式/response hooks、统一 SettingsDestination.providerDefinitions+NavigationPath。
- 全量收尾：Bot 完整 fields/models/rules 配置与运行时、FileGuard mmap/mprotect/硬链接/虚拟fd/device预检/回收站、E1/E3/E4 有界TTY队列+C harness/租约/启动预算、P2远端分页/窗口消费者/加载顺序、P6共享媒体缓存/占位/刷新/导出/QuickTest/ShareExt、N2 schema2/Widget/Soul、真实VAD接入；catalog 4588 三语扫描0缺。
- 独立只读审计后集成修复：TTY 返回实际accepted；P2 deferred不超时抢跑、搜索不按内容误吞重复；MinisTests链接VAD并修正测试bundle定位；VAD Wrapper实例化因模拟器重复静态链接改为仅真机分支，模拟器XCTSkip。
- 最终 Release CI run 51800659486 SUCCESS（remote code 353a3666，本地代码 a2250c2）：standalone gate 95日志 PASS → ARCHIVE SUCCEEDED（xcodebuild 2,829,285 B errors0 warnings1412）→ TIPA打包/审计/上传。独立 audit exit0。TIPA 124,799,500 B SHA256 546a0558…a3661c；unsigned 121,387,321 B SHA256 2ce23e8a…cd84ce。
- 模拟器真实 XCTest：run 51806537721 已执行80个原测试全通过 + VAD资源定位/缺模型回退通过；VAD真实Wrapper实例化在模拟器重复静态链接崩溃，已改设备专属；最终仅测试改动的重跑见 run 51813058702/51813143454（排队/最终日志以交付 final report 为准）。未真机验收，不进入R20。

### R19.7 内续作（仍 R19.6 候选）：最终残余重建
- run 51829726296 SUCCESS：95日志 PASS、ARCHIVE SUCCEEDED errors0 warnings1412、独立 audit exit0；TIPA 124,809,818 B SHA256 a8d94aaf…d8c840（remote code a7815ec5/本地544fa24）。
- 模拟器 模拟器 XCTest run 51833655358 SUCCESS：83 tests 1 skipped(device-only Silero wrapper due duplicate static product) 0 failures。
- 追加：TTY accepted、P2竞态/去重、FileGuard alias锁、CloudKit App调用租约、逐请求逐模型用量持久化、Anthropic/Agent缩放共享缓存。真机未验收；CKSync系统内部调度/远程视频整段下载/Bot字面量/旧aggregate行/FileGuard预检边界/Android未改，未发布Release。

