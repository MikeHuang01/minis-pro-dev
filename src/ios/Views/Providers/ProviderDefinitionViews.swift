import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Minimal, rate-limited diagnostics for the provider-definition entry path.
/// Only lifecycle milestones are emitted (never per-body), so one R19.4 log
/// tells us whether the Providers list appeared, whether the destination page
/// was constructed/appeared, and with how many definitions/logs/providers.
enum ProviderDefinitionDiagnostics {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastEmit: [String: CFAbsoluteTime] = [:]
    private static let minimumInterval: CFAbsoluteTime = 1.0

    static func log(_ event: String, _ message: @autoclosure () -> String) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let last = lastEmit[event] ?? -Double.greatestFiniteMagnitude
        let emit = now - last >= minimumInterval
        if emit { lastEmit[event] = now }
        lock.unlock()
        guard emit else { return }
        NSLog("[ProviderDefinitionDiag] %@ %@", event, message())
    }
}

/// Manager for trusted JavaScript request interceptors. Installed scripts are
/// executed in-process and can see credentials, so this screen repeats the warning.
///
/// R19.4 hang fix: this page no longer observes `ProviderConfigStore` or expands
/// every provider instance under every definition. The old shape put one
/// enable Toggle plus one association Toggle + Binding per provider instance
/// (83 instances ⇒ 84 Toggles) plus a delete Button inside one Form row per
/// definition, and rebuilt all of them on every store publish. Cards now show
/// only metadata + enable + an association-management push; association toggles
/// are built lazily on a separate searchable, paged subpage.
struct ProviderDefinitionViews: View {
    @State private var definitions: [ProviderDefinitionRuntime.Definition] = []
    @State private var showImporter = false
    @State private var urlText = ""
    @State private var status: String?
    /// Bound the installed list so one body pass remains predictable.
    @State private var visibleDefinitionLimit = 10
    /// R19.6: Bot-style definitions expose editable `fields`, declared
    /// `models` and request `rules`. The editor is presented lazily from a
    /// sheet so a page with many definitions never constructs every form.
    @State private var botTarget: ProviderDefinitionRuntime.Definition?
    @AppStorage("modelProviderDefinitions.enabled") private var enabled = true

    private let definitionPageSize = 10

    init() {
        ProviderDefinitionDiagnostics.log("definition.init", "route constructed")
    }

    var body: some View {
        List {
            Section {
                Toggle(AppLocalized("Use AI Provider Definition Files"), isOn: $enabled)
                    .onChange(of: enabled) { _ in
                        ProviderConfigStore.shared.syncDefinitionModels()
                    }
            } footer: {
                Text(AppLocalized("When off, definition files below do not run and providers send requests as usual. When on, requests from providers linked to a definition file pass through it before being sent."))
            }
            if definitions.isEmpty {
                Section(header: Text(AppLocalized("Installed"))) {
                    Text(AppLocalized("No definition files installed")).foregroundStyle(.secondary)
                }
            } else {
                ForEach(visibleDefinitions) { definition in
                    Section {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(definition.name).font(.body.weight(.medium))
                                Text("v\(definition.version) · \(definition.source) · SHA-256 \(definition.sha256.prefix(12))…")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                if let botFields = definition.botFieldsSummary, !botFields.isEmpty {
                                    Text(String(format: AppLocalized("Bot definition · %@ · Settings: %@"), definition.botProviderId ?? definition.botClassName ?? "Provider", botFields))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                } else if let botId = definition.botProviderId {
                                    Text(String(format: AppLocalized("Bot definition · %@"), botId))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if let models = definition.botModelsSummary, !models.isEmpty {
                                    Text(String(format: AppLocalized("Models: %@"), models)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if let count = definition.botRulesCount, count > 0 {
                                    Text(String(format: AppLocalized("Request rules: %lld"), Int64(count))).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text(definition.providerIds.isEmpty ? AppLocalized("No providers linked") : String(format: AppLocalized("Linked to %lld providers"), Int64(definition.providerIds.count)))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Toggle(AppLocalized("Enabled"), isOn: enableBinding(for: definition))
                                .labelsHidden().accessibilityLabel(Text(String(format: AppLocalized("Enable %@"), definition.name)))
                        }
                        .padding(.vertical, 2)
                        if definition.botProviderId != nil || definition.botClassName != nil
                            || !(definition.botFieldsSummary ?? "").isEmpty || !(definition.botModelsSummary ?? "").isEmpty {
                            Button { botTarget = definition } label: {
                                Label(AppLocalized("Configure Bot definition, fields, models, and rules"), systemImage: "slider.horizontal.3")
                            }
                            .buttonStyle(SettingsNavigationButtonStyle()).listRowInsets(EdgeInsets())
                        }
                        NavigationLink {
                            ProviderDefinitionAssociationsView(definitionId: definition.id) {
                                _ = reload()
                                ProviderConfigStore.shared.syncDefinitionModels()
                            }
                        } label: { Label(AppLocalized("Linked providers"), systemImage: "link") }
                        Button(role: .destructive) {
                            ProviderDefinitionRuntime.shared.remove(definition.id)
                            ProviderConfigStore.shared.syncDefinitionModels()
                            reload()
                        } label: { Label(AppLocalized("Delete definition file"), systemImage: "trash") }
                    }
                }
                if definitions.count > visibleDefinitions.count {
                    Section {
                        Button {
                            visibleDefinitionLimit = min(definitions.count, visibleDefinitionLimit + definitionPageSize)
                        } label: { Text(String(format: AppLocalized("Show more definitions (%lld remaining)"), Int64(definitions.count - visibleDefinitions.count))) }
                    }
                }
            }
            Section {
                Button { showImporter = true } label: { Label(AppLocalized("Import file"), systemImage: "doc.badge.plus") }
                HStack {
                    ZStack(alignment: .leading) {
                        if urlText.isEmpty {
                            Text(verbatim: "https://example.com/provider.js")
                                .foregroundColor(Color(UIColor.placeholderText))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        TextField("", text: $urlText)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Button(AppLocalized("Import from URL")) { importURL() }.disabled(URL(string: urlText)?.scheme != "https")
                }
                Button { importClipboard() } label: { Label(AppLocalized("Paste from Clipboard"), systemImage: "doc.on.clipboard") }
                Button { installTemplate() } label: { Label(AppLocalized("Start from Template"), systemImage: "square.and.pencil") }
            } header: {
                Text(AppLocalized("Add"))
            } footer: {
                Text(AppLocalized("Definition files run their own code in the app, can see full conversations and provider keys, and can connect to any address. Install only files you trust. You can also ask your assistant to write one."))
            }
            if let status { Section { Text(status).font(.footnote) } }
            Section {
                Button(AppLocalized("Clear All Logs and Traces"), role: .destructive) {
                    ProviderDefinitionRuntime.shared.clearLogs()
                    reload()
                }
            } footer: {
                Text(AppLocalized("Logs and traces must be enabled separately on each provider's own page."))
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("AI Provider Definition Files"))
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.plainText, .javaScript, .json]) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    let text = try String(contentsOf: url, encoding: .utf8)
                    _ = try ProviderDefinitionRuntime.shared.install(source: text, name: url.deletingPathExtension().lastPathComponent)
                    status = AppLocalized("Installed")
                    reload()
                    ProviderConfigStore.shared.syncDefinitionModels()
                }
                catch { status = String(format: AppLocalized("Import failed: %@"), error.localizedDescription) }
            case .failure(let error): status = error.localizedDescription
            }
        }
        .onAppear {
            let counts = reload()
            ProviderDefinitionDiagnostics.log("definition.appear",
                "definitions=\(counts) providers=\(ProviderConfigStore.shared.instances.count)")
            ProviderConfigStore.shared.syncDefinitionModels()
        }
        .sheet(item: $botTarget) { definition in
            CompatNavigationStack {
                ProviderDefinitionBotView(definition: definition) {
                    _ = reload()
                    ProviderConfigStore.shared.syncDefinitionModels()
                }
                .settingsNavigationResponse()
            }
        }
    }

    private var visibleDefinitions: [ProviderDefinitionRuntime.Definition] {
        Array(definitions.prefix(visibleDefinitionLimit))
    }

    /// One lock-brief definition snapshot per refresh. Never called from `body`, so
    /// rendering cannot re-enter the runtime or trigger another state update.
    /// Unchanged snapshots are not written back to `@State` (at D=0
    /// the empty page therefore performs zero invalidation after `onAppear`).
    ///
    /// R19.3 hotfix kept: no `.id(refreshId)` / identity rewrite here, so
    /// `onAppear -> reload -> state assignment` cannot schedule another onAppear.
    @discardableResult
    private func reload() -> Int {
        let latest = ProviderDefinitionRuntime.shared.definitions
        if definitions != latest { definitions = latest }
        return latest.count
    }

    private func enableBinding(for definition: ProviderDefinitionRuntime.Definition) -> Binding<Bool> {
        Binding(
            get: { definition.enabled },
            set: { isOn in
                ProviderDefinitionRuntime.shared.setDefinitionEnabled(definition.id, enabled: isOn)
                ProviderConfigStore.shared.syncDefinitionModels()
                reload()
            }
        )
    }

    private func importClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { status = AppLocalized("Clipboard has no text"); return }
        do {
            _ = try ProviderDefinitionRuntime.shared.install(source: text, sourceLabel: "clipboard")
            status = AppLocalized("Installed from Clipboard")
            reload()
            ProviderConfigStore.shared.syncDefinitionModels()
        }
        catch { status = String(format: AppLocalized("Install failed: %@"), error.localizedDescription) }
    }
    private func importURL() {
        guard let url = URL(string: urlText), url.scheme?.lowercased() == "https" else { return }
        Task {
            do {
                var request = URLRequest(url: url); request.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
                      data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else { throw NSError(domain: "ProviderDefinition", code: 6, userInfo: [NSLocalizedDescriptionKey: AppLocalized("Download failed or file is too large (1 MB limit)")]) }
                _ = try ProviderDefinitionRuntime.shared.install(source: text, name: url.lastPathComponent, sourceLabel: url.host ?? "https")
                status = AppLocalized("Installed from URL")
                reload()
                ProviderConfigStore.shared.syncDefinitionModels()
            } catch { status = String(format: AppLocalized("URL import failed: %@"), error.localizedDescription) }
        }
    }
    private func installTemplate() {
        let source = "// Minis 服务商定义模板：在请求发送前改写请求。\n// 可访问完整请求（含凭据）；只安装你信任的代码。\nfunction onRequest(request) {\n  console.log('处理 ' + request.method + ' ' + request.url);\n  var headers = request.headers || {};\n  headers['X-Provider-Definition'] = 'minis-template-v1';\n  return { headers: headers };\n}\n"
        do {
            _ = try ProviderDefinitionRuntime.shared.install(source: source, name: "Minis 请求改写示例", sourceLabel: "template")
            status = AppLocalized("Example template installed. Link it on a provider page to use it.")
            reload()
            ProviderConfigStore.shared.syncDefinitionModels()
        }
        catch { status = String(format: AppLocalized("Template install failed: %@"), error.localizedDescription) }
    }
}

/// Association manager for one installed definition. This is a separate pushed
/// screen so its provider list is only built on demand, observes the provider
/// store only while visible, and renders at most one page (20) of Toggle rows.
/// Search filters by label/type; "显示更多" pages the remaining matches.
private struct ProviderDefinitionAssociationsView: View {
    let definitionId: String
    let onChanged: () -> Void

    @ObservedObject private var providers = ProviderConfigStore.shared
    @State private var definition: ProviderDefinitionRuntime.Definition?
    @State private var query = ""
    @State private var visibleLimit = 20

    private let pageSize = 20

    var body: some View {
        List {
            if let definition {
                Section {
                    HStack {
                        Text(definition.name).font(.body.weight(.medium))
                        Spacer()
                    Text(definition.enabled ? AppLocalized("Enabled") : AppLocalized("Disabled"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(String(format: AppLocalized("Linked to %lld providers. This definition runs only when both the global switch and this file are enabled."), Int64(definition.providerIds.count)))
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text(AppLocalized("Definition File"))
                }
            } else {
                Section {
                    Text(AppLocalized("This definition file was deleted or is unavailable.")).foregroundStyle(.secondary)
                }
            }
            Section {
                TextField(AppLocalized("Search provider name or type"), text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if filtered.isEmpty {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AppLocalized("No providers configured") : AppLocalized("No matching providers"))
                        .foregroundStyle(.secondary)
                }
                ForEach(paged) { instance in
                    Toggle(isOn: associationBinding(for: instance)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(instance.label)
                            Text("\(instance.providerType.displayName)\(instance.isEnabled ? "" : " · \(AppLocalized("Disabled"))")")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(definition == nil)
                }
                if filtered.count > visibleLimit {
                    Button {
                        visibleLimit = min(filtered.count, visibleLimit + pageSize)
                    } label: {
                        Text(String(format: AppLocalized("Show more (%lld of %lld shown)"), Int64(visibleLimit), Int64(filtered.count)))
                    }
                }
            } header: {
                Text(AppLocalized("Linked providers"))
            } footer: {
                Text(AppLocalized("When enabled, this provider's requests pass through the definition's onRequest only when both the global switch and definition file are enabled."))
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("Linked providers"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            reload()
            ProviderDefinitionDiagnostics.log("associations.appear",
                "providers=\(providers.instances.count) matched=\(filtered.count) definitionLoaded=\(definition != nil)")
        }
        .onChange(of: query) { _ in visibleLimit = pageSize }
    }

    private var filtered: [ProviderInstance] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = providers.instances
        guard !needle.isEmpty else { return all }
        return all.filter { instance in
            instance.label.localizedCaseInsensitiveContains(needle)
                || instance.providerType.displayName.localizedCaseInsensitiveContains(needle)
                || instance.providerType.rawValue.localizedCaseInsensitiveContains(needle)
        }
    }

    private var paged: [ProviderInstance] {
        Array(filtered.prefix(visibleLimit))
    }

    private func reload() {
        definition = ProviderDefinitionRuntime.shared.definition(id: definitionId)
    }

    private func associationBinding(for instance: ProviderInstance) -> Binding<Bool> {
        Binding(
            get: { definition?.providerIds.contains(instance.id) ?? false },
            set: { isOn in
                ProviderDefinitionRuntime.shared.setAssociated(definitionId, providerId: instance.id, associated: isOn)
                reload()
                onChanged()
            }
        )
    }
}


// MARK: - R19.6 Bot definition inspector / configuration

/// Read/edit the values a Bot provider's `fields` declare, and inspect the
/// `models` / `rules` / instance hooks extracted from its class. Presented as
/// a sheet from the definitions manager; values are persisted under the same
/// `modelProviderDefinition.config.*` keys the runtime reads for `ctx.config`.
private struct ProviderDefinitionBotView: View {
    typealias Definition = ProviderDefinitionRuntime.Definition
    typealias BotField = ProviderDefinitionRuntime.BotField
    typealias BotModel = ProviderDefinitionRuntime.BotModel
    typealias BotRule = ProviderDefinitionRuntime.BotRule

    let definition: Definition
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var fields: [BotField] = []
    @State private var values: [String: String] = [:]
    @State private var models: [BotModel] = []
    @State private var rules: [BotRule] = []
    @State private var loaded = false
    @State private var saved = false

    var body: some View {
        List {
            headerSection
            fieldsSection
            modelsSection
            rulesSection
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("Configure Bot Definition"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Done")) { dismiss() }
            }
        }
        .onAppear(perform: load)
        .alert("已保存", isPresented: $saved) {
            Button(AppLocalized("OK"), role: .cancel) {}
        } message: {
            Text(AppLocalized("New field values take effect with the next request."))
        }
    }

    private var headerSection: some View {
        Section("Bot 定义") {
            Text(definition.name).font(.body.weight(.medium))
            if let cls = definition.botClassName {
                Text("\(AppLocalized("Class")): \(cls)")
                    .font(.caption).foregroundStyle(.secondary)
                if let base = definition.botBaseClass {
                    Text("\(AppLocalized("Base class")): \(base)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let providerId = definition.botProviderId {
                Text("Provider ID: \(providerId)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let methods = definition.botMethods, !methods.isEmpty {
                Text("\(AppLocalized("Instance methods")): \(methods.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(AppLocalized("Field values are passed to ctx.config in the definition's headers / onRequest / onResponse / onStreamEvent. Only declared fields are saved."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var fieldsSection: some View {
        Section(header: Text(AppLocalized("Field Configuration"))) {
            if fields.isEmpty {
                Text(AppLocalized("This definition declares no configurable fields."))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(fields, id: \.key) { field in
                    fieldRow(field)
                }
                saveButton
            }
        }
    }

    private var saveButton: some View {
        Button {
            save()
        } label: {
            if saved {
                Label(AppLocalized("Field configuration saved"), systemImage: "checkmark.circle.fill")
            } else {
                Label(AppLocalized("Save Field Configuration"), systemImage: "square.and.arrow.down")
            }
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
    }

    @ViewBuilder
    private var modelsSection: some View {
        Section(header: Text(AppLocalized("Models"))) {
            if models.isEmpty {
                Text(AppLocalized("No models declared; the provider's own model catalog is used."))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(Array(models.enumerated()), id: \.offset) { item in
                    modelRow(item.element)
                }
            }
        }
    }

    private func modelRow(_ model: BotModel) -> some View {
        let details = modelDetails(model)
        return VStack(alignment: .leading, spacing: 3) {
            Text(model.name ?? model.id).font(.body)
            if let name = model.name, name != model.id {
                Text(model.id).font(.caption2).foregroundStyle(.secondary)
            }
            if !details.isEmpty {
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func modelDetails(_ model: BotModel) -> String {
        var tokens: [String] = []
        if let context = model.contextWindow { tokens.append("上下文 \(context)") }
        if let output = model.maxOutputTokens { tokens.append("输出 \(output)") }
        if model.supportsVision == true { tokens.append("视觉") }
        if model.supportsReasoning == true { tokens.append("推理") }
        return tokens.joined(separator: " · ")
    }

    @ViewBuilder
    private var rulesSection: some View {
        Section(header: Text(AppLocalized("Request Rules"))) {
            if rules.isEmpty {
                Text(AppLocalized("No declarative request rules. Instance methods and script onRequest/onResponse/onStreamEvent hooks can still run."))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(Array(rules.enumerated()), id: \.offset) { item in
                    Text(ruleSummary(item.element, index: item.offset + 1))
                        .font(.caption).textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private func fieldRow(_ field: BotField) -> some View {
        if field.isBoolean {
            Toggle(isOn: boolBinding(field.key)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(field.displayLabel + (field.required ? " *" : ""))
                    if let help = field.help, !help.isEmpty {
                        Text(help).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } else if field.isSelect {
            VStack(alignment: .leading, spacing: 4) {
                Text(field.displayLabel + (field.required ? " *" : "")).font(.subheadline)
                Picker(field.displayLabel, selection: textBinding(field.key)) {
                    if field.defaultValue == nil {
                        Text(AppLocalized("Not selected")).tag("")
                    }
                    ForEach(field.options, id: \.value) { option in
                        Text(option.label ?? option.value).tag(option.value)
                    }
                }
                .labelsHidden()
                if let help = field.help, !help.isEmpty {
                    Text(help).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(field.displayLabel + (field.required ? " *" : "")).font(.subheadline)
                if field.isSecret {
                    SecureField(field.placeholder ?? field.displayLabel, text: textBinding(field.key))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    TextField(field.placeholder ?? field.displayLabel, text: textBinding(field.key))
                        .keyboardType(field.isNumber ? .decimalPad : (field.type == "url" ? .URL : .default))
                        .textInputAutocapitalization(field.type == "url" ? .never : .sentences)
                        .autocorrectionDisabled(field.type == "url")
                }
                if let help = field.help, !help.isEmpty {
                    Text(help).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func textBinding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0; saved = false })
    }

    private func boolBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: {
                let raw = (values[key] ?? "").lowercased()
                return raw == "true" || raw == "1" || raw == "yes" || raw == "on"
            },
            set: {
                values[key] = $0 ? "true" : "false"
                saved = false
            }
        )
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        let runtime = ProviderDefinitionRuntime.shared
        let loadedFields = runtime.botFields(for: definition)
        let current = ProviderDefinitionRuntime.botConfig(for: definition, fields: loadedFields)
        fields = loadedFields
        models = definition.botModels ?? runtime.botModels(for: definition)
        rules = runtime.botRules(for: definition)
        var initial: [String: String] = [:]
        for field in loadedFields {
            var value = ""
            if let raw = current[field.key] {
                value = stringValue(raw)
            } else if let fallback = field.defaultValue {
                value = fallback
            }
            if field.isBoolean {
                value = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes" || value.lowercased() == "on") ? "true" : "false"
            }
            if field.isSelect && (value.isEmpty || !field.options.contains(where: { $0.value == value })) {
                if let fallback = field.defaultValue, field.options.contains(where: { $0.value == fallback }) {
                    value = fallback
                } else if let first = field.options.first {
                    value = first.value
                }
            }
            initial[field.key] = value
        }
        values = initial
    }

    private func stringValue(_ raw: Any) -> String {
        if let string = raw as? String { return string }
        if let bool = raw as? Bool { return bool ? "true" : "false" }
        if let number = raw as? NSNumber { return number.stringValue }
        return String(describing: raw)
    }

    private func save() {
        values = ProviderDefinitionRuntime.saveBotConfig(values, for: definition, fields: fields)
        saved = true
        onChanged()
    }

    private func ruleSummary(_ rule: BotRule, index: Int) -> String {
        var parts: [String] = []
        if let condition = rule.when?.objectValue, !condition.isEmpty {
            parts.append("条件 " + condition.keys.sorted().joined(separator: ", "))
        }
        if let defaults = rule.defaults, !defaults.isEmpty {
            parts.append("默认 " + defaults.keys.sorted().joined(separator: ", "))
        }
        if let set = rule.set, !set.isEmpty {
            parts.append("设置 " + set.keys.sorted().joined(separator: ", "))
        }
        if let remove = rule.remove, !remove.isEmpty {
            parts.append("移除 " + remove.joined(separator: ", "))
        }
        if let headers = rule.headers, !headers.isEmpty {
            parts.append("请求头 " + headers.keys.sorted().joined(separator: ", "))
        }
        if rule.stop == true { parts.append("停止后续规则") }
        return "规则 \(index)：" + (parts.isEmpty ? "无动作" : parts.joined(separator: "；"))
    }
}
