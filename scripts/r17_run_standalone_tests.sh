#!/usr/bin/env bash
# R17 source/contract regression gate.
#
# Runs the same R16 standalone steps in one visible log, then exits non-zero if
# any failed.  These tests are mostly source contracts and a few executable
# Foundation-only harnesses; passing them is NOT a substitute for Xcode tests
# or an on-device check.
set -uo pipefail

mkdir -p test-logs
failed=0

run_swift() {
  local name="$1"
  local file="${2:-src/ios/MinisTests/Standalone/${name}.swift}"
  local log="test-logs/${name}.log"
  echo "::group::${name}"
  if swift "$file" 2>&1 | tee "$log"; then
    echo "PASS ${name}"
  else
    echo "::error::${name} failed"
    failed=1
  fi
  echo "::endgroup::"
}

run_cmd() {
  local name="$1"
  shift
  local log="test-logs/${name}.log"
  echo "::group::${name}"
  if "$@" 2>&1 | tee "$log"; then
    echo "PASS ${name}"
  else
    echo "::error::${name} failed"
    failed=1
  fi
  echo "::endgroup::"
}

# R4-R16 executable/contract harnesses.  Keep every original CI entry.
for name in \
  ChatShareModelTests \
  ResponsesReasoningPassbackTests \
  MinisDevRootfsInstallerTests \
  BackgroundSettingsReachabilityTests \
  KeepAliveAudioLostTests \
  Compat14StreamOpenTests \
  WebSearchHardeningTests \
  WebSearchR16HardeningTests \
  R15EvidenceFixTests \
  R15BackgroundRetryTests \
  R15HistorySummaryTests \
  R15UIFixesTests \
  R15TelemetryAnimationTests \
  R15SkillsFreezeTests \
  R16UIFixesTests \
  R16SkillsStabilityTests \
  R16DiagnosticsExportTests \
  BrowserUserAgentPerTabTests \
  ConfigReadableTests \
  JitCrashHandlerTLVTests \
  BackupRestoreLocalizationTests \
  R198ScheduleManagerTests \
  UsageViewResponsivenessTests \
  RuntimeJITCapabilityTests \
  ResumeRecoveryTests \
  RetryRecoveryFailureTests \
  SessionMemoryViewLayoutTests \
  UserAskDictationTests \
  UserAskRetryTests \
  ComputerVisibilityTests \
  ChatSearchEngineTests \
  RotateScrollJankTests \
  ScheduledResumeAndHeadlessMountTests \
  ShareOneLinkTests \
  SubAgentTerminationTests \
  TTSExternalPauseStuckTests \
  ToolPreviewCloseTests \
  SessionLimitsPerParentTests \
  GuestResourceTests \
  ArchivePreviewTests \
  SpeechOffloadTests \
  FileEditConcurrencyTests \
  ChatBottomClearanceTests \
  ComposerShrinkAbsorptionTests \
  StopRetryPreservationTests \
  ProviderHiddenModelListTests \
  PendingMessageSaveRetryTests
do
  run_swift "$name"
done

run_cmd JITRecoveryOffsetsTests bash -c 'cd src/ios/MinisTests/Standalone && swift JITRecoveryOffsetsTests.swift'

run_cmd DelimitedTextTests bash -c '
  set -eu
  d="$(mktemp -d)"
  cp src/ios/MinisTests/Standalone/DelimitedTextTests.swift "$d/main.swift"
  swiftc src/ios/Views/ContentView/DelimitedTextDocument.swift "$d/main.swift" -o "$d/test"
  "$d/test"
'

# Source cards compile the production Foundation-only parser with its harness.
echo "::group::R16WebSourcesUITests"
r16_sources_tmp="$(mktemp -d)"
if (
  cp src/ios/Views/Chat/AIChatView/Support/WebSearchSources.swift "$r16_sources_tmp/WebSearchSources.swift"
  cp src/ios/MinisTests/Standalone/R16WebSourcesUITests.swift "$r16_sources_tmp/main.swift"
  swiftc "$r16_sources_tmp/WebSearchSources.swift" "$r16_sources_tmp/main.swift" -o "$r16_sources_tmp/r16-web-sources"
  "$r16_sources_tmp/r16-web-sources"
) 2>&1 | tee test-logs/R16WebSourcesUITests.log; then
  echo "PASS R16WebSourcesUITests"
else
  echo "::error::R16WebSourcesUITests failed"
  failed=1
fi
rm -rf "$r16_sources_tmp"
echo "::endgroup::"

# R17 D5: compile the shipping Foundation-only JSONL stream reader with a
# standalone executable harness. Exercises 100 shards, split UTF-8, CRLF,
# unterminated tail, bad/oversized lines, missing streams and batch caps.
echo "::group::R17BackupStreamPolicyTests"
r17_stream_tmp="$(mktemp -d)"
if (
  cp src/ios/Agent/Backup/BackupJSONLStreamReader.swift "$r17_stream_tmp/BackupJSONLStreamReader.swift"
  cp src/ios/MinisTests/Standalone/R17BackupStreamPolicyTests.swift "$r17_stream_tmp/main.swift"
  swiftc "$r17_stream_tmp/BackupJSONLStreamReader.swift" "$r17_stream_tmp/main.swift" -o "$r17_stream_tmp/r17-backup-stream"
  "$r17_stream_tmp/r17-backup-stream"
) 2>&1 | tee test-logs/R17BackupStreamPolicyTests.log; then
  echo "PASS R17BackupStreamPolicyTests"
else
  echo "::error::R17BackupStreamPolicyTests failed"
  failed=1
fi
rm -rf "$r17_stream_tmp"
echo "::endgroup::"

for name in RuntimeJITCapability SessionTelemetry ComposerThinkingControl AgentLoopPauseRecovery
do
  run_swift "${name}Tests"
done

run_cmd runtime_jit_code_region_size_wiring python3 scripts/r8_jit_verify.py

for name in \
  R9RuntimeEnvironment R9SidebarPerf R9BackgroundEntry R9BackupNavigation \
  R9TelemetrySingleRow MinisDevLocalization RootfsActionsContract \
  RootHideReachability MinisDevGenericArchive \
  MinisDevAgentCapability \
  RootfsMaintenanceOperation RootfsMaintenanceMode MarketplacePaginationGuard \
  RootfsFirstEntryAndMinisDevUI SkillSettingsNavigationInvariant \
  CompactionSummaryRecovery HelperSafeResumeRetry SessionLoadAssistantScanReuse \
  AgentCallbackEmbeddedEnvelope SoulRestore AOJITRepair SummaryCopy \
  BlockquoteCopyAccessory FirstDisplaySeed HeightCacheKey MarkdownPerf \
  SessionDiffPerf StreamPacing ComposerRecovery BackgroundOwnership
do
  run_swift "${name}Tests"
done

# R17 pure helper tests are added explicitly as they land.  They run before
# the simulator/device gates and must remain real executable checks.
# R18 P3: compile the shipping Foundation-only rich-text warmup policy with its
# executable harness (tail 79/80/81, hundreds of blocks, budgets, staging).
echo "::group::R18RichTextWarmupPolicyTests"
r18_warmup_tmp="$(mktemp -d)"
if (
  cp src/ios/Agent/Chat/RichTextWarmupPolicy.swift "$r18_warmup_tmp/RichTextWarmupPolicy.swift"
  cp src/ios/MinisTests/Standalone/R18RichTextWarmupPolicyTests.swift "$r18_warmup_tmp/main.swift"
  swiftc "$r18_warmup_tmp/RichTextWarmupPolicy.swift" "$r18_warmup_tmp/main.swift" -o "$r18_warmup_tmp/r18-rich-warmup"
  "$r18_warmup_tmp/r18-rich-warmup"
) 2>&1 | tee test-logs/R18RichTextWarmupPolicyTests.log; then
  echo "PASS R18RichTextWarmupPolicyTests"
else
  echo "::error::R18RichTextWarmupPolicyTests failed"
  failed=1
fi
rm -rf "$r18_warmup_tmp"
echo "::endgroup::"

# R18 P4: compile the shipping Foundation-only streaming display policies with
# their executable harness (thinking coalescing, single-flight generations,
# ordered deferred queue + union flags, final-text equality, follow scroll).
echo "::group::R18StreamingDisplayPolicyTests"
r18_display_tmp="$(mktemp -d)"
if (
  cp src/ios/Agent/Chat/StreamingDisplayPolicy.swift "$r18_display_tmp/StreamingDisplayPolicy.swift"
  cp src/ios/MinisTests/Standalone/R18StreamingDisplayPolicyTests.swift "$r18_display_tmp/main.swift"
  swiftc "$r18_display_tmp/StreamingDisplayPolicy.swift" "$r18_display_tmp/main.swift" -o "$r18_display_tmp/r18-stream-display"
  "$r18_display_tmp/r18-stream-display"
) 2>&1 | tee test-logs/R18StreamingDisplayPolicyTests.log; then
  echo "PASS R18StreamingDisplayPolicyTests"
else
  echo "::error::R18StreamingDisplayPolicyTests failed"
  failed=1
fi
rm -rf "$r18_display_tmp"
echo "::endgroup::"

# R18.1 P2: compile the shipping Foundation-only display-history policy.
if [ -f src/ios/Agent/Chat/DisplayHistoryPolicy.swift ]; then
  echo "::group::R18DisplayHistoryPolicyTests"
  r18_history_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$r18_history_tmp/DisplayHistoryPolicy.swift"
    cp src/ios/MinisTests/Standalone/R18DisplayHistoryPolicyTests.swift "$r18_history_tmp/main.swift"
    swiftc "$r18_history_tmp/DisplayHistoryPolicy.swift" "$r18_history_tmp/main.swift" -o "$r18_history_tmp/r18-history"
    "$r18_history_tmp/r18-history"
  ) 2>&1 | tee test-logs/R18DisplayHistoryPolicyTests.log; then
    echo "PASS R18DisplayHistoryPolicyTests"
  else
    echo "::error::R18DisplayHistoryPolicyTests failed"
    failed=1
  fi
  rm -rf "$r18_history_tmp"
  echo "::endgroup::"
fi

if [ -f src/ios/MinisTests/Standalone/R17DataPolicyTests.swift ]; then
  run_swift R17DataPolicyTests
fi

# R18 P1: compile the shipping Foundation-only refresh gate with its harness.
if [ -f src/ios/Agent/Chat/SessionRefreshGate.swift ]; then
  echo "::group::R18SessionRefreshGateTests"
  r18_gate_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/Chat/SessionRefreshGate.swift "$r18_gate_tmp/SessionRefreshGate.swift"
    cp src/ios/MinisTests/Standalone/R18SessionRefreshGateTests.swift "$r18_gate_tmp/main.swift"
    swiftc "$r18_gate_tmp/SessionRefreshGate.swift" "$r18_gate_tmp/main.swift" -o "$r18_gate_tmp/r18-gate"
    "$r18_gate_tmp/r18-gate"
  ) 2>&1 | tee test-logs/R18SessionRefreshGateTests.log; then
    echo "PASS R18SessionRefreshGateTests"
  else
    echo "::error::R18SessionRefreshGateTests failed"
    failed=1
  fi
  rm -rf "$r18_gate_tmp"
  echo "::endgroup::"
fi

# R18 N1: shipping Foundation-only Web Search attempt policy harness.
if [ -f src/ios/Agent/WebSearch/WebSearchAttemptPolicy.swift ]; then
  echo "::group::R18WebSearchAttemptPolicyTests"
  r18_attempt_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/WebSearch/WebSearchAttemptPolicy.swift "$r18_attempt_tmp/WebSearchAttemptPolicy.swift"
    cp src/ios/MinisTests/Standalone/R18WebSearchAttemptPolicyTests.swift "$r18_attempt_tmp/main.swift"
    swiftc "$r18_attempt_tmp/WebSearchAttemptPolicy.swift" "$r18_attempt_tmp/main.swift" -o "$r18_attempt_tmp/r18-attempt"
    "$r18_attempt_tmp/r18-attempt"
  ) 2>&1 | tee test-logs/R18WebSearchAttemptPolicyTests.log; then
    echo "PASS R18WebSearchAttemptPolicyTests"
  else
    echo "::error::R18WebSearchAttemptPolicyTests failed"
    failed=1
  fi
rm -rf "$r18_attempt_tmp"
echo "::endgroup::"
fi

# R18.1 hotfix: the fallback KaTeX renderer built a WKWebView and inserted it
# into the live key window on a 2 s post-launch timer ("warm-up"). The
# 2026-12-22 device crash (crash-20261222-231616.log) shows the app going active,
# the `[KaTeXRenderer] WKWebView attached to window` line two seconds later, and
# a 9797 ms main-thread hang stacking UIKitCore layout under SwiftUI and
# AttributeGraph. Two gates, both required:
#   1. the shipping Foundation-only policy compiles and executes;
#   2. the renderer/launch source keeps the removed shape removed.
if [ -f src/ios/Agent/Markdown/KaTeXWebViewPolicy.swift ]; then
  echo "::group::R18KaTeXWebViewPolicyTests"
  r18_katex_policy_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/Markdown/KaTeXWebViewPolicy.swift "$r18_katex_policy_tmp/KaTeXWebViewPolicy.swift"
    cp src/ios/MinisTests/Standalone/R18KaTeXWebViewPolicyTests.swift "$r18_katex_policy_tmp/main.swift"
    swiftc "$r18_katex_policy_tmp/KaTeXWebViewPolicy.swift" "$r18_katex_policy_tmp/main.swift" -o "$r18_katex_policy_tmp/r18-katex-policy"
    "$r18_katex_policy_tmp/r18-katex-policy"
  ) 2>&1 | tee test-logs/R18KaTeXWebViewPolicyTests.log; then
    echo "PASS R18KaTeXWebViewPolicyTests"
  else
    echo "::error::R18KaTeXWebViewPolicyTests failed"
    failed=1
  fi
  rm -rf "$r18_katex_policy_tmp"
  echo "::endgroup::"
fi

if [ -f src/ios/MinisTests/Standalone/R18KaTeXWarmUpContractTests.swift ]; then
  run_swift R18KaTeXWarmUpContractTests
fi

if [ -f scripts/r17_tests.py ]; then
  run_cmd r17_toolchain_tools python3 scripts/r17_tests.py
fi

# R18 C1/P5–P6 executable harnesses (shipping Foundation-only helpers and
# source contracts; the cache harness also compiles the coordinator slice).
# R18 N2/N3 compiles and executes the shipping estimate/usage/refresh policies.
# R18.1 E3/E4 compiles and executes the scheduler/registry plus wiring checks.
for name in R18CachePolicyTests R18N2N3PolicyTests R18BackgroundStatusPolicyTests AppLoggerNoiseAndPrivacyTests ExternalURLOpenRouterTests R181E3E4TaskSchedulerTests; do
  if [ -f "src/ios/MinisTests/Standalone/${name}.swift" ]; then
    run_swift "$name"
  fi
done

# R19.2 executable policy/source-contract harnesses.
for name in R19MessagePartsUpdateRetryTests R19DisplayPagingWiringTests R192SkillFilePagingTests R192QuickLookShareCrashTests R193ProviderDefinitionHangTests R193EnvImportTests R193PressFeedbackTests R192UsageLedgerTests R192LaunchBudgetTests R192SchedulerFairnessTests UsageMetricsVectorTests PriceCatalogTests ContextUsageHintTests; do
  if [ -f "src/ios/MinisTests/Standalone/${name}.swift" ]; then
    run_swift "$name"
  fi
done

# R19.4 executable policy/source-contract harnesses. Kept deliberately small:
# R194PerfStallTests is a source-contract audit helper and is not part of the
# required gate; the behavior-bearing tests below are.
# R19.6 adds VADBackendTests (shipping Compat14VAD.swift compiled with
# -DIOS14_NO_VAD against a tiny AppLogger shim, plus selection/wiring guards).
for name in R194EnvExportTests R194MinisDevScanCacheTests R194DebtGuardTests R196N2WidgetSoulTests ProviderQuotaTests VADBackendTests; do
  if [ -f "src/ios/MinisTests/Standalone/${name}.swift" ]; then
    run_swift "$name"
  fi
done

# R19.7: Bot-alignment contracts and chat hot-path regression harnesses.
for name in R197ProviderDefinitionAlignmentTests R197ProviderWebSearchTests R197ChatPerformanceTests; do
  if [ -f "src/ios/MinisTests/Standalone/${name}.swift" ]; then
    run_swift "$name"
  fi
done

# R19.4 P2: compile the shipping display-history policy with its bounded
# first-screen harness (same pattern as R18DisplayHistoryPolicyTests).
if [ -f src/ios/MinisTests/Standalone/R194DisplayP2FirstScreenTests.swift ]; then
  echo "::group::R194DisplayP2FirstScreenTests"
  r194_p2_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$r194_p2_tmp/DisplayHistoryPolicy.swift"
    cp src/ios/MinisTests/Standalone/R194DisplayP2FirstScreenTests.swift "$r194_p2_tmp/main.swift"
    swiftc "$r194_p2_tmp/DisplayHistoryPolicy.swift" "$r194_p2_tmp/main.swift" -o "$r194_p2_tmp/r194-display-p2"
    "$r194_p2_tmp/r194-display-p2"
  ) 2>&1 | tee test-logs/R194DisplayP2FirstScreenTests.log; then
    echo "PASS R194DisplayP2FirstScreenTests"
  else
    echo "::error::R194DisplayP2FirstScreenTests failed"
    failed=1
  fi
  rm -rf "$r194_p2_tmp"
  echo "::endgroup::"
fi

# R19.4 FileGuard: compile the shipping Foundation-only core + trash harness.
if [ -f src/ios/Agent/FileGuard/FileGuardCore.swift ] && [ -f src/ios/MinisTests/Standalone/R194FileGuardTrashTests.swift ]; then
  echo "::group::R194FileGuardTrashTests"
  r194_trash_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/FileGuard/FileGuardCore.swift "$r194_trash_tmp/FileGuardCore.swift"
    cp src/ios/MinisTests/Standalone/R194FileGuardTrashTests.swift "$r194_trash_tmp/main.swift"
    swiftc "$r194_trash_tmp/FileGuardCore.swift" "$r194_trash_tmp/main.swift" -o "$r194_trash_tmp/r194-fileguard-trash"
    "$r194_trash_tmp/r194-fileguard-trash"
  ) 2>&1 | tee test-logs/R194FileGuardTrashTests.log; then
    echo "PASS R194FileGuardTrashTests"
  else
    echo "::error::R194FileGuardTrashTests failed"
    failed=1
  fi
  rm -rf "$r194_trash_tmp"
  echo "::endgroup::"
fi

# R19.5 FileGuard: host/device precheck, trash limits and fd recheck contracts.
if [ -f src/ios/Agent/FileGuard/FileGuardCore.swift ] && [ -f src/ios/MinisTests/Standalone/R195FileGuardTests.swift ]; then
  echo "::group::R195FileGuardTests"
  r195_fg_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/FileGuard/FileGuardCore.swift "$r195_fg_tmp/FileGuardCore.swift"
    cp src/ios/MinisTests/Standalone/R195FileGuardTests.swift "$r195_fg_tmp/main.swift"
    swiftc "$r195_fg_tmp/FileGuardCore.swift" "$r195_fg_tmp/main.swift" -o "$r195_fg_tmp/r195-fileguard"
    "$r195_fg_tmp/r195-fileguard"
  ) 2>&1 | tee test-logs/R195FileGuardTests.log; then
    echo "PASS R195FileGuardTests"
  else
    echo "::error::R195FileGuardTests failed"
    failed=1
  fi
  rm -rf "$r195_fg_tmp"
  echo "::endgroup::"
fi

# R19.5 ProviderDefinition: real JavaScriptCore timeout/fetch/response/stream harness.
if [ -f src/ios/Providers/ProviderDefinitionRuntime.swift ] && [ -f src/ios/MinisTests/Standalone/R195ProviderDefinitionRuntimeTests.swift ]; then
  echo "::group::R195ProviderDefinitionRuntimeTests"
  r195_pd_tmp="$(mktemp -d)"
  if (
    cp src/ios/Providers/ProviderDefinitionRuntime.swift "$r195_pd_tmp/ProviderDefinitionRuntime.swift"
    cp src/ios/MinisTests/Standalone/R195ProviderDefinitionRuntimeTests.swift "$r195_pd_tmp/ProviderDefinitionHarness.swift"
    swiftc "$r195_pd_tmp/ProviderDefinitionRuntime.swift" "$r195_pd_tmp/ProviderDefinitionHarness.swift" -o "$r195_pd_tmp/r195-provider-runtime"
    "$r195_pd_tmp/r195-provider-runtime"
  ) 2>&1 | tee test-logs/R195ProviderDefinitionRuntimeTests.log; then
    echo "PASS R195ProviderDefinitionRuntimeTests"
  else
    echo "::error::R195ProviderDefinitionRuntimeTests failed"
    failed=1
  fi
  rm -rf "$r195_pd_tmp"
  echo "::endgroup::"
fi

# R19.7 official Bot provider-definition compatibility: real JavaScriptCore
# execution against the production runtime (kept in its own temp dir because
# both harness executables use @main).
if [ -f src/ios/Providers/ProviderDefinitionRuntime.swift ] && [ -f src/ios/MinisTests/Standalone/R197BotOfficialCompatTests.swift ]; then
  echo "::group::R197BotOfficialCompatTests"
  r197_pd_tmp="$(mktemp -d)"
  if (
    cp src/ios/Providers/ProviderDefinitionRuntime.swift "$r197_pd_tmp/ProviderDefinitionRuntime.swift"
    cp src/ios/MinisTests/Standalone/R197BotOfficialCompatTests.swift "$r197_pd_tmp/ProviderDefinitionHarness.swift"
    swiftc "$r197_pd_tmp/ProviderDefinitionRuntime.swift" "$r197_pd_tmp/ProviderDefinitionHarness.swift" -o "$r197_pd_tmp/r197-provider-runtime"
    "$r197_pd_tmp/r197-provider-runtime"
  ) 2>&1 | tee test-logs/R197BotOfficialCompatTests.log; then
    echo "PASS R197BotOfficialCompatTests"
  else
    echo "::error::R197BotOfficialCompatTests failed"
    failed=1
  fi
  rm -rf "$r197_pd_tmp"
  echo "::endgroup::"
fi

# R19.8: required @main lifecycle harness, linked to the shipping runtime.
run_cmd R198DefinitionLifecycleTests bash -c '
  tmp="$(mktemp -d)" || exit 1
  trap "rm -f \"$tmp/r198-def\"; rmdir \"$tmp\"" EXIT
  swiftc src/ios/Providers/ProviderDefinitionRuntime.swift \
    src/ios/MinisTests/Standalone/R198DefinitionLifecycleTests.swift \
    -o "$tmp/r198-def" && "$tmp/r198-def"
'

# R19.6 E4: compile and execute the SHIPPING bounded TTY output queue (the
# exact header included by ISHKernel.m) with the host C compiler. Covers FIFO
# order, bounded drop-oldest accounting, producer blocking/wakeup at the high
# watermark, interrupt/cancel/reopen/reset and UTF-8-safe pop.
if [ -f src/ios/iSH/ISHTTYOutputQueue.h ] && [ -f src/ios/MinisTests/Standalone/R196TTYOutputQueueTests.c ]; then
  echo "::group::R196TTYOutputQueueTests"
  r196_ttyq_tmp="$(mktemp -d)"
  if (
    cc -std=c11 -pthread -Wall -Wextra -Werror -O1 \
      src/ios/MinisTests/Standalone/R196TTYOutputQueueTests.c -o "$r196_ttyq_tmp/r196-ttyq"
    "$r196_ttyq_tmp/r196-ttyq"
  ) 2>&1 | tee test-logs/R196TTYOutputQueueTests.log; then
    echo "PASS R196TTYOutputQueueTests"
  else
    echo "::error::R196TTYOutputQueueTests failed"
    failed=1
  fi
  rm -rf "$r196_ttyq_tmp"
  echo "::endgroup::"
fi

# FileGuardCore is Foundation-only shipping logic; compile it with its harness.
if [ -f src/ios/Agent/FileGuard/FileGuardCore.swift ] && [ -f src/ios/MinisTests/Standalone/FileGuardCoreTests.swift ]; then
  echo "::group::FileGuardCoreTests"
  r192_fileguard_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/FileGuard/FileGuardCore.swift "$r192_fileguard_tmp/FileGuardCore.swift"
    cp src/ios/MinisTests/Standalone/FileGuardCoreTests.swift "$r192_fileguard_tmp/main.swift"
    swiftc "$r192_fileguard_tmp/FileGuardCore.swift" "$r192_fileguard_tmp/main.swift" -o "$r192_fileguard_tmp/fileguard-core"
    "$r192_fileguard_tmp/fileguard-core"
  ) 2>&1 | tee test-logs/FileGuardCoreTests.log; then
    echo "PASS FileGuardCoreTests"
  else
    echo "::error::FileGuardCoreTests failed"
    failed=1
  fi
  rm -rf "$r192_fileguard_tmp"
  echo "::endgroup::"
fi

# R19.2 P2 DB keyset cursor policy: compile the shipping DisplayHistoryPolicy
# together with the harness (same pattern as R18DisplayHistoryPolicyTests).
if [ -f src/ios/Agent/Chat/DisplayHistoryPolicy.swift ] && [ -f src/ios/MinisTests/Standalone/R19DisplayHistoryPagePolicyTests.swift ]; then
  echo "::group::R19DisplayHistoryPagePolicyTests"
  r192_page_tmp="$(mktemp -d)"
  if (
    cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$r192_page_tmp/DisplayHistoryPolicy.swift"
    cp src/ios/MinisTests/Standalone/R19DisplayHistoryPagePolicyTests.swift "$r192_page_tmp/main.swift"
    swiftc "$r192_page_tmp/DisplayHistoryPolicy.swift" "$r192_page_tmp/main.swift" -o "$r192_page_tmp/display-page"
    "$r192_page_tmp/display-page"
  ) 2>&1 | tee test-logs/R19DisplayHistoryPagePolicyTests.log; then
    echo "PASS R19DisplayHistoryPagePolicyTests"
  else
    echo "::error::R19DisplayHistoryPagePolicyTests failed"
    failed=1
  fi
  rm -rf "$r192_page_tmp"
  echo "::endgroup::"
fi

# R20 pure-policy suites. These compile the shipping Foundation-only files
# directly. They exercise contracts and state transitions, not UIKit, SQLite
# durability or device behavior; those remain XCTest/simulator/device work.
{
  echo "::group::R20DisplayPolicyTests"
  r20_display_tmp="$(mktemp -d)"
  cp src/ios/R20Core/SessionPrivacyContract.swift "$r20_display_tmp/"
  cp src/ios/R20Display/StreamingDisplayContract.swift src/ios/R20Display/R20SmoothTextDrip.swift \
     src/ios/R20Display/ToolPreviewFramePolicy.swift src/ios/R20Display/ScrollStabilityPolicy.swift "$r20_display_tmp/"
  cp src/ios/Agent/Chat/StreamingDisplayPolicy.swift "$r20_display_tmp/"
  cp src/ios/MinisTests/Standalone/R20DisplayPolicyTests.swift "$r20_display_tmp/main.swift"
  if swiftc "$r20_display_tmp/SessionPrivacyContract.swift" "$r20_display_tmp/StreamingDisplayContract.swift" \
       "$r20_display_tmp/R20SmoothTextDrip.swift" "$r20_display_tmp/ToolPreviewFramePolicy.swift" \
       "$r20_display_tmp/ScrollStabilityPolicy.swift" "$r20_display_tmp/StreamingDisplayPolicy.swift" \
       "$r20_display_tmp/main.swift" \
       -o "$r20_display_tmp/display-policy" && "$r20_display_tmp/display-policy"; then
    echo "PASS R20DisplayPolicyTests"
  else
    echo "::error::R20DisplayPolicyTests failed"
    failed=1
  fi
  rm -rf "$r20_display_tmp"
  echo "::endgroup::"

  echo "::group::R20InteractionHarness"
  r20_interaction_tmp="$(mktemp -d)"
  cp src/ios/R20Core/SessionPrivacyContract.swift "$r20_interaction_tmp/"
  cp src/ios/R20Interaction/BrowserLeasePolicy.swift src/ios/R20Interaction/BrowserPrivacyPolicy.swift \
     src/ios/R20Interaction/VoiceInteractionPolicy.swift "$r20_interaction_tmp/"
  cp src/ios/MinisTests/Standalone/R20InteractionHarness.swift "$r20_interaction_tmp/main.swift"
  if swiftc "$r20_interaction_tmp/SessionPrivacyContract.swift" "$r20_interaction_tmp/BrowserLeasePolicy.swift" \
       "$r20_interaction_tmp/BrowserPrivacyPolicy.swift" "$r20_interaction_tmp/VoiceInteractionPolicy.swift" \
       "$r20_interaction_tmp/main.swift" -o "$r20_interaction_tmp/interaction" \
       && "$r20_interaction_tmp/interaction"; then
    echo "PASS R20InteractionHarness"
  else
    echo "::error::R20InteractionHarness failed"
    failed=1
  fi
  rm -rf "$r20_interaction_tmp"
  echo "::endgroup::"

  echo "::group::R20ProtocolBudgetTests"
  r20_budget_tmp="$(mktemp -d)"
  if swiftc src/ios/R20Protocol/AttemptBudget.swift src/ios/R20Protocol/ToolWireIdentity.swift \
       src/ios/MinisTests/Standalone/R20ProtocolBudgetTests.swift -o "$r20_budget_tmp/budget" \
       && "$r20_budget_tmp/budget"; then
    echo "PASS R20ProtocolBudgetTests"
  else
    echo "::error::R20ProtocolBudgetTests failed"
    failed=1
  fi
  rm -rf "$r20_budget_tmp"
  echo "::endgroup::"

  echo "::group::R20ProtocolToolWireTests"
  r20_wire_tmp="$(mktemp -d)"
  if swiftc src/ios/R20Protocol/ToolWireIdentity.swift \
       src/ios/MinisTests/Standalone/R20ProtocolToolWireTests.swift -o "$r20_wire_tmp/wire" \
       && "$r20_wire_tmp/wire"; then
    echo "PASS R20ProtocolToolWireTests"
  else
    echo "::error::R20ProtocolToolWireTests failed"
    failed=1
  fi
  rm -rf "$r20_wire_tmp"
  echo "::endgroup::"

  # Python-based structural/state-table checks for the R20 system layer.
  # This is not a Swift typecheck; the macOS XCTest lane covers native APIs.
  run_cmd R20SystemContractTests python3 src/ios/MinisTests/R20SystemContractTests.py
}

{
  echo "Standalone gate aggregate result: $([ "$failed" -eq 0 ] && echo PASS || echo FAIL)"
  echo "Timestamp (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Note: source contracts and pure-logic checks only; no device claim."
} | tee test-logs/SUMMARY.txt

exit "$failed"
