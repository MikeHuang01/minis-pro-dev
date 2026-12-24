# Minis Pro R19.4（1.10.2 build 16）最终构建报告

> **结论：真实 macOS CI 已成功构建 R19.4 TIPA（1.10.2 / build 16），source gate 全部 PASS、
> Xcode Release `ARCHIVE SUCCEEDED`（0 errors / 1381 warnings）、独立包审计 exit 0。
> 本版处理 R19.3 真机反馈 6 项并补齐 R17–R19 多项接线/测试欠账；仍有明确未清零边界（§5），
> 全部交互/性能需机主在同一台 iPhone15,3 / iOS 16.0.2 真机验收。未进入 R20，未发布 GitHub Release。**

## 1. 最终候选包

- TIPA：`deliverables/R19.4/MinisPro-R19.4-1.10.2-16-TrollStore.tipa`
  （与 `package/MinisPro-TrollStore.tipa` 字节一致）
- 大小/哈希：**114,506,195 B**；**SHA-256 `27f626fd8f161b208e7c894d4eb93f1991225632264f41093228ff9768d46938`**
- unsigned IPA：`MinisPro-R19.4-1.10.2-16-unsigned.ipa`，**111,102,703 B**，SHA-256 `e1f310f13fa56c419ac05ccee3fdb111a2b6ab76f3e7f1b1b97aa1d2388aa69b`
- bundle：`com.openminis.app`；版本 **1.10.2 (16)**，主程序/Share/FileProvider/AgentWidget 一致；
  最低系统 主/Share/FileProvider **16.0**，AgentWidget **16.2**。
- 展开 `.app`：329,317,764 B；AOJIT/rootfs：AOJIT 25 images / **115,241,820 B**、rootfs **3,984,116 B** 不变；archive entries 299，localized resources 129，dSYMsInsideArchive=[]；mainBinary 263,796,288 B；Bonjour 29 types。
- 主 Mach-O minOS/sdk、`dSYMsInsideArchive=[]` 等以 `independent-audit.json` 为准。

## 2. 构建与验证来源

- GitHub Actions run **`51633666193`**（`r18-build.yml`，workflow_dispatch，ref `r19.2/dev`），
  remote head **`ebe02e023346389f08a999e7347487d647356031`**（`fix(r19.4): mark tool snapshot resolver escaping`，
  与本地代码提交 `82011c9` 同树；本地后续 docs commit 不参与编译）。
- runner **`1000000772`**，label **macos-15**；macOS **15.8.3 (24H241)** arm64，Xcode **26.3 (17C529)**，SDK 26.2，Swift 6.2.4，Go 1.25.5。
- 端到端：source gate **PASS** → Xcode Release **`** ARCHIVE SUCCEEDED **`**
  （`xcodebuild.log` 2,756,540 B；`: error:` **0**，`: warning:` **1381** 条为编译警告，
  不当作 0 warning）→ unsigned IPA/TIPA 打包 → 静态审计 → artifacts 上传全部 success。
- 独立本地审计 `scripts/r17_package_audit.py ... --expected-version 1.10.2 --expected-build 16
  --expected-min-ios 16.0 --min-aot-bytes 100000000`：exit 0，`deliverables/R19.4/independent-audit.json`；
  version 1.10.2 build 16 minimumOS 16.0（Widget 16.2，Share/FileProvider 16.0，扩展同版本）；AOJIT 25 images 115,241,820 B、rootfs 3,984,116 B 不变；展开 329,317,764 B；archive entries 299；localized resources 129；dSYM 不在包内；main Mach-O minOS 16.0.0/sdk 26.2.0。
- GitHub artifact digest ↔ 本地 SHA-256：

  | artifact | id | 大小 (B) | SHA-256 |
  |---|---:|---:|---|
  | packages | 17789034909 | 224,292,738 | `26ca4d95ad97d6241dec650220a29bac5e4e99aca98f5eb92f7da4e42c1447ea` |
  | dSYMs | 17789503784 | 46,635,577 | `494e8a588d56008638335b5cde5f0fecea272c9aa40eef358c79bfe8614b569d` |
  | xcodebuild-log | 17790018507 | 171,424 | `fb0b31b79fd0a38629c790240ebd8ab1abd0101f857dab6c91ad5ad5f83a9288` |
  | standalone-test-logs | 17786599773 | 84,142 | `f58c25e9b9622758f1a5989e045a86aebc82812e7171dfed0f5958e6076aa84c` |

  全部保存在 `deliverables/R19.4/`（zip 与解压目录）；本地 SHA-256 与 digest 一致。
- source gate：`SUMMARY.txt` **Standalone gate aggregate result: PASS**（UTC 2026-12-24T17:25:18Z），
  **89 个独立日志全 PASS**（R19.3 基线 84 个 + 新增 5 个：R194EnvExportTests、R194MinisDevScanCacheTests、
  R194DebtGuardTests、R194DisplayP2FirstScreenTests、R194FileGuardTrashTests）。删除了脚本中重复的
  `MinisDevRootfsInstallerTests` 第二次调用（日志名覆盖，日志数仍 84 基线）；R194PerfStallTests 作为源码审计辅助未纳入必需 gate。
- **模拟器 XCTest**：本轮没有运行/没有结果（用户要求减少不必要测试；R19.3 排队取消的历史保持记录）。
  因此本报告不声称 R19.4 XCTest 全绿；真实通过的是 source gate（含多组真实 swift 编译执行的纯策略 harness）、
  Xcode Release archive、独立包审计。R19.2 最终 80/80 是历史证据，不代表 R19.4。
- 源码分发（提交 docs 后生成并写入交付 README）：全源码 `MinisPro-R19.4-1.10.2-16-source.zip`
  与轻量 iOS 包 `...-source-iOS-light.zip`（排除 `ci-source/feature.patch` 与 `src/android/`）；
  tag **`r19.4-rc1`** 指本地最终 docs 提交。

### 构建过程中的失败与修正（如实）

- 首次/第二次 source gate 失败均来自本轮新增 standalone harness 自身（不是生产代码回归）：
  R194DebtGuardTests 调用 helper 参数顺序错误、R194DisplayP2FirstScreenTests 临时 main.swift 的
  `#filePath` 指向 /tmp 导致源文件读空 + 注释被剥离后找不到 MARK、R194FileGuardTrashTests 误用
  `FileManager.rmdir`、R194MinisDevScanCacheTests 暴露 `MinisDevScanCachePolicy.Envelope` 泛型约束过严。
  已全部修复并上传（commit `32414ee`、`2fb65dd`）；最终 source gate 89 日志 PASS。
- 首次 Xcode 编译失败仅 1 个错误：P2 提取的 `collectToolSnapshots` 漏 `@escaping` resolver
  （`AIChatViewModel+Persistence.swift:1290`）。已在 `82011c9` 修复并上传；最终 run 编译/归档成功。
- runner capacity：macos-26 两次被 capacity 取消、macos-15 多次排队取消（未取 runner 不算结果）；
  最终 run 取得 runner 1000000772 后一次全成功。

## 3. R19.4 改动摘要（完整细节见 `R19_4_IMPLEMENTATION_REPORT.md`）

1. **AI 服务商定义页卡死 + 偶发卡顿**：日志 21:48:13 先有 504 ms 主线程忙（ModelsDevAPI release index 首次在
   ProviderInstancesView 行内 sort 触发）随后 21:48:15.5 起 SwiftUI 挂起至 16 s SIGKILL，内存 120→352 MB。
   更正 entries=83 是模型条、provider 实例 7 个。R19.4 定义页重写为紧凑 List（去 @ObservedObject/无内联
   provider ForEach/定义10与日志20分页/独立搜索分页关联子页/空态 reload 幂等），runtime 改 NSLock 快照+
   异步入盘+锁外 JS；加 `[ProviderDefinitionDiag]` 里程碑日志；install 用 new Function 纯编译不执行顶层、
   多定义链式 onRequest、脱敏增强、console 上限；ModelsDevAPI 锁+延迟300ms预热、provider 行计数不排序。
   **未做**：JS 硬超时/终止 worker、onResponse/fetch/流式改写；R19.3 16s 挂起无唯一根因铁证，需要真机
   复测并用诊断日志定位（四类阶段：providersList.appear / definition.init / definition.appear / associations.appear）。
2. **环境变量导出**：Bot v1 三模式（base64 默认/plain/template）+ 预览 sheet + 剪贴板 2 分钟过期 +
   FileDocument 系统保存（不落 app 容器）+ 可用密钥确认；+16 三语 key；新增 R194EnvExportTests 真实运行通过。
3. **按压高亮**：新视频证明 Bot 是整行通栏冷调浅灰 (202,201,208) 覆盖 537×62px，Pro 旧为内嵌中性深灰
   (195,195,195) 仅 481×34px。改为共享 PressFeedback palette (#CAC9D0 浅色/深色自适应)、设置行
   `.listRowBackground` 整行填充 + SettingsRowPressTracker 报告 isPressed，保留 0.12s 保持/防双击；
   胶囊/会话行同 palette；同步更新 3 个源码契约测试（R193PressFeedback 等最终 PASS）。
4. **MinisDev 重扫**：RootHide 扫描持久缓存（schema/app 版本/廉价元数据指纹、64KB、generation/ticket、
   损坏/升级回退、部署/删除/重置/恢复显式失效）+ rootfs 体积 300s 缓存；检查中显示既有 Checking 文案。
   R194MinisDevScanCacheTests 22 checks 通过。边界：体积显示最长滞后300s；元数据级指纹。
5. **Quick Look 顶栏分界**：为 iOS<16.4 自托管 UINavigationBar 配置不透明 systemBackground /
   shadowColor clear / 四种状态 / non-translucent，消除白-灰带-hairline-白；QL 仍钉在栏下、
   Share 仍走 MinisSharePolicy。R192QuickLookShareCrashTests 8 条 PASS。真机深色/灰底文档待确认。
6. **R17–R19 欠账/接线**：
   - P2 有界首屏：Phase A SQL keyset tail page 有界显示解码/预览+Task.yield，Phase B loadSession 返回前
     完整 agentHistory/用量/快照，vm.messages 有界；compact/远端走旧全量路径再切窗口。
     R194DisplayP2FirstScreenTests 全部通过。边界：完整 raw+agentHistory 仍返回前全量解码、窗口级消费者受限。
   - P6/E3 媒体：ThumbnailCache 指纹重载接入 ImageAttachment/VideoAttachment/MinisMediaViews 三条主路径，
     `.fileDecode` lease 真实生效，file_write/file_edit 成功后 noteFileRewritten + fingerprint 失效；
     R18CachePolicyTests/R181E3E4TaskSchedulerTests 增量断言 PASS。
   - FileGuard：fakefs open/truncate 新增 WRITE/TRUNCATE syscall 保护（O_WRONLY/RDWR/TRUNC/APPEND 已存在
     regular 文件；git 内部豁免），复制型 Recovery Trash（先复制后删、fail-closed、restore/empty API、
     设置 UI 开关/统计/清空）；R194FileGuardTrashTests 74 checks PASS。边界：file_write/file_edit host 写入、
     device/builtin 文本预检、已打开 fd/硬链接、逐条恢复 UI、自动清理等未覆盖。
   - N2：UsageLedgerStore 占位行 hasUsageSample=false、loop-end/activity 订阅补抓 live run、modelIds
     多模型并集、父删级联 removeSession 并挂接 ChatStore 删除 funnel；R194DebtGuardTests 真实运行通过。
   - Widget：真实 active/delegating→running、unreadSessionIds、paused→unfinished（不含预览）；隐藏正文
     保持；等价快照去重减少编码/写盘/刷新。
   - Soul：每次 donation 记录 identifier，关闭优先 `INInteraction.delete(with:[String],completion:)`
     精准撤回，legacy 升级分支才 deleteAll。
   - 本地化：catalog 4467→4492（+25 三语 key；129 既有 key 补缺失语言：zh-Hant+123/en+12；+210 语言值），
     22 新功能文件 502 位置 issues 167→0。边界：Provider 定义 runtime 错误/status 未包 AppLocalized、
     既有 zh-Hans 占位符语序未改、Widget extension 携带 xcatalog 未验证。
   - 测试精简：去重 MinisDevRootfsInstaller 第二次调用；新增 5 个必要 harness；不跑 XCTest；旧行为/安全
     契约保留；不通过删测试来换绿。

## 4. R17–R19 欠账审计结论

`docs/r19.4/R19_4_DEBT_AUDIT.md`（84KB）为权威审计（另有 `.tmp/r194-quick-audit.md` 快速交叉复核）。
真正未完成/未接线项：P2 部分、P6-WIRING/E3-MEDIA、PROV-SAFETY 部分、L10N-NEW、QUOTA-TEST；原计划
安全降级之外的 E1 全后台预算/E4 严格背压/C1–C2 全量删 Compat/VAD 属理想化边界。R19.4 已处理 P2/P6/
FileGuard/N2/Widget/Soul/本地化并补 Provider 安全多数项；**未修** `ProviderQuotaTests.swift` 旧 harness
（仍缺 NetworkSessionFactory 桩/过期 UI 断言，未纳入 gate，不声称通过）。

## 5. 仍未清零/未验证（必须诚实披露）

- 全部真机交互与性能：Provider 定义页（含 R19.3 root cause 未唯一证实）、预览顶栏、按压整行背景深浅色、
  环境变量导出 UI/剪贴板/文件保存、MinisDev 缓存命中与失效、P2 会话打开/发送/压缩/截断/流式/上滚、
  Thumbnail 真实滚动/覆盖刷新、FileGuard syscall 弹窗/trash/restore、WidgetKit 实际渲染、Soul 分享面板缓存、
  新本地化文案——均待机主真机验收，不以 CI/静态审计代替。
- P2：loadSession 返回前仍全量 loadMessages/构建 agentHistory（首屏显示解码有界但完整 raw+history 内存峰值仍在）；
  compact 会话仍构建全量展示再切片；远端/尾页空/指纹不可用走旧路径；chat 内搜索/自动标题等只看窗口；
  页首截断/单轮>600 行折叠边界可能与全量略异；loadSession 期间 composer 未禁用的既有竞态仍在。
- ProviderDefinition：JS 硬超时/资源隔离仍缺（while(true) 占请求线程，不占共享锁/主线程）；无 fetch/
  onResponse/流式响应；D=0 空态防御性重写+诊断仍需真机确认能解决原挂起；错误文案英文 NSError。
- FileGuard：ftruncate/mmap 已打开可写 fd 不再复查；保护开启前已打开 fd/SCM_RIGHTS/硬链接别名/
  host FileManager file_write/file_edit/device builtin shell 未覆盖；O_RDWR 只读用途可能保守弹窗；
  同一命令同文件夹 allow 共用；trash 只对 hook 有 hostPath 的路径有效；rm -rf 无事务整树恢复；
  无自动淘汰/上限；payload-manifest 崩溃残留未引用 item；restore TOCTOU 理论窗口；无逐条恢复 UI；C 改动未本地编译（CI 已编译通过）。
- P6：HTTP(S) ImageAttachment、大图预览、全屏、ChatInputBar gallery、ToolLiveSheet/LinkAndDrop gallery
  等仍直接解码未接租约；VideoAttachment 已缓存旧对象不自动重建；取消是 waiter 级非 decode 级。
- N2：占位行只记 id 集合不拆 per-model token 桶；从未被任何 observer 见到的 run 仍可能无行；
  Widget 写入仍主线程编码/写盘；Soul 升级后先改身份再关闭的旧无 id donation 仍走一次性 deleteAll。
- E1/E3/E4：P6/E3 媒体已补，但非所有后台任务套预算、非所有网络/媒体租约、E4 非严格背压/spool 无磁盘硬上限；
  C1/C2 未全量删 Compat/VAD/setCachedHeight；QUOTA-TEST 未修；全量历史 catalog 缺口未审校。
- 背景切换 337–402 ms 停顿（→ Background/iSH governor 附近）未改；Settings 根页 3–6.6s 首次展示未整体证明消除。
- 包体对比：R19.4 TIPA 114,506,195 B vs R19.3 114,343,715 B：**+162,480 B（+0.1421%）**；展开 329,317,764 vs 328,967,886：+349,878 B（+0.1064%）；vs R19 113,909,305 B：+596,890 B（+0.5240%）；AOJIT/rootfs 不变。静态包体变化，不是运行性能/存储收益。（静态字节，不是运行性能/耗电收益）。

## 6. 回退

- 新包 1.10.2(16) bundle `com.openminis.app`，可用保留的 R19.3 1.10.1(15)、R19.2 1.10.0(14)、
  R19 1.9.0(13) TIPA 覆盖回退（同 bundle；旧数据自行备份）。不要用其它 bundle/未签名包覆盖。
- 代码回退点：tag `r19.4-rc1`（最终 docs 提交）/代码 commit `82011c9`；R19.3 `r19.3-rc1`=7122277。
- 未发布 GitHub Release，无线上用户影响。
