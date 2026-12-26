# Minis Pro R19.7（1.10.5 build 19）最终构建与验收报告

## 1. 最终候选（供机主真机验收）

- TIPA：`deliverables/R19.7/MinisPro-R19.7-1.10.5-19-TrollStore.tipa`
  - **124,861,621 B**；SHA-256 **`4ebd18b08063bcbd79f6d796613ef251db8a53ca54ecc8a4e7ff2ebd4ac8ab50`**
- unsigned IPA：`MinisPro-R19.7-1.10.5-19-unsigned.ipa`，121,448,036 B，SHA-256 `e6075b85722b5e7d5e97608579296cea353594241c0122b291c379bbfe058e58`
- bundle `com.openminis.app`；主程序/Share/FileProvider/AgentWidget 均 **1.10.5 (19)**；minOS 主/Share/FileProvider 16.0、Widget 16.2。
- 展开 `.app` 351,895,047 B；AOJIT 25 images 115,241,820 B；rootfs 3,984,116 B；archive entries 305；localized resources 129；mainBinary 264,093,008 B；dSYM 不在安装包。
- 本机独立重跑 `scripts/r17_package_audit.py --expected-version 1.10.5 --expected-build 19 --expected-min-ios 16.0 --min-aot-bytes 100000000`：**exit 0**；TIPA 重新计算哈希与 CI artifact 一致。

## 2. 真实 CI 证据

- Release run **`51915198827` SUCCESS**，remote compile code **`1b7d10edfb0184fe08425ca0e65fea8df8f26396`**，对应本地 HEAD `ab332dd`；macos-26 / Xcode 26.3 / SDK 26.2。
- standalone source gate **PASS，99 个日志**；含 `R197BotOfficialCompatTests`（真实 JavaScriptCore，**52 checks PASS**）、`R197ChatPerformanceTests`（25 checks）、`R197ProviderDefinitionAlignmentTests`、`R197ProviderWebSearchTests`，以及既有 R17–R19.6 门禁。
- Xcode **`** ARCHIVE SUCCEEDED **`**；xcodebuild.log 2,831,307 B，`: error:` **0**，`: warning:` **1417**（不称 0 warning）。
- 构建后元数据门禁 `Guard iOS 16 Settings metadata depth` **PASS**：最终 dSYM UUID `d9569ca7-57ad-3695-955b-78d62b90a162`；`SettingsSheet.body` 最大直接符号 **950→675 B**，`settingsDestination` **930→126 B**（上限 800 B）。已知旧包 body1096/dest929 与 R19.6 最终包 body950/dest930 均被该门禁拒绝。
- 最终源码模拟器 XCTest run **`51915249406` SUCCESS**（sha `1b7d10ed`，runner1000000917）；本版新加 `R197SettingsSheetHostingTests`，真实 `UIWindow + UIHostingController(SettingsSheet)` 加载并两轮布局；最终日志 artifact 未在本机完整下载（网络多次中断），故不在此臆写总测试条数；以 run 的 SUCCESS 状态与该 smoke suite 纳入 `-only-testing` 为据。
- 旧 run 中：smoke 首次编译暴露 `Section(header:footer:)` 写法错误、R197 官方兼容测试暴露 capabilities 对象被 `[...]` 定界符漏读及 3 条 harness 期望问题；均已修复并在最终 run51915198827/51915249406 验证，不把失败旧 run 说成通过。

## 3. 设置闪退：根因、证据与修复

完整证据见 `docs/r19.7/R19_7_SETTINGS_CRASH_ROOT_CAUSE.md`。

- 两份 `.ips`（04:40:48 与 12:56:36）主程序 UUID 都是旧候选 `c10019c5…`，同 138 帧栈、同为 `_gatherGenericParameterCounts→createBoundGenericType→decodeMangledType/decodeGenericArgs` 递归栈溢出；旧候选 TIPA `a8d94aaf…`。最终 R19.6 TIPA/dSYM UUID 是 `e38b1788…`，**没有被这两份日志真机执行**。继续用同版本号 1.10.4(18) 是混淆来源，R19.7 明确升到 1.10.5(19)。
- 根因不是数据/SQLite：SwiftUI 设置根由巨型条件返回类型与多行深修饰器 TupleView 构成，iOS16 打开 sheet 解构泛型元数据耗尽 1 MiB 主线程栈。只恢复 typed 路径/根 value link 不够；R19.6 最终包仍有巨大返回类型。
- R19.7：typed 路由值保留；`Compat14PathStack<Element>` 的内容/目标 builder 擦为 AnyView；`settingsDestination` 改普通 switch→AnyView；每个根行、反馈弹窗、8 个 section 自身、外层 root 层层在小边界擦除。CI dSYM 实证逐步把目标泛型从 930B 降到126B、body从950B降到675B。
- 新增构建后符号门禁与模拟器 hosting smoke。**真机打开设置仍由机主最终确认；在 iPhone15,3/iOS16.0.2 实测前不写“真机已通过”。**

## 4. 对照官方 Bot 的 UI/功能对齐

证据：`docs` 所属工作区 `.tmp/r197/video-analysis.md`、`bot-research-binary.md`、`bot-recipes/`（官方 Bot 二进制内嵌 recipe 与 JS 示例摘录，非猜测）。

1. **定义文件页**：按视频改为 顶部开关+说明 → 已安装（空态「尚未安装定义文件」）→ 添加（导入文件、URL 示例、网址导入、剪贴板、模板）→ 添加区脚注风险提示 → 底部红色清除日志和追踪+说明。移除定义页内联日志历史冗余（保留 clearLogs、逐 provider 日志/追踪开关与 Bot 元数据编辑器）。新增文案三语入 catalog。
2. **AI 服务商列表入口**：仍是同一 `SettingsDestination.providerDefinitions` value 路由，新增真实 `modelProviderDefinitions.enabled` 的「开启/关闭」状态，去掉与 NavigationLink 原生箭头重复的手动 chevron。
3. **服务商详情定义选择**：改为视频同款「AI 服务商定义文件」Section +「定义文件」Picker（无/已安装定义单选，切换时先解绑旧关联）；无关联显示不适用说明与「管理定义文件」入口；保留逐服务商记录日志/追踪两个真实开关。覆盖 OpenAI Responses API 在内的实例。
4. **服务商详情网页搜索**：新增独立「网页搜索」Toggle+「搜索适配器」Picker+动态说明，写入现有 `webSearch.adapterOverride.<id>`，并新增显式 `webSearch.providerEnabled.<id>`（缺省按自动路由决定，兼容旧用户；显式优先）。`WebSearchSettings/Policy/Service` 的可用性、自动、AnyNative 与真实搜索入口统一使用该 gating。全局 Agent Tools WebSearch 仍是总开关。
5. **适配器**：对已有真实后端做 UI 与路由：Anthropic、OpenAI Responses、OpenAI Chat、Gemini、OpenRouter（web plugin 官方 host）、xAI（web_search 官方 host）、独立 Tavily/Brave/Exa、自动/Off。OpenRouter/xAI 成为真实显式可路由 adapter，不再只是别名标签；不匹配 host 被拒。
   - **未实现，不造假菜单**：ChatGPT/Codex account search、GitHub Copilot、Kimi Code、GLM Coding Plan、Zhipu/Z.ai、Volcengine Ark、DeepSeek Search API、Qwen/Bailian、Moonshot、WorkBuddy。它们无本地 HTTP 契约实测，未添加到 Pro 菜单；与官方完整 15 项仍有这些后端差距，后续需账号/协议实测单独补。
6. **Responses**：视频未出现独立名为 RESPONSES 的菜单；本地化/二进制证明是 Responses API 格式与 `OpenAIResponsesSearch`。保留 Pro API Format picker（Chat Completions / Responses API），其详情页同样获得上述定义 Picker 与网页搜索设置，不虚构未知独立入口。

## 5. 官方 Bot JS 定义真实兼容层（不再只是自造 onRequest）

- 从官方 recipe 证据实现并接线：官方 `Provider/OpenAIProvider/OpenAIResponsesProvider/AnthropicProvider/GeminiProvider` 继承链、`registerProvider`、`ProviderError`；静态 `id/name/version/api/format/fields/models/capabilities`；`async models(ctx)` 与 `async *send(req,ctx)`；`host.fetch`（`status/ok/headers/text/json` 属性、`lines()/events()/readText()`）、`store/sleep/uuid/now/crypto/base64/supports`；实例 `url/params/messages/tools/system/headers/auth` 及 `auth={header,field}`；声明式 rules 新增 `rename`、when `hasTools/hasImages/isAgentLoop/thinking/config.*`；capability 只减不加。
- **生产消费者已接上（不是死 API）**：
  - `ProviderConfigStore.performModelRefresh` 在后台调用 `fetchDynamicModels`，runtime 缓存成功结果并让 `botModels(for:)`/reconcile 注入普通模型，启动后保留上次成功列表；失败保留旧缓存。
  - `OpenAIProvider.sendMessage` 与 `streamMessage` 在 `buildRequest` 后、任何 HTTP/字节流创建前调用 `sendViaDefinition`；`openai-chat` 自定义 send 的非流式与流式文本/usage/finish 均转成既有 LLMResponse/LLMStreamChunk，零 vendor HTTP。其它 format 或返回 tool_calls 给出明确错误，不静默丢。
  - `AIChatViewModel+ToolDefinitions.makeAgentTools` 在请求末端应用 `effectiveCapabilityOverrides`：`tools:false`、`tools.web_search:false/reason`、imageInput 拒绝会从该模型实际工具 schema 移除；class 级 caps 以 `*` 覆盖动态模型，模型级合并只减。
  - 旧 Pro `onRequest/onResponse/onStreamEvent/fetch` 完整保留，旧 state 可解码。
- **仍不支持/边界**：`host.browser`（supports('browser')=false）、`ctx.thinking/sessionId` 未注入、`ctx.signal` 只是占位（真实取消靠 deadline）、auth expiresAt 不自动调度刷新、host.store 是 UserDefaults 命名空间且仅逐条64KB截断非全局配额、自定义 send 的 chunk 在定义返回后缓冲回放而非逐token透传、仅 openai-chat 自定义 Provider.send，多 send 定义只取首个。以上都是明确边界，不当作完全字节兼容或已实测所有第三方脚本。

## 6. 长上下文/项目会话界面卡顿优化

详见 `docs/r19.7/R197_CHAT_PERF_REPORT.md`；本机复跑 `tools/r197_chat_perf_bench.py`：

- V3 快照 footer 判定原在每条 assistant 行里 `messages.last(where:)` → 提到循环外一次；尾部有40个排队/systemInfo 行时额外回看次数 n=2000 从 **40,180→41（980×）**；无尾部旧是 O(N) 冗余回看1000→1，不夸称二次方。
- seed 循环原每个 user 行 `first(where: id)` 全表扫 → 一次建立 `[UUID: ChatMessage]`；n=2000 扫描单位 **1,000,000→2,000（500×）**，语义与原相同（按 messages 而非分页窗口 messageIndex）。
- 悬浮工具预览原 `floatingToolPreview`+`hasAnyToolBlocks` 每次 body 重扫所有 messages×blocks（后者在布局中被多处读取）。新增 Foundation-only `ToolPreviewStructure` 修订号，在 messages 数组元素身份变化、blocks 写入、toolStatus nil↔non-nil 边沿、isCompactedHistory 真变化时递增；`ToolPreviewMemo` 先比 revision，命中 O(1)，空结果也缓存。800消息/2340块模型下20000次 body pass 块访问 **46,800,000→2,340（20,000×）**，边沿/压缩失效行为测试通过。注：写相等 blocks 数组也会 bump，只多一次重建不影响正确性；token 文本增长不 bump。
- 这些是算法层计数模型/真实 Swift harness，不等同真机耗时/帧率；真机体感仍列验收项，不承诺所有卡顿清零。

## 7. R17–R18 历史核查与债务清理

- 审计 `.tmp/r197/audit-r17-r18.md`、`audit-r19.md`：R17 D5 通用批量 JSONL reader、失败保存队列已延续；R18.2旧 P2未分页/E3无消费者/E4无任务UI/N2旧结论是当时快照，R19.6源码已推进，不当作当前缺口。没有证据表明需要重写这些子系统；本轮保留并在最终 SHA 跑既有模拟器行为套件与 gate。
- 修正 R19.6 FINAL 关于远程视频的错误表述：源码最终是 AVURLAsset/AVAssetImageGenerator range-first，失败才 fallback 整段；未有任何 revert。README/handoff 原本正确。仍不声称所有服务器都只读所需区间。
- 清理 SettingsSheet 过时按压/面包屑长注释；移除 ProviderDefinitions 页内联 entries/visibleEntryLimit 状态与无效日志列表渲染；修复旧源码契约测试误把“typed 根”当修复证据的问题，换成 AnyView 边界+真实 dSYM 符号门禁；修复性能报告 footer 计数口径，不混用不同单位。
- 文档列出全部仍存边界：CloudKit系统内部调度/可能不回调、FileGuard文本预检/内核压力真机、E4 TTY真机吞吐、旧单行混合模型用量无法拆分、Widget/Soul/VAD真机、远程视频真机、Android未改。**这些不是本轮 CI 能证明完成的事项。**

## 8. 门禁定位（不混淆证据档位）

- **真实编译/归档/dSYM实测**：Release run51915198827；99 gate 日志在 `final-standalone-test-logs/`。
- **真实执行的行为 harness**：R197官方定义52 checks（JavaScriptCore + fixture）；R197ChatPerf 25 checks（Swift计数模型）；既有 R195 runtime、R196 TTY C harness、N2、FileGuard等。
- **源码契约/结构测试**：R193/R197DefAlignment/R197WebSearch等字符串/结构核验，不等于UI行为或类型证明；类型证明来自 Xcode Release 编译。
- **模拟器 XCTest**：run51915249406 SUCCESS，含 SettingsSheet hosting smoke；不含真机iOS16 runtime，不覆盖全部UI点击。
- **真机**：待机主按 `docs/r19.7/R19_7_真机测试步骤.md` 验收。先核对 1.10.5(19)，优先设置闪退，其次定义页/详情/网页搜索/官方脚本/长会话卡顿。未发布 Release、未进入 R20。
