import SwiftUI
import UIKit
import UserNotifications

// [T-tools-granular-switches] Two independent switches over the optional tools.
//
//   Browser Use  (`browser_use`)                   — Settings › Tools, default ON.
//   Sub Agents   (`subagent_task` + `agent_status`) — Settings › Sub Agents, default ON.
//
// They are independent: browser_use is a mature capability and was wrongly
// bundled under the one-round "CyberAgent" master switch (cdbfd4f75).
// agent_status rides with subagent_task (same `if`, appear and vanish
// together) — a status/cancel tool is meaningless without delegation.
//
// [T-sub-agents-v1] The agents switch is OWNED BY the Sub Agents page, which is
// where its definitions live; this page shows Browser Use alone and does not
// cross-reference it. The storage key is unchanged, so the two bypass guards
// that read it directly (minis-scheduled child-of-current, and the dispatcher's
// refusal of a stale subagent_task call) follow automatically.
//
// Every other registered tool (shell_execute, file_read/write/edit,
// read_image, memory_write/get) stays always available and does not
// appear here — decided in review: they are the model's basic working
// set, not something to withhold per user.
//
// Off means removed, not refused: `makeAgentTools()` leaves the definition
// out of the schema and the system prompt drops the sentences that
// advertise it, so the model never learns the tool exists. The dispatcher
// and the `minis-browser-use` CLI bridge keep a belt-and-braces refusal for
// a request built before the switch flipped. A helper (child agent) obeys
// the same switches — delegation passed its own gate, but a switch can flip
// mid-run and the child's next turn must honour it (T-tools-master-switch).
enum AgentToolSwitch: String, CaseIterable {
    case browser = "agent.tools.browser.enabled"
    case agents = "agent.tools.agents.enabled"
    case scheduled = "agent.tools.scheduledTasks.enabled"
    case webSearch = "agent.tools.webSearch.enabled"
    /// [T-user-ask] Default ON. Exposure also needs an interactive run
    /// (AIChatViewModel.computeUserAskExposure).
    case userAsk = "agent.tools.userAsk.enabled"

    var key: String { rawValue }

    /// [T-sub-agents-ga] Both default ON.
    ///
    /// Sub Agents shipped behind this default-OFF switch while the feature was
    /// still settling; it has since stabilised and Android has defaulted it ON
    /// all along (AgentToolSwitch.kt, `AGENTS(..., true)`), so the two
    /// platforms disagreed on what a fresh install does. This closes that.
    ///
    /// The cost the old default guarded against is real and has not gone away —
    /// a fan-out of background agents spends real tokens — but it is a property
    /// of USING the feature, not of the feature being unfinished, and the
    /// footer on the Sub Agents page states it plainly. Withholding a stable
    /// capability from everyone who never opened Settings is the worse trade.
    ///
    /// A user who already set either switch keeps their value: UserDefaults
    /// then HAS an entry and this default is never consulted. So this flip
    /// reaches only people who never touched it — anyone who deliberately
    /// turned Sub Agents OFF stays off.
    var defaultValue: Bool {
        switch self {
        case .browser: return true
        case .agents: return true
        case .userAsk: return UserAskSettings.defaultEnabled
        case .scheduled: return true
        case .webSearch: return true
        }
    }

    /// Nonisolated so the shell / CLI bridges can read it off the main actor.
    ///
    /// [T-sub-agents-v1] The [T-agents-debug-only] Release gate that forced
    /// `.agents` to false here is REMOVED: sub agents ship to everyone. This is
    /// the single read every consumer goes through — makeAgentTools(), the
    /// prompt builder, the dispatcher and the CLI bridges — so the switch and
    /// its default are the whole story.
    nonisolated var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? defaultValue
    }

    /// The switch governing a tool name; nil = always available.
    nonisolated static func governing(_ toolName: String) -> AgentToolSwitch? {
        switch toolName {
        case "browser_use": return .browser
        case SubAgentDefinition.toolName: return .agents
        case UserAskTool.name: return .userAsk
        case "minis-scheduled": return .scheduled
        case "web_search": return .webSearch
        default: return nil
        }
    }

    nonisolated static func isToolEnabled(_ toolName: String) -> Bool {
        governing(toolName)?.isEnabled ?? true
    }

    /// Apply the app-wide scheduled-task gate without deleting or rewriting
    /// jobs. The registry keeps per-job enable/disable state; this gate only
    /// affects whether any timer can fire and whether scheduling is exposed.
    @MainActor
    static func apply(enabled: Bool) {
        ScheduledTaskGate.apply(enabled: enabled)
    }

    // MARK: Migration from the single master switch (cdbfd4f75)

    private static let migrationKey = "agent.tools.granular.v1.migrated"
    /// The one-round master switch that gated browser_use + delegate_task.
    static let legacyMasterKey = "agent.tools.enabled"

    /// Carry the user's earlier choice forward, once:
    /// - master switch explicitly ON  → agents ON (browser is on by default
    ///   now regardless);
    /// - master switch explicitly OFF, or the older Settings › Agents switch
    ///   explicitly OFF → agents OFF;
    /// - nothing set → nothing written; each switch takes its default.
    ///
    /// [T-sub-agents-ga] That middle case now MATTERS rather than merely
    /// pinning the default: with agents defaulting ON, writing the explicit
    /// `false` is the only thing that keeps a user who once switched
    /// delegation off from silently getting it back on upgrade. Leaving the
    /// write out — it used to be a no-op — would now reverse their decision.
    /// browser_use is a product decision (mature, default on), so a master
    /// OFF does not turn it off — that switch was about agents.
    static func migrateLegacyIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: migrationKey) else { return }
        d.set(true, forKey: migrationKey)
        guard d.object(forKey: AgentToolSwitch.agents.key) == nil else { return }
        if let master = d.object(forKey: legacyMasterKey) as? Bool {
            d.set(master, forKey: AgentToolSwitch.agents.key)
        } else if let helpers = d.object(forKey: HelperSettingsView.legacyEnabledKey) as? Bool, !helpers {
            d.set(false, forKey: AgentToolSwitch.agents.key)
        }
    }
}

// MARK: - [T-device-shell] Runtime environment (App / Device / Hybrid)
//
// Where `shell_execute` actually runs. Stored under `agent.run.environment`.
//
//   app       iSH Linux guest — the only option on an App Store build, and the
//             default everywhere (an existing install keeps its behaviour).
//   device    The real iOS filesystem via posix_spawn. Offered ONLY when a
//             jailbreak or TrollStore marker was detected; picking it on a
//             stock device is impossible from the UI and is clamped to `app`
//             on read, so a plist restored from another device cannot make the
//             app spawn into a sandbox it cannot reach.
//   hybrid    Probe with `command -v` on the device shell first, fall back to
//             iSH when the binary does not exist there.
enum AgentRunEnvironment: String, CaseIterable, Identifiable {
    case app
    case device
    case hybrid

    /// The single storage key. Read through `current`, never directly.
    static let key = "agent.run.environment"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app:
            return AppLocalized("App 环境", comment: "Runtime environment option: app sandbox / iSH")
        case .device:
            return AppLocalized("设备环境", comment: "Runtime environment option: real device filesystem")
        case .hybrid:
            return AppLocalized("混合", comment: "Runtime environment option: device first, iSH fallback")
        }
    }

    var detailText: String {
        switch self {
        case .app:
            return AppLocalized("Commands run inside the app's own Linux environment. Nothing outside /var/minis is reachable.", comment: "Runtime environment option description: app")
        case .device:
            return AppLocalized("Commands run on the device itself (jailbreak paths included). Files under /var/minis stay mapped to the app.", comment: "Runtime environment option description: device")
        case .hybrid:
            return AppLocalized("Bridges the device and the app's Linux environment: device binaries run on the device, Linux tools (python3, busybox, musl) run in Linux, and the Linux side sees the whole device filesystem at /var/minis/device, so files can be copied either way and Linux scripts can change iOS files. Prefix a command with @linux or @device to pick the side explicitly.", comment: "Runtime environment option description: hybrid")
        }
    }

    /// Options the picker may offer on this device.
    static var availableCases: [AgentRunEnvironment] {
        DeviceEnvironmentInfo.current.supportsDeviceShell ? allCases : [.app]
    }

    /// Effective environment. Clamped to `.app` when the device has no
    /// jailbreak/TrollStore marker, which is also what keeps App Store builds
    /// exactly as they were.
    static var current: AgentRunEnvironment {
        let stored = UserDefaults.standard.string(forKey: key) ?? app.rawValue
        let parsed = AgentRunEnvironment(rawValue: stored) ?? .app
        guard parsed != .app else { return .app }
        return DeviceEnvironmentInfo.current.supportsDeviceShell ? parsed : .app
    }

    /// True when shell_execute may reach the device at all (device or hybrid).
    static var usesDeviceShell: Bool { current != .app }

    /// True when the device filesystem is the primary namespace (device mode).
    static var isStrictlyDevice: Bool { current == .device }
}

struct ContextManagementView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @AppStorage(AutoCompactSetting.modeKey) private var mode = ""
    @AppStorage(AutoCompactSetting.legacyKey) private var previouslyAutomatic = false
    @AppStorage(AutoCompactSetting.key) private var percent = 0
    @AppStorage(AutoCompactSetting.fixedKey) private var fixed = false
    @AppStorage(AutoCompactSetting.tokenKey) private var tokens = 0
    @AppStorage(AutoCompactSetting.idleFixedKey) private var idleFixed = false
    @AppStorage(AutoCompactSetting.idlePercentKey) private var idlePercent = 0
    @AppStorage(AutoCompactSetting.idleTokenKey) private var idleTokens = 0
    @AppStorage(R31CompactionSource.key) private var compactionModelSource = R31CompactionSource.follow.rawValue
    @AppStorage(AutoCompactSetting.rangeTokenKey) private var rangeTokens = 0
    @AppStorage(AutoCompactSetting.rangePercentKey) private var rangePercent = 0
    @State private var showCompactionPicker = false
    @State private var rangeEdit = ""
    @State private var editingRange = false
    @State private var rangePercentEdit = ""
    @State private var editingRangePercent = false
    @State private var model: AutoCompactSetting.Preview?
    @State private var resolved = false
    @State private var edit = ""
    @State private var editingLimit = false
    @State private var idleEdit = ""
    @State private var editingIdleLimit = false

    private var selected: AutoCompactSetting.Mode {
        AutoCompactSetting.Mode(rawValue: mode) ?? (mode.isEmpty && previouslyAutomatic ? .standard : .ask)
    }

    var body: some View {
        Form {
            methods
            compactionModel
            trigger
            if selected == .seamless { idleSummary }
            compactionRange
            preview
        }
        .navigationTitle(AppLocalized("Context Management"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showCompactionPicker) {
            CompatNavigationStack { R31CompactionPicker(source: $compactionModelSource) }
                .settingsNavigationResponse()
        }
        .task(id: [store.configRevision, store.authRevision]) {
            let next = await AIChatViewModel.contextDefaultPreview(store: store)
            guard !Task.isCancelled else { return }
            model = next
            // Build 22 persisted the segment alone when the user never
            // entered a number. Keep every explicitly stored count intact.
            if fixed && tokens == 0, let next { tokens = next.suggestedTokens }
            resolved = true
        }
        .alert(AppLocalized("Fixed Token Count"), isPresented: $editingLimit) {
            TextField("60 – 100000", text: $edit).keyboardType(.numberPad)
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Save")) { if let n = validLimit { tokens = n } }
                .disabled(validLimit == nil)
        } message: { Text(AppLocalized("Enter thousands of tokens (60–100,000). For example, 892 means 892,000 tokens.")) }
        .alert(rangeTitle, isPresented: $editingRange) {
            TextField("1 – 100000", text: $rangeEdit).keyboardType(.numberPad)
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Save")) { if let validRange { rangeTokens = validRange } }
                .disabled(validRange == nil)
        } message: {
            Text(R20UIStrings.text("以千 Token 为单位输入，例如 32 表示 32,000。范围须低于后台开始点或压缩触发点。", "Enter thousands of tokens. For example, 32 means 32,000. Stay below the background start or compaction trigger."))
        }
        .alert(R20UIStrings.text("自定义百分比", "Custom Percentage"), isPresented: $editingRangePercent) {
            TextField("1 – 99", text: $rangePercentEdit).keyboardType(.numberPad)
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Save")) {
                if let value = R31CompactionRangePercent.edited(rangePercentEdit) { rangePercent = value }
            }.disabled(R31CompactionRangePercent.edited(rangePercentEdit) == nil)
        } message: {
            Text(R20UIStrings.text("输入 1–99 之间的整数百分比。", "Enter a whole percentage from 1 to 99."))
        }
        .alert(AppLocalized("Background Start Token Count"), isPresented: $editingIdleLimit) {
            TextField("60 – 100000", text: $idleEdit).keyboardType(.numberPad)
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Save")) {
                if let value = AutoCompactSetting.editedTokens(thousands: idleEdit) { idleTokens = value }
            }.disabled(AutoCompactSetting.editedTokens(thousands: idleEdit) == nil)
        } message: {
            Text(AppLocalized("Enter thousands of tokens (60–100,000). The effective start point stays at least 20 percentage points before the compaction wait line."))
        }
    }

    private var validLimit: Int? {
        if edit == String(fixedTokens / 1_000) { return fixedTokens }
        return AutoCompactSetting.editedTokens(thousands: edit)
    }

    private var fixedTokens: Int {
        (AutoCompactSetting.minimumTokens...AutoCompactSetting.maximumTokens).contains(tokens)
            ? tokens : AutoCompactSetting.defaultTokens
    }

    private var fixedBinding: Binding<Bool> {
        Binding(get: { fixed }, set: { enabled in
            if enabled && tokens == 0, let model {
                tokens = model.suggestedTokens
            }
            fixed = enabled
        })
    }

    private var idleFixedBinding: Binding<Bool> {
        Binding(get: { idleFixed }, set: { enabled in
            if enabled && idleTokens == 0 {
                let suggested = model?.idleSummaryThreshold(.percent(0), waitLine: waitLine) ?? AutoCompactSetting.defaultTokens
                idleTokens = max(AutoCompactSetting.minimumNewTokens, suggested / 1_000 * 1_000)
            }
            idleFixed = enabled
        })
    }

    private var methods: some View {
        Section {
            method(.seamless, AppLocalized("Seamless Compaction"), AppLocalized("Summarize earlier messages in the background before the conversation fills up."))
            method(.standard, AppLocalized("Standard Compaction"), AppLocalized("Automatically summarize earlier messages near capacity. The conversation waits for the summary."))
            method(.ask, AppLocalized("Ask Each Time"), AppLocalized("Ask before sending to a nearly full conversation. Running tasks still compact automatically."))
        } header: {
            Text(AppLocalized("Compaction Method"))
        } footer: {
            if mode.isEmpty && !previouslyAutomatic {
                Text(AppLocalized("No method chosen yet. You will be asked how to compact when you first send to a nearly full conversation."))
            } else if selected == .seamless {
                Text(AppLocalized("Each summary uses an additional model request and may rebuild the prompt cache. Background summaries may incur charges."))
            }
        }
    }

    private func method(_ value: AutoCompactSetting.Mode, _ title: String, _ subtitle: String) -> some View {
        Button {
            AutoCompactSetting.select(value)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundColor(.primary)
                    Text(subtitle).font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                SettingsChoiceMark().opacity(value == selected ? 1 : 0)
            }.contentShape(Rectangle())
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
        .accessibilityAddTraits(value == selected ? .isSelected : [])
    }

    private var trigger: some View {
        Section {
            Picker(AppLocalized("Compaction Trigger"), selection: fixedBinding) {
                Text(AppLocalized("Percentage")).tag(false)
                Text(AppLocalized("Fixed Token Count")).tag(true)
            }.pickerStyle(.segmented).disabled(!resolved && tokens == 0)
            if fixed {
                Button {
                    edit = String(fixedTokens / 1_000)
                    editingLimit = true
                } label: {
                    HStack {
                        Text(AppLocalized("Compaction Trigger")).foregroundColor(.primary)
                        Spacer()
                        HStack(spacing: 4) {
                            Text(verbatim: fixedTokens.isMultiple(of: 1_000) ? String(fixedTokens / 1_000) : fixedTokens.formatted())
                                .foregroundColor(.primary)
                            if fixedTokens.isMultiple(of: 1_000) { Text(verbatim: "k").foregroundColor(.secondary) }
                        }.accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: fixedTokens.formatted()))
                    }
                }
            } else {
                Picker(AppLocalized("Compaction Trigger"), selection: Binding(
                     get: { AutoCompactOffer.wait.normalized(percent) },
                     set: { percent = AutoCompactOffer.wait.normalized($0) })) {
                    Text(AppLocalized("Automatic (85%)")).tag(0)
                    ForEach(AutoCompactOffer.wait.choices(current: percent), id: \.self) { p in
                        Text(verbatim: percentLabel(p, lane: .foreground)).tag(p)
                    }
                }.pickerStyle(.menu)
            }
        } footer: {
            if fixed {
                Text(AppLocalized("Use the same token count for all models, at least 60k. If it is too large for a model, its automatic trigger applies."))
            } else {
                Text(AppLocalized("How much context to use before compacting. Automatic is about 85%; a lower percentage only triggers earlier."))
            }
        }
    }

    private var waitLine: Int {
        model?.threshold(fixed ? .tokens(fixedTokens) : .percent(AutoCompactOffer.wait.normalized(percent))) ?? 0
    }

    private var idleCount: Int {
        (AutoCompactSetting.minimumTokens...AutoCompactSetting.maximumTokens).contains(idleTokens)
            ? idleTokens : AutoCompactSetting.defaultTokens
    }

    private var idleStart: Int? {
        guard let model else { return nil }
        return model.idleSummaryThreshold(
            idleFixed ? .tokens(idleCount) : .percent(AutoCompactOffer.idle.normalized(idlePercent)),
            waitLine: waitLine)
    }

    private let followTitle = R20UIStrings.text("跟随当前会话模型", "Follow Current Session Model")
    private let rangeTitle = R20UIStrings.text("压缩范围", "Compaction Range")

    private var compactionModel: some View {
        Section {
            Menu {
                Button { compactionModelSource = R31CompactionSource.follow.rawValue } label: {
                    if compactionSource == .follow { Label(followTitle, systemImage: "checkmark") }
                    else { Text(verbatim: followTitle) }
                }
                Button { showCompactionPicker = true } label: {
                    let title = R20UIStrings.text("选择模型或分组…", "Choose Model or Group…")
                    if compactionSource == .follow { Text(verbatim: title) }
                    else { Label(title, systemImage: "checkmark") }
                }
            } label: {
                LabeledContent(R20UIStrings.text("压缩模型", "Compaction Model")) {
                    HStack(spacing: 4) {
                        Text(verbatim: selectedSourceLabel).multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.foregroundColor(.secondary)
                }.foregroundColor(.primary)
            }
        } footer: {
            Text(R20UIStrings.text("压缩模型将较早的对话整理为摘要。选择独立模型或模型组后，待摘要内容只会发给所选模型的服务商或组内服务商，不会改换聊天模型。", "The compaction model summarizes earlier messages. An explicit choice sends this content only to the selected model or group members and does not change the chat model."))
        }
    }

    private var compactionSource: R31CompactionSource? {
        R31CompactionSource(rawValue: compactionModelSource)
    }

    private var selectedSourceLabel: String {
        if compactionSource == .follow { return followTitle }
        if case .group(let id)? = compactionSource, let group = store.group(for: id) {
            return R20UIStrings.text("模型组", "Group") + " · " + group.name
        }
        if case .entry(let id)? = compactionSource, let entry = store.entry(for: id),
           R31CompactionSource.isCandidate(entry, store: store),
           let instance = store.instance(for: entry.providerInstanceId) {
            return instance.label + " · " + entry.model.displayName
        }
        return R20UIStrings.text("原选择不可用", "Selection Unavailable")
    }

    private var rangeCeiling: Int? {
        if selected == .seamless, let idleStart { return idleStart }
        return waitLine > 0 ? waitLine : nil
    }

    private var validRange: Int? {
        if rangeTokens > 0 && rangeEdit == String(rangeTokens / 1_000) { return rangeTokens }
        return AutoCompactSetting.editedRange(thousands: rangeEdit, before: rangeCeiling)
    }

    private var effectiveRange: Int? {
        AutoCompactSetting.rangeLimit(window: model?.window ?? 0, waitLine: waitLine,
                                      idleLine: selected == .seamless ? idleStart : nil,
                                      tokens: rangeTokens, percent: rangePercent)
    }

    private var selectedRangePercent: Int { R31CompactionRangePercent.normalized(rangePercent) }

    private var rangePercentBinding: Binding<Int> {
        Binding(get: { selectedRangePercent }, set: { value in
            if value == R31CompactionRangePercent.custom {
                rangePercentEdit = selectedRangePercent == 0 ? "" : String(selectedRangePercent)
                editingRangePercent = true
            } else { rangePercent = value }
        })
    }

    private var compactionRange: some View {
        Section {
            Picker(rangeTitle, selection: Binding(get: { rangeTokens > 0 }, set: { isFixed in
                if isFixed {
                    let suggested = (effectiveRange ?? 32_000) / 1_000
                    rangeEdit = String(min(AutoCompactSetting.maximumTokens / 1_000, max(1, suggested)))
                    editingRange = true
                } else { rangeTokens = 0 }
            })) {
                Text(AppLocalized("Percentage")).tag(false)
                Text(AppLocalized("Fixed Token Count")).tag(true)
            }.pickerStyle(.segmented)
            if rangeTokens > 0 {
                Button {
                    rangeEdit = String(rangeTokens / 1_000)
                    editingRange = true
                } label: {
                    HStack {
                        Text(rangeTitle).foregroundColor(.primary)
                        Spacer()
                        HStack(spacing: 4) {
                            Text(verbatim: rangeTokens.isMultiple(of: 1_000) ? String(rangeTokens / 1_000) : rangeTokens.formatted())
                                .foregroundColor(.primary)
                            if rangeTokens.isMultiple(of: 1_000) { Text(verbatim: "k").foregroundColor(.secondary) }
                        }.accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: rangeTokens.formatted()))
                    }
                }
            } else {
                Picker(rangeTitle, selection: rangePercentBinding) {
                    Text(requestPercent(0, automatic: 50)).tag(0)
                    ForEach(R31CompactionRangePercent.choices(current: rangePercent), id: \.self) { value in
                        Text(verbatim: requestPercent(value, automatic: 50)).tag(value)
                    }
                    Text(R20UIStrings.text("自定义…", "Custom…")).tag(R31CompactionRangePercent.custom)
                }.pickerStyle(.menu)
            }
        } header: { Text(rangeTitle) } footer: {
            Text(R20UIStrings.text("自动压缩从最早的消息开始，默认最多取上下文窗口的 50%。超出范围的一整轮保留原文。实际范围会限制在后台开始点或触发点以下，不影响手动指定的压缩位置。", "Automatic compaction starts with the oldest messages, up to 50% of the context window by default. A turn that does not fit stays intact. The range stays below the background start or trigger and does not override manual anchors."))
        }
    }

    @ViewBuilder private var idleSummary: some View {
        Section {
            Picker(AppLocalized("Background Start Point"), selection: idleFixedBinding) {
                Text(AppLocalized("Percentage")).tag(false)
                Text(AppLocalized("Fixed Token Count")).tag(true)
            }.pickerStyle(.segmented).disabled(!resolved)
            if idleFixed {
                Button {
                    idleEdit = String(idleCount / 1_000)
                    editingIdleLimit = true
                } label: {
                    HStack {
                        Text(AppLocalized("Background Start Point")).foregroundColor(.primary)
                        Spacer()
                        Text(verbatim: AutoCompactSetting.tokenLabel(idleCount))
                            .foregroundColor(.secondary)
                    }
                }.disabled(!resolved)
            } else {
                Picker(AppLocalized("Background Start Point"), selection: Binding(
                     get: { AutoCompactOffer.idle.normalized(idlePercent) },
                     set: { idlePercent = AutoCompactOffer.idle.normalized($0) })) {
                    Text(idleAutomaticLabel).tag(0)
                    ForEach(AutoCompactOffer.idle.choices(current: idlePercent), id: \.self) { p in
                        Text(verbatim: percentLabel(p, lane: .background)).tag(p)
                    }
                }.pickerStyle(.menu).disabled(!resolved)
            }
        } footer: {
            if !resolved || model == nil {
                Text(AppLocalized("A default model is needed to preview the background start point."))
            } else if idleStart == nil {
                Text(AppLocalized("Automatic background summaries are unavailable for this context window or wait line."))
            } else {
                Text(R20UIStrings.text("自动在上下文的 75% 开始，至少比需要等待的触发点提前 10 个百分点。后台摘要可能产生费用。", "Automatic starts at 75%, at least 10 percentage points before waiting. Background summaries may incur charges."))
            }
        }
    }

    private var idleAutomaticLabel: String {
        let value = 75
        return String(format: AppLocalized("Automatic (%lld%%)"), Int64(value))
    }

    @ViewBuilder private var preview: some View {
        Section {
            let window = model?.window ?? 0
            let threshold = waitLine
            LabeledContent(AppLocalized("Model"), value: model?.name ?? "—")
            LabeledContent(AppLocalized("Context Window"), value: AutoCompactSetting.tokenLabel(window))
                .accessibilityValue(Text(verbatim: window > 0 ? window.formatted() : "—"))
            thresholdRow(AppLocalized("Compaction Trigger"),
                         request: fixed ? AutoCompactSetting.tokenLabel(fixedTokens) : requestPercent(AutoCompactOffer.wait.normalized(percent), automatic: 85),
                         effective: triggerDescription(threshold, window))
            if selected == .seamless {
                thresholdRow(AppLocalized("Background Start Point"),
                             request: idleFixed ? AutoCompactSetting.tokenLabel(idleCount) : requestPercent(
                                 AutoCompactOffer.idle.normalized(idlePercent),
                                 automatic: AutoCompactSetting.IdleSummaryTrigger.automaticPercent(window: window)),
                             effective: idleStart.map { triggerDescription($0, window) }
                                 ?? (window > 0 ? AppLocalized("Automatic background summaries are unavailable for this context window or wait line.") : "—"))
            }
            thresholdRow(rangeTitle, request: rangeTokens > 0 ? AutoCompactSetting.tokenLabel(rangeTokens) : requestPercent(selectedRangePercent, automatic: 50),
                         effective: triggerDescription(effectiveRange ?? 0, window))
        } header: { Text(AppLocalized("Default Model")) } footer: {
            if resolved && model == nil {
                Text(AppLocalized("No default model available"))
            } else if fixed, let model, model.threshold(.percent(0)) > 0,
                      fixedTokens > model.threshold(.percent(0)) {
                Text(AppLocalized("The fixed limit exceeds this model's automatic trigger. The automatic value shown above applies."))
            }
        }
    }

    private func triggerDescription(_ threshold: Int, _ window: Int) -> String {
        guard window > 0 else { return "—" }
        guard threshold > 0 else { return AppLocalized("Automatic compaction unavailable for this window") }
        let share = (Double(threshold) / Double(window)).formatted(.percent.precision(.fractionLength(0)))
        return "\(AutoCompactSetting.tokenLabel(threshold)) · \(share)"
    }

    private func percentLabel(_ value: Int, lane: AutoCompactOffer.Lane) -> String {
        let percent = "\(value)%"
        return lane.isLegacy(value) ? "\(percent) · \(R20UIStrings.text("旧值", "Previous setting"))" : percent
    }

    private func requestPercent(_ value: Int, automatic: Int) -> String {
        value == 0 ? String(format: AppLocalized("Automatic (%lld%%)"), Int64(automatic)) : "\(value)%"
    }

    private func thresholdRow(_ title: String, request: String, effective: String) -> some View {
        let values = VStack(alignment: .trailing, spacing: 2) {
            Text(verbatim: effective).font(.subheadline)
            Text(verbatim: R20UIStrings.text("设置：\(request)", "Setting: \(request)"))
                .font(.caption)
        }
        .foregroundColor(.secondary)
        .monospacedDigit()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text(verbatim: title).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                values.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                Text(verbatim: R20UIStrings.text("生效：\(effective)", "Effective: \(effective)"))
                    .font(.subheadline).foregroundColor(.secondary)
                Text(verbatim: R20UIStrings.text("设置：\(request)", "Setting: \(request)"))
                    .font(.caption).foregroundColor(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: R20UIStrings.text("设置：\(request)，生效：\(effective)", "Setting: \(request), effective: \(effective)")))
    }
}

/// Match Tool Loading, including the inset provided by SettingsRowButtonStyle.
private struct SettingsChoiceMark: View {
    var body: some View {
        Image(systemName: CompatSymbol.resolve("checkmark"))
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(Color.accentColor)
            .accessibilityHidden(true)
    }
}

/// Keep the title at full opacity on touch down and release.
private struct CapabilityHeaderStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .onChange(of: configuration.isPressed) { pressed in
                guard pressed, isEnabled else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
    }
}

/// Keep the header and lazy details in one top-aligned Form row.
private struct LinuxCapabilitiesDisclosure: View {
    let jitSupport: String
    let refreshSupport: () -> Void
    @State private var showDeviceCapabilities = false

    private var expansion: Binding<Bool> {
        Binding(get: { showDeviceCapabilities }, set: { setExpanded($0) })
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != showDeviceCapabilities else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { showDeviceCapabilities = expanded }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                setExpanded(!showDeviceCapabilities)
            } label: {
                HStack(spacing: 8) {
                    Text(AppLocalized("Device Capabilities")).foregroundColor(.primary)
                        .transaction { $0.animation = nil }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(showDeviceCapabilities ? 90 : 0))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(CapabilityHeaderStyle())
            // Match navigation rows without changing the expanded details' insets.
            .padding(.trailing, 16 - LinuxActionStyle.insets.trailing)
            .accessibilityRepresentation {
                DisclosureGroup(isExpanded: expansion) {
                    EmptyView()
                } label: {
                    Text(AppLocalized("Device Capabilities"))
                }
            }
            if showDeviceCapabilities {
                Divider().transition(.identity)
                LinuxDeviceCapabilities(jitSupport: jitSupport, refreshSupport: refreshSupport)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.identity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .listRowInsets(LinuxActionStyle.insets)
    }
}

struct ToolsSettingsView: View {
    /// [T-env-tag-refresh] Re-renders the Runtime Environment picker when the
    /// device-environment probe lands after this page was opened.
    @ObservedObject private var deviceEnvironment = DeviceEnvironmentObserver.shared
    @AppStorage(AgentToolSwitch.browser.key) private var browserEnabled: Bool = AgentToolSwitch.browser.defaultValue
    @AppStorage(AgentToolSwitch.scheduled.key) private var scheduledEnabled: Bool = AgentToolSwitch.scheduled.defaultValue
    @AppStorage(AgentToolSwitch.webSearch.key) private var webSearchEnabled: Bool = AgentToolSwitch.webSearch.defaultValue
    @AppStorage(LinuxAcceleration.modeKey) private var accelMode: String = LinuxAcceleration.optimized
    @AppStorage("agent.jit.regionMB") private var jitRegionMB: Int = 192
    /// [T-device-shell] `agent.run.environment` — app / device / hybrid.
    @AppStorage(AgentRunEnvironment.key) private var runEnvironment: String = AgentRunEnvironment.app.rawValue
    @AppStorage(QueuedMessageDelivery.key) private var queuedMessageDelivery: String = QueuedMessageDelivery.app.rawValue
    @AppStorage(LongToolMode.key) private var longToolMode: String = LongToolMode.wait.rawValue
    @AppStorage(LongToolMode.thresholdKey) private var longToolThreshold: Double = LongToolMode.defaultThreshold
    @State private var jitDebugger: Bool? = nil
    /// [T-trollstore-jit] Executable memory without a debugger (TrollStore /
    /// jailbreak below iOS 26). nil until the background check completes.
    @State private var jitFacts: RuntimeJITCapability.Facts?
    @State private var jitSupportRevision: UInt = 0
    @State private var checkSetupAfterSelection = false
    @State private var showJITSetup = false
    /// Only the lightweight route is stored here. The destination view is
    /// created by the sheet builder after the user taps one of its rows.
    @State private var runtimeDestination: RuntimeEnvironmentDestination?
    // [T-user-ask]
    @AppStorage(UserAskSettings.enabledKey) private var userAskEnabled: Bool = UserAskSettings.defaultEnabled
    @AppStorage(UserAskSettings.timeoutMinutesKey) private var userAskTimeout: Int = UserAskSettings.defaultTimeoutMinutes
    @AppStorage(UserAskSettings.notifyInBackgroundKey) private var userAskNotify: Bool = UserAskSettings.defaultNotifyInBackground
    @State private var notificationsDenied = false
    @State private var showScheduledTasks = false
    /// [T-websearch-settings-freeze] R15: present Search API Settings in a
    /// lazy sheet instead of a NavigationLink destination inside this Form.
    /// On iOS 16 a Form row's destination builder can be evaluated eagerly /
    /// repeatedly during the push (the same freeze the Runtime Environment
    /// rows were moved out of the Form for in R9).
    @State private var showWebSearchSettings = false
    @AppStorage(WebSearchSettings.sourceKey) private var webSearchSourceRaw: String = "follow"
    @State private var webSearchGroups: [ModelGroup] = []
    @State private var webSearchSourceReason = ""
    @State private var webSearchSourceReady = false
    @State private var webSearchEffectiveLabel = ""
    @State private var webSearchRefreshID: UInt = 0
    // [T-tool-loading-mode] Mirrors ToolLoadingSettings.globalMode. Deliberately
    // @State, not @AppStorage: the value is a rawValue Int and the resolver must
    // stay the single decoder for legacy/Android-written values.
    @State private var toolLoadingMode: ToolLoadingMode = ToolLoadingSettings.globalMode

    var body: some View {
        Form {
            // Engine preference is independent of model optimization and live JIT state.
            Section {
                modeChoice(AppLocalized("Source Default"), LinuxAcceleration.source, selection: $accelMode)
                modeChoice(AppLocalized("JIT Kernel"), LinuxAcceleration.jit, selection: $accelMode)
                modeChoice(AppLocalized("Optimized"), LinuxAcceleration.optimized, selection: $accelMode)

                RuntimeJITToggle(mode: $accelMode, facts: jitFacts) { showJITSetup = true }
                if accelMode == LinuxAcceleration.jit {
                    Stepper(value: $jitRegionMB, in: 16...256, step: 16) {
                        HStack {
                            Text(AppLocalized("Next launch"))
                            Spacer()
                            Text("\(jitRegionMB) MB").foregroundColor(.secondary)
                        }
                    }
                    if !jitReady && jitFacts != nil {
                        Button {
                            showJITSetup = true
                        } label: {
                            Label(LKey("Set Up JIT…"), systemImage: CompatSymbol.resolve("bolt.fill"))
                        }
                        .buttonStyle(SettingsNavigationButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                }
                RuntimeJITRegionUsageView()
                LinuxCapabilitiesDisclosure(jitSupport: jitStatusText, refreshSupport: refreshJITSupport)
            } header: {
                Text(AppLocalized("Linux Acceleration"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(accelFooter)
                    if let facts = jitFacts, accelMode == LinuxAcceleration.jit {
                        let capability = RuntimeJITCapability.resolve(facts)
                        if let block = capability.block {
                            Text(RuntimeJITCapability.reason(for: block, facts: facts))
                        } else if capability.route == .debugger {
                            Text(AppLocalized("If the debugger does not answer at launch, Minis keeps this setting but runs on the gadget engine."))
                        }
                    }
                    if accelMode == LinuxAcceleration.jit {
                        Text(AppLocalized("Runtime JIT is independent of AOJIT; AOJIT keeps its own switch."))
                        Text(AppLocalized("Code region: 192 MB default, 256 MB maximum. A change takes effect after restarting the app, not in the current process."))
                    }
                }
                .font(.footnote)
                .foregroundColor(.secondary)
            }

            // [T-device-shell] Where shell_execute runs. The device options are
            // offered ONLY when a jailbreak / TrollStore marker was detected;
            // otherwise the row states plainly that the app environment is the
            // only one, and `AgentRunEnvironment.current` clamps a stored
            // device/hybrid value back to `.app` on read.
            Section {
                if environmentOptions.count > 1 {
                    ForEach(environmentOptions) { option in
                        modeChoice(option.displayName, option.rawValue, selection: $runEnvironment)
                    }
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: CompatSymbol.resolve("iphone"))
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AgentRunEnvironment.app.displayName)
                            Text(LKey(AppLocalized("No jailbreak or TrollStore environment was detected.", comment: "Runtime environment row: only the app environment exists")))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                // No destination view type occurs in the Form. In particular,
                // never depend on NavigationLink's destination builder laziness
                // for a List row on iOS 16 (it may be evaluated on construction
                // or as state changes during a tap).
                runtimeDestinationRow(.terminal, title: LKey("Device Terminal"), symbol: "terminal")
                runtimeDestinationRow(.status, title: LKey("Device Status"), symbol: "gauge")
                runtimeDestinationRow(.marketplace, title: LKey("Marketplace"), symbol: "bag")
                runtimeDestinationRow(.gitWorkspace, title: LKey("Git Workspace"), symbol: "arrow.triangle.branch")
                if DeviceEnvironmentInfo.current.supportsDeviceShell {
                    runtimeDestinationRow(.packages, title: LKey("Packages"), symbol: "shippingbox")
                }
                // [T-device-file-browser] Only where the app can see the device.
                if DeviceEnvironmentInfo.current.supportsDeviceShell, !DeviceEnvironmentInfo.current.isSandboxed {
                    runtimeDestinationRow(.files, title: LKey("Device Files"), symbol: "folder")
                }
                // [T-system-write-backup]
                if environmentOptions.count > 1 {
                    runtimeDestinationRow(.systemChanges, title: LKey("System Changes"), symbol: "clock.arrow.circlepath")
                }
            } header: {
                Text(LKey(AppLocalized("Runtime Environment", comment: "Settings section header: where shell commands run")))
            } footer: {
                Text(environmentFooter)
            }

            toolLoadingSection

            messageDeliverySection

            longToolSection

            Section {
                toolRow(AppLocalized("Browser Use"), tool: "browser_use", icon: "globe", isOn: $browserEnabled)
            } footer: {
                Text(AppLocalized("Browse the web in the in-app browser: open pages, read them, click and type. Stable and on by default. When off, the tool is removed from every conversation — the model does not see it at all."))
            }

            Section {
                toolRow(AppLocalized("Web Search"), tool: "web_search", icon: "magnifyingglass", isOn: $webSearchEnabled)
                Picker(AppLocalized("Search Source"), selection: $webSearchSourceRaw) {
                    Text(AppLocalized("Follow Current Model")).tag("follow")
                    ForEach(webSearchGroups) { group in Text(group.name).tag(group.id) }
                }
                HStack(alignment: .top, spacing: 8) {
                    Text(AppLocalized("Currently effective"))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Text(webSearchEffectiveLabel)
                        .multilineTextAlignment(.trailing)
                        .foregroundColor(webSearchSourceReady && webSearchEnabled ? .green : .orange)
                }
                Button {
                    showWebSearchSettings = true
                } label: {
                    HStack {
                        Label(AppLocalized("Search API Settings"), systemImage: CompatSymbol.resolve("key.fill"))
                        Spacer()
                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(SettingsNavigationButtonStyle())
                .listRowInsets(EdgeInsets())
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AppLocalized("An explicitly selected model group tries available members in configured order until one succeeds; a failed attempt may incur another charge. Follow Current Model uses only the current model's adapter."))
                    if !webSearchSourceReady && webSearchEnabled {
                        Text(webSearchSourceReason).foregroundColor(.orange)
                    }
                }
            }

            // [T-settings-order-bot] Match Bot's tool order: Web Search →
            // User Interaction → Scheduled Tasks. User Interaction used to sit
            // after Model Optimization at the very bottom, which separated the
            // three tool cards Bot shows together.
            userAskSections

            Section {
                toolRow(AppLocalized("Scheduled Tasks"), tool: "minis-scheduled", icon: "clock", isOn: $scheduledEnabled)
                    .onChange(of: scheduledEnabled) { enabled in
                        AgentToolSwitch.apply(enabled: enabled)
                    }
                if scheduledEnabled {
                    Button {
                        showScheduledTasks = true
                    } label: {
                        HStack {
                            Text(AppLocalized("All Scheduled Tasks"))
                            Spacer()
                            Image(systemName: CompatSymbol.resolve("chevron.right"))
                                .font(.caption.weight(.semibold)).foregroundColor(.secondary)
                        }
                        .padding(.leading, 36)
                    }
                    .buttonStyle(SettingsNavigationButtonStyle())
                    .listRowInsets(EdgeInsets())
                    NavigationLink {
                        ScheduleWakeSettings()
                    } label: {
                        HStack {
                            Text(R20UIStrings.text("唤醒与设置", "Wake & Settings"))
                            Spacer()
                            Text(R20UIStrings.text("提醒与前台运行", "Reminders & foreground"))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.leading, 32)
                    }
                }
                NavigationLink {
                    BurnSettingsView()
                } label: {
                    Label(R20UIStrings.burnTitle, systemImage: "flame")
                }
            } footer: {
                Text(AppLocalized("Lets the assistant schedule prompts to run later or on a schedule (minis-scheduled). When off, the assistant is not told about it, existing tasks pause (they are kept), and the Scheduled Tasks button on the chat list is hidden."))
            }

            // [T-model-optimization-per-model] Per-model entry point. The
            // switch itself lives in the model picker (where the model is),
            // and this row is the discoverable way to reach every model that
            // has one, plus a sentence about what it changes.
            // [T-settings-order-bot] Kept as the last card on the page.
            Section {
                NavigationLink {
                    ModelOptimizationSettingsView()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: CompatSymbol.resolve("bolt.badge.automatic.fill"))
                            .font(.system(size: 14))
                            .foregroundColor(.primary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLocalized("Model Optimization"))
                            Text(AppLocalized("Global default + per-model override"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } footer: {
                Text(AppLocalized("DeepSeek and Claude models can each be switched between Optimization Logic and the App Default request path."))
            }
            // [T-sub-agents-v1] No Agents section here, and deliberately not
            // even a read-only pointer row: the switch belongs to the Sub Agents
            // page, next to the definitions it governs.
        }
        .navigationTitle(LKey("Agent Tools"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Enforce the persisted global scheduled-task gate when Settings is
            // opened after a process launch; default is ON for new installs.
            AgentToolSwitch.apply(enabled: AgentToolSwitch.scheduled.isEnabled)
            // [T-tool-loading-mode] Re-read the global value: another surface
            // (minis-config, a settings reset) may have changed it while this
            // view was off screen.
            toolLoadingMode = ToolLoadingSettings.globalMode
            refreshWebSearchSourceStatus()
            // [T-device-shell] Clamp a stored device/hybrid choice that this
            // device cannot honour (restored backup, or a build without the
            // markers) so the visible picker and the router always agree.
            if !DeviceEnvironmentInfo.current.supportsDeviceShell,
               runEnvironment != AgentRunEnvironment.app.rawValue {
                runEnvironment = AgentRunEnvironment.app.rawValue
            }
        }
        .task(id: webSearchRefreshID) { await loadWebSearchPreview() }
        .task(id: jitSupportRevision) { await loadJITSupport(revision: jitSupportRevision) }
        .onChange(of: webSearchSourceRaw) { _ in refreshWebSearchSourceStatus() }
        .onChange(of: webSearchEnabled) { _ in refreshWebSearchSourceStatus() }
        // [T-env-bridge] Create / remove /var/minis/device for the Linux side.
        .onChange(of: runEnvironment) { _ in
            AIChatViewModel.syncDeviceRootBridgeInBackground()
        }
        .onChange(of: accelMode) { mode in
            checkSetupAfterSelection = mode == LinuxAcceleration.jit
            if checkSetupAfterSelection { refreshJITSupport() }
        }
        .sheet(isPresented: $showJITSetup, onDismiss: refreshJITSupport) {
            JITSetupSheet(attached: $jitDebugger).settingsNavigationResponse()
        }
        .sheet(item: $runtimeDestination) { destination in
            RuntimeEnvironmentSheet(destination: destination).settingsNavigationResponse()
        }
        .sheet(isPresented: $showScheduledTasks) {
            CompatNavigationStack {
                ScheduledTasksSettingsView()
            }
            .settingsNavigationResponse()
        }
        .sheet(isPresented: $showWebSearchSettings, onDismiss: refreshWebSearchSourceStatus) {
            CompatNavigationStack {
                WebSearchSettingsView(onSourceChange: refreshWebSearchSourceStatus)
            }
            .settingsNavigationResponse()
        }
        .compatTask {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            notificationsDenied = status == .denied
        }
    }

    private func refreshWebSearchSourceStatus() {
        let store = ProviderConfigStore.shared
        webSearchGroups = store.config.modelGroups
        webSearchRefreshID &+= 1
    }

    @MainActor private func loadWebSearchPreview() async {
        let store = ProviderConfigStore.shared
        let status = await WebSearchSettings.resolvePreviewAvailability(store: store)
        guard !Task.isCancelled else { return }
        webSearchSourceReady = status.isAvailable
        webSearchSourceReason = status.reason
        if let entry = status.entries.first,
           let instance = store.instance(for: entry.providerInstanceId) {
            let adapter = WebSearchService.resolvedAdapter(
                override: WebSearchSettings.adapterOverride(providerId: instance.id),
                instance: instance, modelId: entry.model.id)
            let backend: String
            if WebSearchPolicy.independentAdapters.contains(adapter) {
                backend = String(format: AppLocalized("%@ Search API"), WebSearchSettings.Provider(rawValue: adapter)?.title ?? adapter)
            } else if WebSearchPolicy.nativeAdapters.contains(adapter) {
                backend = WebSearchPolicy.nativeAdapterLabel(adapter)
            } else {
                backend = AppLocalized("No compatible search adapter")
            }
            let modelName = entry.model.displayName
            let value = "\(instance.label) · \(modelName) · \(backend)"
            webSearchEffectiveLabel = status.isPreview
                ? String(format: AppLocalized("New chat default preview: %@"), value)
                : value
        } else {
            webSearchEffectiveLabel = AppLocalized("Currently unavailable")
        }
    }

    private func runtimeDestinationRow(_ destination: RuntimeEnvironmentDestination,
                                       title: LocalizedStringKey,
                                       symbol: String) -> some View {
        Button {
            runtimeDestination = destination
        } label: {
            HStack {
                Label(title, systemImage: CompatSymbol.resolve(symbol))
                Spacer()
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(SettingsNavigationButtonStyle())
        .listRowInsets(EdgeInsets())
    }

    /// [T-device-shell] Options the picker may show on this device.
    private var environmentOptions: [AgentRunEnvironment] { AgentRunEnvironment.availableCases }

    /// Detected markers (or the reason there are none) plus what the selected
    /// mode actually does — the two things a user needs to choose safely.
    private var environmentFooter: String {
        let selected = AgentRunEnvironment(rawValue: runEnvironment) ?? .app
        var text = DeviceEnvironmentInfo.current.diagnosticText + "\n\n" + selected.detailText
        // [T-signing-entitlements] The deciding fact for system access.
        text += "\n\n" + AppLocalized("Signature: no-sandbox \(SigningEntitlements.noSandbox ? "✓" : "✗"), platform-application \(SigningEntitlements.platformApplication ? "✓" : "✗"), persona-mgmt \(SigningEntitlements.personaManagement ? "✓" : "✗")")
        if selected != .app, DeviceEnvironmentInfo.current.isSandboxed {
            text += "\n\n" + AppLocalized("This copy of Minis still runs inside the iOS app sandbox, because its signature carries no system entitlements. Install Minis-TrollStore.tipa with TrollStore (or sign the IPA with Minis-TrollStore.entitlements via ldid) to get system file access, a device shell and root.")
        }
        return text
    }

    /// [T-tool-loading-mode] Extracted from `body`: the ForEach + three-row
    /// picker is enough expression for the Swift type checker to matter inside
    /// an already-large Form.
    /// [T-queued-message-delivery] Messages sent while the agent works: cut in
    /// after the current tool call (App, default) or wait for the turn's end.
    private var messageDeliverySection: some View {
        Section {
            Picker(AppLocalized("Messages During a Reply"), selection: $queuedMessageDelivery) {
                Text(AppLocalized("App")).tag(QueuedMessageDelivery.app.rawValue)
                Text(AppLocalized("After the Turn")).tag(QueuedMessageDelivery.afterTurn.rawValue)
            }
        } footer: {
            Text(queuedMessageDelivery == QueuedMessageDelivery.afterTurn.rawValue
                 ? AppLocalized("A message you send while the reply is still running waits in the queue and is sent when this turn ends, like the Claude app.")
                 : AppLocalized("A message you send while the reply is still running is delivered after the current tool call, and the agent answers it right away."))
        }
    }

    /// [T-background-long-tools] Long tool calls: the turn waits (App,
    /// default) or the call moves to the background and wakes the agent when
    /// it finishes (Claude).
    private var longToolSection: some View {
        Section {
            Picker(AppLocalized("Long-Running Tools"), selection: $longToolMode) {
                Text(AppLocalized("App")).tag(LongToolMode.wait.rawValue)
                Text(AppLocalized("Run in Background")).tag(LongToolMode.background.rawValue)
            }
            if longToolMode == LongToolMode.background.rawValue {
                Picker(AppLocalized("Move to Background After"), selection: $longToolThreshold) {
                    Text(verbatim: "15s").tag(15.0)
                    Text(verbatim: "30s").tag(30.0)
                    Text(verbatim: "60s").tag(60.0)
                    Text(verbatim: "2m").tag(120.0)
                }
            }
        } footer: {
            Text(longToolMode == LongToolMode.background.rawValue
                 ? AppLocalized("A command still running after this time keeps running in the background. The reply ends right away, and when the command finishes its output is sent to the agent, which continues on its own.")
                 : AppLocalized("The reply waits until every command has finished."))
        }
    }

    private func modeChoice(_ title: String, _ value: String, selection: Binding<String>) -> some View {
        let selected = selection.wrappedValue == value
        return Button {
            if selection.wrappedValue != value { selection.wrappedValue = value }
        } label: {
            HStack(spacing: 10) {
                Text(title).foregroundColor(.primary)
                Spacer(minLength: 8)
                if selected { SettingsChoiceMark() }
            }
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var toolLoadingSection: some View {
        // [T-tool-loading-mode] What enters the context, not what is
        // approved. Sits above Browser Use because it changes the shape of
        // every tool schema, including Browser Use's own.
        Section {
            ForEach(ToolLoadingMode.allCases) { mode in
                Button {
                    toolLoadingMode = mode
                    ToolLoadingSettings.setGlobalMode(mode)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LKey(mode.titleKey))
                                .foregroundColor(.primary)
                            Text(LKey(mode.subtitleKey))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 8)
                        if toolLoadingMode == mode {
                            SettingsChoiceMark()
                        }
                    }
                }
                .buttonStyle(SettingsRowButtonStyle())
                .listRowInsets(EdgeInsets())
                .accessibilityAddTraits(toolLoadingMode == mode ? .isSelected : [])
            }
        } header: {
            Text(AppLocalized("Tool Loading"))
        } footer: {
            Text(AppLocalized("Applies to new conversations only. Each conversation keeps the mode it was created with, so changing this does not affect chats that are already running."))
        }
    }

    /// [T-trollstore-jit] JIT can run: a debugger services the trap protocol,
    /// or the process may map executable memory itself.
    private var jitReady: Bool { jitFacts.map { RuntimeJITCapability.resolve($0).isAvailable } ?? false }

    private func refreshJITSupport() {
        jitSupportRevision &+= 1
    }

    @MainActor private func loadJITSupport(revision: UInt) async {
        // The first self-map capability check can be slow. A previous result
        // must not overwrite a newer refresh or present setup on a stale mode.
        let snapshot = await Task.detached(priority: .utility) { () -> RuntimeJITProbeSnapshot in
            let env = DeviceEnvironmentInfo.shared
            return RuntimeJITProbeSnapshot(
                osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                selfMapAvailable: ISHKernel.jitSelfMapAvailable(),
                regionClaimed: ISHKernel.jitRegionClaimed(),
                debuggerAttached: ISHKernel.jitDebuggerAttached(),
                platformApplication: SigningEntitlements.platformApplication,
                noSandbox: SigningEntitlements.noSandbox,
                isTrollStore: env.isTrollStore,
                isJailbroken: env.isJailbroken)
        }.value
        guard !Task.isCancelled, revision == jitSupportRevision else { return }
        // StikDebug availability asks UIApplication whether the scheme is
        // registered, so it stays on the main actor.
        let servicer = JITBootstrap.isStikDebugInstalled
        jitDebugger = snapshot.debuggerAttached
        jitFacts = RuntimeJITCapability.Facts(
            osMajorVersion: snapshot.osMajor,
            isArm64: Self.isArm64Build,
            debuggerAttached: snapshot.debuggerAttached,
            trapServicerInstalled: servicer,
            selfMapAvailable: snapshot.selfMapAvailable,
            regionClaimed: snapshot.regionClaimed,
            platformApplication: snapshot.platformApplication,
            noSandbox: snapshot.noSandbox,
            isTrollStore: snapshot.isTrollStore,
            isJailbroken: snapshot.isJailbroken,
            mode: accelMode
        )
        guard checkSetupAfterSelection else { return }
        checkSetupAfterSelection = false
        if accelMode == LinuxAcceleration.jit, !jitReady {
            showJITSetup = true
        }
    }

    private static var isArm64Build: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    private var jitStatusText: String {
        guard let facts = jitFacts else { return AppLocalized("Checking…") }
        switch RuntimeJITCapability.resolve(facts).route {
        case .selfMap: return AppLocalized("Available (no debugger needed)")
        case .debugger: return AppLocalized("Debugger Attached")
        case nil: return AppLocalized("Unavailable")
        }
    }

    private var accelFooter: String {
        switch accelMode {
        case LinuxAcceleration.jit:
            return AppLocalized("JIT translates Linux code at runtime. The selected mode takes effect at Linux startup.")
        case LinuxAcceleration.optimized:
            // [T-opt-decouple] This footer used to advertise the request-side
            // optimisation set (byte-stable prefix, 1h tools TTL, batched image
            // eviction). Those now have their own switch under Model
            // Optimization and no longer follow this mode — saying otherwise
            // is what made "pick JIT → optimisations silently off" look
            // intentional.
            return AppLocalized("Default Linux engine settings: gadget dispatcher, no executable memory used, live command progress with \r bars and a heartbeat. This switch covers the Linux engine only — the request-level optimisations (byte-stable prompt prefix, tools cache TTL, batched image eviction) have their own switch under Model Optimization.")
        default:
            return AppLocalized("Stock upstream engine behaviour: no JIT, no executable memory. This switch covers the Linux engine only; the request-level optimisations are configured separately under Model Optimization.")
        }
    }

    // MARK: - [T-user-ask] User interaction

    @ViewBuilder
    private var userAskSections: some View {
        Section {
            toolRow(AppLocalized("User Interaction"), tool: "user_ask", icon: "questionmark.bubble", isOn: $userAskEnabled)
            if userAskEnabled {
                // [T-tools-subrow-indent] Sub-settings of the tool: their labels
                // line up with the tool's title, past the icon column. The
                // indent is on the label, so the value / switch stays at the
                // trailing edge and the row separator follows the label in.
                Picker(selection: $userAskTimeout) {
                    ForEach(UserAskSettings.timeoutChoices, id: \.self) { m in
                        Text(m == 0 ? AppLocalized("Indefinitely") : AppLocalized("\(m) min")).tag(m)
                    }
                } label: {
                    Text(AppLocalized("Wait for an answer")).padding(.leading, Self.subRowIndent)
                }
                Toggle(isOn: $userAskNotify) {
                    Text(AppLocalized("Notify when in the background")).padding(.leading, Self.subRowIndent)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(AppLocalized("Lets the assistant ask you to choose between options, or to confirm a risky action before doing it, on a card in the chat. Only in chats you are in — never for sub agents, Shortcuts or scheduled tasks. When off, the assistant decides for itself and does not take risky actions without your go-ahead."))
                if userAskEnabled && userAskNotify && notificationsDenied {
                    Text(AppLocalized("Notifications are off for Minis in iOS Settings — questions will only show when you open the app."))
                        .foregroundColor(.orange)
                }
            }
        }
    }

    /// toolRow's icon column (22) plus its spacing (10): where its title starts.
    static let toolIconColumn: CGFloat = 22
    static let toolIconSpacing: CGFloat = 10
    static let subRowIndent: CGFloat = toolIconColumn + toolIconSpacing

    func toolRow(_ title: String, tool: String, icon: String, iconSize: CGFloat = 14,
                 accent: Color = Color.accentColor, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: Self.toolIconSpacing) {
                Image(systemName: CompatSymbol.resolve(icon))
                    .font(.system(size: iconSize))
                    .foregroundColor(isOn.wrappedValue ? accent : Color.secondary)
                    .frame(width: Self.toolIconColumn)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(tool).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
                }
            }
        }
    }
}

/// Configuration for the independent public-web search APIs. Keeping this
/// separate from provider credentials allows a DeepSeek chat model to search.
struct WebSearchSettingsView: View {
    @Environment(\.presentationMode) private var presentationMode
    var onSourceChange: (() -> Void)? = nil
    @AppStorage(WebSearchSettings.providerKey) private var providerRaw: String = WebSearchSettings.Provider.tavily.rawValue
    @AppStorage(WebSearchSettings.sourceKey) private var sourceRaw: String = "follow"
    @State private var apiKey: String = ""
    /// [T-websearch-settings-freeze] Snapshot the provider store once on
    /// appearance instead of reading it (and the Keychain) from `body` on every
    /// render. Rendered inside a lazy sheet (see ToolsSettingsView); the
    /// NavigationLink-in-Form route froze on iOS 16.
    @State private var groups: [ModelGroup] = []
    @State private var instances: [ProviderInstance] = []
    @State private var nativeAdapterAvailable = false
    @State private var sourceStatus: WebSearchSettings.SourceAvailability?

    private var provider: WebSearchSettings.Provider {
        WebSearchSettings.Provider(rawValue: providerRaw) ?? .tavily
    }

    private var statusText: String {
        if provider != .none && !apiKey.isEmpty { return AppLocalized("Web Search is ready.") }
        if nativeAdapterAvailable {
            return AppLocalized("No Search API key is set. Provider-native search adapters can still answer web_search.")
        }
        if provider == .none { return AppLocalized("Web Search is not configured.") }
        return AppLocalized("Enter an API key to enable web_search.")
    }

    /// Re-reads the provider store and Keychain-backed credential snapshots.
    /// Called on appearance and after a successful credential save — never
    /// from `body`, so a render does not hit the Keychain.
    private func refreshSnapshot() {
        let store = ProviderConfigStore.shared
        groups = store.config.modelGroups
        instances = store.config.instances
        refreshCredentialSnapshot()
        sourceStatus = WebSearchSettings.resolveSourceAvailability(currentEntryId: nil, store: store)
    }

    private func refreshCredentialSnapshot() {
        apiKey = WebSearchSettings.apiKey
        nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable
        sourceStatus = WebSearchSettings.resolveSourceAvailability(currentEntryId: nil)
    }

    var body: some View {
        // A plain inset-grouped List (as on the Environment Variables page)
        // keeps every row native on iOS 14 and avoids Form's style-config
        // initializer on the 14.0 deployment floor.
        List {
            Section(header: Text(AppLocalized("Search Source"))) {
                Text(AppLocalized("An explicitly selected model group tries available members in configured order until one succeeds; a failed attempt may incur another charge. Follow Current Model uses only the current model's adapter."))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(sourceStatus?.reason ?? AppLocalized("Open a chat to check current model availability."))
                    .font(.footnote)
                    .foregroundColor(sourceStatus?.isAvailable == true ? .green : .secondary)
            }
            Section(header: Text(AppLocalized("Search API")), footer: Text(AppLocalized("Choose Tavily, Brave Search, or Exa. The key is stored in the Keychain and is not included in prompts or logs. Search API requests follow Settings › Network (Default Route)."))) {
                Picker(AppLocalized("Provider"), selection: $providerRaw) {
                    ForEach(WebSearchSettings.Provider.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                if provider != .none {
                    SecureField(LocalizedStringKey(provider.keyPlaceholder), text: $apiKey)
                        .textContentType(.password)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Button(AppLocalized("Save API Key")) {
                        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        WebSearchSettings.saveAPIKey(trimmed)
                        refreshCredentialSnapshot()
                        onSourceChange?()
                    }
                }
            }
            Section(header: Text(AppLocalized("Provider Adapter Overrides")), footer: Text(AppLocalized("Automatic only matches official provider endpoints and compatible sign-ins. For a relay or custom base URL, choose the protocol adapter explicitly, or Off."))) {
                ForEach(instances) { instance in
                    Picker(instance.label, selection: Binding(
                        get: { WebSearchSettings.adapterOverride(providerId: instance.id) },
                        set: { newValue in
                            WebSearchSettings.setAdapterOverride(newValue, providerId: instance.id)
                            // The override changes which adapter is usable for
                            // this provider, so refresh the snapshot now rather
                            // than leaving the status row stale. This is still a
                            // user action, never a read from `body`.
                            refreshCredentialSnapshot()
                            onSourceChange?()
                        }
                    )) {
                        Text(AppLocalized("Automatic")).tag("automatic")
                        Text("Anthropic (web_search_20250305)").tag("anthropic")
                        Text("OpenAI Responses (web_search)").tag("openaiResponses")
                        Text("OpenAI Chat (web_search_options)").tag("openaiChat")
                        Text("OpenRouter (web plugin)").tag("openRouter")
                        Text("xAI (web_search)").tag("xAI")
                        Text("Gemini (googleSearch)").tag("gemini")
                        Text("Tavily").tag("tavily")
                        Text("Brave Search").tag("brave")
                        Text("Exa").tag("exa")
                        Text(AppLocalized("Off")).tag("off")
                    }
                }
            }
            Section {
                Text(statusText)
                    .foregroundColor(provider != .none && !apiKey.isEmpty ? .green : .secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(AppLocalized("Search API Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
            }
        }
        .onAppear {
            refreshSnapshot()
        }
    }
}

/// Routes a sheet only after ToolsSettingsView receives a row tap. Keeping the
/// concrete destination switch outside the Form protects iOS 16 List building
/// from constructing views and their stored state eagerly.
enum RuntimeEnvironmentDestination: String, Equatable, Identifiable {
    case terminal, status, marketplace, gitWorkspace, packages, files, systemChanges

    var id: String { rawValue }
}

struct RuntimeEnvironmentSheet: View {
    let destination: RuntimeEnvironmentDestination
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        CompatNavigationStack {
            destinationView
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalized("Done")) {
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var destinationView: some View {
        switch destination {
        case .terminal: DeviceShellConsoleView()
        case .status: DeviceStatusView()
        case .marketplace: MarketplaceView()
        case .gitWorkspace: GitWorkspaceView(embedsNavigation: false)
        case .packages: DevicePackagesView(embedsInNavigation: false)
        case .files: FileBrowserView.deviceRoot(showsCloseButton: false)
        case .systemChanges: SystemChangesView()
        }
    }
}

extension AIChatViewModel {
    /// Per-tool gate (Settings › Tools).
    nonisolated static func toolEnabled(_ sw: AgentToolSwitch) -> Bool { sw.isEnabled }

    /// The refusal a stale call gets if a request built before the switch
    /// flipped still names a gated tool.
    static let toolsDisabledMessage =
        "This tool is turned off in the app's settings. Tell the user they can enable it there; do not retry."
}

// MARK: - Acceleration modes

/// The three Linux engine modes. Model optimization is a separate preference.
enum LinuxAcceleration {
    static let modeKey = "agent.linux.acceleration.mode"
    static let source = "source"
    static let jit = "jit"
    static let optimized = "optimized"

    static var current: String {
        UserDefaults.standard.string(forKey: modeKey) ?? optimized
    }

    static var isJIT: Bool { current == jit }
    static var isOptimized: Bool { current == optimized }
}

/// Kept as the single read point for the prompt-prefix work, so call sites do
/// not each have to know about the acceleration mode.
///
/// [T-model-optimization-per-model] Two model families (DeepSeek and Claude)
/// get their OWN switch, stored under `agent.model.optimization.<modelID>`.
/// Resolution runs in three layers:
///
///   1. **session freeze** — `SessionInferenceConfig.optimizationMode`, written
///      once when the session is created (`freeze(for:modelID:)`) and read
///      first thereafter, so flipping the switch never changes the
///      optimisation set under a conversation that is already running;
///   2. **per-model override** — `agent.model.optimization.<modelID>`, values
///      `optimized` / `default` / `inherit` (absent = inherit);
///   3. **global default** — `agent.model.optimization.global`, values
///      `optimized` / `default` (default `optimized`).
///
/// [T-opt-decouple] Step 3 used to read `agent.linux.acceleration.mode`
/// (`source` / `jit` / `optimized`) — the key that drives the Linux engine.
/// Picking "JIT kernel" or "Source default" there therefore silently disabled
/// the request optimisations. The two concerns are now independent: nothing in
/// this type reads the acceleration key any more.
enum ModelOptimizationSettings {
    static let optimized = "optimized"
    static let compat = "default"
    /// Per-model only: "follow the global default". Absent key == inherit.
    static let inherit = "inherit"

    /// [T-opt-decouple] The optimisation switch, independent of
    /// `LinuxAcceleration.modeKey`.
    static let globalKey = "agent.model.optimization.global"

    /// Key used before `globalKey` existed. Read once and copied into
    /// `globalKey` on the first read after the upgrade, so a user who had
    /// turned optimisation off keeps that choice; `globalKey` is authoritative
    /// from then on and this key is never consulted again.
    static let legacyModeKey = "agent.model.optimization.mode"

    /// Per-model override prefix. Full key: `agent.model.optimization.<modelID>`.
    static let perModelPrefix = "agent.model.optimization."
    /// Model IDs the user removed from the per-model optimisation list. This
    /// is a UI list preference only; the model stays configured in its LLM
    /// Provider. Removing a row also drops its override, so it follows global.
    static let hiddenModelsKey = "agent.model.optimization.hiddenModelIDs"
    /// Which model the agent is currently bound to, so the request path (which
    /// has no model id in scope at some call sites) can resolve the per-model
    /// key without being rebuilt. Written by the model pickers on selection.
    static let activeModelKey = "agent.model.activeModelID"

    static func key(for modelID: String) -> String { perModelPrefix + modelID }

    /// Model IDs currently hidden from the per-model optimisation list.
    static func hiddenModelIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenModelsKey) ?? [])
    }

    /// Hide or restore a row without touching the configured model itself.
    /// Hiding clears any per-model override so the model follows the global
    /// default while it is absent from the list.
    static func setHidden(_ hidden: Bool, for modelID: String) {
        var ids = hiddenModelIDs()
        if hidden {
            ids.insert(modelID)
            setMode(inherit, for: modelID)
        } else {
            ids.remove(modelID)
        }
        UserDefaults.standard.set(ids.sorted(), forKey: hiddenModelsKey)
    }

    /// Only DeepSeek and Claude get the per-model switch — the two families the
    /// optimisations were tuned against.
    nonisolated static func supportsPerModel(_ modelID: String) -> Bool {
        let id = modelID.lowercased()
        return id.contains("deepseek") || id.contains("claude")
    }

    /// Canonical `optimized` / `default`, or nil for anything that carries no
    /// opinion (nil, empty, `inherit`, an unknown string).
    nonisolated static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case optimized: return optimized
        case compat, "compat", "app-default", "app_default", "appdefault": return compat
        default: return nil
        }
    }

    /// Global default. `globalKey` wins; the pre-freeze `…optimization.mode`
    /// key is migrated into it on first read (the upgrade path).
    nonisolated static var globalMode: String {
        let d = UserDefaults.standard
        if let stored = normalized(d.string(forKey: globalKey)) { return stored }
        if let legacy = normalized(d.string(forKey: legacyModeKey)) {
            // One-time migration: from here on the new key answers.
            d.set(legacy, forKey: globalKey)
            return legacy
        }
        return optimized
    }

    static func setGlobalMode(_ mode: String) {
        UserDefaults.standard.set(normalized(mode) ?? optimized, forKey: globalKey)
    }

    /// The per-model override actually stored for this model, or nil when the
    /// model inherits (key absent / `inherit` / unreadable).
    nonisolated static func storedOverride(for modelID: String) -> String? {
        normalized(UserDefaults.standard.string(forKey: key(for: modelID)))
    }

    /// Effective mode for one model: per-model override first, then global.
    nonisolated static func mode(for modelID: String?) -> String {
        guard let modelID, supportsPerModel(modelID),
              let stored = storedOverride(for: modelID) else { return globalMode }
        return stored
    }

    /// `inherit` clears the per-model key so the model tracks the global mode.
    static func setMode(_ mode: String, for modelID: String) {
        if mode == inherit {
            UserDefaults.standard.removeObject(forKey: key(for: modelID))
        } else {
            UserDefaults.standard.set(normalized(mode) ?? optimized, forKey: key(for: modelID))
        }
    }

    /// What the per-model picker shows: the RAW stored choice
    /// (`optimized` / `default` / `inherit`), not the resolved mode.
    nonisolated static func pickerMode(for modelID: String) -> String {
        storedOverride(for: modelID) ?? inherit
    }

    /// The model the chat is currently using. Set by the pickers on selection.
    static var activeModelID: String? {
        get { UserDefaults.standard.string(forKey: activeModelKey) }
        set {
            if let newValue { UserDefaults.standard.set(newValue, forKey: activeModelKey) }
            else { UserDefaults.standard.removeObject(forKey: activeModelKey) }
        }
    }

    nonisolated static var isOptimized: Bool {
        isOptimized(forModel: UserDefaults.standard.string(forKey: activeModelKey))
    }

    /// Per-model resolution for call sites that DO know the model id.
    /// (`forModel:`, not `for:`, so it cannot be confused with the session
    /// overload below — both take a `String?`.)
    nonisolated static func isOptimized(forModel modelID: String?) -> Bool {
        mode(for: modelID) == optimized
    }

    // MARK: - Session freeze  [T-opt-freeze]

    /// Snapshot the resolved mode into the session's inference config.
    ///
    /// Idempotent on purpose: an already-frozen session is left alone, so
    /// re-binding a model (or a group whose default member differs) cannot
    /// move the optimisation set under a turn that already ran with the old
    /// one. Called from the session-creation path only
    /// (`AIChatViewModel.createInitialBinding`).
    @MainActor
    static func freeze(for sessionId: String, modelID: String?) {
        let store = ProviderConfigStore.shared
        var cfg = store.inferenceConfig(for: sessionId) ?? SessionInferenceConfig()
        if normalized(cfg.optimizationMode) != nil { return }
        cfg.optimizationMode = mode(for: modelID)
        store.setInferenceConfig(cfg, for: sessionId)
    }

    /// The frozen value, or nil for a session that predates the freeze (or was
    /// created outside the chat path, e.g. a child session).
    @MainActor
    static func frozenMode(for sessionId: String?) -> String? {
        guard let sessionId,
              let raw = ProviderConfigStore.shared.inferenceConfig(for: sessionId)?.optimizationMode
        else { return nil }
        return normalized(raw)
    }

    /// Carry a source session's freeze into a freshly created one (fork,
    /// duplicate). No-op when the source has no frozen value — the copy then
    /// resolves live, exactly like any other legacy session.
    @MainActor
    static func copyFreeze(from sourceSessionId: String, to newSessionId: String) {
        guard let frozen = frozenMode(for: sourceSessionId) else { return }
        let store = ProviderConfigStore.shared
        var cfg = store.inferenceConfig(for: newSessionId) ?? SessionInferenceConfig()
        if normalized(cfg.optimizationMode) != nil { return }
        cfg.optimizationMode = frozen
        store.setInferenceConfig(cfg, for: newSessionId)
    }

    /// Session-level read, the one the request path uses: the frozen value
    /// wins; a session that was never frozen (created before this existed, or
    /// created outside the chat path) falls back to the live per-model → global
    /// resolution so its behaviour is exactly what it was.
    @MainActor
    static func isOptimized(for sessionId: String?) -> Bool {
        if let frozen = frozenMode(for: sessionId) { return frozen == optimized }
        return isOptimized
    }
}

// MARK: - JIT bootstrap (ported from Husk)

/// A sideloaded iOS app cannot grant itself executable memory on iOS 26/27:
/// TXM enforces W^X and `dynamic-codesigning` only applies to platform
/// binaries. The workable route is an attached debugger, so the app asks one
/// to attach and hands it the JIT script. Ported from Husk
/// (Leviidev/Husk, GPL-2.0-or-later): docs/02-jit-substrate.md and
/// src/app/Husk/JITBootstrap.swift. The script itself is bundled at
/// Resources/husk-jit.js, unchanged.
@MainActor
enum JITBootstrap {
    static var isStikDebugInstalled: Bool {
        guard let u = URL(string: "stikjit://") else { return false }
        return UIApplication.shared.canOpenURL(u)
    }

    static var debuggerAttached: Bool {
#if targetEnvironment(simulator)
        return false
#else
        return ISHKernel.jitDebuggerAttached()
#endif
    }

    /// [T-jit-husk-parity] Claim the JIT region as soon as a debugger is
    /// attached, not when the Linux kernel happens to boot. StikDebug relaunches
    /// the app after attaching and lets go a while later; the kernel boots
    /// lazily (first command or terminal), by which time the debugger was often
    /// gone and JIT silently fell back to gadgets. Called on every transition to
    /// `.active`; the allocator is idempotent and never traps unless StikDebug is
    /// installed (a brk to a debugger that does not answer freezes the app).
    static func claimIfPossible() {
#if !targetEnvironment(simulator)
        ISHKernel.setJITTrapServicerExpected(isStikDebugInstalled)
        guard LinuxAcceleration.isJIT, !ISHKernel.shared.isBooted,
              !ISHKernel.jitRegionClaimed() else { return }
        ISHKernel.installJITRegionIfEnabled()
#endif
    }

    /// husk-jit.js as base64url, which StikDebug's `script-data` expects.
    static func scriptBase64URL() -> String? {
        guard let url = Bundle.main.url(forResource: "husk-jit", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let data = text.data(using: .utf8) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Ask StikDebug to attach and run the script. iOS backgrounds us; after
    /// the attach StikDebug relaunches the app, and boot installs the region.
    @discardableResult
    static func requestStikDebugAttach() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        var url = "stikjit://enable-jit?bundle-id=\(bundleID)"
        if let script = scriptBase64URL() {
            url += "&script-data=\(script)"
        }
        guard let target = URL(string: url), UIApplication.shared.canOpenURL(target) else {
            return false
        }
        UIApplication.shared.open(target)
        return true
    }

    /// TrollStore installs can be granted JIT without a pairing file.
    @discardableResult
    static func requestTrollStoreAttach() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let url = URL(string: "apple-magnifier://enable-jit?bundle-id=\(bundleID)") else {
            return false
        }
        UIApplication.shared.open(url)
        return true
    }
}

// MARK: - JIT setup sheet

struct JITSetupSheet: View {
    @Binding var attached: Bool?
    @Environment(\.presentationMode) private var presentationMode
    @State private var message: String?

    /// Where an uninstalled StikDebug can be fetched. Opening this is the only
    /// thing the app can do when the URL scheme is not registered: a sideloaded
    /// app cannot install another app for the user.
    private static let stikDebugDownloadURL =
        URL(string: "https://github.com/StikDebug/StikDebug/releases/latest")!

    /// "26.2", "27.0", … — shown in the sheet so the guidance below is read
    /// against the device it applies to instead of in the abstract.
    private var osVersionText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }

    /// iOS 26 and later refuse W^X exemption to anything but a platform binary
    /// or a process with an attached debugger. Older systems can still be
    /// granted executable memory by TrollStore / a jailbreak alone.
    private var requiresDebugger: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
    }

    private func openStikDebugDownload() {
        UIApplication.shared.open(Self.stikDebugDownloadURL)
        message = AppLocalized("Opening the StikDebug download page. Install it, then come back and tap “Check Again”.")
    }

    var body: some View {
        CompatNavigationStack {
            List {
                Section {
                    HStack {
                        Text(AppLocalized("System Version"))
                        Spacer()
                        Text("iOS \(osVersionText)")
                            .foregroundColor(.secondary)

                    }
                    HStack {
                        Text(AppLocalized("Debugger"))
                        Spacer()
                        Text(attached == true ? AppLocalized("Attached") : AppLocalized("Not Attached"))
                            .foregroundColor(attached == true ? Color.green : Color.secondary)
                    }
                } header: {
                    Text(AppLocalized("Current Device"))
                } footer: {
                    if requiresDebugger {
                        Text(AppLocalized("iOS 26 and later only grant executable memory to an attached debugger (StikDebug) or to a platform binary installed by TrollStore or a jailbreak. On this device, choosing JIT therefore requires the StikDebug attach below."))
                    } else {
                        Text(AppLocalized("Below iOS 26, TrollStore or a jailbreak can grant executable memory on its own — no debugger is needed. StikDebug also works if you prefer it."))
                    }
                }

                Section {
                    Button {
                        openStikDebugDownload()
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Text("1")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .frame(width: 20, height: 20)
                                .compatBackground(JITBootstrap.isStikDebugInstalled
                                            ? Color.green.opacity(0.2) : Color.secondary.opacity(0.15),
                                            in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AppLocalized("Install StikDebug (a separate app)"))
                                Text(AppLocalized("Tap to open the download page"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if JITBootstrap.isStikDebugInstalled {
                                Image(systemName: CompatSymbol.resolve("checkmark")).foregroundColor(.green)
                            } else {
                                Image(systemName: CompatSymbol.resolve("arrow.up.right.square"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())
                    step(2, AppLocalized("Import this device's pairing file into StikDebug."))
                    step(3, AppLocalized("Connect LocalDevVPN if StikDebug asks for it."))
                    step(4, AppLocalized("Tap “Attach with StikDebug” below. The app will switch away and come back."))
                } header: {
                    Text(AppLocalized("Manual JIT setup"))
                } footer: {
                    Text(AppLocalized("iOS grants executable memory only to a debugger attached to this process. There is no switch that can bypass that; StikDebug (or a TrollStore install) is the step that does it."))
                }

                Section {
                    Button {
                        if JITBootstrap.requestStikDebugAttach() {
                            message = AppLocalized("Switching to StikDebug… when it returns, this app restarts and JIT is installed at boot.")
                        } else {
                            // Not installed (or the scheme is not registered by
                            // the installed build): send the user to the
                            // download page instead of leaving a dead end.
                            openStikDebugDownload()
                            message = AppLocalized("StikDebug is not installed. The download page just opened — install it, then come back and tap “Check Again”.")
                        }
                    } label: {
                        Label(LKey("Attach with StikDebug"), systemImage: CompatSymbol.resolve("ant"))
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())
                    Button {
                        if JITBootstrap.requestTrollStoreAttach() {
                            message = AppLocalized("Asking TrollStore to enable JIT…")
                        } else {
                            message = AppLocalized("TrollStore is not installed.")
                        }
                    } label: {
                        Label(LKey("Enable with TrollStore (alternative)"), systemImage: CompatSymbol.resolve("sparkles"))
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())
                    Button {
                        attached = JITBootstrap.debuggerAttached
                        // [T-jit-husk-parity] Take the region while it is there.
                        if attached == true { JITBootstrap.claimIfPossible() }
                        message = attached == true
                            ? AppLocalized("Debugger attached — JIT will install on the next boot.")
                            : AppLocalized("No debugger is attached yet.")
                    } label: {
                        Label(LKey("Check Again"), systemImage: CompatSymbol.resolve("arrow.clockwise"))
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())
                } footer: {
                    if let message { Text(message) }
                }
            }
            .compatInsetGroupedList()
            .navigationTitle(LKey("JIT"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
            }
            .onAppear { attached = JITBootstrap.debuggerAttached }
        }
    }

    private func step(_ n: Int, _ text: String, done: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(width: 20, height: 20)
                .compatBackground(done ? Color.green.opacity(0.2) : Color.secondary.opacity(0.15), in: Circle())
            Text(text)
            Spacer()
            if done { Image(systemName: CompatSymbol.resolve("checkmark")).foregroundColor(.green) }
        }
    }
}

// MARK: - Model optimisation (per model)

/// Compact "Optimization Logic / App Default / Inherit" control for one model.
///
/// Holds its own selection state: `UserDefaults` alone does not invalidate a
/// SwiftUI body, so a bare `Binding(get:set:)` would leave the label stale
/// after the first tap. The state is the RAW stored choice (including
/// `inherit`), not the resolved mode — otherwise re-opening the menu would
/// turn "inherit" into a hard-wired per-model value on the next tap.
struct ModelOptimizationModePicker: View {
    let modelID: String
    var compact: Bool = false

    @State private var mode: String = ModelOptimizationSettings.inherit

    private var inheritLabel: String {
        // Spell out what "inherit" currently resolves to, so the row is
        // readable without opening the menu.
        let resolved = ModelOptimizationSettings.globalMode == ModelOptimizationSettings.optimized
            ? AppLocalized("Optimization Logic")
            : AppLocalized("App Default")
        return AppLocalized("Inherit (\(resolved))")
    }

    private var label: String {
        switch mode {
        case ModelOptimizationSettings.optimized: return AppLocalized("Optimization Logic")
        case ModelOptimizationSettings.compat: return AppLocalized("App Default")
        default: return inheritLabel
        }
    }

    var body: some View {
        Picker(selection: $mode) {
            Text(inheritLabel).tag(ModelOptimizationSettings.inherit)
            Text(AppLocalized("Optimization Logic")).tag(ModelOptimizationSettings.optimized)
            Text(AppLocalized("App Default")).tag(ModelOptimizationSettings.compat)
        } label: {
            Text(label)
                .font(.system(size: compact ? 10 : 13, weight: .medium))
                .foregroundColor(.secondary)
        }
        .pickerStyle(.menu)
        .onAppear { mode = ModelOptimizationSettings.pickerMode(for: modelID) }
        .onChange(of: mode) { newValue in
            ModelOptimizationSettings.setMode(newValue, for: modelID)
            // Configuring a model is as good a signal as picking it that this
            // is the model the request path should resolve against.
            ModelOptimizationSettings.activeModelID = modelID
        }
    }
}

/// Every DeepSeek / Claude model that has a per-model switch, plus the global
/// default, in one list.
struct ModelOptimizationSettingsView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    /// Local copy so the menu label refreshes: `UserDefaults` writes do not
    /// invalidate a SwiftUI body on their own.
    @State private var globalMode: String = ModelOptimizationSettings.globalMode
    @State private var hiddenIDs: Set<String> = ModelOptimizationSettings.hiddenModelIDs()
    @State private var showAddSheet = false

    /// One row per model ID. The same model can be present under several
    /// provider instances, but its optimisation setting is keyed by model id
    /// only; showing every entry duplicated identical controls. Keep a stable
    /// representative entry for each id.
    private var models: [ModelEntry] {
        var unique: [String: ModelEntry] = [:]
        for entry in store.config.modelEntries
        where ModelOptimizationSettings.supportsPerModel(entry.model.id) && unique[entry.model.id] == nil {
            unique[entry.model.id] = entry
        }
        return unique.values.sorted {
            let order = $0.model.displayName.localizedCaseInsensitiveCompare($1.model.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.model.id < $1.model.id
        }
    }

    private var visibleModels: [ModelEntry] {
        models.filter { !hiddenIDs.contains($0.model.id) }
    }

    private var hiddenModels: [ModelEntry] {
        models.filter { hiddenIDs.contains($0.model.id) }
    }

    private func hideModel(_ modelID: String) {
        ModelOptimizationSettings.setHidden(true, for: modelID)
        hiddenIDs = ModelOptimizationSettings.hiddenModelIDs()
    }

    private func restoreModel(_ modelID: String) {
        ModelOptimizationSettings.setHidden(false, for: modelID)
        hiddenIDs = ModelOptimizationSettings.hiddenModelIDs()
    }

    var body: some View {
        List {
            // [T-opt-decouple] The global default used to be the Linux page's
            // three-mode picker. Now that the two are independent, the switch
            // that governs the request path lives here.
            Section {
                Picker(selection: $globalMode) {
                    Text(AppLocalized("Optimization Logic")).tag(ModelOptimizationSettings.optimized)
                    Text(AppLocalized("App Default")).tag(ModelOptimizationSettings.compat)
                } label: {
                    Text(AppLocalized("App Default Mode"))
                }
                .onChange(of: globalMode) { newValue in
                    ModelOptimizationSettings.setGlobalMode(newValue)
                }
            } header: {
                Text(AppLocalized("Global"))
            } footer: {
                Text(AppLocalized("Applies to every model unless a model below sets its own mode. Sessions keep the mode they were created with, so changing this does not affect conversations that are already running."))
            }

            Section {
                if visibleModels.isEmpty {
                    Text(AppLocalized(models.isEmpty
                                      ? "No DeepSeek or Claude model yet. Add one under LLM Providers first."
                                      : "No models shown. Add an existing model below."))
                        .foregroundColor(.secondary)
                }
                ForEach(visibleModels) { entry in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.model.displayName)
                            Text(entry.model.id)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        ModelOptimizationModePicker(modelID: entry.model.id)
                    }
                }
                // Native swipe-to-delete (left swipe) without the iOS 15-only
                // swipeActions modifier: this project still deploys to iOS 14.
                .onDelete { offsets in
                    for index in offsets {
                        hideModel(visibleModels[index].model.id)
                    }
                }
                Button {
                    showAddSheet = true
                } label: {
                    Label(AppLocalized("Add Existing Model"), systemImage: CompatSymbol.resolve("plus.circle"))
                }
            } footer: {
                Text(AppLocalized("Optimization Logic keeps the prompt prefix byte-stable and extends the tools cache TTL to 1 hour. App Default sends the request the way the app has always sent it — note that stable key ordering (.sortedKeys) still applies under App Default, because it is an unconditional correctness/determinism pass in the JSON encoder, not part of the optimisation set: an A/B comparison therefore measures the optimisation logic itself, not key ordering. A per-model choice wins over the global mode above."))
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Model Optimization"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { globalMode = ModelOptimizationSettings.globalMode }
        .sheet(isPresented: $showAddSheet) {
            CompatNavigationStack {
                List {
                    if hiddenModels.isEmpty {
                        Text(AppLocalized("All configured DeepSeek and Claude models are already shown."))
                            .foregroundColor(.secondary)
                    } else {
                        Section {
                            ForEach(hiddenModels) { entry in
                                Button {
                                    restoreModel(entry.model.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.model.displayName)
                                            Text(entry.model.id)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: CompatSymbol.resolve("plus.circle.fill"))
                                            .foregroundColor(.accentColor)
                                    }
                                }
                                .buttonStyle(SettingsRowButtonStyle())
                                .listRowInsets(EdgeInsets())
                            }
                        } footer: {
                            Text(AppLocalized("Restored models follow the global default until you choose a per-model mode."))
                        }
                    }
                }
                .compatInsetGroupedList()
                .navigationTitle(LKey("Add Existing Model"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .compatTopBarTrailing) {
                        Button(AppLocalized("Done")) { showAddSheet = false }
                    }
                }
            }
        }
    }
}


// MARK: - [T-builtin-shell] Device terminal

/// A plain command console for the device side: the device's own shell when
/// it has one, otherwise the built-in ios_system shell. One command at a time;
/// output is appended to a scrolling transcript.
struct DeviceShellConsoleView: View {
    @State private var command = ""
    @State private var transcript = ""
    @State private var running = false
    @State private var cwdNote = ""

    private var usesBuiltin: Bool {
        !(DeviceEnvironmentInfo.current.supportsDeviceShell && DeviceShellExecutor.hasShell)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                ScrollViewReader { proxy in
                    Text(transcript.isEmpty ? header : transcript)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .id("bottom")
                        .onChange(of: transcript) { _ in proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .background(Color(UIColor.secondarySystemBackground))
            Divider()
            HStack(spacing: 8) {
                Text("$").font(.system(.body, design: .monospaced)).foregroundColor(.secondary)
                TextField(AppLocalized("Command"), text: $command, onCommit: run)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .compat14TextInputAutocapitalization(.never)
                    .disabled(running)
                if running {
                    ProgressView()
                } else {
                    Button(action: run) {
                        Image(systemName: CompatSymbol.resolve("return"))
                    }
                    .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .navigationTitle(LKey("Device Terminal"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Clear")) { transcript = "" }
            }
        }
    }

    private var header: String {
        if usesBuiltin, !BuiltinDeviceShell.isAvailable {
            return AppLocalized("The built-in shell could not be loaded: \(BuiltinDeviceShell.loadError ?? "unknown reason")")
        }
        let sandboxNote = DeviceEnvironmentInfo.current.isSandboxed
            ? "\n\n" + AppLocalized("This copy of Minis is still sandboxed, so most system folders are invisible to it. Install Minis-TrollStore.tipa with TrollStore.")
            : ""
        return (usesBuiltin
            ? AppLocalized("Built-in shell (ios_system): this device has no /bin/sh. Supports ls, cp, mv, rm, cat, grep, sed, awk, find, tar, chmod and more, with pipes and redirections.")
            : AppLocalized("Device shell: \(DeviceShellExecutor.shellPath)")) + sandboxNote
    }

    private func run() {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !running else { return }
        command = ""
        running = true
        transcript += (transcript.isEmpty ? "" : "\n") + "$ " + line + "\n"
        let builtin = usesBuiltin
        DispatchQueue.global(qos: .userInitiated).async {
            let output: String
            let code: Int
            if builtin {
                let result = BuiltinDeviceShell.run(line, timeout: 120)
                output = result.output
                code = result.exitCode
            } else {
                let result = DeviceShellExecutor.run(line, timeout: 120, handle: DeviceShellProcessHandle(),
                                                     onLine: { _ in }, onPartial: { _ in })
                output = result.output
                code = result.exitCode
            }
            DispatchQueue.main.async {
                let clean = AIChatViewModel.sanitizeTerminalOutput(output)
                transcript += clean
                if code != 0 { transcript += (clean.hasSuffix("\n") || clean.isEmpty ? "" : "\n") + "[exit \(code)]\n" }
                running = false
            }
        }
    }
}

// MARK: - [T-system-write-backup] System changes

/// Every device file the agent changed through the file tools, newest first,
/// each with a one-tap restore of the version that was there before.
struct SystemChangesView: View {
    @State private var entries: [SystemWriteBackupEntry] = []
    @State private var pendingRestore: SystemWriteBackupEntry?
    @State private var message: String?

    var body: some View {
        List {
            if entries.isEmpty {
                Text(AppLocalized("No system files have been changed by the agent yet."))
                    .foregroundColor(.secondary)
            } else {
                Section(footer: Text(AppLocalized("Tap a change to put the file back the way it was before it. Copies are kept in /var/minis/backups/system (the latest 500 changes). Changes made by shell commands are not recorded here."))) {
                    ForEach(entries) { entry in
                        Button { pendingRestore = entry } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.path)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                Text(Self.subtitle(for: entry))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                }
            }
            if let message {
                Section { Text(message).font(.footnote) }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("System Changes"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .compatAlert(AppLocalized("Restore this file?"),
                     isPresented: Binding(get: { pendingRestore != nil },
                                          set: { if !$0 { pendingRestore = nil } }),
                     message: pendingRestore.map { Self.restoreMessage(for: $0) } ?? "") {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) { pendingRestore = nil }
            CompatAlertAction(AppLocalized("Restore"), role: .destructive) {
                guard let entry = pendingRestore else { return }
                pendingRestore = nil
                DispatchQueue.global(qos: .userInitiated).async {
                    let error = SystemWriteBackup.restore(entry)
                    DispatchQueue.main.async {
                        message = error.map { AppLocalized("Restore failed: \($0)") }
                            ?? AppLocalized("Restored \(entry.path)")
                        reload()
                    }
                }
            }
        }
    }

    private func reload() {
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = SystemWriteBackup.entries()
            DispatchQueue.main.async { entries = loaded }
        }
    }

    private static func subtitle(for entry: SystemWriteBackupEntry) -> String {
        let date = DateFormatter.localizedString(from: entry.date, dateStyle: .short, timeStyle: .medium)
        let kind = entry.backupPath == nil
            ? AppLocalized("new file")
            : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
        return "\(date) · \(entry.tool) · \(kind)"
    }

    private static func restoreMessage(for entry: SystemWriteBackupEntry) -> String {
        entry.backupPath == nil
            ? AppLocalized("\(entry.path) did not exist before this change. Restoring removes it.")
            : AppLocalized("\(entry.path) will be replaced by the copy saved before this change.")
    }
}
