# R17 第一批 B0 范围、风险与 Actions 预算

## 文件范围

### B0：交付流程与基线

- 删除/移出 active：`.github/workflows/build-r4.yml`、`.github/workflows/r10-record-aot.yml`（原件保存在 `docs/history/`，仅作历史证据，不会被执行）。
- 新增：`.github/workflows/r17-build.yml`（唯一候选构建入口，只上传 artifact，无发布步骤、无写权限）、`.github/workflows/release.yml`（独立手动审批发布，当前不派发）。
- 新增：`scripts/r17_prepare_aot.py`、`scripts/r17_package_audit.py`、`scripts/r17_run_standalone_tests.sh`、`scripts/r17_tests.py`、`scripts/r17_verify_release.py`、`tools/r17/package_report.py`。
- 固定输入：以 8 个按字节连续分片 `ci-inputs/aojit-images.zip.part-aa`…`part-ah` 存入仓库（每片约 6.63 MiB，避免单次 Git/API 大二进制上传被网络或网关拒绝；不改变归档原始字节），CI 按通配排序拼回 `out/aojit-images.zip` 后由 `r17_prepare_aot.py` 校验完整 SHA-256；总计 55,632,003 B，SHA-256 `2d81ceb78185cdc42b6f831bac55c54bc22f3b958a9f2c80eff092787cfded6a`，来自已验证 R16 `aojit-images` artifact `17385839112`，run `50673946693`，25 镜像 / ABI `c7e70f43` / JIT code version 11。
- 版本标识：主工程与扩展由 `1.8.0 (8)` 提升为 `1.8.1 (9)`，bundle ID 不变，便于覆盖安装区分；这是 R17 候选的版本标识，不代表已发布。
- 更新源码契约测试只改原测试对旧单体 workflow 的路径/硬编码 R16 发布说明依赖，改为验证新的测试入口、只读构建和独立审批发布；R16 历史发布说明仍可从归档读取。未削弱行为断言。

### B1：数据可靠性（在独立工作树完成后合并）

- D1：`ChatStore+Messages.swift` 及直接调用方/测试；可能波及持久化调用点。
- D2/D3：`BackupImporter.swift`、`BackupImporter+Categories.swift`、`ChatStore+BackupRestore.swift`、`ChatStore+Schema.swift`、`ChatStore+CompactMarkers.swift`。
- D4/D5：`BackupFormat.swift`、`BackupExporter.swift`、`BackupImporter+Categories.swift` 及新 JSONL 读取器、`ChatStore+Messages.swift`/`BackupRestore.swift` 的序列化恢复路径、测试。
- 预计集成时需要手工解决 D2/D3 与 D4/D5 在恢复写入/读取上的交叉；以 D1 的错误分类和 D2 的许可不变量为共同基础，不能简单选一边丢弃。

## 主要风险与处置

1. **Windows 无 Swift/Xcode**：本机仅能做源码审查、Python 辅助测试、静态核对；真实编译、XCTest、归档/打包由 GitHub Actions 完成，失败时保留真实日志并逐次修，不把未运行说成通过。
2. **私有仓库无历史缓存**：`.github/workflows/build-r17.yml` 使用严格缓存键、移除 fallback 与 DerivedData 缓存；首次需冷建 LAME/FFmpeg/iSH/rootfs/Rclone/AOT objects，可能数小时。Actions 预算用尽时需向机主报告，不换公开仓库绕行。
3. **网络不稳定**：本会话已遇 GitHub 443 间歇失败、R16 TIPA 下载很慢；推送/下载/运行都用幂等重试或 API 查询，不重复派发构建。
4. **保护现有数据**：D1–D5 是数据正确性改动，不能以性能/进度为由删失败路径或恢复拒绝检查。不能证明 A（运行中）与 D（缺父行）不被写时，不发布 TIPA。
5. **测试性质**：既有 standalone 多数是源码契约，新增 XCTest/纯逻辑测试需实际执行。若模拟器/测试宿主无法建立，明确列出未运行的 L2 层，不能拿源码字符串匹配替代行为验证。
6. **发布安全**：构建 job 只有 `contents: read`，旧发布工作流不再 active；发布环境若当前私有仓库计划不支持 required reviewer，则不发布，只给私有 artifact/本地包，待机主确认。
7. **真机指标不可在此测量**：启动、内存 footprint、CPU、发热、耗电、帧率、真实网络/磁盘压力一律标“待真机验证”；可测量的只有包体字节、归档内容、自动化测试结果与 CI 构建时长。

## 预计 Actions 次数（计划值，非承诺）

- 基线辅助/私有仓库连通与首个候选验证：预计 1 次 source-tests + 1 次 build（build 依赖测试通过）；若编译出现由新改动导致的真实错误，预计额外 1–3 次修复重跑。
- 每次完整目标：**约 2–4 次 workflow run**；source-tests 预计数分钟，build 首次冷构建预计 1–3 小时；若命中新仓库缓存，后续可明显缩短。实际耗时/分钟以 Actions 页面为准，本轮结束如实记录。
- 不启动发布 workflow（0 次发布），不消耗公共发布或覆盖任何现有 R16 Release。

## B0 通过条件

- 私有仓库存在 R16 基线 tag 和 R17 分支/提交；旧包与输入哈希留存。
- `r17-build.yml` 只在手动 dispatch 后运行，最终 artifact 包含经审计 TIPA、unsigned IPA、dSYM、完整日志、工具链/包体报告；无 `gh release` 路径。
- 新 helper 测试通过；全部旧 standalone 入口有可追踪日志；CI 实际成功/失败均记录。
- 最终 TIPA 的静态审计与 R16 同口径包体报告生成；真机步骤和未验证项写清后才进入交付。

## 实际结果（2026-12-22）

- 预计 2–4 次，实际本日在私有仓库共派发 8 次（含早期 standalone 文件名/契约/模板参数错误与 D5 泛型/枚举/路径修复；全部失败均有日志、未用跳过/放宽测试掩盖）；最终 run `51043814754` source-tests + build 全成功。首次私有冷缓存构建在 run `51036056840` 成功（约 14m50s），最终使用缓存 13m14s；不是同条件基准。
- B0 通过条件满足：只读 artifact 构建、最终 TIPA 审计、unsigned IPA、dSYM（GitHub artifact 独立保存，本机同步留存）、构建日志、元数据、包体报告；0 个 Release，0 次公开发布，未派发 release workflow。
- B1 代码全部进入最终构建；但 D5 仅消息主路径流式化、D1 UI 保存重试未做、新增 XCTest 未在 L2 执行，已在进度表/候选报告明确列为未完成或未验证，不能把 B1 表述为所有验收项已通过。
