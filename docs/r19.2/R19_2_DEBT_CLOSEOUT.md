# R19.2 residual debt close-out (N2 / E3 / E1 / C1 / C2)

Scope: `r19.2/dev` working tree, no commit/push. Static review + tree-sitter
syntax checks on Windows (no Swift toolchain here); standalone harnesses are
added for macOS/Linux runners and are not claimed as executed here.

## N2 — persisted sub-agent / run-session usage

Implemented in `src/ios/Agent/Usage/UsageLedgerStore.swift` (new, zero edits
to AgentJobRegistry / HelperRunner / Persistence):

- Independent bounded JSON ledger: `Application Support/MinisChat/usage-ledger.json`,
  capacity 2000 rows, atomic writes. Not a second global usage database.
- Row fields: `parentSessionId`, `runSessionId`, `jobId`, `model` (effective /
  resolved id when known), four token buckets (`inputTokens`, `outputTokens`,
  `cacheReadTokens`, `cacheWriteTokens`), `updatedAt`, `finishedAt`, `status`.
- Idempotent by `runSessionId`: repeated terminal finishes replace one row;
  a late running snapshot cannot downgrade a terminal row; buckets only move
  up. Running snapshots are debounced 300 ms; terminal rows flush immediately.
- Capture is zero-intrusion: observes the existing `.agentJobDidFinish`
  notification (posted for done/cancelled/failed/timeout) and
  `.sessionDidUpdate` while a child is running. The finished child is still in
  `ViewModelCache` when `finish()` posts (running children are never evicted).
  `child.sessionTokenStats` is stored as the run aggregate (includes persisted
  grandchild rows), so nested sub-agents roll up through their direct parent.
- `AIChatViewModel.sessionTokenStats` (`AIChatViewModel+ContextUsage.swift`):
  resident child VMs still win and are collected in `residentRunSessions`;
  the ledger then adds only rows not in that set, so cache + ledger never
  double-count the same run. Evicted/relaunched children still count.
- The global `UsageStatsView` is unchanged and still sums every message row
  (including child session rows) via `ChatStore.fetchUsageStats()`; the ledger
  is not consulted there, so sub-agent usage is not double-counted globally.

Required integration by lead (not edited here): call
`UsageLedgerStore.shared.installObservers()` once at launch in `MinisApp.swift`
and add the new source file to the Xcode target/pbxproj. `sessionTokenStats`
also calls it idempotently as a safeguard.

Limits: a run killed before any `.sessionDidUpdate` snapshot has no rows to
recover; ledger rows are not pruned when a parent session is deleted (bounded
by capacity only); the ledger records the model id, not per-model buckets for
runs that switched models mid-run.

## E3 — heavy-resource leases

`HeavyResourceScheduler.swift` extended (existing API defaults preserved):

- `background: Bool` flag on `acquire` / `withLease`; background leases have a
  per-resource quota (`network` 2, `fileDecode` 1, `terminal` 1 under the
  default limits), reserving at least one slot for foreground work on
  multi-slot resources. `setBackgroundLimit(_:for:)` overrides it.
- Foreground waiters get a small preference over equally-aged background
  waiters; existing aging (`elapsed / 10 s`) promotes old background waiters
  after roughly 5 s so they cannot starve. Explicit `priority` still dominates.
- Snapshot adds `backgroundActive` / `backgroundWaiting`; cancellation and
  idempotent release semantics are preserved for both classes.

Newly covered call sites:

- `WebSearchService.perform` wraps the single HTTP exchange for native and
  independent search in `.network`. Credential resolution / OAuth refresh and
  response parsing stay outside the lease; a cancelled waiter maps to
  `.cancelled` via `CancellationError`.
- `BackupExporter.export` and `BackupImporter.import` hold a background
  `.fileDecode` lease for the serialized export/import body only. Passphrase
  and permission decisions happen in `options` before the call; the background
  quota leaves one decode slot for foreground image rendering.

Still not lease-covered (honest boundary): automatic/background model-list
refresh and quota refresh (`ProviderConfigStore` / `ModelsDevAPI` / `QuotaStore`
owned elsewhere), media decoding outside `ThumbnailCache` / `read_image`, and
backup upload/download network layers. The main provider HTTP body/stream
establishment and terminal leases from R19 remain.

## E1 — unified launch-task budget

New `src/ios/Agent/Runtime/LaunchTaskBudget.swift` (Foundation-only actor):

- Classes `prefetch < background < foreground`; total ceiling default 2,
  prefetch quota default 1; eligible admission order is foreground → background
  → prefetch, FIFO within a class.
- `beginForegroundWork()` / `endForegroundWork()` make new background/prefetch
  admissions yield; already-running work is not cancelled. Foreground budget
  work is still admitted during foreground interactive work.
- `LaunchThermalLevel` (`nominal/fair/serious/critical`): `serious` and
  `critical` pause NEW prefetch only; existing prefetch continues. The actor
  seeds from `ProcessInfo.thermalState` and observes
  `thermalStateDidChangeNotification`.
- Cancellation-aware waiting (cancelled waiter returns `CancellationError`,
  consumes no slot); `run` releases on success, throw and cancellation.
- Pure rules live in the `LaunchTaskBudgetPolicy` marker block for the
  standalone harness.

Wiring status: API + harness are ready; the actual call sites of model-list
auto refresh, Marketplace prefetch and voice-catalog prefetch live in files
owned by other agents (`ProviderConfigStore.swift`, `MinisApp.swift`,
`EnhancedBackgroundSettingsView.swift`) and were not modified here. Proposed
one-line consumption: `try? await LaunchTaskBudget.shared.run(.prefetch) { ... }`
for optional warm-up, and `try? await LaunchTaskBudget.shared.run(.background)
{ ... }` for non-critical background work. Keep restore reconcile, migrations
and core chat outside the budget so correctness never waits on it.

## C1 — deletion candidate ledger (preserved, not deleted)

Per the original C1 instruction this ledger records deletion candidates
without a destructive sweep. Historical incident explanations, copyright /
license notices and protocol notes remain in place.

| Candidate | Why it looks removable | Why it is kept now | Evidence needed before deletion |
|---|---|---|---|
| `MessageListLayout.setCachedHeight(_:at:)` and its `geometryReaderConfirmed` chain | No production caller found in R18 audit; only the definition + comments/tests refer to it. | R18 ledger explicitly says no Swift build/rotation/video-height regression run proved removal safe; deleting would also change the `[CellSizing]` / `GR-IGNORED` branches and existing purge source guards. | A runtime rotation / video-height / fold test plus a successful Mac/Xcode build. Kept in `MessageListLayout.swift`. |
| Remaining `#available(iOS 15.0, *)` branches in `Compat14UI.swift` / `Compat14Core.swift` | Deployment floor is now iOS 16.0; some branches are statically always true. | Many shims also encode iOS 16.x / 17 / 26 behaviour or are referenced by existing source-guard tests; no blanket deletion without per-branch proof. Existing `compat14…` API names are kept for call-site stability. | Per-branch audit + simulator/device smoke on iOS 16.x and 17/26. |
| `Shared/Compat/` source-guard tests / stream wrappers (`compat14Notifications`, etc.) | May look like legacy shims. | They still carry iOS 16 compat and stream wrappers used on current systems; explicit R19 boundary keeps them. | Dedicated compile + runtime verification before any removal. |
| `Compat14VAD` | It is a compatibility stub. | VAD stays intentionally disabled because the vendored RealTimeCutVAD xcframework has a newer minimum; enabling or removing the stub by metadata alone was previously shown risky. | Rebuilt/verified VAD framework + device smoke test. Kept disabled. |
| Copyright / license / historical fault comments | Not executable. | Required provenance; R19.2 scope is behaviour debt only. | N/A — keep. |

## C2 — conservative iOS-14/15-only cleanup actually performed

Deployment floor in this tree: main app / Share 16.0, AgentWidget 16.2. The
following is the only code deleted, chosen because the removed branch is
provably unreachable on iOS 16+ and its private fallback had no other caller:

- `Shared/Compat14/Compat14UI.swift`:
  - `Compat14BorderedButtonStyle.makeBody` — removed the
    `if #available(iOS 15.0, *) { native } else { Compat14BorderedButtonBody }`
    and kept the native `.buttonStyle(.bordered)` + `.tint(tint)` path.
  - `Compat14BorderedProminentButtonStyle.makeBody` — same for
    `.borderedProminent`.
  - Removed the now-unreferenced `private struct Compat14BorderedButtonBody`
    (the hand-drawn iOS 14/15 fallback). A whole-tree search before removal
    found its only two references were those two else-branches.
- All `Compat14BorderedButtonStyle` / `Compat14BorderedProminentButtonStyle`
  call sites and type names are unchanged, so the change is source-compatible.

Deliberately NOT deleted: `Compat14UI`'s many other `#available(iOS 15.0, *)`
branches (some have iOS 16/17/26 relevance or guard tests), `Compat/` shims,
stream wrapper helpers, VAD stub, `setCachedHeight`, and historical
copyright/license/protocol comments. No mass sweep was performed. A Mac/Xcode
build and iOS 16.x / 17 / 26 smoke run remain required before treating this as
fully verified.

## Test entry points added

- `src/ios/MinisTests/Standalone/R192UsageLedgerTests.swift`
  — extracts shipping `UsageLedgerPolicy` and executes merge/idempotency/
  terminal/window/exclusion/bounded tests; checks N2 wiring and that the global
  Usage page ignores the ledger. Run: `swift R192UsageLedgerTests.swift`.
- `src/ios/MinisTests/Standalone/R192SchedulerFairnessTests.swift`
  — compiles the shipping `HeavyResourceScheduler.swift` with `swiftc` and
  executes background quota, foreground preference, aging, cancellation,
  `withLease` wait-policy and mixed-load checks; checks WebSearch/Backup/
  Restore wiring. Run: `swift R192SchedulerFairnessTests.swift`.
- `src/ios/MinisTests/Standalone/R192LaunchBudgetTests.swift`
  — compiles the shipping `LaunchTaskBudget.swift` and executes admission,
  foreground yield, thermal pause/resume, cancellation, throw-release and
  ordering checks. Run: `swift R192LaunchBudgetTests.swift`.

These are standalone harnesses (not added to an Xcode scheme or CI script by
this agent). All new/modified Swift files were checked with
`.tools/check_swift_syntax.py` (tree-sitter grammar only, no type check); the
Mac/Xcode build + harness execution remains for the integrating agent.
