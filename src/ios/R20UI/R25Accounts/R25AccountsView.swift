import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct R25AccountsView: View {
    @State private var accounts: [R25Account] = []
    @State private var region: R25Region = .cn
    @State private var newUID = ""
    @State private var newLabel = ""
    @State private var newKey = ""
    @State private var pendingDelete: R25Account?
    @State private var confirmingDelete = false
    @State private var writingAccounts = false
    @State private var status: String?

    @State private var catalogs: [String: [LLMModel]] = [:]
    @State private var modelSelections: [String: Set<String>] = [:]
    @State private var manualModelIDs: [String: String] = [:]
    @State private var balances: [String: String] = [:]
    @State private var busyAccounts: Set<String> = []

    @State private var choosingImport = false
    @State private var readingImport = false
    @State private var showImportPreview = false
    @State private var imported: [R25Account] = []
    @State private var importPreview: R25Transfer.ImportPreview?
    @State private var importSelection: Set<String> = []
    @State private var importError: String?

    @State private var choosingExport = false
    @State private var confirmingExport = false
    @State private var exporting = false
    @State private var exportSelection: Set<String> = []
    @State private var exportDocument: R25AccountsExportDocument?
    @State private var exportError: String?

    private var exportable: [R25Account] {
        accounts.filter { account in
            !account.isAPIKey && account.transferDomain.flatMap(R25Transfer.region(ofDomain:)) == account.region
        }
    }

    var body: some View {
        Form {
            if let status { Section { Text(status).font(.footnote) } }
            if accounts.isEmpty {
                Section(AppLocalized("Accounts")) {
                    Text(AppLocalized("No accounts added on this device.")).foregroundStyle(.secondary)
                }
            }
            ForEach(R25Region.allCases, id: \.self) { region in
                ForEach(accounts.filter { $0.region == region }) { account in accountSection(account) }
            }
            addKeySection
            transferSection
        }
        .navigationTitle(AppLocalized("WorkBuddy Accounts"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() } // Local Keychain only.
        .fileImporter(isPresented: $choosingImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            acceptImport(result)
        }
        .sheet(isPresented: $showImportPreview, onDismiss: clearImport) { importSheet }
        .sheet(isPresented: $choosingExport, onDismiss: presentExportIfPrepared) { exportSheet }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json, defaultFilename: "workbuddy-accounts") { result in
            switch result {
            case .success: status = AppLocalized("Plaintext account export completed. Keep the file secure.")
            case .failure: status = AppLocalized("The export file could not be saved.")
            }
            exportDocument = nil
        }
        .onChange(of: exporting) { isPresented in if !isPresented { exportDocument = nil } }
        .alert(AppLocalized("Delete this account from this device?"), isPresented: $confirmingDelete, presenting: pendingDelete) { account in
            Button(AppLocalized("Delete account"), role: .destructive) { deleteAccount(account) }
            Button(AppLocalized("Cancel"), role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text(AppLocalized("This also removes the models associated with this account from the main list."))
        }
    }

    private var addKeySection: some View {
        Section {
            Picker(AppLocalized("Region"), selection: $region) {
                ForEach(R25Region.allCases, id: \.self) { Text(regionTitle($0)).tag($0) }
            }
            if let portal = URL(string: region == .cn ? "https://www.workbuddy.cn/profile/keys" : "https://www.workbuddy.ai/profile/keys") {
                Link(destination: portal) {
                    Label(R20UIStrings.text("前往官网管理 API Key", "Manage API keys on the official site"), systemImage: "safari")
                }
            }
            TextField(AppLocalized("Local account ID"), text: $newUID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField(AppLocalized("Display label (optional)"), text: $newLabel)
            SecureField(AppLocalized("API key"), text: $newKey)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(AppLocalized("Add account"), action: addAccount)
                .disabled(writingAccounts || !R25Account.validUID(R25Account.normalizedUID(newUID)) || !R25Account.validToken(trimmed(newKey)))
        } header: {
            Text(AppLocalized("Add API key"))
        } footer: {
            Text(AppLocalized("Choose a local account ID, not a secret. Keys stay on this device and are never exported. Saving does not contact the service."))
        }
    }

    private var transferSection: some View {
        Section {
            Button { choosingImport = true } label: {
                Label(AppLocalized("Import account JSON"), systemImage: "square.and.arrow.down")
            }
            .disabled(readingImport || writingAccounts)
            if readingImport { ProgressView(AppLocalized("Reading account file…")) }
            Button {
                exportSelection = []
                exportError = nil
                choosingExport = true
            } label: {
                Label(AppLocalized("Select accounts to export"), systemImage: "square.and.arrow.up")
            }
            .disabled(exportable.isEmpty || readingImport || writingAccounts)
        } header: {
            Text(AppLocalized("Account transfer"))
        } footer: {
            Text(AppLocalized("Existing accounts are never overwritten. Exports contain plaintext credentials for the selected transfer accounts only."))
        }
    }

    private func accountSection(_ account: R25Account) -> some View {
        Section {
            LabeledContent(AppLocalized("Authorization"), value: authorization(account.expiresAt))
            LabeledContent(AppLocalized("Balance"), value: account.isAPIKey ? AppLocalized("Not supported for API keys") : (balances[account.id] ?? AppLocalized("Not checked")))
            Button(AppLocalized("Refresh model catalog")) { Task { await refreshCatalog(account) } }
                .disabled(busyAccounts.contains(account.id) || writingAccounts)
            if !account.isAPIKey {
                Button(AppLocalized("Check balance")) { Task { await refreshBalance(account) } }
                    .disabled(busyAccounts.contains(account.id) || writingAccounts)
            }
            if busyAccounts.contains(account.id) { ProgressView() }
            catalogRows(account)
            HStack {
                TextField(AppLocalized("Model ID"), text: Binding(
                    get: { manualModelIDs[account.id, default: ""] },
                    set: { manualModelIDs[account.id] = $0 }
                ))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(AppLocalized("Add model")) { addManualModel(account, rawID: manualModelIDs[account.id, default: ""]) }
                    .buttonStyle(.borderless)
                    .disabled(writingAccounts || trimmed(manualModelIDs[account.id, default: ""]).isEmpty)
            }
            Button(AppLocalized("Delete account"), role: .destructive) {
                pendingDelete = account
                confirmingDelete = true
            }
            .disabled(writingAccounts || busyAccounts.contains(account.id))
        } header: {
            Text(regionTitle(account.region) + " · " + safeLabel(account))
        } footer: {
            Text(AppLocalized("Only refresh and balance actions contact the service. Manage published models in the provider settings."))
        }
    }

    @ViewBuilder private func catalogRows(_ account: R25Account) -> some View {
        let catalog = catalogs[account.id, default: []]
        if !catalog.isEmpty {
            ForEach(catalog) { model in
                Toggle(isOn: selectionBinding(model.id, selection: Binding(
                    get: { modelSelections[account.id, default: []] },
                    set: { modelSelections[account.id] = $0 }
                ))) {
                    VStack(alignment: .leading) {
                        Text(model.displayName)
                        if model.displayName != model.id { Text(model.id).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            Button(AppLocalized("Add selected models to main list")) { publishModels(account) }
                .disabled(writingAccounts || modelSelections[account.id, default: []].isEmpty)
        }
    }

    private var importSheet: some View {
        NavigationStack {
            List {
                if let preview = importPreview {
                    Section {
                        LabeledContent(AppLocalized("Duplicates within the file"), value: String(preview.duplicates))
                        LabeledContent(AppLocalized("Unsupported records"), value: String(preview.skipped))
                        if preview.accounts.isEmpty { Text(AppLocalized("No accounts found in the file.")) }
                        if let importError { Text(importError).foregroundStyle(.red) }
                    } footer: {
                        Text(AppLocalized("Select accounts to import. Existing accounts will not be replaced."))
                    }
                    ForEach(R25Region.allCases, id: \.self) { region in
                        let rows = preview.accounts.filter { $0.region == region }
                        if !rows.isEmpty {
                            Section(regionTitle(region)) {
                                ForEach(rows) { row in
                                    Toggle(isOn: selectionBinding(row.id, selection: $importSelection)) {
                                        VStack(alignment: .leading) {
                                            Text(row.label)
                                            Text(row.replacesExisting ? AppLocalized("Already on this device — skipped") : authorization(row.expiresAt))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .disabled(row.replacesExisting || writingAccounts)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(AppLocalized("Review account import"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { showImportPreview = false }.disabled(writingAccounts)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Import"), action: commitImport).disabled(importSelection.isEmpty || writingAccounts)
                }
            }
        }
        .interactiveDismissDisabled(writingAccounts)
    }

    private var exportSheet: some View {
        NavigationStack {
            List {
                Section {
                    Label(AppLocalized("This JSON contains unencrypted access and refresh tokens. Anyone with the file may use these accounts. Do not share it or save it to a shared location. Delete it when the transfer is complete."), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    if let exportError { Text(exportError).foregroundStyle(.red) }
                }
                ForEach(R25Region.allCases, id: \.self) { region in
                    let rows = exportable.filter { $0.region == region }
                    if !rows.isEmpty {
                        Section(regionTitle(region)) {
                            ForEach(rows) { account in
                                Toggle(safeLabel(account), isOn: selectionBinding(account.id, selection: $exportSelection))
                            }
                        }
                    }
                }
            }
            .navigationTitle(AppLocalized("Select accounts to export"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(AppLocalized("Cancel")) { choosingExport = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Export")) { confirmingExport = true }.disabled(exportSelection.isEmpty)
                }
            }
            .alert(AppLocalized("Export plaintext credentials?"), isPresented: $confirmingExport) {
                Button(AppLocalized("Cancel"), role: .cancel) {}
                Button(AppLocalized("Continue to Save"), role: .destructive, action: prepareExport)
            } message: {
                Text(AppLocalized("Only the selected migration accounts are included. The file is not encrypted and must be kept private."))
            }
        }
    }

    private func reload() async {
        do { accounts = try await R25Vault.shared.accounts() }
        catch { status = AppLocalized("Could not read local accounts. Unlock this device and try again.") }
    }

    private func addAccount() {
        let uid = R25Account.normalizedUID(newUID)
        let key = trimmed(newKey)
        guard !writingAccounts, R25Account.validUID(uid), R25Account.validToken(key) else { return }
        let scalars = trimmed(newLabel).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }.prefix(64)
        let label = String(String.UnicodeScalarView(Array(scalars)))
        guard !uid.contains(key), !label.contains(key) else {
            status = AppLocalized("Do not put the API key in the account ID or display label.")
            return
        }
        let account = R25Account(region: region, uid: uid, label: label, accessToken: key, refreshToken: nil, expiresAt: nil, isAPIKey: true)
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                let count = try await R25Vault.shared.insertNew([account])
                if count == 0 {
                    status = AppLocalized("An account with this ID already exists in this region. It was not changed.")
                    return
                }
                newUID = ""
                newLabel = ""
                newKey = ""
                status = AppLocalized("Account saved on this device.")
                await reload()
            } catch { status = AppLocalized("Account could not be saved. Existing accounts were not changed.") }
        }
    }

    private func acceptImport(_ result: Result<[URL], Error>) {
        guard !readingImport, !writingAccounts else { return }
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result { status = AppLocalized("Could not open the account file.") }
            return
        }
        readingImport = true
        clearImport()
        Task {
            defer { readingImport = false }
            do {
                let existing = try await R25Vault.shared.accounts()
                let (candidates, preview) = try await Task.detached(priority: .userInitiated) {
                    try R25AccountsImportFile.read(url, existing: existing)
                }.value
                imported = candidates
                importPreview = preview
                showImportPreview = true
            } catch R25Transfer.Failure.fileTooLarge {
                status = AppLocalized("The account file is larger than 4 MiB.")
            } catch is R25Vault.Failure {
                status = AppLocalized("Could not read local accounts. No account was imported.")
            } catch {
                status = AppLocalized("Could not preview this account file. No account was imported.")
            }
        }
    }

    private func commitImport() {
        guard !writingAccounts, let importPreview else { return }
        let allowed = Set(importPreview.accounts.filter { !$0.replacesExisting }.map(\.id))
        let selected = imported.filter { allowed.contains($0.id) && importSelection.contains($0.id) }
        guard !selected.isEmpty else { return }
        writingAccounts = true
        importError = nil
        Task {
            defer { writingAccounts = false }
            do {
                let count = try await R25Vault.shared.insertNew(selected)
                status = count == 0
                    ? AppLocalized("No accounts imported. The selected accounts already exist.")
                    : AppLocalized("Accounts imported:") + " \(count)/\(selected.count). " + AppLocalized("Existing accounts were preserved.")
                showImportPreview = false
                await reload()
            } catch { importError = AppLocalized("Import could not be saved. Existing accounts were not changed. Try again.") }
        }
    }

    private func clearImport() {
        imported = []
        importPreview = nil
        importSelection = []
        importError = nil
    }

    private func prepareExport() {
        let selected = exportable.filter { exportSelection.contains($0.id) }
        guard !selected.isEmpty else { return }
        do {
            exportDocument = R25AccountsExportDocument(data: try R25Transfer.encode(selected))
            choosingExport = false
        } catch { exportError = AppLocalized("Could not prepare the export. No file was written.") }
    }

    private func presentExportIfPrepared() {
        exportSelection = []
        exportError = nil
        if exportDocument != nil { exporting = true }
    }

    private func deleteAccount(_ account: R25Account) {
        pendingDelete = nil
        guard !writingAccounts, !busyAccounts.contains(account.id) else { return }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                try await R25Vault.shared.remove(id: account.id)
                R25Buddy.forget(account)
                catalogs[account.id] = nil
                modelSelections[account.id] = nil
                manualModelIDs[account.id] = nil
                balances[account.id] = nil
                status = AppLocalized("Account deleted from this device.")
                await reload()
            } catch { status = AppLocalized("Account could not be deleted. Existing accounts were not changed.") }
        }
    }

    private func refreshCatalog(_ account: R25Account) async {
        guard !writingAccounts, busyAccounts.insert(account.id).inserted else { return }
        defer { busyAccounts.remove(account.id) }
        do {
            var seen: Set<String> = []
            let fetched = try await R25Buddy.catalog(account)
            let safe = fetched.filter { model in
                validModelID(model.id) && !containsCredential(model.id, of: account)
                    && !containsCredential(model.displayName, of: account) && seen.insert(model.id).inserted
            }
            guard !safe.isEmpty else { throw R25Buddy.Failure.noModels }
            catalogs[account.id] = safe
            modelSelections[account.id] = modelSelections[account.id, default: []].intersection(safe.map(\.id))
            status = AppLocalized("Model catalog updated. Choose the models you want to add.")
        } catch { status = serviceError(error, fallback: AppLocalized("Could not refresh the model catalog. You can add a model ID manually.")) }
    }

    private func refreshBalance(_ account: R25Account) async {
        guard !account.isAPIKey, !writingAccounts, busyAccounts.insert(account.id).inserted else { return }
        defer { busyAccounts.remove(account.id) }
        do {
            let value = try await R25Buddy.balance(account)
            balances[account.id] = value == "—" || containsCredential(value, of: account) ? AppLocalized("Unavailable") : value
        } catch {
            balances[account.id] = AppLocalized("Unavailable")
            status = serviceError(error, fallback: AppLocalized("Could not check balance. Try again later."))
        }
    }

    private func publishModels(_ account: R25Account) {
        guard !writingAccounts else { return }
        let chosen = catalogs[account.id, default: []].filter { modelSelections[account.id, default: []].contains($0.id) }
        guard !chosen.isEmpty else { return }
        R25Buddy.install(account, models: chosen)
        modelSelections[account.id] = []
        status = AppLocalized("Selected models were added. Existing models were not replaced.")
    }

    private func addManualModel(_ account: R25Account, rawID: String) {
        guard !writingAccounts else { return }
        let id = trimmed(rawID)
        guard validModelID(id), !containsCredential(id, of: account) else {
            status = AppLocalized("Enter a valid model ID, not a credential.")
            return
        }
        let model = LLMModel(id: id, displayName: id, provider: "OpenAI", modalityOverride: [.textInput, .textOutput])
        R25Buddy.install(account, models: [model])
        manualModelIDs[account.id] = nil
        status = AppLocalized("Model saved to the main list. Existing models were not replaced.")
    }

    private func serviceError(_ error: Error, fallback: String) -> String {
        // Map known cases only. Transport/decoding errors may contain URLs or response text.
        guard let failure = error as? R25Buddy.Failure else { return fallback }
        switch failure {
        case .expired: return AppLocalized("Authorization has expired.")
        case .rejected: return AppLocalized("The service denied access. Check your authorization and plan.")
        case .unsupported: return AppLocalized("This operation is not supported for this account.")
        default: return fallback
        }
    }

    private func validModelID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }
    }

    private func selectionBinding(_ id: String, selection: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(id) }, set: { isSelected in
            if isSelected { selection.wrappedValue.insert(id) } else { selection.wrappedValue.remove(id) }
        })
    }

    private func containsCredential(_ value: String, of account: R25Account) -> Bool {
        [account.accessToken, account.refreshToken].compactMap { $0 }.contains { !$0.isEmpty && value.contains($0) }
    }

    private func safeLabel(_ account: R25Account) -> String {
        let fallback = account.isAPIKey ? AppLocalized("API key") : AppLocalized("Migrated account")
        let name = account.label
        let safe = !name.isEmpty && name != account.uid && !containsCredential(name, of: account) ? name : fallback
        return safe + " · " + String(account.id.prefix(8))
    }

    private func authorization(_ expiresAt: Date?) -> String {
        guard let expiresAt else { return AppLocalized("Saved locally — not verified") }
        if expiresAt <= Date() { return AppLocalized("Expired") }
        return AppLocalized("Expires:") + " " + expiresAt.formatted(date: .abbreviated, time: .shortened)
    }

    private func regionTitle(_ region: R25Region) -> String {
        region == .cn ? AppLocalized("China mainland") : AppLocalized("Global")
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum R25AccountsImportFile {
    // Called on a detached task. Copy at most the transfer limit plus one sentinel byte.
    static func read(_ url: URL, existing: [R25Account]) throws -> ([R25Account], R25Transfer.ImportPreview) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = R25Transfer.maximumFileBytes
        var data = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw R25Transfer.Failure.fileTooLarge }
        }
        let preview = try R25Transfer.inspectImport(data, existing: existing)
        let newIDs = Set(preview.accounts.filter { !$0.replacesExisting }.map(\.id))
        return (try R25Transfer.decode(data).filter { !$0.isAPIKey && newIDs.contains($0.id) }, preview)
    }
}

private struct R25AccountsExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw R25Transfer.Failure.invalidDocument }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
