# R18 C1 cleanup ledger (dead code / duplicate routing)

Scope: `worktrees/r18-c1` only (`r18/c1-cleanup`, based on R17 `d31896f`).
Static evidence only — this environment has no Swift toolchain or device, so
no claim of a compiled or runtime-verified deletion is made below.

| Symbol | Static references found | Target / dynamic / ObjC / config check | Behaviour-replacement test | Action / rollback |
|---|---|---|---|---|
| `MessageListLayout.setCachedHeight(_:at:)` (`src/ios/Agent/MessageList/MessageListLayout.swift:898`) | Whole-worktree `git grep setCachedHeight`: only the definition (line 898) and the comment at line 388. No production caller, no test call (note: `RotateScrollJankTests` refers to `geometryReaderConfirmed`, not this method). | Pure Swift method on a `final class` (no `@objc`, no selector/string lookup, no nib/Storyboard action, not a resource; file is compiled directly in the Minis app target). Its only side effect is the `heightCache` write + `geometryReaderConfirmed.insert`. | `MinisTests/Standalone/RotateScrollJankTests.swift:58` still checks the width purge clears `geometryReaderConfirmed`; no executable rotation/video-height/collapse behaviour test exists in this worktree. | **Kept (uncertain / not deleted).** Without a Swift build + rotation/video/fold regression run, the chain is not proven safe to remove. Rollback would be trivial (`git revert`) if a later R18 step deletes it. |
| `MessageListLayout.geometryReaderConfirmed` chain (`MessageListLayout.swift:159, 465–475, 815, 861, 867, 874, 900, 1050`) | Reads at 465 (GR-IGNORED branch) and 861; writes at 867, 874, 900, 1050; insertion only at 900 inside `setCachedHeight`. | Same file only; no external reader. While `setCachedHeight` has no callers the set stays empty, so the `[CellSizing][GR-IGNORED]` branch is unreachable in production. | Covered only by the existing rotate-scroll source guards; no runtime test here. | **Kept with `setCachedHeight`.** Removing it would also change the `[CellSizing]` log branch and the existing purge guard tests, and needs the same runtime coverage. |
| `MinisApp.pendingURLWhileLocked` (view `@State`) | Previously `MinisApp.swift` only (declaration, `onOpenURL`, lock replay, two maintenance observers). | SwiftUI view state, not persisted/ObjC. | `MinisTests/Standalone/ExternalURLOpenRouterTests.swift` covers locked queue/FIFO/dedupe/replay; source guard asserts the state no longer exists. | **Deleted** in `23e9eeb`. |
| Duplicate `guard !RootfsMaintenanceState.shared.isActive` and second `.rootfsMaintenanceExited` observer in `MinisApp.onOpenURL` | Previously `MinisApp.swift` only; second guard stored into `pendingURLWhileLocked` (the lock-screen slot) after the first had already returned. | SwiftUI closure, not referenced elsewhere. | Same router tests cover maintenance + lock ordering and repeated-exit idempotency; source guard asserts one maintenance-exit observer and no maintenance guard in `MinisApp`. | **Deleted** in `23e9eeb`. |
| `RootfsMaintenanceState.deferExternalURL(_:)` / `takeDeferredExternalURLs()` (`iSH/RootfsManager.swift`) | Now only their definitions and `RootfsMaintenanceModeTests.swift` string checks; production routing uses `ExternalURLOpenRouter.pending`. | `RootfsMaintenanceState` is shared with kernel/auto-boot guards; methods are internal and could be used by other callers/extensions not in this worktree. Out of C1's owned files. | `ExternalURLOpenRouterTests` covers deferred external URLs through the new FIFO. | **Kept (uncertain / not deleted)** to avoid touching the shared Rootfs state file and keep the existing Rootfs maintenance test anchors. |

## Log noise / privacy policy notes

- `Shared/AppLogger.swift` keeps `debug` compiled out of Release and `verbose`
  lazy (`@autoclosure`); `.info/.notice/.warning/.error/.critical/.fault` are
  now `@autoclosure` too (existing call syntax unchanged).
- Default `.info` mode folds only the explicit allow-list
  `coalescedInfoTags` (per-row `[Store] INSERT ok`, no-change
  `[ReloadTrace] SKIP-LOAD`, repeated `[ModelList] refresh outcome` /
  `refreshAllModelsIfNeeded: SKIP`). First line is immediate; repeats in the
  10 s window are counted and reported on the next written line. No timer and
  no pending buffer; warnings/errors/notices/migrations are never folded;
  `.verbose` writes every event. The allow-list lives in the logger so the
  P1/P2-owned `ChatStore+Messages.swift` and `AIChatViewModel+Persistence.swift`
  need no edit.
- Detailed payloads are off by default and auto-expire:
  `AppLogger.enableDetail(for:)` (default 600 s), `isDetailEnabled(at:)`
  returns false after the wall-clock expiry without a timer.
- Producer-side summaries in `AppLogger`: `urlSummary` (scheme/host/ext/
  pathChars/queryItems/hasQuery/hasFragment), `pathSummary`,
  `commandSummary`, `errorKind`, `safeDetail` (uses existing
  `LogRedaction.sanitizeForExport`, one line, capped 160 chars).
- D1/D2 logs inspected read-only (not edited here): `ChatStore+Messages.swift`
  logs only ids/counts/sortOrder/role/sqlite error text; `ChatStore+BackupRestore.swift`
  only id + sqlite error; `BackupImporter+Categories.swift` only counts/paths of
  package entries, no message body. No change required for C1.

## Test registration

New standalone tests (not yet listed in a CI runner script from this agent):

- `src/ios/MinisTests/Standalone/AppLoggerNoiseAndPrivacyTests.swift`
- `src/ios/MinisTests/Standalone/ExternalURLOpenRouterTests.swift`

Both compile the shipping sources with `xcrun swiftc` on macOS (same pattern as
`LogRedactionTests.swift`). On Windows they were only static-reviewed; see the
C1 final report for exact commands and remaining risk.
