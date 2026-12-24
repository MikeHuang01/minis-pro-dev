# Minis Pro R19.3（1.10.1 build 15）最终构建报告

> **结论：真实 macOS CI 已成功产出 R19.3 候选 TIPA（1.10.1 / build 15），
> source gate 全绿、Xcode Release `ARCHIVE SUCCEEDED`、独立包审计通过。
> 本版含 4 项 R19.2 真机新反馈修复；仍待机主同机真机验收，且 §5 列出尚未清零的
> 产品/性能边界，不代表“全部理想化边界已清零”。未进入 R20，未发布 GitHub Release。**

## 1. 最终候选包

- 文件：`deliverables/R19.3/MinisPro-R19.3-1.10.1-15-TrollStore.tipa`
  （与 `package/MinisPro-TrollStore.tipa` 字节一致）
- 大小：**114,343,715 B**
- SHA-256：`c7cdf613db1d84ab56b65ba258885b8b5322400c8c0386010bf4a12873eb9254`
- bundle：`com.openminis.app`；`CFBundleName = Minis Pro`
- 版本：**1.10.1 (build 15)**，主程序/Share/FileProvider/AgentWidget 全部一致
- 最低系统：主程序/Share/FileProvider **16.0**；AgentWidget **16.2**
- 主 Mach-O LC_BUILD_VERSION：minos 16.0.0，sdk 26.2.0，platform 2 (iOS)
- `dsymInsideArchive=[]`；展开 `.app` **328,967,886 B**；archive entries 299，
  localized resources 129。
- unsigned IPA：**110,944,535 B**，SHA-256
  `435ecdfe84e9a7bbe3551e6b3bb670909156b17e38f5b2683762d791312468a9`。

## 2. 构建与验证来源

- GitHub Actions **run `51575945298`**（`r18-build.yml`，workflow_dispatch，
  ref `r19.2/dev`），云端 head_sha **`ab3f014c60cc9d4949255efe7b209f716dcaa906`**
  （本地 `5408cd0` 的树；在 R19.2 最终 `7d10a5f5` 基础上增加 R19.3 修复与版号）。
- runner **`1000000724`**，`macos-26`（macOS 26.7.3 arm64，build 25G342）；
  Xcode **26.3 (17C529)**，SDK **26.2**，Swift **6.2.4**，Go **1.25.5**。
- 作业全成功：source gate **PASS** → Xcode Release **`** ARCHIVE SUCCEEDED **`**
  （`xcodebuild.log` **2,752,817 B**，`: error:` 计数 0；`: warning:` 1375 条为编译
  警告，不当作 0 warning）→ unsigned IPA/TIPA 打包 → 静态审计 → 上传成功。
- 本地独立审计 `scripts/r17_package_audit.py`：
  `--expected-version 1.10.1 --expected-build 15 --expected-min-ios 16.0
  --min-aot-bytes 100000000` **exit 0**，结果 `independent-audit.json`：
  - AOJIT ABI `c7e70f43` / 25 images / 段 **115,241,820 B** 不变；
    rootfs **3,984,116 B** 不变；`version=1.10.1 build=15 minimumOS=16.0`。
  - 版本扩展检查：AgentWidget 1.10.1(15)/16.2；FileProvider、Share 1.10.1(15)/16.0。

### GitHub artifact digest ↔ 本地 SHA-256

| artifact | id | 大小 (B) | SHA-256（GitHub digest = 本地下载） |
|---|---:|---:|---|
| packages | 17766675775 | 223,964,975 | `4b74ae90d04500024d01b84fb8e00f89bbd24a06878dcd16f0b47e5c57e40267` |
| dSYMs | 17766061520 | 46,309,302 | `ccdbdf827551d77d38ab1cba2aad46f2842eb3490dcea5d34a5d87900474f6d1` |
| xcodebuild-log | 17765148502 | 173,137 | `a3c9a1cca9a6ac4e6f3c85d7e01c78dc3c532ad573b9b95e86b61d497dd6ce9f` |
| standalone-test-logs | 17764660428 | 77,694 | `e5b1a5dee89d5eef0e74c962dd5040c98c0d4b602ddeb82a7b7d2b8a50dd101d` |

全部保存在 `deliverables/R19.3/` 的 zip 与解压目录；packages zip `testzip=None`。

源码分发包（本地 tag `r19.3-rc1`，提交 `60795b7`，文档含本报告）：

- `MinisPro-R19.3-1.10.1-15-source.zip`：129,487,506 B，5,584 条目，
  SHA-256 `181f1b485f7ff2216bd1d03476a35d24b5644f686d49d925d4c864dc76cd28b9`。
- `MinisPro-R19.3-1.10.1-15-source-iOS-light.zip`：108,356,754 B，4,391 条目，
  SHA-256 `6e86c82011324cf83d21611e1b2e7b61b147bab3688401e481b6bae6b5f963c0`。
- 轻量包排除 `ci-source/feature.patch` 与 `src/android`，保留设计源/iOS 源码/模型/
  tokenizer/本地化/扩展；均 `ZipFile.testzip()=None`。

### source gate / XCTest

- source gate 汇总 `SUMMARY.txt`：**Standalone gate aggregate result: PASS**
  （2026-12-24T11:33:58Z），**84 个日志全部通过**，含 R19.2 全部既有门禁与
  R19.3 三个新 harness：
  - `R193ProviderDefinitionHangTests`：PASS（页面刷新不再更换 identity）。
  - `R193EnvImportTests`：PASS；生产 `EnvVarImportParser` 在 macOS 以真实 `swift`
    子进程编译并执行 dotenv/JSON/转义/错误/500 条上限共 25+ 断言。
  - `R193PressFeedbackTests`：PASS；锁住非对称动画、0.12s 按住高亮、防双击。
  - `SkillSettingsNavigationInvariantTests`、`ComposerThinkingControlTests` 等均保持 PASS。
- **XCTest（模拟器）**：R19.3 同一 7 套件的最终重跑 run `51587629686`（head
  `856c678b`，仅比构建提交 `ab3f014c` 多 R19.3 文档提交 `60795b7`/本报告）在交付时
  仍处于 macos-26 runner 排队；此前 run `51582330343`/`51582879407` 被 GitHub
  capacity 取消（runner_id=0，未执行任何测试，不算通过）。故**本报告不声称
  R19.3 XCTest 已全绿**；已实际通过的是 R19.2 最终提交 `c4049a63` 的 **80/80**
  （run `51558532825`，证据 `deliverables/R19.2/final-xctest-51558532825.zip`）。
  R19.3 的真实 Xcode archive、独立包审计、84 个 source gate 日志已通过；XCTest
  待 runner 可用后补充。这是待补验证项，不冒称完成。

## 3. 本版四项真机反馈修复（详见 R19_3_IMPLEMENTATION_REPORT.md）

1. **AI 服务商定义文件页卡死**：根因 `ProviderDefinitionViews.reload()` 在
   `.id(refreshId)` 上每次生成新 UUID → `onAppear` 无限重建，18:05 设备日志
   HangDetector 27 秒后被 SIGKILL。已去掉 identity churn，刷新只更新状态。
2. **Soul「你」UI 对齐 Minis Bot**：分享联系人 Toggle 独立卡片+卡外说明；「你」
   改为三行 LabeledContent（头像/显示名称/称呼，右值“未设置”或缩略图，占位
   “可选”），移除大蓝头像按钮；文案/说明按 Bot 原中英文并补 zh-Hant；保留头像
   emoji/照片/移除、保存、开关等全部功能。
3. **环境变量导入文件/粘贴**：新增顶部导入菜单（粘贴/选择文件…）、`.env` 与 JSON
   解析器、预览确认、新增/覆盖/跳过统计、覆盖保留原备注与开关、invalid 行列表、
   500 条上限、安全作用域文件读取与 1MB 输入上限；新增 15 个本地化 key。
4. **点击深色按压反馈**：把共享/设置/会话按压样式改为“按下立即全深度，松手
   0.12s 淡出”；设置根列表点按松手后保持整行深色 0.12s 再推页并防双击；解决
   R19.2 因对称缓入+立即推页导致快速点击看不到深灰的问题。颜色沿用浅色 0.20/
   深色 0.15（Bot 原视频实测≈RGB202,201,208）；无缩放/布局变化。

版本变更：pbxproj 全部 14 处 `MARKETING_VERSION=1.10.1`、`CURRENT_PROJECT_VERSION=15`
（主 app + 三扩展），workflow source grep、expected audit、标题/metadata 同步。

## 4. R17–R19 欠账复核结论（诚实）

**已经落实、有 R19.2/R19.3 真实构建或测试证据的**：

- R17：D1 多 pending 本地重试保存（含独立 UI 重试入口）、D5 消息/其余 JSONL 类别
  有界 reader、P2 展示草稿离主线程与代际提交门、E1/E2/E3/E4 初期接线、N2/N3、C1。
- R18：P2 DB keyset 读层与 V3 首屏有界/上滚 DB 页、E1 LaunchTaskBudget 对自动模型
  发现、语音目录预取、聊天前后台让出；E3 模型/配额/搜索/备份/主网络租约；E4 spool；
  N2 持久账本；C1/C2 最小清理；D1 重试。
- R19/R19.2：Skills 只读分页/受控编辑、Quick Look AirDrop 崩溃 mitigation、
  用量/价格、ProviderDefinition、Soul/导出、文件保护、Widget、按压/胶囊，以及
  R19.2 80 项模拟器 XCTest 全绿（run 51558532825）。
- **仍不满足“全部理想化边界清零”的**：见 §5。它们不是本轮四项反馈的阻塞项，但
  不能对外宣称 R17–R19 所有计划均已 100% 实现；其中 P2 首屏解码峰值、Provider
  定义协议/超时、E1/E3 全覆盖、文件保护无回收站/原地写入边界尤其需要如实披露。

## 5. 仍未清零的实现边界

- **P2 不是完整“显示/模型历史分离”**：`loadSession` 仍全量 `loadMessages` 给模型
  历史，`vm.messages` 保留全量；V3 只是把首屏渲染窗口有界并上滚时按 DB keyset
  读更早页，**首屏解码峰值未真正下降**；stream/compact 重载会清空已加载旧页重读。
- **E1/E3/E4 覆盖边界**：E1 不是所有后台任务都套预算（Marketplace 按需不预取）；
  E3 不是每个媒体解码/网络/配额路径都有租约；E4 `TerminalOutputStagingBuffer`
  是内存上限+临时文件缓冲，不是严格生产者背压；极端磁盘增长/同步 I/O 风险仍在。
- **ProviderDefinition**：仅 `onRequest` 请求改写（url/method/headers/body），无宿主
  `fetch`、`onResponse`、流式响应改写；无 JS 执行硬超时/资源隔离（死循环可卡住
  串行队列）；安装语法验证会执行顶层代码；一个 provider 只走第一个 enabled 且
  关联的定义；脱敏仅原始 credential 值。**不能原样兼容 Bot 全部定义。**
- **FileGuard**：iSH syscall 级拦截；device/builtin 文本预检可被变量/glob 绕过；
  不拦原地写入（`>`/truncate/cp over/dd/file_write/file_edit）；**无回收站**。
- **Widget**：running/unfinished/unread 部分简化；无真机 WidgetKit 验证。
- **Soul 联系人**：依赖 Intents/系统分享缓存，实际显示需真机；关闭时
  `INInteraction.deleteAll` 会清除本 App 的全部 donations（当前仅此一处）。
- **C1/C2**：仅最小安全清理；VAD 仍关闭；Compat 未全量删除；`setCachedHeight` 等保留。
- **ProviderQuotaTests**：旧独立 harness 原本缺 NetworkSessionFactory/旧 UI 断言，
  未纳入新 gate 列表，不声称通过。
- **真机未验收**：R19.2 与 R19.3 全部修复均需机主在 iPhone15,3 / iOS16.0.2 实测；
  CI/XCTest/静态审计不等于真机通过。R19.3 的按压反馈强度/时长、Soul 视觉、环境变量
  导入及 Provider 定义页均需肉眼/操作验证。

## 6. 包体变化

- R19.3 TIPA 114,343,715 B；展开 app 328,967,886 B。
- vs R19.2 114,313,181 B：**+30,534 B（+0.0267%）**；展开
  328,891,680→328,967,886：**+76,206 B（+0.0232%）**。
- vs R19 113,909,305 B：+434,410 B（+0.3814%）；这是静态包体变化，不是运行性能/
  存储占用收益数据。AOJIT 段、rootfs 均未变。

## 7. 回退

- 新包 1.10.1(15) bundle `com.openminis.app`；可用已保留的 R19.2 1.10.0(14) 或 R19
  1.9.0(13) TIPA 覆盖回退（旧数据自行备份）。不要用其它 bundle/未签名包覆盖。
- 代码回退点：`r19.2-rc1`（9bd976b，R19.2 最终文档提交；app 代码为 7d10a5f5 树）
  或 `r19.0-rc1`/`d45c29d`。R19.3 本地 tag `r19.3-rc1`。
- 本轮未发布 GitHub Release，无线上用户影响。
