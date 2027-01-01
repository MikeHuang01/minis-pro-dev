import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

func R29soul41Text(_ zh: String, _ en: String) -> String {
    let fallback = ConfigReadableRenderer.currentLanguage.hasPrefix("zh") ? zh : en
    return AppBundle.current.localizedString(forKey: en, value: fallback, table: nil)
}

/// Settings page for SOUL.md — Minis's persistent personality file.
/// Lives between Skills and Memory in the Agent Runtime section.
@MainActor
struct SoulSettingsView: View {
    @State private var name: String = SoulMetadata.default.name
    /// Raw emoji value loaded from SOUL.md. Not user-editable; preserved
    /// verbatim on save so we don't rewrite a value the user (or another
    /// device) may have set in the file. UI always shows `displayEmoji`.
    @State private var rawEmoji: String = SoulMetadata.default.emoji
    /// [T-soul-custom-icon] The user's identity icon: an emoji, a
    /// `data:image/png;base64,…` URI, or empty for the default sparkle.
    @State private var icon: String = SoulMetadata.default.icon
    @State private var showIconOptions = false
    @State private var showEmojiPrompt = false
    @State private var emojiDraft = ""
    @State private var showPhotoPicker = false
    @State private var photoItem: CompatPhotoItem? = nil
    @State private var iconError: String? = nil
    @State private var style: String = SoulMetadata.default.style
    @State private var lang: String = SoulMetadata.default.lang
    @State private var bodyText: String = ""
    @State private var saveError: String? = nil
    @State private var didJustSave: Bool = false
    @State private var showRestoreConfirm: Bool = false
    @State private var showForceSyncDone: Bool = false
    @Environment(\.presentationMode) private var presentationMode
    @State private var loadedFile = SoulFile(metadata: .default, body: "")
    @State private var didLoad = false
    private let onDismiss: (() -> Void)?
    @State private var soulEditor: R29soul41SoulEditor.Request?
    @State private var library = SoulPersonalityLibrary()
    @State private var selected: String?
    @State private var pendingSelection: String?
    @State private var confirmDiscard = false
    @State private var showCreate = false
    @State private var newName = ""
    @State private var showImport = false
    @State private var importing = false
    @State private var deleting: String?
    @State private var showDelete = false
    @State private var activeNames: [String] = []
    @State private var shareSheetContact: Bool = SoulStore.userProfile.shareSheetContact
    @State private var userName: String = SoulStore.userProfile.userName
    @State private var userCall: String = SoulStore.userProfile.userCall
    @State private var userIcon: String = SoulStore.userProfile.userIcon
    @State private var showUserIconOptions = false
    @State private var showUserEmojiPrompt = false
    @State private var userEmojiDraft = ""
    @State private var showUserPhotoPicker = false
    @State private var userPhotoItem: CompatPhotoItem? = nil
    @State private var pendingDraftWork: DispatchWorkItem?
    /// Mirrors `SyncV2Bootstrap.isEnabled` so the Force iCloud Sync row
    /// shows / hides reactively when the user toggles iCloud sync in
    /// Settings. Same pattern as SkillDetailView (#440 / 3a4fe546).
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false

    init(onDismiss: (() -> Void)? = nil) { self.onDismiss = onDismiss }

    private static var langOptions: [(label: String, value: String)] {
        [
            (AppLocalized("Auto"), "auto"),
            (AppLocalized("Chinese"), "zh"),
            (AppLocalized("English"), "en"),
        ]
    }

    private func localized(_ zh: String, _ en: String) -> String {
        let fallback = ConfigReadableRenderer.currentLanguage.hasPrefix("zh") ? zh : en
        return AppBundle.current.localizedString(forKey: en, value: fallback, table: nil)
    }

    /// Exit the pushed page through the unsaved-changes gate. While `isDirty`
    /// the system back button is hidden (so a swipe/pop cannot silently drop
    /// edits), and the leading chevron below calls this instead.
    private func requestExit() {
        pendingSelection = nil
        if isDirty { confirmDiscard = true }
        else { dismiss() }
    }

    private func dismiss() {
        if let onDismiss { onDismiss() } else { presentationMode.wrappedValue.dismiss() }
    }

    var body: some View {
        settingsForm
            .navigationBarBackButtonHidden(isDirty)
            .compat14InteractiveDismissDisabled(isDirty)
            .toolbar {
                // R19.5: this is a pushed page, so its leading slot belongs to
                // the system back button. Only while dirty (when that button is
                // hidden) do we show a matching chevron that opens the
                // unsaved-changes confirmation instead of a second "Cancel".
                ToolbarItem(placement: .compatTopBarLeading) {
                    if isDirty {
                        Button(action: requestExit) {
                            Image(systemName: CompatSymbol.resolve("chevron.backward"))
                        }
                        .accessibilityLabel(AppLocalized("Back"))
                        .disabled(!didLoad || importing)
                    } else if let onDismiss {
                        Button(AppLocalized("Done"), action: onDismiss)
                    }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Save")) { save() }
                        .disabled(!didLoad || !isDirty || isBodyOverLimit || importing)
                }
            }
            .compatAlert(localized("未保存的修改", "Unsaved changes"),
                         isPresented: $confirmDiscard,
                         message: pendingSelection == nil
                     ? localized("退出前会将提示词保存为仅本机的恢复草稿，不注入也不包含在备份中。", "The prompt will be saved as a device-only recovery draft; drafts are not injected or backed up.")
                            : localized("丢弃当前编辑并切换人格文件？", "Discard edits and switch personality file?")) {
                CompatAlertAction(pendingSelection == nil
                                 ? localized("保存草稿并退出", "Save Draft & Exit")
                                 : localized("丢弃修改", "Discard"),
                                 role: pendingSelection == nil ? .default : .destructive) {
                    if let target = pendingSelection {
                        guard discardSelectedDraft() else { return }
                        reload(discardingChanges: true)
                        select(target)
                    } else {
                        if currentFile.metadata != loadedFile.metadata {
                            save()
                            guard !isDirty else { return }
                            dismiss()
                            return
                        }
                        guard saveDraft() else { return }
                        dismiss()
                    }
                }
                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            }
            .onAppear { if !didLoad { reload() } }
            .sheet(item: $soulEditor, onDismiss: { reload() }) { request in
                R29soul41SoulEditor(request: request)
            }
            .onChange(of: bodyText) { _ in scheduleDraftSave() }
            .onChange(of: shareSheetContact) { value in SoulStore.updateUserProfile { $0.shareSheetContact = value } }
            .onChange(of: userName) { value in
                SoulStore.updateUserProfile { $0.userName = Self.sanitizedProfileField(value, max: 80) }
            }
            .onChange(of: userCall) { value in
                SoulStore.updateUserProfile { $0.userCall = Self.sanitizedProfileField(value, max: 40) }
            }
            .fileImporter(isPresented: $showImport, allowedContentTypes: [.plainText, .text, UTType(filenameExtension: "md") ?? .text]) { result in
                switch result {
                case .success(let url): importPersonality(from: url)
                case .failure(let error): saveError = error.localizedDescription
                }
            }
    }

    /// One-line display fields only: drop Unicode control characters (this
    /// includes CR/LF) and cap the length. Shared by the display name and the
    /// preferred form of address, matching the prompt sanitizer.
    private static func sanitizedProfileField(_ value: String, max: Int) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(max))
    }

    private var settingsForm: some View {
        Form {
            soulsSection
            Section {
                previewCard
            }

            Section(header: Text(LKey("Identity"))) {
                CompatLabeledContent(AppLocalized("Name")) {
                    TextField(AppLocalized("Minis Pro"), text: $name)
                        .multilineTextAlignment(.trailing)
                        .compat14TextInputAutocapitalization(.words)
                        .compat14SubmitLabel(.done)
                }
                CompatLabeledContent(AppLocalized("Style")) {
                    TextField(AppLocalized("e.g. Warm, direct, opinionated"), text: $style)
                        .multilineTextAlignment(.trailing)
                }
                Picker(AppLocalized("Language"), selection: $lang) {
                    ForEach(Self.langOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
            }

            shareContactSection
            youSection

            Section {
                personalityEditor
            } header: {
                Text(AppLocalized("Personality Prompt") + (selected.map { " · " + $0 } ?? ""))
            } footer: {
                bodyLengthFooter
            }

            personalitySection

            Section {
                CompatRoleButton(.destructive) {
                    showRestoreConfirm = true
                } label: {
                    Label(LKey("Restore Default"), systemImage: CompatSymbol.resolve("arrow.uturn.backward"))
                }

                // Force iCloud Sync — re-marks SOUL.md dirty and asks
                // SyncCore to send immediately. Same gating predicate
                // as SkillDetailView (47fd61ef / 3a4fe546): hidden
                // entirely when the user has iCloud sync off, since
                // the action would no-op on a disabled engine.
                if #available(iOS 17.0, *), iCloudSyncEnabled {
                    Button {
                        Task { await forceSyncSoul() }
                    } label: {
                        HStack {
                            Label(LKey("Force iCloud Sync"), systemImage: CompatSymbol.resolve("icloud.and.arrow.up"))
                            Spacer()
                            if showForceSyncDone {
                                Text(AppLocalized("Queued"))
                                    .foregroundColor(.green)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }.disabled(isDirty || !didLoad || importing)

            if let saveError {
                Section {
                    Text(saveError)
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }
        }
        .navigationTitle(LKey("Soul"))
        .navigationBarTitleDisplayMode(.inline)
        .disabled(!didLoad || importing)
        // Using .alert (not .confirmationDialog) so the dialog stays
        // centered on iPad / Mac. confirmationDialog without a source
        // rect renders as a popover anchored to the screen's top edge
        // on regular-width size classes.
        .compatAlert(
            AppLocalized("Restore Default"),
            isPresented: $showRestoreConfirm,
            message: AppLocalized("Restore default SOUL.md? Your current personality will be replaced.")) {

            CompatAlertAction(AppLocalized("Restore Default"), role: .destructive) {
                restoreDefault()
            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
        }
        .modifier(SoulIconEditing(
            icon: $icon,
            showEmojiPrompt: $showEmojiPrompt,
            emojiDraft: $emojiDraft,
            showPhotoPicker: $showPhotoPicker,
            photoItem: $photoItem,
            iconError: $iconError
        ))
        .sheet(isPresented: $showUserEmojiPrompt) {
            SoulEmojiPickerSheet(draft: $userEmojiDraft) { chosen in
                userIcon = chosen
                SoulStore.updateUserProfile { $0.userIcon = chosen }
            }
        }
        .compatPhotoPicker(isPresented: $showUserPhotoPicker, selection: $userPhotoItem, matching: .images, photoLibrary: .shared())
        .onChange(of: userPhotoItem) { item in
            guard let item else { return }
            Task {
                if let data = await item.loadData(), let image = UIImage(data: data), case .success(let encoded) = SoulIconImage.encode(image) {
                    await MainActor.run {
                        userIcon = encoded
                        SoulStore.updateUserProfile { $0.userIcon = encoded }
                        userPhotoItem = nil
                    }
                }
            }
        }
        .overlay(Group {
            if didJustSave {
                Text(AppLocalized("Saved"))
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .compatBackground(Color.green.opacity(0.85), in: Capsule())
                    .foregroundColor(.white)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }, alignment: .bottom)
    }

    /// R19.3 Bot parity: the share-sheet toggle is its own single-row card,
    /// followed by the explanatory footer outside the card (Bot's Soul page).
    private var shareContactSection: some View {
        Section {
            Toggle(AppLocalized("Show as a contact in the share sheet"), isOn: $shareSheetContact)
        } footer: {
            Text(AppLocalized("Your assistant appears at the top of the system share sheet with this name and picture. What you share there is only filled into a chat and is not sent until you tap Send. After you turn this off, iOS may keep showing it for a while."))
        }
    }

    /// R19.3 Bot parity: "You" is a three-row labelled card — Picture / Not Set,
    /// Display Name / Optional, Call Me / Optional — with the explanation in the
    /// section footer. Kept as a computed view to help SwiftUI's type checker.
    private var youSection: some View {
        Section {
            Button {
                showUserIconOptions = true
            } label: {
                CompatLabeledContent(AppLocalized("Picture")) {
                    HStack(spacing: 6) {
                        if let image = SoulIconImage.decode(userIcon) {
                            Image(uiImage: image).resizable().scaledToFill()
                                .frame(width: 24, height: 24).clipShape(Circle())
                        } else if !userIcon.isEmpty {
                            Text(userIcon).font(.system(size: 20))
                        } else {
                            Text(AppLocalized("Not Set")).foregroundColor(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Color(.tertiaryLabel))
                    }
                }
                .padding(.horizontal, 4)
            }
            .buttonStyle(SettingsRowButtonStyle())
            .listRowInsets(EdgeInsets())
            .contentShape(Rectangle())
            .accessibilityLabel(AppLocalized("Picture"))
            .accessibilityValue(Text(userIcon.isEmpty ? AppLocalized("Not Set") : AppLocalized("Set")))
            .confirmationDialog(AppLocalized("Your Picture"), isPresented: $showUserIconOptions) {
                Button(AppLocalized("Choose Emoji…")) { showUserEmojiPrompt = true }
                Button(AppLocalized("Choose Image…")) { showUserPhotoPicker = true }
                if !userIcon.isEmpty {
                    Button(AppLocalized("Remove Picture"), role: .destructive) {
                        userIcon = ""
                        SoulStore.updateUserProfile { $0.userIcon = "" }
                    }
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("Any image works. You choose the square to use, and it's shown as a circle."))
            }
            CompatLabeledContent(AppLocalized("Display Name")) {
                TextField(AppLocalized("Optional"), text: $userName)
                    .multilineTextAlignment(.trailing)
            }
            CompatLabeledContent(AppLocalized("Call Me")) {
                TextField(AppLocalized("Optional"), text: $userCall)
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text(AppLocalized("You"))
        } footer: {
            Text(AppLocalized("Call Me is sent to your chosen model provider with every chat so the assistant can address you. Your picture stays on this device, in iCloud and in backups, and is never sent to a model."))
        }
    }

    // MARK: - Subviews

    // Standard Form row — the insetGrouped section provides the rounded
    // card chrome automatically, so we only render content here. Matches
    // the visual width of every other section on the page.
    private var previewCard: some View {
        HStack(alignment: .center, spacing: 12) {
            // [T-soul-custom-icon] Tappable, and it has to LOOK tappable: a
            // bare glyph sitting on the card reads as decoration, and the
            // pencil badge alone was too easy to miss. A filled circle gives
            // the icon a defined edge and a hit area the eye can find, which
            // is the same treatment the category badges elsewhere in Settings
            // use. It doubles as a backdrop for transparent PNG icons, whose
            // whole point is having no background of their own.
            Button {
                showIconOptions = true
            } label: {
                // Inset inside the 52pt button so the grey disc stays visible
                // as a ring even when the icon is an image, which otherwise
                // fills the whole frame and hides the affordance entirely.
                SoulIconView(icon: icon, size: SoulIconImage.renderPoints)
                    .frame(width: 44, height: 44)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.secondary.opacity(0.12)))
                    .overlay(
                        Circle().strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
                    )
                    // The badge sits INSIDE the circle's bounds rather than
                    // straddling its edge. Overhanging it (even with padding)
                    // gets clipped to a sliver by the enclosing Button label,
                    // which is what made the pencil hard to see.
                    //
                    // Drawn as an explicit filled Circle + pencil glyph rather
                    // than `pencil.circle.fill` with .palette: that symbol's
                    // "circle" layer is the BACKGROUND, so on the white card it
                    // rendered as an invisible disc with a bare diagonal stroke
                    // floating over it. Compositing it ourselves also lets the
                    // badge keep a contrasting ring against a dark icon image.
                    .overlay(Group {
                        Image(systemName: CompatSymbol.resolve("pencil"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Color.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.accentColor))
                            .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 1, y: 1)
                    }, alignment: .bottomTrailing)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(LKey("Change icon"))
            // [T-soul-custom-icon] Attached to the BUTTON, not to the whole
            // page. A confirmationDialog anchors its popover to the view it
            // is attached to, so hanging it off the Form (as this first did)
            // pointed the arrow at the middle of the page — visibly at the
            // Style row — instead of at the icon the user tapped. Only the
            // dialog needs the anchor; the alerts and the photo picker are
            // centered/full-screen and stay at page level.
            .compatConfirmationDialog(AppLocalized("Change icon"), isPresented: $showIconOptions,
                message: AppLocalized("Any image works. It's cropped to a square and shown with rounded corners.")
            ) {

                CompatAlertAction(AppLocalized("Choose Emoji…")) {
                    emojiDraft = (icon.isEmpty || SoulIconImage.isDataURI(icon)) ? "" : icon
                    showEmojiPrompt = true

                }
                CompatAlertAction(AppLocalized("Choose Image…")) {
                    showPhotoPicker = true 
                }
                if !icon.isEmpty {

                    CompatAlertAction(AppLocalized("Use Default"), role: .destructive) {
                        icon = "" 
                    }}

                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? "Minis Pro" : name)
                    .font(.title3.weight(.semibold))
                if !style.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(style)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private var personalityEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $bodyText)
                .disabled(selected == nil)
                .frame(minHeight: 220)
                .font(.system(.body, design: .monospaced))
                .compat14ScrollContentBackground(.hidden)
            // SwiftUI's TextEditor has no native placeholder. We render
            // a greyed hint on top when the body is empty + not being
            // typed into. allowsHitTesting(false) so taps fall through
            // to the editor below.
            if bodyText.isEmpty {
                Text(selected == nil
                     ? localized("点下方的人格文件，即可在这里编辑它的提示词。", "Tap a personality file below to edit its prompt here.")
                     : AppLocalized("Describe the personality and voice you want for your agent"))
                    .font(.system(.body, design: .monospaced))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var documents: [SoulPersonalityLibrary.Document] {
        library.documents(primaryBody: loadedFile.body)
    }

    private var soulsSection: some View {
        Section {
            ForEach(library.additional.filter { $0.soulID != nil }) { document in
                Button { soulEditor = .init(document: document) } label: {
                    HStack(spacing: 10) {
                        SoulIconView(icon: document.identity?.icon ?? "", size: 28)
                        Text(document.displayName).foregroundColor(.primary).lineLimit(1)
                        Spacer()
                        if !document.enabled {
                            Text(R29soul41Text("已停用", "Disabled")).font(.caption).foregroundColor(.secondary)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
                    }
                }
                .contextMenu {
                    Button { soulEditor = .init(copy: document) } label: {
                        Label(R29soul41Text("复制 Soul", "Duplicate Soul"), systemImage: "plus.square.on.square")
                    }
                }
            }
            Button { soulEditor = .init() } label: {
                Label(R29soul41Text("新建 Soul", "New Soul"), systemImage: "plus")
            }
        } header: {
            Text(R29soul41Text("Soul 管理", "Souls"))
        } footer: {
            Text(R29soul41Text("每个普通聊天都可以选择自己的 Soul。所有 Soul 共用记忆；你的姓名、称呼和头像仍在下方统一设置。",
                "Each ordinary chat can have its own soul. All souls share memory and the user profile below."))
        }
        .disabled(isDirty)
    }

    private var personalitySection: some View {
        Section(header: Text(localized("人格文件", "Personality Files")), footer: personalityFooter, content: {
            ForEach(documents.filter { $0.soulID == nil }) { document in
                personalityRow(document)
            }
            Button {
                newName = ""
                showCreate = true
            } label: {
                Label(localized("新建人格", "New Personality"), systemImage: CompatSymbol.resolve("plus"))
            }
            .disabled(isDirty)
            .compatAlert(localized("新建人格", "New Personality"), isPresented: $showCreate) {
                CompatAlertInput(localized("文件名", "File name"), text: $newName)
                CompatAlertAction(AppLocalized("Save")) { addDocument(named: newName, body: "") }
                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            }
            Button { showImport = true } label: {
                Label(localized("导入人格文件", "Import Personality File"), systemImage: CompatSymbol.resolve("square.and.arrow.down"))
            }
            .disabled(isDirty)
            if importing { ProgressView() }
        })
        .compatAlert(localized("删除人格文件？", "Delete personality file?"), isPresented: $showDelete,
                     message: deleting == SoulPersonalityLibrary.primary
                     ? localized("只清除 SOUL.md 的人格正文，保留身份和图标。", "Clear only the SOUL.md prompt. Keep identity and icon.")
                     : deleting) {
            CompatAlertAction(AppLocalized("Delete"), role: .destructive) { deleteDocument() }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
        }
    }

    private var personalityFooter: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(localized("当前注入：", "Currently included: ") + (activeNames.isEmpty
                 ? localized("无", "None") : activeNames.joined(separator: localized("、", ", "))))
            Text(localized("选择使用所有已启用人格的聊天会注入这些文件。点按文件可在上方编辑，左滑删除。",
                           "Chats using all enabled personalities include these files in the system prompt. Tap a file to edit above or swipe left to delete."))
            Text(localized("导入后默认关闭，请核对内容再开启。空白、重复或超限的提示词不会注入。额外人格和开关仅保存在本机。",
                           "Review imports before enabling them. Empty, duplicate or oversized prompts are skipped. Additional files and switches are local to this device."))
        }
    }

    private func personalityRow(_ document: SoulPersonalityLibrary.Document) -> some View {
        HStack {
            Button {
                guard selected != document.name else { return }
                if isDirty {
                    pendingSelection = document.name
                    confirmDiscard = true
                } else { select(document.name) }
            } label: {
                HStack {
                    Image(systemName: CompatSymbol.resolve(selected == document.name ? "checkmark.circle.fill" : "doc.text"))
                        .foregroundColor(selected == document.name ? .accentColor : .secondary)
                    Text(document.name).lineLimit(2)
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Toggle(document.name, isOn: Binding(get: { document.enabled }, set: { value in
                guard !isDirty else {
                    saveError = localized("请先保存、取消或完成草稿退出。", "Save, cancel, or leave the editor before changing switches.")
                    return
                }
                var next = library
                if document.name == SoulPersonalityLibrary.primary { next.primaryEnabled = value }
                else if let i = next.additional.firstIndex(where: { $0.id == document.id }) {
                    next.additional[i].enabled = value
                }
                persist(next)
            })).labelsHidden().disabled(isDirty)
        }
        .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {
            CompatSwipeAction(AppLocalized("Delete"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                guard !isDirty else {
                    saveError = localized("请先保存或放弃修改。", "Save or discard your changes first.")
                    return
                }
                deleting = document.name
                showDelete = true
            }
        }
    }

    /// Footer under the personality editor. Renders a green count when the
    /// body is within budget and a red over-limit message when it isn't.
    /// Save is disabled in the over-limit branch.
    private var bodyLengthFooter: some View {
        let check = SoulStore.isOverLimit(bodyText)
        return HStack(spacing: 6) {
            if check.isOverLimit {
                Image(systemName: CompatSymbol.resolve("exclamationmark.triangle.fill"))
                    .foregroundColor(.red)
            }
            switch check {
            case .ok:
                if isBodyOverLimit {
                    Text(localized("人格文件不能超过 64 KiB。", "Personality files must not exceed 64 KiB."))
                        .foregroundColor(.red)
                } else {
                    Text(soulBodyCountText(bodyText)).foregroundColor(.secondary)
                }
            case .overLimit(let count, let cap):
                Text(AppLocalized("Over limit: \(count) / \(cap) tokens. Each CJK character and each Latin word counts as one."))
                    .foregroundColor(.red)
            }
        }
        .font(.footnote)
    }

    /// Counter shown when the body is within budget.
    private func soulBodyCountText(_ body: String) -> String {
        let count = SoulStore.tokenCount(body)
        return AppLocalized("\(count) / \(SoulStore.bodyTokenLimit) tokens")
    }

    private var isBodyOverLimit: Bool {
        SoulStore.isOverLimit(bodyText).isOverLimit || (selected != SoulPersonalityLibrary.primary && bodyText.utf8.count > SoulPersonalityLibrary.maxBytes)
    }

    // MARK: - Persistence

    private var currentFile: SoulFile {
        SoulFile(
            metadata: SoulMetadata(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                // Round-trip the on-disk emoji untouched — UI no longer
                // edits this field, but a SOUL.md authored elsewhere
                // (other device / hand-edit) should not have its emoji
                // rewritten on save.
                emoji: rawEmoji,
                style: style,
                lang: lang,
                icon: icon
            ),
            body: selected == SoulPersonalityLibrary.primary ? bodyText : loadedFile.body
        )
    }

    private var isDirty: Bool {
        didLoad && (currentFile != loadedFile || bodyChanged || selected.flatMap { library.drafts[$0] } != nil)
    }

    private var bodyChanged: Bool {
        guard let selected else { return false }
        let restoredDraft = library.documents(primaryBody: loadedFile.body, applyingDrafts: true)
            .first { $0.name == selected }?.body ?? ""
        return bodyText != restoredDraft
    }

    @discardableResult
    private func saveDraft() -> Bool {
        guard let selected else { return true }
        guard bodyChanged else { return true }
        pendingDraftWork?.cancel()
        pendingDraftWork = nil
        var next = library
        next.drafts[selected] = .init(baseBody: documents.first { $0.name == selected }?.body ?? "", body: bodyText)
        return persist(next)
    }

    private func scheduleDraftSave() {
        pendingDraftWork?.cancel()
        guard let selected, selected != SoulPersonalityLibrary.primary, bodyChanged else { return }
        let work = DispatchWorkItem { saveDraft() }
        pendingDraftWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    @discardableResult
    private func discardSelectedDraft() -> Bool {
        guard let selected, library.drafts[selected] != nil else { return true }
        pendingDraftWork?.cancel()
        pendingDraftWork = nil
        var next = library
        next.drafts.removeValue(forKey: selected)
        return persist(next)
    }

    private func select(_ target: String?) {
        let doc = documents.first { $0.name == target }
        selected = doc?.name
        bodyText = library.documents(primaryBody: loadedFile.body, applyingDrafts: true).first { $0.name == target }?.body ?? ""
    }

    private func refreshActiveNames() {
        let documents = self.documents.filter { $0.soulID == nil }
        activeNames = SystemPromptBuilder.activePersonalities(documents).map(\.name)
    }

    private func readPrimary() throws -> SoulFile {
        if let file = SoulStore.load() { return file }
        guard !FileManager.default.fileExists(atPath: SoulStore.fileURL.path) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return SoulFile(metadata: .default, body: "")
    }

    private func reload(discardingChanges: Bool = false) {
        guard discardingChanges || !isDirty else { return }
        do {
            let file = try readPrimary()
            library = try SoulPersonalityLibrary.load()
            name = file.metadata.name
            rawEmoji = file.metadata.emoji
            icon = file.metadata.icon
            style = file.metadata.style
            lang = file.metadata.lang
            loadedFile = file
            select(selected)
            refreshActiveNames()
            didLoad = true
            saveError = nil
        } catch {
            didLoad = false
            saveError = error.localizedDescription
        }
    }

    @discardableResult
    private func persist(_ next: SoulPersonalityLibrary) -> Bool {
        do {
            try next.save(replacing: library)
            library = next
            refreshActiveNames()
            saveError = nil
            return true
        } catch { saveError = error.localizedDescription; return false }
    }

    private func addDocument(named raw: String, body: String) {
        guard !bodyChanged else { return }
        var filename = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if ![".md", ".txt", ".markdown"].contains(where: { filename.lowercased().hasSuffix($0) }) { filename += ".md" }
        guard library.canAdd(filename) else {
            saveError = localized("文件名无效、已存在或为保留名称 SOUL.md，请换一个名称。", "Use a valid, unique file name other than SOUL.md.")
            return
        }
        guard body.utf8.count <= SoulPersonalityLibrary.maxBytes, !SoulStore.isOverLimit(body).isOverLimit else {
            saveError = localized("人格文件超过 2000 Token 或 64 KiB，未导入。", "Personality exceeds 2,000 tokens or 64 KiB. Not imported.")
            return
        }
        var next = library
        next.additional.append(.init(name: filename, body: body, enabled: false))
        if persist(next) { select(filename) }
    }

    private func importPersonality(from url: URL) {
        importing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            var imported: String?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &error) { source in
                guard ["txt", "md", "markdown"].contains(url.pathExtension.lowercased()),
                      let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true, let size = info.fileSize, size <= SoulPersonalityLibrary.maxBytes,
                      let data = try? Data(contentsOf: source), data.count <= SoulPersonalityLibrary.maxBytes,
                      let text = String(data: data, encoding: .utf8), !text.contains("\0") else { return }
                imported = text
            }
            let content = imported
            let failure = error?.localizedDescription
            DispatchQueue.main.async {
                importing = false
                guard let content, failure == nil else {
                    saveError = failure ?? localized("请选择不超过 64 KiB 的 UTF-8 Markdown 或 TXT 文件。", "Choose a UTF-8 Markdown or TXT file up to 64 KiB.")
                    return
                }
                addDocument(named: url.lastPathComponent, body: content)
            }
        }
    }

    private func deleteDocument() {
        guard !isDirty, let deleting else { return }
        if deleting == SoulPersonalityLibrary.primary {
            var file = loadedFile
            file.body = ""
            do {
                try savePrimary(file)
            }
            catch { saveError = error.localizedDescription; return }
            if library.drafts[SoulPersonalityLibrary.primary] != nil {
                var next = library
                next.drafts.removeValue(forKey: SoulPersonalityLibrary.primary)
                guard persist(next) else { return }
            }
        } else {
            var next = library
            let removed = next.additional.first { $0.name == deleting }
            next.additional.removeAll { $0.name == deleting }
            next.drafts.removeValue(forKey: deleting)
            guard persist(next) else { return }
            if let removed { R29soul41SessionSelection.forget(removed.selectionID) }
        }
        if selected == deleting { select(nil) }
        refreshActiveNames()
        saveError = nil
    }

    private func savePrimary(_ file: SoulFile) throws {
        guard try readPrimary() == loadedFile else { throw CocoaError(.fileWriteFileExists) }
        try SoulStore.save(file)
        // Serialization normalizes the trailing newline and empty name.
        loadedFile = try readPrimary()
        name = loadedFile.metadata.name
        rawEmoji = loadedFile.metadata.emoji
    }

    private func save() {
        guard didLoad, !isBodyOverLimit else { return }
        do {
            if currentFile != loadedFile { try savePrimary(currentFile) }
            if let selected, selected != SoulPersonalityLibrary.primary,
               bodyChanged || library.drafts[selected] != nil {
                var next = library
                guard let i = next.additional.firstIndex(where: { $0.name == selected }) else { return }
                next.additional[i].body = bodyText
                next.drafts.removeValue(forKey: selected)
                guard persist(next) else { return }
            }
            if selected == SoulPersonalityLibrary.primary, library.drafts[SoulPersonalityLibrary.primary] != nil {
                var next = library
                next.drafts.removeValue(forKey: SoulPersonalityLibrary.primary)
                if next != library, !persist(next) { return }
            }
            guard saveError == nil else { return }
            select(selected)
            refreshActiveNames()
            saveError = nil
            withAnimation { didJustSave = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { didJustSave = false }
            }
        } catch {
            saveError = error.localizedDescription
        }
    }

    /// Bidirectional Soul sync: push local SOUL.md up and pull the
    /// latest remote SoulV2 down. Mirrors `ProviderInstancesView`'s
    /// Force iCloud Sync entry (which uses the same `bidirectionalSync`
    /// helper). iOS-17 gated because the v2 sync surface is.
    @available(iOS 17.0, *)
    @MainActor
    private func forceSyncSoul() async {
        // 1. Re-mark local SOUL.md dirty (if present) so the upload
        //    side ships our copy.
        _ = await ForceSyncHelper.markSoulDirty()
        // 2. Run a full sendNow + fullFetchAndReconcile cycle so any
        //    peer-newer SoulV2 lands and the merger overwrites local
        //    via SoulStore.applyRemoteContent (LWW by mtime).
        await ForceSyncHelper.bidirectionalSync(recordTypes: ["SoulV2"])
        // 3. Re-read the on-disk file in case the merger just replaced
        //    it with a peer's newer copy — otherwise the form stays
        //    showing the pre-sync values.
        reload()
        showForceSyncDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showForceSyncDone = false }
    }

    private func restoreDefault() {
        guard !isDirty else { return }
        var parsed = SoulMDParser.parse(SoulStore.defaultContent)
        parsed.metadata.icon = icon
        do {
            try savePrimary(parsed)
            style = parsed.metadata.style
            lang = parsed.metadata.lang
            select(nil)
            refreshActiveNames()
            saveError = nil
        } catch { saveError = error.localizedDescription }
    }
}

@MainActor
private struct R29soul41SoulEditor: View {
    typealias Document = SoulPersonalityLibrary.Document
    struct Request: Identifiable {
        let id = UUID()
        var document: Document? = nil
        var copy: Document? = nil
    }
    let request: Request
    @Environment(\.presentationMode) private var presentationMode
    @State private var name: String
    @State private var style: String
    @State private var icon: String
    @State private var prompt: String
    @State private var enabled: Bool
    @State private var showIconOptions = false
    @State private var showEmojiPrompt = false
    @State private var emojiDraft = ""
    @State private var showPhotoPicker = false
    @State private var photoItem: CompatPhotoItem?
    @State private var iconError: String?
    @State private var saveError: String?
    @State private var showDelete = false

    init(request: Request) {
        self.request = request
        let source = request.document ?? request.copy
        _name = State(initialValue: request.document?.displayName ?? request.copy.map { copy in
            String(copy.displayName.prefix(110)) + R29soul41Text("（副本）", " (Copy)")
        } ?? "")
        _style = State(initialValue: source?.identity?.style ?? "")
        _icon = State(initialValue: source?.identity?.icon ?? "")
        _prompt = State(initialValue: source?.body ?? "")
        _enabled = State(initialValue: request.document?.enabled ?? true)
    }

    var body: some View {
        CompatNavigationStack {
            form
                .navigationTitle(request.document == nil ? R29soul41Text("新建 Soul", "New Soul")
                                 : R29soul41Text("编辑 Soul", "Edit Soul"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .compatTopBarLeading) {
                        Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                    }
                    ToolbarItem(placement: .compatTopBarTrailing) {
                        Button(AppLocalized("Save")) { save() }
                            .disabled(cleanName.isEmpty || SoulStore.isOverLimit(prompt).isOverLimit || photoItem != nil)
                    }
                }
                .modifier(SoulIconEditing(icon: $icon, showEmojiPrompt: $showEmojiPrompt, emojiDraft: $emojiDraft,
                    showPhotoPicker: $showPhotoPicker, photoItem: $photoItem, iconError: $iconError))
                .compatAlert(R29soul41Text("删除 Soul？", "Delete Soul?"), isPresented: $showDelete,
                    message: R29soul41Text("聊天和记忆会保留；使用此 Soul 的聊天将改用默认 Soul。",
                        "Chats and memory stay. Chats using this soul will use the default soul.")) {
                    CompatAlertAction(AppLocalized("Delete"), role: .destructive) { delete() }
                    CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
                }
        }
        .compat14InteractiveDismissDisabled(true)
    }

    private var form: some View {
        Form {
            Section(header: Text(AppLocalized("Identity"))) {
                iconButton
                TextField(AppLocalized("Name"), text: $name)
                TextField(AppLocalized("Style"), text: $style)
                Toggle(R29soul41Text("允许在聊天中选择", "Available for chats"), isOn: $enabled)
            }
            Section {
                TextEditor(text: $prompt).frame(minHeight: 180).font(.body.monospaced())
            } header: {
                Text(AppLocalized("Personality Prompt"))
            } footer: {
                Text("\(SoulStore.tokenCount(prompt)) / \(SoulStore.bodyTokenLimit) tokens")
            }
            if let saveError { Text(saveError).foregroundColor(.red).font(.footnote) }
            if request.document != nil {
                Section {
                    Button(role: .destructive) { showDelete = true } label: {
                        Text(R29soul41Text("删除 Soul", "Delete Soul"))
                    }
                }
            }
        }
    }

    private var iconButton: some View {
        Button { showIconOptions = true } label: {
            HStack {
                SoulIconView(icon: icon, size: SoulIconImage.renderPoints)
                Text(AppLocalized("Change icon"))
            }
        }
        .compatConfirmationDialog(AppLocalized("Change icon"), isPresented: $showIconOptions) {
            CompatAlertAction(AppLocalized("Choose Emoji…")) {
                emojiDraft = SoulIconImage.isDataURI(icon) ? "" : icon
                showEmojiPrompt = true
            }
            CompatAlertAction(AppLocalized("Choose Image…")) { showPhotoPicker = true }
            CompatAlertAction(AppLocalized("Use Default")) { icon = "" }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
        }
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        do {
            let original = try SoulPersonalityLibrary.load()
            let name = cleanName
            guard !name.isEmpty, name.count <= 128, name.rangeOfCharacter(from: .controlCharacters) == nil else {
                saveError = R29soul41Text("请输入 1–128 个字符的单行名称。", "Enter a name between 1 and 128 characters on one line.")
                return
            }
            guard !original.additional.contains(where: {
                $0.name != request.document?.name && $0.displayName.caseInsensitiveCompare(name) == .orderedSame
            }) else {
                saveError = R29soul41Text("已有同名 Soul。", "A soul with this name already exists.")
                return
            }
            var next = original
            let id = request.document?.soulID ?? UUID()
            let document = Document(name: request.document?.name ?? id.uuidString + ".md",
                body: prompt, enabled: enabled, soulID: id, identity: .init(name: name, style: style, icon: icon))
            if let editing = request.document {
                guard let index = next.additional.firstIndex(of: editing) else { throw CocoaError(.fileWriteFileExists) }
                next.additional[index] = document
            } else {
                next.additional.append(document)
            }
            try next.save(replacing: original)
            presentationMode.wrappedValue.dismiss()
        } catch { saveError = error.localizedDescription }
    }

    private func delete() {
        guard let document = request.document else { return }
        do {
            let original = try SoulPersonalityLibrary.load()
            var next = original
            guard let index = next.additional.firstIndex(of: document) else { throw CocoaError(.fileWriteFileExists) }
            next.additional.remove(at: index)
            next.drafts.removeValue(forKey: document.name)
            try next.save(replacing: original)
            R29soul41SessionSelection.forget(document.selectionID)
            presentationMode.wrappedValue.dismiss()
        } catch { saveError = error.localizedDescription }
    }
}

/// Device default for new ordinary chats; can sit next to the native home title.
@MainActor
struct R29soul41DefaultSoulPicker: View {
    @State private var library: SoulPersonalityLibrary?
    @State private var chosenID = SoulPersonalityLibrary.primary
    @State private var showManagement = false

    var body: some View {
        Menu {
            if let library {
                Section(header: Text(R29soul41Text("新聊天的默认 Soul", "Soul for New Chats"))) {
                    option(SoulStore.displayName(for: SoulStore.cachedMetadata.name), id: SoulPersonalityLibrary.primary)
                    ForEach(library.additional.filter(\.enabled)) { document in
                        option(document.displayName, id: document.selectionID)
                    }
                }
            }
            Button { showManagement = true } label: {
                Label(R29soul41Text("管理 Soul…", "Manage Souls…"), systemImage: "slider.horizontal.3")
            }
        } label: {
            Image(systemName: "person.crop.circle")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(R29soul41Text("新聊天的默认 Soul", "Soul for New Chats")))
        .accessibilityValue(Text(chosenName))
        .task { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: R29soul41SessionSelection.changed)) { _ in reload() }
        .sheet(isPresented: $showManagement) {
            CompatNavigationStack {
                SoulSettingsView(onDismiss: { showManagement = false })
            }
        }
    }

    private var chosenName: String {
        library?.additional.first { $0.selectionID == chosenID }?.displayName
            ?? SoulStore.displayName(for: SoulStore.cachedMetadata.name)
    }

    private func reload() {
        let current = try? SoulPersonalityLibrary.load()
        library = current
        chosenID = current?.resolvedSelection(R29soul41SessionSelection.defaultID, fallback: nil)
            ?? SoulPersonalityLibrary.primary
    }

    private func option(_ title: String, id: String) -> some View {
        Button { R29soul41SessionSelection.setDefault(id) } label: {
            if chosenID == id { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }
}

private extension Character {
    /// True for characters that are genuinely emoji.
    ///
    /// `isEmoji` alone is not enough: Unicode gives ASCII digits and `#`/`*`
    /// the Emoji property (they are the bases of keycap sequences like 1️⃣), so
    /// a bare "1" would pass. The rule below accepts a scalar only when it
    /// either defaults to emoji presentation, or is part of a multi-scalar
    /// cluster (a keycap, flag or ZWJ sequence), which is what excludes plain
    /// digits and letters while keeping 1️⃣ and 🇯🇵.
    var isEmojiGlyph: Bool {
        guard let first = unicodeScalars.first else { return false }
        if unicodeScalars.count > 1 {
            return unicodeScalars.contains { $0.properties.isEmoji }
        }
        return first.properties.isEmojiPresentation
    }
}

/// [T-soul-custom-icon] Emoji picker for the Soul identity icon: two rows of
/// suggestions plus a free-form field.
///
/// The suggestions are all **Unicode 6.0 (2010)** characters — the original
/// emoji block that every platform has shipped for over a decade. That matters
/// because this value syncs: an icon set on iOS is read by the Android build
/// and rendered with the system font there. Newer additions (🫡 U+1FAE1, 2021;
/// 🩻 2022) render as a blank box on anything that has not updated its font,
/// which would look like data loss rather than a style choice. Skin-toned and
/// ZWJ-sequence emoji are avoided for the same reason.
///
/// Chosen for "an agent's face": expressive enough to read as a persona at
/// 18pt in the chat header, and visually distinct from each other at that size.
private struct SoulEmojiPickerSheet: View {
    @Binding var draft: String
    let onPick: (String) -> Void
    @Environment(\.presentationMode) private var presentationMode

    private static let suggestions: [[String]] = [
        ["✨", "🤖", "🐱", "🦊", "🐧", "🦉", "🌟", "⚡"],
        ["🧠", "💡", "🔮", "🚀", "🌊", "🍀", "🎯", "🐳"],
    ]

    var body: some View {
        CompatNavigationStack {
            VStack(spacing: 20) {
                // Live preview at the size the chat header actually uses, so
                // the user judges the glyph at its real scale rather than at
                // whatever the field happens to render.
                // Same circular treatment as the settings card, so the preview
                // shows what the icon will actually look like in place.
                SoulIconView(icon: draft, size: SoulIconImage.renderPoints)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.secondary.opacity(0.12)))
                    .padding(.top, 8)

                ForEach(Array(Self.suggestions.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 10) {
                        ForEach(row, id: \.self) { emoji in
                            Button {
                                // Tap fills the field AND becomes the value —
                                // "点击和自动填入".
                                draft = emoji
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 28))
                                    .frame(width: 38, height: 38)
                                    .background(
                                        Circle().fill(draft == emoji
                                                      ? Color.accentColor.opacity(0.22)
                                                      : Color.secondary.opacity(0.10))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                TextField(AppLocalized("✨"), text: $draft)
                    .font(.system(size: 28))
                    .multilineTextAlignment(.center)
                    .frame(height: 52)
                    .compatBackground(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    // Every keystroke is normalized to a single emoji: typing
                    // a second one REPLACES the first, and non-emoji input is
                    // dropped outright rather than rejected later with an
                    // error the user has to read.
                    .onChange(of: draft) { newValue in
                        let cleaned = Self.normalize(newValue, previous: draft)
                        if cleaned != newValue { draft = cleaned }
                    }

                Text(AppLocalized("Tap a suggestion or type one emoji. These render the same on iOS and Android."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .navigationTitle(LKey("Choose Emoji"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Set")) {
                        onPick(draft)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(draft.isEmpty)
                }
            }
        }
        .compatDetents([.height(380)])
    }

    /// Keep at most one emoji, preferring whatever the user just added.
    ///
    /// Works on `Character` (grapheme clusters) so a flag or ZWJ sequence —
    /// several scalars rendering as one glyph — survives as a single unit
    /// instead of being sliced apart.
    static func normalize(_ input: String, previous: String) -> String {
        let emoji = input.filter(\.isEmojiGlyph)
        guard let last = emoji.last else { return "" }
        // Taking the LAST emoji is what makes a second keystroke replace the
        // first rather than being ignored.
        return String(last)
    }
}

/// [T-soul-custom-icon] The icon picker's presentation chain, lifted out of
/// `SoulSettingsView.body`.
///
/// Not a style choice: inlining these four presentation modifiers pushed the
/// `body` expression past what the type-checker will solve ("unable to
/// type-check this expression in reasonable time"). A ViewModifier gives the
/// solver a fresh, small expression to work on.
private struct SoulIconEditing: ViewModifier {
    @Binding var icon: String
    @Binding var showEmojiPrompt: Bool
    @Binding var emojiDraft: String
    @Binding var showPhotoPicker: Bool
    @Binding var photoItem: CompatPhotoItem?
    @Binding var iconError: String?

    func body(content: Content) -> some View {
        content
            // A sheet, not an alert: an alert body only takes text fields and
            // buttons, so the suggestion grid could not live in one.
            .sheet(isPresented: $showEmojiPrompt) {
                SoulEmojiPickerSheet(draft: $emojiDraft) { chosen in
                    icon = chosen
                }
            }
            .compatPhotoPicker(isPresented: $showPhotoPicker, selection: $photoItem,
                          matching: .images, photoLibrary: .shared())
            // Single-parameter form: the two-parameter `onChange` is iOS 17+,
            // and this target still deploys lower.
            .onChange(of: photoItem) { newItem in
                guard let newItem else { return }
                Task { await applyPickedImage(newItem) }
            }
            .compatAlert(AppLocalized("Can't use that image"),
                   isPresented: Binding(get: { iconError != nil },
                                        set: { if !$0 { iconError = nil } }),
                message: iconError ?? "") {

                CompatAlertAction(AppLocalized("OK"), role: .cancel) {
                    iconError = nil 
                }
            }
    }

    /// Accept exactly one emoji.
    ///
    /// Counting `Character`s (grapheme clusters), not scalars, so a flag or a
    /// skin-toned/ZWJ emoji — several scalars rendering as one glyph — counts
    /// as one. Empty input clears back to the default rather than storing a
    /// blank.
    private func applyEmojiDraft() {
        let trimmed = emojiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { icon = ""; return }
        guard trimmed.count == 1 else {
            iconError = AppLocalized("Please enter exactly one emoji.")
            return
        }
        icon = trimmed
    }

    /// Load, validate and normalize a picked photo into the stored form.
    private func applyPickedImage(_ item: CompatPhotoItem) async {
        defer { photoItem = nil }
        guard let data = await item.loadData(),
              let image = UIImage(data: data) else {
            await MainActor.run { iconError = AppLocalized("That image couldn't be read.") }
            return
        }
        // [T-soul-icon-opaque-rounded] Opaque images are accepted now — the
        // transparency requirement was a presentation concern and moved to
        // `SoulIconView`, which clips every image to a rounded rectangle. Only
        // an undecodable image is refused here, so this path and the
        // `minis-config` path apply exactly the same rule.
        switch SoulIconImage.encode(image) {
        case .success(let uri):
            await MainActor.run { icon = uri }
        case .failure:
            await MainActor.run {
                iconError = AppLocalized("That image couldn't be read.")
            }
        }
    }
}
