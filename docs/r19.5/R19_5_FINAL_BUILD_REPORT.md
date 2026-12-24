# Minis Pro R19.5（1.10.3 build 17）最终构建报告

> **结论：真实 macOS CI 已成功产出 R19.5 TIPA（1.10.3 / build 17），source gate 92 日志全 PASS、
> Xcode Release `ARCHIVE SUCCEEDED`（errors 0 / warnings 1407）、独立包审计 exit 0。**
> 本轮包含用户 R19.4 真机新反馈的全部实现修复 + R17–R19 及并入功能的大范围剩余项收尾；
> **AI 无法代替机主真机验收**，R19.5 待机主睡醒验收，未进入 R20，未发布 GitHub Release。
> 明确残余边界见 §5（不得省略）。

## 1. 最终候选包

- TIPA：`deliverables/R19.5/MinisPro-R19.5-1.10.3-17-TrollStore.tipa`（与 `package/MinisPro-TrollStore.tipa` 字节一致）
- 大小/SHA-256：**114,397,088 B**；**SHA-256 `b8689fd72d99c140790c6286c938e2510a6faa9fbe2436e36a979b415e5ccf39`**
- unsigned IPA：`MinisPro-R19.5-1.10.3-17-unsigned.ipa`，**110,997,638 B**，SHA-256 `35b9500d7353263c1af8e3031fc9748829d967431c54e66916290cabcdc10c04`
- bundle `com.openminis.app`，版本 **1.10.3 (17)** 主程序/Share/FileProvider/AgentWidget 一致；
  minOS 主/Share/FileProvider 16.0、AgentWidget 16.2。
- 展开 `.app` 328,979,017 B；AOJIT/rootfs：AOJIT 25 images / **115,241,820 B**、rootfs **3,984,116 B** 不变；archive entries 299，localized resources 129，dSYMsInsideArchive=[]；mainBinary 263,458,048 B。
- 本地独立审计 `scripts/r17_package_audit.py --expected-version 1.10.3 --expected-build 17
  --expected-min-ios 16.0 --min-aot-bytes 100000000` exit 0：version 1.10.3 build 17 minimumOS 16.0（Widget 16.2，Share/FileProvider 16.0，扩展同版本 1.10.3/17）；AOJIT 25 images 115,241,820 B、rootfs 3,984,116 B 不变；展开 328,979,017 B；archive entries 299；localized resources 129；dSYM 不在包内；main Mach-O minOS 16.0.0/sdk 26.2.0。

## 2. 构建与验证来源

- GitHub Actions run **`51678862572`**（`r18-build.yml`，workflow_dispatch，ref `r19.2/dev`），
  remote head **`f154f08bbfc09aa7eba47099245c3c4d51dee903`**（对应本地代码提交 `ee4af29`；
  其后本地/远端仅追加 docs commit，不参与编译）。
- runner **`1000000782`**，label `macos-15`；macOS **15.8.3 (24H241)** arm64，Xcode **26.3 (17C529)**，SDK 26.2，Swift 6.2.4，Go 1.25.5。
- 端到端：source gate **PASS**（`SUMMARY.txt` UTC 2026-12-24T22:34:24Z，**92 个日志全 PASS**）→
  Xcode Release `** ARCHIVE SUCCEEDED **`（`xcodebuild.log` **2,766,327 B**；`: error:` **0**；
  `: warning:` **1407** 条编译警告，不当作 0 warning）→ unsigned/TIPA 打包 → 静态审计 → 上传全部 success。
- source gate 覆盖：原 R19.4 门禁 + R195FileGuardTests（FileGuardCore+harness swiftc 真实运行，75 checks PASS）+
  R195ProviderDefinitionRuntimeTests（ProviderDefinitionRuntime+harness 真实 JavaScriptCore 运行，PASS）+
  ProviderQuotaTests 正式纳入并通过（ALL PASSED）；最终 **92 日志全 PASS**。
- GitHub artifact digest ↔ 本地 SHA-256：

  | artifact | id | 大小 (B) | SHA-256 |
  |---|---:|---:|---|
  | packages | 17808063083 | 224,075,443 | `0e45dcb94c5d781c6d8e3fa6b51b2556aaa5f94cd5621d21233abb9ad73bf970` |
  | dSYMs | 17808063040 | 45,995,980 | `5b6e5819d0ca7e42dc2964062be937b169f65295eef4a995dbd834317a4edbb3` |
  | xcodebuild-log | 17808276258 | 172,573 | `3e809fcddad2036a448887302df61131aea8ba191df4bc77e1c1c617fc3bbabd` |
  | standalone-test-logs | 17805398750 | 95,081 | `63464f6e5126b7cccbe75cbf1e04bd236ba14331a0e88c94efef256cffb0183e` |

  均存于 `deliverables/R19.5/`（zip 与解压目录），本地 SHA-256 与 digest 一致。
- 模拟器 XCTest：本轮仍未运行/无结果（Windows 无法运行；用户要求减少不必要测试；时间用于真实 source gate/
  archive/真机交付）。不声称 R19.5 XCTest 全绿；真实通过的是 source gate（含真实 swift/JavaScriptCore 行为 harness）、
  Xcode Release archive、独立包审计。R19.2 80/80 仅为历史证据。
- 源码分发（最终 docs 提交后生成，大小/SHA 只写 `deliverables/R19.5/README.txt`）：
  全源码 `MinisPro-R19.5-1.10.3-17-source.zip`、轻量 `...-iOS-light.zip`（排除 `ci-source/feature.patch`、`src/android/`）；
  tag **`r19.5-rc1`** 指最终 docs 提交。

### 本轮构建失败/取消（如实；均修正后最终成功）

- run 51669232038 source gate 失败：E4 `hasSpoolWorkLocked` 漏 `()`；Provider executor `startupError = self.startupError`
  自赋值；DebtGuard 新 harness `entry(...)` 参数顺序错误 → 修复。
- run 51670875472 gate 失败：R195 Provider harness 被复制为 `main.swift` 与 `@main` 冲突（改非 main 文件名）。
- run 51671524882 gate PASS、Xcode 失败 13 个错误：MirrorSpeedTestView 后台 closure 直接改 @MainActor 属性/调用
  actor 方法；OAuthHTTPClient 3 处 `URLResponse??` 条件绑定（改为区分 bridge nil 与 held 返回 nil，不提前转发 held 响应）；
  P2 Persistence 丢 `loadStart` 变量；`collectToolSnapshots` resolver 漏 `@escaping`；ToolLiveSheet `MediaRef? ?? ""`
  类型、ViewBuilder 内 `_ = ref` → 全部修复。
- run 51675884395 gate 失败：ProviderQuotaTests single-flight 并发断言偶发竞态（async let 调度顺序）→ 改确定性
  （先启动 first + 20ms 再并发 second；生产逻辑未改），后续 PASS。
- run 51676761589 排队 15min 后被 GitHub runner capacity 取消（runner=0，未执行，不算结果）→ 自动重派。
- run **51678862572** 取得 runner 1000000782 后一次全链路成功。

## 3. 主要交付摘要（详见 R19_5_IMPLEMENTATION_REPORT.md）

1. **设置白卡片/按压/后台行/搜索**：根列表回归原生 `NavigationLink(value:)`，删 R19.4 全局 tracker/listRowBackground/
   延迟 push，白卡恢复、导航稳定；`ProviderInstancesView` 定义入口改惰性 value 路由（诊断日志的
   `definition.init`/`providersList.appear` 每秒重建在代码层根除）；新增 `SettingsRowButtonStyle` 并应用到 24 文件约 82
   个设置子页行级 Button（Tools 市场/软件包/设备文件等、Permissions Background 整行可点/审批模式等）；环境变量搜索/
   表单本地化。残余：4 个带嵌套按钮的 onTapGesture 模型行/More Models/少数未审计目的页（§5）。
2. **定义页/Responses 服务商/导出返回卡死**：R19.4 真机诊断证明卡死时 `definition.init`/`providersList.appear`
   持续每秒重建 + SettingsSheet 12–55s 慢打开；按官方 OpenMinis 的 NavigationStack+NavigationLink 模式重写根导航。
   R19.5 真机日志（`[ProviderDefinitionDiag]`）将直接验证；不宣称已真机通过。
3. **Soul/Env/Rootfs**：Soul 主页面删除多余 Cancel，仅 dirty 时显示自定义返回并在未保存确认下退出；Rootfs 冷启动立即
   显示持久缓存“已部署·digest”（stale-while-revalidate，miss 绝不伪造），维护启动移至 Actions，文案改为
   “从文件中选择 MinisDev”“MinisDev remote link”并加三语 key；Env 搜索/表单全部本地化。
4. **ProviderDefinition**：独立 worker+JS 循环插桩硬超时（while(true) 2s 抛 code7，worker退出）+调用方 semaphore 后备；
   flat onRequest/onResponse/onStreamEvent/fetch(Promise/await) 多定义链；OpenAI/Gemini/Anthropic 三协议响应/流式接线，
   补 DualAuth prepare；install 纯编译；Bot class 风格最小兼容（基类 shim、registerProvider、headers(ctx.config)、
   static 元数据摘要）；**Bot models/rules/fields 配置 UI/其它实例方法未实现**。
5. **P2 懒加载**：loadSession 返回前不再 loadMessages/构建 agentHistory；只做有界 tail page 显示+轻量状态，后台/按需
   `ensureModelHistoryLoaded()` 单飞补全模型历史/用量/快照；所有发送/压缩/重试/程序化入口 gate；compact marker 走单行
   sort_order 投影；R194DisplayP2 harness 已真跑 PASS。残余：远端同步全量、窗口级消费者等（§5）。
6. **E1/E3/E4**：E1 预算覆盖 models.dev 预热/刷新、启动密钥诊断、技能下载、缓存 warmup、价格自动刷新、镜像探测；
   E3 租约补全 OAuth/Model/Voice/MCP/Skill/Soul/Shell/价格/镜像/OpenAI 非流式与图片、备份/rclone、SkillZip；
   E4 环形 spool 硬上限 64MiB/终端、异步 worker、主线程零磁盘 IO、丢最旧+计数、非主线程 backpressure、兼容旧 API。
   残余：严格 TTY 生产者背压需改内核驱动，部分系统托管传输未租约。
7. **C1/C2**：低版本 availability 119→3 分支/58→1 属性，删约 2440 行死兼容层与 setCachedHeight 死链；VAD 核实为启用中的
   能量检测兜底保留；应用级 textSelection 直连等。
8. **P6/E3 媒体**：ThumbnailCache 新增远程/本地指纹/尺寸策略，ImageAttachment/VideoAttachment/MinisMediaViews/全屏/
   gallery/ToolLiveSheet/HelperBlock/Artifacts 等显示解码全迁移共享缓存+租约/合并/写后失效；视频 renderer 刷新。
9. **FileGuard**：host file_write/file_edit/memory_write 同确认+先入 trash；预检 >/>>/truncate/dd/cp/tee/@device；
   回收站限额淘汰/逐条恢复与清空 UI/旧 manifest 兼容；fakefs fd 首次 write/pwrite/ftruncate 复查（0/1/2 verdict）；
   R195FileGuardTests 75 checks PASS。残余：mmap/硬链接别名/虚拟目录 fd/部分非文件工具内部写、新英文 key 未入 catalog。
10. **N2/Widget/Soul**：per-model token buckets/显式 run start-finish hooks/父删 tombstone；Widget 后台 actor 编码写盘+
    generation/privacy 互斥+真去重；Soul 完全移除 deleteAll（旧无 id 只清记账不误删）。
11. **测试债**：ProviderQuotaTests 修复并真实 PASS；R195ProviderDefinitionRuntimeTests/R195FileGuardTests 真实 PASS；
    最终 source gate 92 日志 PASS；未跑 XCTest。

## 4. 包体对比

R19.5 TIPA 114,397,088 B vs R19.4 114,506,195 B：**-109,107 B（-0.0953%）**；展开 328,979,017 vs 329,317,764：-338,747 B（-0.1029%）；vs R19.3 114,343,715 B：+53,373 B（+0.0467%）；unsigned 110,997,638 B（-105,065 B vs R19.4）。AOJIT/rootfs 不变。静态包体变化，不是运行性能/存储收益。（静态字节，不是运行性能/存储收益；AOJIT/rootfs 不变）。

## 5. 仍未清零/未验证边界（AI 必须如实；真机验收项）

- **真机未验收**：全部 UI（设置白卡/按压/子页整行/后台行、Soul、Rootfs即时状态、Env 搜索导出、定义页/Responses 服务商/
  导出返回是否还卡）、P2 长会话发送/压缩/截断/上滚/搜索窗口、媒体滚动/同名覆盖刷新、FileGuard syscall 弹窗/trash/恢复、
  WidgetKit、Soul 分享面板、ProviderDefinition 超时/响应流式——均需机主实测；CI/XCTest/静态审计≠真机通过。
- **按压范围**：4 个 onTapGesture 模型行（UnifiedModelPicker groupRow/两 entryRow、ProviderInstanceDetail modelEntryRow）
  无按住填色；SessionModelPicker More Models plain NavigationLink；UsageStatsView/MemoryManagementView/LogManagementView/
  FileGuardSettingsView/ConfigAuditView/CrashDiagnosticsView/MountDetailView/AboutView/BrowserSheetView 等未全量审计；
  行高/对齐（统一 16/11 padding）需目检。
- **ProviderDefinition**：Bot 完整引擎（models/rules 数据应用、fields 配置表单/持久化、其它实例方法）未实现，仅 headers +
  static 元数据 + flat hooks；复杂 Bot 定义不能原样兼容；JS 硬超时/循环插桩在极端动态代码下仍有理论绕过；错误文案英文。
- **P2**：远端只读会话仍同步完整 loadRemoteMessages；完整 raw 解码仍在后台 ensure 发生（必然，非首屏/返回前）；
  窗口级 in-chat search/自动标题首轮/helper runSummary/interrupted 标记只看已加载窗口；compact divider 用窗口内行；
  页首不可见 reminder/单轮>600 行折叠边界；loadSession 运行中 turn 的 debug RPC 场景；失败场景程序化 `.sent`；
  messageSortOrder 主键假定；性能收益无真机 A/B。
- **FileGuard**：mmap(MAP_SHARED,PROT_WRITE) 未拦、硬链接别名未检测、普通虚拟 fakefs fd 无法反查 guest、unlinked fd 结算、
  非 assistant 的 App 内部写不弹、device 文本预检变量/glob/脚本内/未列命令仍可绕过（iSH kernel 兜底）、回收站无事务整树恢复、
  大文件 restore/empty 主线程同步、单条超上限保留、新 ~35 个 UI 英文 key 未入 Localizable；
- **E1/E3/E4**：严格 TTY 生产者背压需 ISHKernel/TTY 驱动有界队列，未做（当前硬上限丢最旧+标记+非主线程 backpressure）；
  BrowserUse legacy downloadTask/Rootfs delegate/CloudKit/rclone 阻塞 RPC/Rootfs 批量解包未持租约；E1 关键恢复不套预算。
- **C1/C2**：Providers 3 处 #available 保留；VAD 仍用能量检测兜底非 RealTimeCutVAD；真实高版本分支保留；无真机。
- **P6**：ChatExportRenderer/Provider test base64/图标/Soul/ShareExtension/Agent 模型图片预处理未迁（非显示）；远程 60s
  条件重验证非推送；已显示静态视图需下次 render；全屏 ToolLiveSheet 异步前短占位；远程视频整段下载；真机未测。
- **N2/Widget/Soul**：per-model 瞬时切换归因能力有限、child aggregate 含孙归 child 当前 model；Widget 真机未测；
  旧版无 id donation 无法按 id 撤回（现在只清记账，不再 deleteAll）。
- **其他**：Android/跨端未改；历史本地化缺口未全量审校；R19.5 未运行 XCTest；未发布 Release；不进入 R20。

## 6. 回退

- 新包 1.10.3(17) bundle `com.openminis.app`，可用 R19.4 1.10.2(16)/R19.3 1.10.1(15)/R19.2 1.10.0(14)/R19 1.9.0(13)
  TIPA 覆盖（同 bundle，数据自行备份）；不要用其它 bundle/未签名包覆盖。
- 代码回退点：tag `r19.5-rc1`（最终 docs 提交）/代码 `ee4af29`；R19.4 `r19.4-rc1`=535bf21；R19.3=7122277。
- 未发布 GitHub Release，无线上用户影响。
