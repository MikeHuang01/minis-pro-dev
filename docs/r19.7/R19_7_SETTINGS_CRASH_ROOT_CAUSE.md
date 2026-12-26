# R19.7 设置闪退根因与修复证据

## 1. 结论

R19.6 的两次真机崩溃是同一份 **pre-fix 中间包**产生的同一个主线程 Swift 泛型元数据递归栈溢出。最终 R19.6 候选包没有被这两份 `.ips` 实际执行；而最终候选的 SwiftUI 结构仍保留足够的巨型泛型返回类型，所以“换回 typed `Compat14PathStack` + value link”并不能证明修复。R19.7 改为在最小边界做类型擦除，并新增构建后 dSYM 符号复杂度门禁与模拟器宿主布局烟测。

## 2. 两份 `.ips` 的身份（不是推测）

| 项 | 2026-12-26 04:40:48 | 2026-12-26 12:56:36 |
|---|---|---|
| 文件 | `Minis-2026-12-26-044048.ips` | `Minis-2026-12-26-125636.ips` |
| 版本 | 1.10.4 (18) | 1.10.4 (18) |
| pid / 启动 | 17116 / 04:40:47 | 20296 / 06:08:20 |
| `slice_uuid` / 主程序 UUID | `c10019c5-6807-31ec-b7a5-eedae8703e57` | **同为 `c10019c5-…`** |
| 主线程栈 | 138 帧 | **同 138 帧、同一偏移链** |
| 异常 | main thread `EXC_BAD_ACCESS/SIGSEGV/KERN_PROTECTION_FAILURE`，栈保护页写失败 | 同左 |

- 与 `c10019c5…` 匹配的二进制/dSYM/包来自旧下载 `.tmp/r197-final-download/`（run `51829726296`）：TIPA `a8d94aaf08b5176826611f9c53c3857422c450de72d61831709db7a5c9d8c840`、124,809,818 B；匹配 dSYM UUID 也是 `c10019c5…`。
- 交付目录最终 R19.6 TIPA `e6857f26…`、unsigned IPA、`deliverables/R19.6` dSYM 三者的主程序 UUID 均为 `e38b1788-475f-3750-86f9-8006384456c0`，与两份 `.ips` 都不相同。
- 因此 12:56 的日志只能证明旧候选再次崩溃，不能证明最终候选已被真机复测；旧/新候选都使用 1.10.4(18) 使这种混淆不可见。R19.7 将版本升为 **1.10.5 (19)**，验收必须以该版本与实际二进制 UUID 为准。

## 3. 栈与代码证据

通用崩溃链：

```
EXC_BAD_ACCESS (SIGSEGV)
libswiftCore  _gatherGenericParameterCounts
           → _gatherGenericParameters
           → DecodedMetadataBuilder::createBoundGenericType
           → decodeMangledType ↔ decodeGenericArgs（递归）
           → swift_getTypeByMangledNameInContext
Minis      ___swift_instantiateConcreteTypeFromMangledNameV2 + 0x40
```

用 UUID 匹配的旧 dSYM 与包内真实二进制核对：

- `imageOffset 0x7f88c` 是 `___swift_instantiateConcreteTypeFromMangledNameV2` 内把元数据结果写入缓存的指令。
- 调用方 `0x1549c30`（旧二进制的实际指令位置）前一条 `bl` 在 `0x1549c2c`，传参 `x1 = 0x109c4e328`；dSYM 在该地址的符号是 `SwiftUI._ConditionalContent<…AboutView…EnvironmentVariablesView…>` 的巨型嵌套 `settingsDestination` 返回类型元数据 pattern，缓存槽 `x0 = 0x10f6a43f8` 对应同一类型。
- 下一层 `0x1554df8` 位于 `SettingsSheet.settingsDestination` 生成的巨型条件视图构造中；外层 SwiftUI 视图链、`UIWindow`/`UISheetPresentationController` 转场布局均在同一调用栈。问题发生在设置 sheet 首次呈现、布局时解析 SwiftUI 视图泛型，不是数据损坏、SQLite、Keychain 或业务逻辑。
- 旧根写法 `.navigationDestination(for:) { settingsDestination(dest) }` 与 root `List` 在同一 body 表达式中，直接将整个 40+ 分支条件类型带入 body 构建。

最终 R19.6 虽然把根行改回 value link，但：

- `Compat14PathStack<Element, Content: View, Destination: View>` 仍把巨型条件类型放在 `Destination` 泛型参数与 `navigationDestination` builder 中；
- `settingsDestination` 仍以 `@ViewBuilder`/`some View` 返回所有分支嵌套的 `_ConditionalContent`；
- 根 `List` 的 `aboutSection` 与其他 section 的 `NavigationLink`/`.compatConfirmationDialog` 修饰器仍叠成极深 `TupleView`；
- 旧“源码包含某字符串”的断言只锁定当时写法，不验证 iOS 16 运行时泛型元数据深度。

## 4. R19.7 修复

1. `Compat14PathStack<Element: Hashable>` 只保留具体路由元素；内容与目标页面在 wrapper 初始化时转为 `AnyView`，SwiftUI `NavigationStack` 不再携带业务页面巨型泛型。
2. `SettingsSheet.settingsDestination` 改为普通 switch + `-> AnyView`；`settingsPage` 在每条独立分支中包 `AnyView(page.settingsNavigationResponse())`，不再生成 40 路 `_ConditionalContent`。首次 R19.7 CI dSYM 实测 destination 最大符号从 930 B 降到 **126 B**。
3. `settingsNavigationRow` 返回 `AnyView`；反馈按钮、确认弹窗及每个根行在进入 `List`/`Section` 的 `TupleView` 前分别擦除；8 个根 section 自身也返回 `AnyView(Section…)`，使 `List` 的 content 变成 `TupleView<(AnyView × 8)>`，而不是 8 个不同巨型 opaque 类型；`body` 最外层再包 `AnyView(root)` 后叠加 appearance 修饰器。第一次仅擦除 destination（destination 930→126 B，但 body 仍 950 B）；第二次只擦外层 root 后 body 符号仍 950 B，因为保留的 8 个 opaque section 仍在编译期展开。第三次因此同时擦除全部 section 本体，再由 CI dSYM 复测 body 长度。
4. 清理过时按压实现注释；更新按压/导航/ProviderDefinition 契约测试到新结构，移除虚假的“proven typed root”断言。
5. 新增 `scripts/r197_settings_metadata_gate.py` 并在真实 archive 后执行：解析 dSYM 的 Mach-O symbol table，检查编译产物中 `SettingsSheet.body` 与 `settingsDestination` 直接符号长度（回归阈值 800 B）。它拒绝已知崩溃旧包（body 1096 B / destination 929 B）和最终 R19.6 包（body 950 B / destination 930 B）以及仅擦外层 root 的中间 R19.7 构建（body 仍 950 B）；最终 R19.7 真实 dSYM（UUID d9569ca7…）为 **body 675 B / destination 126 B，门禁 PASS**，不能只靠源码 grep。
6. 新增 hosted XCTest `R197SettingsSheetHostingTests`，在模拟器通过真实 `UIWindow + UIHostingController(SettingsSheet)` 加载并执行两轮布局。该测试防宿主崩溃；**iOS 16.0.2 真机仍是最终判据**。

## 5. 验证口径

- 编译、Release、dSYM 门禁、模拟器 XCTest、独立 TIPA 审计的最终结果由 `R19_7_FINAL_BUILD_REPORT.md` 记录。
- 在机主安装 R19.7 并实际打开设置之前，不将本修复标为“真机已通过”。
