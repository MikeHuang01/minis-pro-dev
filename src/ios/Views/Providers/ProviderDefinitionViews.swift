import SwiftUI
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
    @State private var entries: [ProviderDefinitionRuntime.Entry] = []
    @State private var showImporter = false
    @State private var urlText = ""
    @State private var status: String?
    /// Bound both variable-length lists so a large installed set or log history
    /// never turns one body pass into an unbounded number of cells.
    @State private var visibleDefinitionLimit = 10
    @State private var visibleEntryLimit = 20
    /// R19.6: Bot-style definitions expose editable `fields`, declared
    /// `models` and request `rules`. The editor is presented lazily from a
    /// sheet so a page with many definitions never constructs every form.
    @State private var botTarget: ProviderDefinitionRuntime.Definition?
    @AppStorage("modelProviderDefinitions.enabled") private var enabled = true

    private let definitionPageSize = 10
    private let entryPageSize = 20

    init() {
        ProviderDefinitionDiagnostics.log("definition.init", "route constructed")
    }

    var body: some View {
        List {
            Section {
                Toggle("使用 AI 服务商定义文件", isOn: $enabled)
                Text("关闭时定义文件不会运行，服务商请求不受影响。开启后，关联定义文件的请求会在发送前经过 JavaScript 处理。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Label("定义文件会在 App 内运行自己的代码，可看到完整对话和服务商密钥，并可连接任意地址。请只安装你信任的文件。", systemImage: "exclamationmark.shield.fill")
                    .font(.footnote).foregroundStyle(.orange)
            }
            Section("添加方式") {
                Button { showImporter = true } label: { Label("导入文件", systemImage: "doc.badge.plus") }
                HStack {
                    TextField("https://…", text: $urlText).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("从网址导入") { importURL() }.disabled(URL(string: urlText)?.scheme != "https")
                }
                Button { importClipboard() } label: { Label("从剪贴板粘贴", systemImage: "doc.on.clipboard") }
                Button { installTemplate() } label: { Label("从模板开始", systemImage: "sparkles") }
            }
            if let status { Section { Text(status).font(.footnote) } }
            if definitions.isEmpty {
                Section("已安装") {
                    Text("尚未安装").foregroundStyle(.secondary)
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
                                    Text("Bot 定义 · \(definition.botProviderId ?? definition.botClassName ?? "Provider") · 设置：\(botFields)")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                } else if let botId = definition.botProviderId {
                                    Text("Bot 定义 · \(botId)")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if let models = definition.botModelsSummary, !models.isEmpty {
                                    Text("模型：\(models)")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                if let count = definition.botRulesCount, count > 0 {
                                    Text("请求规则：\(count) 条")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text(definition.providerIds.isEmpty ? "未关联服务商" : "已关联 \(definition.providerIds.count) 个服务商")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Toggle("启用", isOn: enableBinding(for: definition))
                                .labelsHidden()
                                .accessibilityLabel(Text("启用 \(definition.name)"))
                        }
                        .padding(.vertical, 2)
                        if definition.botProviderId != nil || definition.botClassName != nil
                            || !(definition.botFieldsSummary ?? "").isEmpty || !(definition.botModelsSummary ?? "").isEmpty {
                            Button {
                                botTarget = definition
                            } label: {
                                Label("配置 Bot 定义、字段、模型与规则", systemImage: "slider.horizontal.3")
                            }
                            .buttonStyle(SettingsNavigationButtonStyle())
                            .listRowInsets(EdgeInsets())
                        }
                        NavigationLink {
                            ProviderDefinitionAssociationsView(definitionId: definition.id) {
                                _ = reload()
                                ProviderConfigStore.shared.syncDefinitionModels()
                            }
                        } label: {
                            Label("关联服务商", systemImage: "link")
                        }
                        Button(role: .destructive) {
                            ProviderDefinitionRuntime.shared.remove(definition.id)
                            ProviderConfigStore.shared.syncDefinitionModels()
                            reload()
                        } label: {
                            Label("删除定义文件", systemImage: "trash")
                        }
                    }
                }
                if definitions.count > visibleDefinitions.count {
                    Section {
                        Button {
                            visibleDefinitionLimit = min(definitions.count, visibleDefinitionLimit + definitionPageSize)
                        } label: {
                            Text("显示更多定义（剩余 \(definitions.count - visibleDefinitions.count) 个）")
                        }
                    }
                }
            }
            Section("日志与追踪") {
                Text("在各自服务商页面分别开启日志或追踪。记录有数量上限，敏感请求头会脱敏。")
                    .font(.caption).foregroundStyle(.secondary)
                if entries.isEmpty { Text("暂无记录").foregroundStyle(.secondary) }
                ForEach(visibleEntries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(entry.kind) · \(entry.providerId.prefix(10)) · \(entry.at.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                        Text(entry.message).font(.caption).textSelection(.enabled)
                    }
                }
                if entries.count > visibleEntries.count {
                    Button {
                        visibleEntryLimit = min(entries.count, visibleEntryLimit + entryPageSize)
                    } label: {
                        Text("显示更多日志（剩余 \(entries.count - visibleEntries.count) 条）")
                    }
                }
                Button("清除全部日志和追踪记录", role: .destructive) {
                    ProviderDefinitionRuntime.shared.clearLogs()
                    reload()
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle("AI 服务商定义文件")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.plainText, .javaScript, .json]) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    let text = try String(contentsOf: url, encoding: .utf8)
                    _ = try ProviderDefinitionRuntime.shared.install(source: text, name: url.deletingPathExtension().lastPathComponent)
                    status = "已安装"
                    reload()
                    ProviderConfigStore.shared.syncDefinitionModels()
                }
                catch { status = "导入失败：\(error.localizedDescription)" }
            case .failure(let error): status = error.localizedDescription
            }
        }
        .onAppear {
            let counts = reload()
            ProviderDefinitionDiagnostics.log("definition.appear",
                "definitions=\(counts.definitions) entries=\(counts.entries) providers=\(ProviderConfigStore.shared.instances.count)")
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

    private var visibleEntries: [ProviderDefinitionRuntime.Entry] {
        Array(entries.prefix(visibleEntryLimit))
    }

    /// One lock-brief memory snapshot per refresh. Never called from `body`, so
    /// rendering cannot re-enter the runtime or trigger another state update.
    /// Unchanged snapshots are not written back to `@State` (at D=0/entries=0
    /// the empty page therefore performs zero invalidation after `onAppear`).
    ///
    /// R19.3 hotfix kept: no `.id(refreshId)` / identity rewrite here, so
    /// `onAppear -> reload -> state assignment` cannot schedule another onAppear.
    @discardableResult
    private func reload() -> (definitions: Int, entries: Int) {
        let snapshot = ProviderDefinitionRuntime.shared.snapshot()
        if definitions != snapshot.definitions { definitions = snapshot.definitions }
        if entries != snapshot.entries { entries = snapshot.entries }
        return (snapshot.definitions.count, snapshot.entries.count)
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
        guard let text = UIPasteboard.general.string, !text.isEmpty else { status = "剪贴板没有文本"; return }
        do {
            _ = try ProviderDefinitionRuntime.shared.install(source: text, sourceLabel: "clipboard")
            status = "已从剪贴板安装"
            reload()
            ProviderConfigStore.shared.syncDefinitionModels()
        }
        catch { status = "安装失败：\(error.localizedDescription)" }
    }
    private func importURL() {
        guard let url = URL(string: urlText), url.scheme?.lowercased() == "https" else { return }
        Task {
            do {
                var request = URLRequest(url: url); request.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
                      data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else { throw NSError(domain: "ProviderDefinition", code: 6, userInfo: [NSLocalizedDescriptionKey: "下载失败或文件过大（上限 1 MB）"]) }
                _ = try ProviderDefinitionRuntime.shared.install(source: text, name: url.lastPathComponent, sourceLabel: url.host ?? "https")
                status = "已从网址安装"
                reload()
                ProviderConfigStore.shared.syncDefinitionModels()
            } catch { status = "网址导入失败：\(error.localizedDescription)" }
        }
    }
    private func installTemplate() {
        let source = "// Minis 服务商定义模板：在请求发送前改写请求。\n// 可访问完整请求（含凭据）；只安装你信任的代码。\nfunction onRequest(request) {\n  console.log('处理 ' + request.method + ' ' + request.url);\n  var headers = request.headers || {};\n  headers['X-Provider-Definition'] = 'minis-template-v1';\n  return { headers: headers };\n}\n"
        do {
            _ = try ProviderDefinitionRuntime.shared.install(source: source, name: "Minis 请求改写示例", sourceLabel: "template")
            status = "示例模板已安装。请在服务商页面关联后使用。"
            reload()
            ProviderConfigStore.shared.syncDefinitionModels()
        }
        catch { status = "模板安装失败：\(error.localizedDescription)" }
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
                        Text(definition.enabled ? "已启用" : "已停用")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("已关联 \(definition.providerIds.count) 个服务商。仅在全局开关和该定义文件均开启时生效。")
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("定义文件")
                }
            } else {
                Section {
                    Text("该定义文件已被删除或不可用。").foregroundStyle(.secondary)
                }
            }
            Section {
                TextField("搜索服务商名称或类型", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if filtered.isEmpty {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "尚未配置服务商" : "没有匹配的服务商")
                        .foregroundStyle(.secondary)
                }
                ForEach(paged) { instance in
                    Toggle(isOn: associationBinding(for: instance)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(instance.label)
                            Text("\(instance.providerType.displayName)\(instance.isEnabled ? "" : " · 已停用")")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(definition == nil)
                }
                if filtered.count > visibleLimit {
                    Button {
                        visibleLimit = min(filtered.count, visibleLimit + pageSize)
                    } label: {
                        Text("显示更多（已显示 \(visibleLimit) / \(filtered.count)）")
                    }
                }
            } header: {
                Text("关联服务商")
            } footer: {
                Text("开启后，仅当全局开关和定义文件启用时，该服务商的请求才会经过定义文件的 onRequest 处理。")
            }
        }
        .compatInsetGroupedList()
        .navigationTitle("关联服务商")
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
            Section("Bot 定义") {
                Text(definition.name).font(.body.weight(.medium))
                if let cls = definition.botClassName {
                    Text("类：\(cls)")
                        .font(.caption).foregroundStyle(.secondary)
                    if let base = definition.botBaseClass {
                        Text("基类：\(base)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let providerId = definition.botProviderId {
                    Text("Provider ID：\(providerId)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !(definition.botMethods ?? []).isEmpty {
                    Text("实例方法：\((definition.botMethods ?? []).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("字段值会传给定义中的 headers / onRequest / onResponse / onStreamEvent 的 ctx.config。只有声明过的字段会保存。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("字段配置") {
                if fields.isEmpty {
                    Text("该定义没有声明可配置字段。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(fields, id: \.key) { field in
                        fieldRow(field)
                    }
                    Button {
                        save()
                    } label: {
                        if saved {
                            Label("已保存字段配置", systemImage: "checkmark.circle.fill")
                        } else {
                            Label("保存字段配置", systemImage: "square.and.arrow.down")
                        }
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())
                }
            }

            Section("模型") {
                if models.isEmpty {
                    Text("未声明模型，使用服务商自身的模型目录。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(models.enumerated()), id: \.offset) { item in
                        let model = item.element
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.name ?? model.id).font(.body)
                            if model.name != nil && model.name != model.id {
                                Text(model.id).font(.caption2).foregroundStyle(.secondary)
                            }
                            var tokens: [String] = []
                            if let context = model.contextWindow { tokens.append("上下文 \(context)") }
                            if let output = model.maxOutputTokens { tokens.append("输出 \(output)") }
                            if model.supportsVision == true { tokens.append("视觉") }
                            if model.supportsReasoning == true { tokens.append("推理") }
                            if !tokens.isEmpty {
                                Text(tokens.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section("请求规则") {
                if rules.isEmpty {
                    Text("没有声明式请求规则。仍可执行实例方法或脚本 onRequest/onResponse/onStreamEvent。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(rules.enumerated()), id: \.offset) { item in
                        Text(ruleSummary(item.element, index: item.offset + 1))
                            .font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle("配置 Bot 定义")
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
            Text("新的字段值将在下一次请求中生效。")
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
                        Text("未选择").tag("")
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
