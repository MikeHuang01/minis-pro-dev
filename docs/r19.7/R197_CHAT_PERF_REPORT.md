# R19.7 聊天热路径性能（perf-chat）

用户反馈：会话上下文很多、做项目时软件有时卡顿，尤其会话界面。本文件记录定位、改
动、量化证据与未验证边界。**未做真机与类型检查**（本机 Windows 无 Swift/Xcode），
只做了 tree-sitter 语法解析 + 纯算法微基准。

## 1. 定位到的热点（代码调用路径）

1. **AIChatView.body 每帧全量扫描（最重要）**
   `AIChatView` 通过 `CachedViewModel` 无条件转发整个 vm 的 `objectWillChange`，因此
   body 在每次流式 tick、输入框每次 keystroke（`@Published inputText`）、每次
   `isNearBottom`/`isAtFirstTurn` 写入、以及任何无关发布时都会重算。body 里
   `floatingToolPreview` 对 `vm.messages` 做 `filter(...).flatMap{ blocks.filter }`，
   `hasFloatingPreview` 又依赖 `hasAnyToolBlocks` 的 `contains{}`，且 `hasFloatingPreview`
   在 `messagesArea` 内被读 4 次（2×`padding(.bottom:)` + 2×`animation(value:)`）。长项目
   会话是 `O(messages × blocks)` 的全扫，反复发生。

2. **applySnapshot footer 判定 O(N²)**
   `MessageListV3Coordinator+Snapshot.swift` 的逐消息循环里，对**每个 assistant 消息**
   调 `messages.last(where: { $0.role == .assistant })`。每次调用从数组尾部回扫到最后一个
   assistant 行，成本 `O(trailing)`；当会话尾部有 k 个非 assistant 行（排队消息 /
   systemInfo / compact divider，项目会话常见）时整体 `O(N·k)`，且**每次流式 block 数
   变化都会重跑**。

3. **applySnapshot seed 循环 O(N²)**
   同一函数的 seed 循环对**每个 `.wholeMessage`（user 气泡）行**调
   `messages.first(where: { $0.id == msgId })`，即每行一次全表线性扫描 → `O(N²)`。

## 2. 改动（5 个现有文件 + 1 个新测试 + 1 个基准脚本）

- `src/ios/Agent/Chat/ChatModels.swift`
  - 新增 `enum ToolPreviewStructure`（标记块 `BEGIN/END R197 ToolPreviewStructure`，
    Foundation-only，`NSLock` + `nonisolated(unsafe) ` 计数器）：只在“哪些块带
    `toolStatus`”的**结构**可能变化时自增。
  - `ChatMessage.blocks`、`AssistantBlock.toolStatus`（仅 nil↔non-nil 边沿）、
    `ChatMessage.isCompactedHistory`（值变化）加 `didSet` bump，集中覆盖所有增删/成员
    条件变化点。
- `src/ios/Agent/Chat/AIChatViewModel.swift`
  - `messages` 数组赋值时按“元素身份变化”bump（`zip(...).allSatisfy`），只在数组被替换
    时前进，不在原地内容/状态变更时前进。
- `src/ios/Views/Chat/AIChatView/AIChatView.swift`
  - 新增 `ToolPreviewMemo`（普通引用类型，`@State` 持有），`revision` 为
    `UInt64?`（`nil`=未解析，**空结果也会被缓存**，避免无工具会话反复全扫）。
    命中路径先比较 revision 再决定是否遍历 messages —— 真正的 O(1) 快路。
  - `AIChatView` 新增 `@State var toolPreviewMemo`。
- `src/ios/Views/Chat/AIChatView/AIChatView+MessagesArea.swift`
  - `floatingToolPreview` 与 `hasAnyToolBlocks` 都改走 memo，消除同一 body pass 内的多次全扫。
- `src/ios/Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift`
  - footer 的 `lastAssistantMessageId` 提到循环外；seed 循环改用一次构建的
    `messageById: [UUID: ChatMessage]`（**特意不用 `messageIndex`**：它按渲染窗口
    `displayMessages` 建索引，翻页后与完整 `messages` 有偏移；`messageById` 与旧
    `first(where:)` 搜索同一数组，语义等价）。
- 新增 `src/ios/MinisTests/Standalone/R197ChatPerformanceTests.swift`（未改共享 gate
  runner，由 lead 统一登记）。
- 新增 `tools/r197_chat_perf_bench.py`（可在无 Swift 主机复算）。

## 3. 一致性/正确性论证（关键）

- 预览成员谓词 = `role == .assistant && !isCompactedHistory && toolStatus != nil`。
  三个分量分别被三个 `didSet` 覆盖；`messages` 替换被 vm 覆盖。因此任何成员变化都会
  推进 revision → 缓存必然重建，不会读到旧集合。
- 状态**值**变化（streaming→running→success）不动 revision；缓存里保存的是块的**引用**，
  视图直接读其 `toolStatus`，所以状态更新仍然即时可见，同时不触发重建。
- `isCompactedHistory` 原地翻转（数组身份不变）也会 bump，补齐了原数组观察者的盲区。

## 4. 量化（`tools/r197_chat_perf_bench.py`，同谓词模型，非真机）

fixture：800 消息 / 2340 块 / 1950 tool-bearing。

| 项 | 改前 | 改后 |
|---|---:|---:|
| 悬浮工具预览，20000 次 body pass 的块访问 | 46,800,000 | 2,340（一次遍历后 O(1)） |
| 同规模每秒 60 pass 的块访问 | 140,400/s | ~0/s |
| 边沿失效（nil→non-nil） | — | 正确纳入新块 |
| seed 扫描单位（n=600） | 90,000 | 600（150×） |
| seed 扫描单位（n=2000） | 1,000,000 | 2,000（500×） |
| footer 额外回看次数（n=2000，+40 尾部行） | 40,180 | 41（980×） |
| footer 额外回看次数（n=2000，无尾部行） | 1,000（仅 N 次冗余回看，非二次方） | 1（一次从末尾命中） |

> footer 的基线诚实口径：只计新增的额外回看次数；每行原本就有的 `id` 比较不计入
> before/after 差量。无尾部非 assistant 行时旧实现是 N 次冗余回看（O(N)，非二次方），
> 新实现一次命中；有排队/systemInfo 尾部时才退化为 O(N × trailing)。工具预览和 seed
> 字典才是本轮收益最大的两项。以上为同谓词 Python/Swift 计数模型，不是 iPhone 实测。

## 5. 未验证边界（必须如实）

- **未真机**：卡顿是否体感改善、滚动帧率、内存/CPU 均未测；本轮只消除算法层的重复
  全扫，属“必要非充分”。
- **未做类型检查**：本机无 Swift/Xcode；只过 tree-sitter 语法。`@State` 持普通 class、
  `nonisolated(unsafe)`、`zip(...).allSatisfy` 等均已尽量保守写法，但需 CI `swiftc` 验证。
- `blocks` 的 `didSet` 对“写入相等数组”也会 bump（注释已写明），不影响正确性，仅多一次
  重建。
- 未改动 `SettingsSheet`/`Compat14UI`/`Providers` 视图、`xcstrings`；未做 git commit。
