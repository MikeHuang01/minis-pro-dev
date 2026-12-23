# Minis Pro R19 implementation report

> Candidate identity: **1.9.0 (13)**, branch `r19/dev`, code candidate
> `ead7807` (includes compile fixes `ceb2747`; GitHub snapshot `737e06c7`).
> This report covers implementation and static evidence; final
> CI/TIPA numbers live in `R19_FINAL_BUILD_REPORT.md`.

## 1. P0 device freeze — Skills file screen

The user-supplied R18.2 diagnostics (app 1.8.4 build 12, iPhone15,3 / iOS
16.0.2) were analysed in `.tmp/r19-diagnostics`:

- `crumbs-1798022968534.txt`: the final `skills.row.tap` / `skills.detail.appear`
  at 18:53:19.755 was followed by the footprint rising from ~76 MB to 245.8 MB
  in about 11 seconds. No breadcrumb existed between detail and file screen.
- `logs/minis-2026-12-23.log`: at 18:53:24 the first `MAIN HANG 2005ms` was
  sampled; repeated stacks were AttributeGraph / SwiftUI / UIKit / CoreText.
  `TextContainerGuard` recorded the `UITextView` being measured as
  `414 × 10000000` at 18:49:03 while the same hang grew memory to 301 MB.
- `crash-20261223-185320.log` and `crash-20261223-184859.log`: foreground
  SIGKILL after hang stacks; no memory-pressure kill, no disk wait in the top
  frames. Injected tweak libraries are present but the reproducible action is
  the file-row tap.

Root cause: the file screen still exposed a SwiftUI-hosted `UITextView` with
unbounded vertical measurement plus SwiftUI text/dirty/toolbar state around it.
R18.2's `UIViewRepresentable` removed `TextEditor`, but not the measurement or
state feedback cycle.

Change (`c6327c3`): `SkillFileEditorView` is now a stateless
`UIViewControllerRepresentable`. `SkillFileEditorViewController` owns the
`UITextView` with finite constraints to its root view, loads text once,
tracks dirty state without SwiftUI bindings, shows its own Save button, and
presents UIKit alerts. `SkillFileDetailView` only supplies navigation title.
Breadcrumbs now cover load start/end, didAppear, first edit, saved, save failed
and disappear. The R15/R16/navigation contracts were updated; the first CI
source gate run exposed and we fixed one exact-string mismatch in
`UIAlertController(title: AppLocalized("Error")`.

### R19 additional live-use feedback — context percentages disagree

The user's next in-app screenshot (20:21) showed the composer placeholder saying
**上下文已用 24% · 254.3k / 1050k** while the telemetry ring below showed
**33%** during the same running turn. Trace:

- Both displays start from `AIChatViewModel.contextUsage`, built from the
  provider-reported `latestContextTokens` against the effective model window.
- The telemetry ring reads that @Published value directly, including live
  per-API-call `liveContextTokens`; it is the current accurate figure.
- `contextUsageHint` (placeholder) was only regenerated at tier crossings and
  loop end. A later API call inside a multi-tool turn changed `contextUsage`
  from 24% to 33% without crossing a tier, leaving the older 24% hint on
  screen. A secondary edge was `ContextUsage.percent` lacked the 0–100 clamp
  already used by the telemetry ring.

Fix (`ead7807`): `publishContextUsage` now refreshes an existing hint from the
same `next` value on every real contextUsage change (new generation); nil
usage clears it. `ChatInputBar` applies a newer generation in place when the
usage line is already visible, avoiding a debounce window with stale text.
`ContextUsage.percent` now rounds and clamps identically to
`SessionTelemetry.Context.percent` (0...100). Thus the ring and placeholder
always show the same used/window percentage; the live ring was the accurate
value at the moment of the screenshot. R19 source-contract tests
(`ContextUsageHintTests`, `ProviderQuotaTests`) were updated.

## 2. R17/R18 debt closure (application code)

| Item | R19 implementation | Honest boundary |
|---|---|---|
| P2 UI paging | `CollectionViewMessageListV3` now builds a trailing display window from `DisplayHistoryPagePlan`; initial window is turn-aligned; scrolling to the top loads earlier pages; anchor by exact item id (whole message, assistant block, tool group, header/footer) keeps the reading offset. `vm.messages` and `agentHistory` remain complete for model requests, search, export and totals. Files: three V3 coordinator files (`c43447b`). | `loadSession` still reads the full raw rows before the V3 window; this is real UI pagination and object reduction inside the list, not a new SQL LIMIT/cursor query. No device anchor measurement yet. |
| E1 startup/first frame | Marketplace first-selected-tab load (R18.1); KaTeX warmup stays disabled; first-formula cold budget 8s, unique queue cap 24, formula length cap 16 384, timeout drains callbacks and removes WebView (`7d3eefb`); SkillStore list rows read off-main through a short-lived read-only SQLite connection and read transaction, with actor-handle fallback only on open/prepare failure; automatic model refresh serialized with 250/350 ms yields. | No blanket launch task-quota framework; live WebKit first-frame latency still needs device measurement. |
| E2 diagnostics/background | Existing timer/root-owner work retained. Added minimal checkpoint phases, persisted bounded checkpoint records, `resumeDecision`, `BackgroundLeaseLedger` acquire/release/reassess, warmup deferral on Low Power/thermal tiers, detail-diagnostics skip (`cc0b9e9`, `808ff73`, `2b30b9a`). Scheduled insurance notifications now use `jobId + plannedAt epoch` (Run Now separate manual namespace) and cancel the exact occurrence. | Checkpoint resume decisions and decorative-animation policy are exposed and tested at policy level, not yet wired into a new interactive resume prompt or every animation. Battery threshold relies on Low Power Mode/thermal (battery argument is -1). UIApplication's real expiry handler is unchanged; ledger is observational. |
| E3 heavy-resource scheduler | `.fileDecode` retained. `.network` now gates LLM HTTP body / stream establishment in OpenAI, Anthropic, Gemini and Antigravity; backoff and body consumption happen after release. `.terminal` wraps shell execution in `executeCommand` across iSH/device/builtin/Hybrid/OnDemandBash after permission/delay. `withLease` allows non-Sendable SDK response tuples (Swift 5 mode; verified by macOS CI). | Not every background URL/data fetch uses a lease; only the main LLM and terminal consumers. No thermal stress test. |
| E4 terminal/multi-task | `CommandTaskRegistry` adds source/title/agentJobId, cancellation handlers, stop grace, `.abandoned`/`.timedOut`, `reclaimExpired`, current-generation-only fencing and read-only `RuntimeTaskSnapshot`; `ISHExecutionCoordinator.armAbandon(jobId:after:)` gives a 3s per-job grace; device/builtin/probe report PID and cancellation handle; `AgentJobRegistry` links run session to agent job. Running Tasks sheet reads command + agent snapshots, shows jobId/state/session/PID, and stops only the target job (registry → shell fallback). | Device/builtin stop and blocked iSH I/O abandon need real-iPhone validation. No dedicated new full-screen tasks manager; existing Running Tasks sheet was upgraded. |
| N1 search dedup | Existing R18.1 dedupe/budget retained. | Paid-provider live test optional. |
| N2 context/cost | Versioned offline price catalog `offline-public-prices-2026-12-23-peak-upper-bound` uses current official DeepSeek rates (fetched 2026-12-23): `deepseek-flash` 0.30/0.006/1.20 and `deepseek-v4-pro` 1.32/0.044/3.96 USD per million input/cache-hit/output; peak is conservative upper bound, unknown models/prices return nil→“—”. `TokenUsageSheet` only prices a single attributed reported model, otherwise unknown; displays rate version, cache buckets and search counts. `WebSearchService` records real outbound native/independent request attempts (retry = separate request) per session in bounded UserDefaults; no query stored. Parent `sessionTokenStats` adds actual child session usage. | Cache breakdown remains provider-reported buckets plus separate next-request estimate (not a persisted per-request category snapshot). Child cost aggregation only covers child sessions still resident in `ViewModelCache`; no billing-grade persisted per-subagent invoice. Existing calibrated context meter is reused; no new provider-wide calibration table. Independent search price stays unknown unless a price is supplied. |
| N3 model refresh | Credential+provider/config SHA-256 scope in persisted defaults keys (no plaintext credential), per-scope consecutive failure count, exponential 60s→6h backoff, success clears count, vendor-fallback is not success, manual joins same in-flight and bypasses wait, config/credential rotation fences late results, single automatic worker with yield (`7d3eefb`). | Real network/provider failure timing only proven by policy harness/CI compile, not a long device run. |
| D1 save reliability | Fresh-schema fix and retry UI retained. Pending failure is now an ordered array (same raw id replaces, no silent drop of different rows), failure queue captures every append failure in current session, Retry Save replays each pending raw row sequentially with per-row retrying/generation checks, updates the exact nil history entry and clears only that row (`4c6329e`, type fix `ceb2747`). | SQLite fault injection remains the simulator XCTest suite; no destructive trigger installation on the user's device. |
| D5 large JSONL | All categories streaming per R18.1/merged candidate; confirmed no remaining debt. | Real 100-shard device peak not measured. |

## 3. R19 C2 — deployment floor and compatibility

- All 12 historical `IPHONEOS_DEPLOYMENT_TARGET = 14.0` entries in
  `Minis.xcodeproj/project.pbxproj` are now 16.0. FileProvider was already
  16.0; AgentWidget stays 16.2 (2 entries). Counts: 16.0 ×14, 16.2 ×2.
- `MARKETING_VERSION = 1.9.0` and `CURRENT_PROJECT_VERSION = 13` in all 14
  configuration entries. Info.plist values are generated by Xcode.
- `Makefile` target is 16.0. VAD remains compiled through its stub: the
  vendored RealTimeCutVAD xcframework was built with a newer minimum and must
  not be enabled by only editing metadata. Compat14 sources are kept where
  they also encode iOS 16.x/17/26 fallbacks; no risky mass-delete was done.
  This is a deliberate, documented compatibility boundary, not a claim that
  every historical shim was deleted.
- Workflow source gate requires `CURRENT_PROJECT_VERSION = 13`; TIPA audit
  expects 1.9.0/13/min-iOS 16.0; default audit min-iOS is 16.0.

## 4. R19 C3 — source/resource accounting

- Six `Icon-full*.png` (17,698,081 B) are not referenced by
  `Assets.xcassets/AppIcon.appiconset/Contents.json`; moved to
  `design/ios-appicon/` with provenance/README. This shrinks the **source**
  tree/archive only; it was never claimed as TIPA savings.
- `bashism_test_vectors.json` is a test-only vector with no runtime consumer;
  removed from the app Resources copy phase while the test vector remains in
  `src/shared/bashism/`. `bashism_rules.json` stays (runtime BashismDetector).
- `travel-planning-session.json` and `test-data-health.json` stay because
  `SessionDataSimulator` reads them at runtime for debug flows; icons,
  tokenizer, offline model catalogs, localization, design sources, 25 AOJIT
  images and AOT are preserved.
- R19 light source archive excludes the large historical
  `ci-source/feature.patch` and Android platform copy; full archive retains
  both and records SHA-256.

## 5. R19 C4 — storage preview and package audit

- `StorageManagementView` adds an on-demand Space Usage Details sheet: scans
  the full container off-main, allocated vs logical bytes, file-identity
  dedupe, mutually exclusive categories for sessions/attachments/artifacts/
  files/rootfs/models/cache/skills/temp/backup/other.
- “Clear Logs & Caches” now measures first, shows a confirmation alert with
  cleanable category bytes and protected categories, executes only after
  confirmation, re-measures actual allocated before/after difference, reports
  failures/error detail, and keeps sessions/user files/offline deps/backups/
  rollback state untouched. `81a0e34`, Swift syntax OK; macOS CI is the type
  check.
- TIPA audit + `tools/r17/package_report.py` compare actual R18.2 vs R19
  package bytes/groups/AOT/dSYM isolation. dSYMs are uploaded separately and
  never placed in TIPA.

## 6. Verification log

- Tree-sitter syntax checked all changed Swift files; `git diff --check`
  clean.
- CI run `51328790709` (smoke 3, snapshot `a6203519`) passed source gate and
  reached Xcode; it exposed three type errors in D1/E1 (`String?` session id,
  closure result type, remaining old `readSkillRowSnapshots()` call). Fixed in
  `ceb2747`; a fresh final build was then started from `2163b3f4` (run recorded
  in final report).
- The first two smoke runs (`51321005195` capacity cancellation,
  `51323901702` source contract failures, corrected in `f52a979`/`fe6e97d`)
  are not deliverables and are not counted as passing builds.
- No Windows Swift/Xcode exists. Only macOS CI logs and TIPA audit are accepted
  as compile/package evidence; user device test remains final acceptance.
