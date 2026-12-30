import SwiftUI

@MainActor
extension AIChatView {
    var r20ShowsBlankCards: Bool {
        vm.sessionId == nil && vm.messages.isEmpty && !vm.isLoadingSession
            && !vm.isProcessing && !vm.isHelper && remoteDeviceId == nil
    }

    var r20UsesPrivateUI: Bool { vm.r20BurnEnabled || vm.r20SessionHandle.isEphemeral }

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

    var body: some View {
        let burn = vm.r20BurnEnabled
        let policy = vm.r20MemoryPolicy
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: Binding(get: { vm.r20BurnEnabled }, set: setBurn)) {
                    Label {
                        Text(R20UIStrings.burnTitle)
                            .foregroundColor(burn ? R20BurnCardPalette.warmTitle : R20BurnCardPalette.neutralTitle)
                    } icon: {
                        Image(systemName: burn ? "flame.fill" : "flame")
                            .foregroundColor(burn ? R20BurnCardPalette.warmFlame : R20BurnCardPalette.neutralSecondary)
                    }
                }.tint(R20BurnCardPalette.warmToggle)
                    .frame(minHeight: 44)
                if burn {
                    Text(R20UIStrings.text("停止对话 \(R20UIStrings.duration(vm.r20BurnDurationSeconds)) 后焚毁", "Burn after \(R20UIStrings.duration(vm.r20BurnDurationSeconds)) of inactivity"))
                        .font(.footnote).foregroundColor(R20BurnCardPalette.warmSubtitle)
                        .padding(.leading, 28).padding(.bottom, 10)
                }
                if burn {
                    Divider().overlay(R20BurnCardPalette.warmDivider)
                    HStack(spacing: 8) {
                        Label {
                            Text(R20UIStrings.text("时长", "Duration"))
                                .foregroundColor(R20BurnCardPalette.warmTitle)
                        } icon: {
                            Image(systemName: "clock")
                                .foregroundColor(R20BurnCardPalette.warmAccent)
                        }
                        Spacer()
                        Menu {
                            ForEach(BurnPreferences.presetDurations, id: \.self) { duration in
                                Button { setDuration(duration) } label: {
                                    if vm.r20BurnDurationSeconds == duration {
                                        Label(R20UIStrings.duration(duration), systemImage: "checkmark")
                                    } else { Text(R20UIStrings.duration(duration)) }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(R20UIStrings.duration(vm.r20BurnDurationSeconds)).foregroundColor(R20BurnCardPalette.warmAccent)
                                Image(systemName: "chevron.right").font(.caption2).foregroundColor(R20BurnCardPalette.warmAccent)
                            }.contentShape(Rectangle())
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(
                LinearGradient(
                    colors: burn
                        ? [R20BurnCardPalette.warmSurfaceTop, R20BurnCardPalette.warmSurfaceBottom]
                        : [R20BurnCardPalette.neutralSurface, R20BurnCardPalette.neutralSurface],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(
                        LinearGradient(
                            colors: burn
                                ? [R20BurnCardPalette.warmBorderTop, R20BurnCardPalette.warmBorderBottom]
                                : [Color.clear, Color.clear],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )

            VStack(spacing: 0) {
                toolRow(R20UIStrings.text("技能", "Skills"), image: "puzzlepiece.extension", count: skillCount, action: onSkills)
                Divider().overlay(R20BurnCardPalette.neutralDivider)
                toolRow("MCP", image: "wrench.and.screwdriver", count: mcpCount, action: onMCPs)
                Divider().overlay(R20BurnCardPalette.neutralDivider)
                HStack(spacing: 8) {
                    Button(action: onMemory) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(R20UIStrings.text("记忆", "Memory"), systemImage: "brain.head.profile")
                                .foregroundColor(R20BurnCardPalette.neutralTitle)
                            if let disclosure = policy.r20DisplayDisclosure {
                                Text(disclosure).font(.footnote).foregroundColor(R20BurnCardPalette.neutralSecondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 4)
                    Toggle(AppLocalized("Memory"), isOn: Binding(
                        get: { vm.r20MemoryPolicy.recallEnabled },
                        set: { vm.setSessionMemoryEnabled($0) }
                    ))
                    .labelsHidden()
                    .disabled(!vm.r20MemoryPolicy.r20CanChangePreference)
                }
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(R20BurnCardPalette.neutralSurface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(R20UIStrings.text("只影响这个会话，之后可在“…”菜单更改。", "Only affects this chat. Change it later from the “…” menu."))
                .font(.footnote).foregroundColor(R20BurnCardPalette.neutralSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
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
            HStack(spacing: 8) {
                Label(title, systemImage: CompatSymbol.resolve(image))
                    .foregroundColor(R20BurnCardPalette.neutralTitle)
                Spacer(minLength: 4)
                Text(R20UIStrings.text("\(count) 个开启", "\(count) enabled"))
                    .font(.subheadline).foregroundColor(R20BurnCardPalette.neutralSecondary)
                Image(systemName: "chevron.right").font(.caption2).foregroundColor(R20BurnCardPalette.neutralSecondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct R20BurnOptionsView: View {
    @ObservedObject var vm: AIChatViewModel
    let owner: SessionHandle
    let setBurn: (Bool) -> Void
    let setDuration: (TimeInterval) -> Void
    let onNewChat: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmBurn = false
    @State private var isDeleting = false
    @State private var requestedNewMode: Bool?

    var body: some View {
        CompatNavigationStack {
            Form {
                if vm.r20SessionHandle == owner || vm.sessionId == nil && owner.id.hasPrefix("draft:") {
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
                    if vm.r20BurnEnabled && vm.sessionId != nil {
                        Section {
                            Button(R20UIStrings.text("立即焚毁", "Burn Now"), role: .destructive) { confirmBurn = true }
                                .disabled(isDeleting)
                        }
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
        .alert(R20UIStrings.text("立即焚毁此对话？", "Burn this chat now?"), isPresented: $confirmBurn) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(R20UIStrings.text("立即焚毁", "Burn Now"), role: .destructive) {
                guard vm.r20SessionHandle == owner, vm.r20BurnEnabled, !isDeleting else { return }
                isDeleting = true
                Task {
                    let deleted = await vm.r20BurnNow()
                    isDeleting = false
                    if deleted { dismiss() }
                    else { vm.r20PolicyNotice = R20UIStrings.text("未能焚毁。请重试。", "Could not burn this chat. Try again.") }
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
}

extension MemoryPolicySnapshot {
    var r20CanChangePreference: Bool {
        guard globalMemoryEnabled, !(isBurnEnabled && suppressMemoryForBurn) else { return false }
        switch mode {
        case .disabled(.policyNotLoaded), .disabled(.expired), .disabled(.helperSession), .disabled(.globalDisabled), .disabled(.burnSuppression): return false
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
