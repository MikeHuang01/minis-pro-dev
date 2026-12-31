import SwiftUI

@MainActor
extension AIChatView {
    var r20ShowsBlankCards: Bool {
        vm.sessionId == nil && vm.messages.isEmpty && !vm.isLoadingSession
            && !vm.isProcessing && !vm.isHelper && remoteDeviceId == nil
    }

    var r20UsesPrivateUI: Bool { vm.r20BurnEnabled || vm.r20SessionHandle.isEphemeral }

    var r22KeepMessage: Text { Text(r22KeepExplanation) }
    @ViewBuilder var r22KeepActions: some View {
        Button(AppLocalized("Cancel"), role: .cancel) { r22KeepOwner = nil }
        Button(R20UIStrings.text("保留为普通会话", "Keep as regular chat")) {
            guard let owner = r22KeepOwner, owner == vm.r20SessionHandle else { return }
            r22KeepOwner = nil
            Task { await vm.r22KeepChat(owner) }
        }
    }

    func r20InitializeDraftUI() {
        guard sessionId == nil, r20ShowsBlankCards, !r20InitializedDraft else { return }
        r20InitializedDraft = true
        vm.r20ApplyBurnDraftDefaults(BurnPreferences.load().defaultsForNewSession())
    }

    func r20PreflightComposerSend() -> Bool {
        r20InitializeDraftUI()
        return vm.r20PrepareForSend()
    }

    var r20BlankCards: some View {
        R20BlankSessionCards(vm: vm,
                             setBurn: r20ChangeBurnMode, setDuration: r20ChangeBurnDuration,
                             onSkills: { showSessionSkills = true }, onMCPs: { showSessionMCPs = true },
                             onMemory: { showSessionMemory = true })
            .padding(.horizontal, 24)
    }

    var r20BurnOptions: some View {
        R20BurnOptionsView(vm: vm, owner: vm.r20SessionHandle,
                           setBurn: r20ChangeBurnMode, setDuration: r20ChangeBurnDuration,
                           onNewChat: r20OpenNewChat)
    }

    func r20ChangeBurnMode(_ enabled: Bool) {
        guard vm.r20BurnEnabled != enabled else { return }
        guard vm.r20SetBurnEnabled(enabled) else {
            vm.r20PolicyNotice = R20UIStrings.text("已发送对话不能切换隐私范围；请新建相应模式的空白对话。", "A sent chat cannot change privacy domains; start a new blank chat in the requested mode.")
            return
        }
    }

    func r20ChangeBurnDuration(_ seconds: TimeInterval) {
        guard let valid = BurnPreferences.validatedDuration(seconds), vm.r20SetBurnDuration(valid) else {
            vm.r20PolicyNotice = R20UIStrings.text("无法更改当前会话的时长。", "Could not change the duration of this chat.")
            return
        }
        var preferences = BurnPreferences.load()
        preferences.lastDurationSeconds = valid
        preferences.save()
    }

    func r20OpenNewChat(burnEnabled: Bool) {
        showR20BurnOptions = false
        NotificationCenter.default.post(name: .newChatRequested, object: nil,
                                        userInfo: ["r20BurnEnabled": burnEnabled])
    }
}

private struct R20BlankSessionCards: View {
    @ObservedObject var vm: AIChatViewModel
    @ObservedObject private var skillStore = SkillStore.shared
    @ObservedObject private var mcpStore = MCPStore.shared
    let setBurn: (Bool) -> Void
    let setDuration: (TimeInterval) -> Void
    let onSkills: () -> Void
    let onMCPs: () -> Void
    let onMemory: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color {
        scheme == .dark ? Color(red: 1, green: 0.60, blue: 0.35) : Color(red: 0.72, green: 0.23, blue: 0.07)
    }

    private func icon(_ name: String, color: Color = .secondary) -> some View {
        Image(systemName: CompatSymbol.resolve(name)).foregroundColor(color)
            .frame(width: 20).accessibilityHidden(true)
    }

    var body: some View {
        let burn = vm.r20BurnEnabled
        let policy = vm.r20MemoryPolicy
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: Binding(get: { vm.r20BurnEnabled }, set: setBurn)) {
                    HStack(spacing: 12) {
                        icon("flame.fill", color: burn ? accent : .secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(R20UIStrings.burnTitle).foregroundColor(.primary)
                            if burn {
                                Text(R20UIStrings.text("停止对话 \(R20UIStrings.duration(vm.r20BurnDurationSeconds)) 后焚毁", "Burn after \(R20UIStrings.duration(vm.r20BurnDurationSeconds)) of inactivity"))
                                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }.tint(Color(red: 1, green: 0.42, blue: 0.08))
                    .frame(minHeight: 46)
                if burn {
                    Divider().padding(.leading, 32).padding(.trailing, -12)
                    HStack(spacing: 12) {
                        icon("timer", color: accent)
                        BurnDurationPicker(value: vm.r20BurnDurationSeconds,
                                           title: R20UIStrings.text("时长", "Duration"),
                                           valueColor: accent, onSelect: setDuration)
                    }
                }
            }
            .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 1)
            .background(burn ? Color(red: 1, green: 0.42, blue: 0.1).opacity(scheme == .dark ? 0.18 : 0.095) : Color(uiColor: .secondarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(burn ? accent.opacity(0.35) : .clear, lineWidth: 0.8).allowsHitTesting(false))

            VStack(spacing: 0) {
                toolRow(R20UIStrings.text("技能", "Skills"), image: "puzzlepiece.extension", count: skillCount, action: onSkills)
                Divider().padding(.leading, 32).padding(.trailing, -12)
                toolRow("MCP", image: "wrench.and.screwdriver", count: mcpCount, action: onMCPs)
                Divider().padding(.leading, 32).padding(.trailing, -12)
                HStack(spacing: 8) {
                    Button(action: onMemory) {
                        HStack(spacing: 12) {
                            icon("brain.head.profile")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(R20UIStrings.text("记忆", "Memory"))
                                if let disclosure = policy.r20DisplayDisclosure {
                                    Text(disclosure).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    R21SessionMemoryToggle(vm: vm, compact: true)
                }
                .frame(minHeight: 46)
            }
            .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 1)
            .background(Color(uiColor: .secondarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(R20UIStrings.text("只影响这个会话，之后可在“…”菜单更改。", "Only affects this chat. Change it later from the “…” menu."))
                .font(.caption).foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
        }
        .font(.callout)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: burn)
        .frame(maxWidth: 380)
    }

    private var skillCount: Int {
        skillStore.skills.filter { skill in
            vm.sessionId.map { skillStore.isEnabledForSession(skill.id, sessionId: $0) } ?? skill.isEnabled
        }.count
    }

    private var mcpCount: Int {
        mcpStore.servers.filter { server in
            vm.sessionId.map { mcpStore.isEnabledForSession(server.id, sessionId: $0) } ?? server.enabled
        }.count
    }

    private func toolRow(_ title: String, image: String, count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon(image)
                Text(title)
                Spacer(minLength: 4)
                Text(R20UIStrings.text("\(count) 个开启", "\(count) enabled"))
                    .font(.subheadline).foregroundColor(.secondary)
                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor private var r22KeepExplanation: String {
    R20UIStrings.text("保留当前聊天记录并停止自动焚毁。记录将进入普通会话，可被搜索，并可能随你的设置同步和备份。记忆默认关闭。", "Keep this history and stop automatic deletion. The chat will be searchable and may sync or be backed up according to your settings. Memory starts off.")
}

private struct R20BurnOptionsView: View {
    @ObservedObject var vm: AIChatViewModel
    let owner: SessionHandle
    let setBurn: (Bool) -> Void
    let setDuration: (TimeInterval) -> Void
    let onNewChat: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmBurn = false
    @State private var confirmKeep = false
    @State private var selectingDate = false
    @State private var selectedDate = Date()
    @State private var isDeleting = false
    @State private var requestedNewMode: Bool?

    var body: some View {
        CompatNavigationStack {
            Form {
                if owner.isEphemeral && vm.sessionId == owner.id && vm.r20BurnEnabled {
                    activeDetails
                } else if vm.r20SessionHandle == owner || vm.sessionId == nil && owner.id.hasPrefix("draft:") {
                    Section {
                        Toggle(R20UIStrings.burnTitle, isOn: Binding(get: { vm.r20BurnEnabled }, set: { value in
                            setBurn(value)
                            if vm.r20BurnEnabled != value { requestedNewMode = value }
                        }))
                            .tint(.orange)
                        if vm.r20BurnEnabled {
                            BurnDurationPicker(value: vm.r20BurnDurationSeconds,
                                               title: R20UIStrings.text("当前时长", "Current duration"), onSelect: setDuration)
                                .disabled(vm.isProcessing || isDeleting)
                            if let deadline = vm.r20BurnDeadline, vm.sessionId != nil {
                                TimelineView(.periodic(from: .now, by: 30)) { context in
                                    let seconds = BurnDeadlinePolicy.remainingSeconds(expiresAt: deadline, at: context.date)
                                    LabeledContent(R20UIStrings.text("剩余时间", "Time remaining"), value: R20UIStrings.duration(seconds))
                                }
                            }
                        }
                    } footer: {
                        if vm.r20BurnEnabled { Text(R20UIStrings.burnDescription(vm.r20BurnDurationSeconds)) }
                    }
                }
                if let notice = vm.r20PolicyNotice { Text(notice).foregroundColor(.secondary) }
            }
            .navigationTitle(R20UIStrings.burnTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { dismiss() }
                }
            }
        }
        .overlay { if vm.r21PurgeInProgress && !isDeleting { Color(uiColor: .systemBackground).ignoresSafeArea() } }
        .interactiveDismissDisabled(isDeleting || vm.r21PurgeInProgress || vm.r22KeepingChat)
        .onReceive(NotificationCenter.default.publisher(for: .r20EphemeralSessionDidPurge)) { event in
            if !isDeleting, (event.object as? String) == owner.id { dismiss() }
        }
        .alert(R20UIStrings.text("关闭阅后即焚？", "Turn off Burn After Reading?"), isPresented: $confirmKeep) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(R20UIStrings.text("保留为普通会话", "Keep as regular chat")) {
                guard vm.r20SessionHandle == owner else { return }
                dismiss()
                Task { await vm.r22KeepChat(owner) }
            }
        } message: { Text(r22KeepExplanation) }
        .alert(R20UIStrings.text("立即焚毁此对话？", "Burn this chat now?"), isPresented: $confirmBurn) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(R20UIStrings.text("立即焚毁", "Burn Now"), role: .destructive) {
                guard vm.r20SessionHandle == owner, vm.r20BurnEnabled, !isDeleting else { return }
                isDeleting = true
                dismiss()
                Task {
                    let deleted = await vm.r20BurnNow()
                    isDeleting = false
                    if !deleted { vm.r20PolicyNotice = R20UIStrings.text("未能焚毁。请重试。", "Could not burn this chat. Try again.") }
                }
            }
        } message: {
            Text(R20UIStrings.text("此操作将删除本机临时对话，无法撤销。", "This permanently deletes the temporary chat from this device."))
        }
        .alert(R20UIStrings.burnTitle, isPresented: Binding(get: { requestedNewMode != nil }, set: { if !$0 { requestedNewMode = nil } })) {
            Button(AppLocalized("Cancel"), role: .cancel) { requestedNewMode = nil }
            Button(R20UIStrings.text("新建对话", "New Chat")) {
                if let requestedNewMode { onNewChat(requestedNewMode) }
                requestedNewMode = nil
            }
        } message: {
            Text(R20UIStrings.text("已发送的对话不能更改隐私范围。请新建一个相应模式的空白对话；原对话不会迁移或删除。", "A sent chat cannot change privacy domains. Start a new blank chat in the requested mode; the original remains unchanged."))
        }
    }

    private var idle: Bool {
        vm.r20SessionHandle == owner && vm.r20BurnRecord?.state == .idle && !vm.isProcessing && !vm.r22KeepingChat
    }

    private func extend(to date: Date) {
        guard idle, let anchor = vm.r20BurnRecord?.idleSince, date > Date() else { return }
        let duration = ceil(date.timeIntervalSince(anchor) / 60) * 60
        if !vm.r20SetBurnDuration(duration) {
            vm.r20PolicyNotice = R20UIStrings.text("请选择一年以内的有效时间。", "Choose a time within one year.")
        }
    }

    @ViewBuilder private var activeDetails: some View {
        Section {
            if idle, let deadline = vm.r20BurnDeadline, let start = vm.r20BurnRecord?.idleSince {
                LabeledContent(R20UIStrings.text("焚毁时间", "Burn at"), value: deadline.formatted(date: .abbreviated, time: .shortened))
                LabeledContent(R20UIStrings.text("开始计时", "Timer started"), value: start.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text(R20UIStrings.text("停下后重新计时", "Timer restarts when the turn ends")).foregroundColor(.secondary)
            }
            BurnDurationPicker(value: vm.r20BurnDurationSeconds, title: R20UIStrings.text("时长", "Duration"), onSelect: setDuration).disabled(!idle)
        } footer: { Text(R20UIStrings.burnDescription(vm.r20BurnDurationSeconds)) }
        if let deadline = vm.r20BurnDeadline, idle {
            Section {
                ForEach([1, 7, 30], id: \.self) { days in
                    Button(R20UIStrings.text("延后 \(days) 天", "Extend by \(days) day(s)")) {
                        if let later = Calendar.current.date(byAdding: .day, value: days, to: deadline) { extend(to: later) }
                    }
                }
                Button(R20UIStrings.text("选择日期…", "Choose date…")) { selectedDate = deadline; selectingDate.toggle() }
                if selectingDate {
                    DatePicker(R20UIStrings.text("焚毁时间", "Burn at"), selection: $selectedDate, in: deadline...)
                    Button(AppLocalized("Save")) { extend(to: selectedDate); selectingDate = false }
                }
            } header: { Text(R20UIStrings.text("延后", "Extend")) }
        }
        Section {
            Label(R20UIStrings.text("本机的临时消息和文件", "Local temporary messages and files"), systemImage: "doc.text")
            Label(R20UIStrings.text("不会撤回已发给模型的内容、外部副本或已执行的操作。", "Messages sent to a model, external copies and completed actions cannot be recalled."), systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundColor(.secondary)
        } header: { Text(R20UIStrings.text("焚毁范围", "What gets deleted")) }
        Section {
            Button(R20UIStrings.text("关闭阅后即焚", "Turn off Burn After Reading")) { confirmKeep = true }.disabled(!idle)
            Button(R20UIStrings.text("立即焚毁…", "Burn Now…"), role: .destructive) { confirmBurn = true }
                .disabled(isDeleting || vm.r22KeepingChat)
        }
    }
}

struct R21SessionMemoryToggle: View {
    @ObservedObject var vm: AIChatViewModel
    let compact: Bool
    @State private var pendingOwner: SessionHandle?
    @AppStorage("memory.global.enabled") private var masterEnabled = true

    var body: some View {
        let owner = vm.r20SessionHandle
        let policy = vm.r20MemoryPolicy
        let toggle = Toggle(AppLocalized("memory_session_enabled"), isOn: Binding(
            get: { masterEnabled && vm.r20MemoryPolicy.recallEnabled },
            set: { value in
                guard owner == vm.r20SessionHandle, masterEnabled else { return }
                if vm.r20WillUsePrivateStorage {
                    if value { pendingOwner = owner }
                    else { vm.r21SetPrivateRecall(false, owner: owner) }
                } else { vm.setSessionMemoryEnabled(value) }
            }))
        Group {
            if compact { toggle.labelsHidden() } else { toggle }
        }
        .disabled(!masterEnabled || !policy.r20CanChangePreference || (policy.isEphemeral && vm.isProcessing))
        .alert(R20UIStrings.text("仅为本次对话读取记忆？", "Read memories for this chat only?"),
               isPresented: Binding(get: { pendingOwner != nil }, set: { if !$0 { pendingOwner = nil } }),
               presenting: pendingOwner) { captured in
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(R20UIStrings.text("允许只读", "Allow read-only access")) {
                vm.r21SetPrivateRecall(true, owner: captured)
            }
        } message: { _ in
            Text(R20UIStrings.text("已有记忆可能随请求发给模型。本次对话不会写入长期记忆，也不改变其他对话的设置。", "Existing memories may be sent to the model. This chat will not write long-term memories or change other chats."))
        }
    }
}

extension MemoryPolicySnapshot {
    var r20CanChangePreference: Bool {
        guard globalMemoryEnabled else { return false }
        switch mode {
        case .disabled(.policyNotLoaded), .disabled(.expired), .disabled(.helperSession), .disabled(.globalDisabled): return false
        default: return true
        }
    }

    var r20DisplayDisclosure: String? {
        if let readOnlyDisclosure { return R20UIStrings.text(readOnlyDisclosure, "Reads existing memory only. No new memories are saved.") }
        switch mode {
        case .disabled(.globalDisabled): return AppLocalized("memory_global_off")
        case .disabled(.policyNotLoaded): return AppLocalized("Loading…")
        case .disabled(.helperSession): return AppLocalized("memory_session_helper_unavailable")
        case .disabled(.expired): return R20UIStrings.text("此对话已过期", "This chat has expired")
        default:
            return isBurnEnabled && suppressMemoryForBurn ? R20UIStrings.text("已随阅后即焚关闭", "Turned off by Burn After Reading") : nil
        }
    }
}
