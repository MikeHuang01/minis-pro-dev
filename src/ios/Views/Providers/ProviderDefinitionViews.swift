import SwiftUI
import UniformTypeIdentifiers

/// Manager for trusted JavaScript request interceptors. Installed scripts are
/// executed in-process and can see credentials, so this screen repeats the warning.
struct ProviderDefinitionViews: View {
    @ObservedObject private var providers = ProviderConfigStore.shared
    @State private var definitions: [ProviderDefinitionRuntime.Definition] = []
    @State private var entries: [ProviderDefinitionRuntime.Entry] = []
    @State private var showImporter = false
    @State private var urlText = ""
    @State private var status: String?
    @AppStorage("modelProviderDefinitions.enabled") private var enabled = true

    var body: some View {
        Form {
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
            Section("已安装") {
                if definitions.isEmpty { Text("尚未安装").foregroundStyle(.secondary) }
                ForEach(definitions) { definition in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(definition.name).font(.body.weight(.medium))
                                Text("v\(definition.version) · \(definition.source) · SHA-256 \(definition.sha256.prefix(12))…")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Toggle("启用", isOn: Binding(get: { definition.enabled }, set: { ProviderDefinitionRuntime.shared.setDefinitionEnabled(definition.id, enabled: $0); reload() }))
                                .labelsHidden()
                        }
                        ForEach(providers.instances) { instance in
                            Toggle("关联：\(instance.label)", isOn: Binding(
                                get: { definition.providerIds.contains(instance.id) },
                                set: { ProviderDefinitionRuntime.shared.setAssociated(definition.id, providerId: instance.id, associated: $0); reload() }))
                                .font(.caption)
                        }
                        Button("删除定义文件", role: .destructive) { ProviderDefinitionRuntime.shared.remove(definition.id); reload() }
                            .font(.caption)
                    }.padding(.vertical, 4)
                }
            }
            Section("日志与追踪") {
                Text("在各自服务商页面分别开启日志或追踪。记录有数量上限，敏感请求头会脱敏。")
                    .font(.caption).foregroundStyle(.secondary)
                if entries.isEmpty { Text("暂无记录").foregroundStyle(.secondary) }
                ForEach(entries.prefix(80)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(entry.kind) · \(entry.providerId.prefix(10)) · \(entry.at.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                        Text(entry.message).font(.caption).textSelection(.enabled)
                    }
                }
                Button("清除全部日志和追踪记录", role: .destructive) { ProviderDefinitionRuntime.shared.clearLogs(); reload() }
            }
        }
        .navigationTitle("AI 服务商定义文件")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.plainText, .javaScript, .json]) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                do { let text = try String(contentsOf: url, encoding: .utf8); _ = try ProviderDefinitionRuntime.shared.install(source: text, name: url.deletingPathExtension().lastPathComponent); status = "已安装"; reload() }
                catch { status = "导入失败：\(error.localizedDescription)" }
            case .failure(let error): status = error.localizedDescription
            }
        }
        .onAppear { reload() }
    }

    /// Refreshes the in-memory snapshots without changing this view's identity.
    /// R19.3 hotfix: an earlier version also rewrote an `.id(refreshId)` here,
    /// so `onAppear -> reload -> new identity -> onAppear` looped forever on the
    /// main thread (user crash-20261224-180505.log: SIGKILL after a 27 s hang).
    private func reload() {
        definitions = ProviderDefinitionRuntime.shared.definitions
        entries = ProviderDefinitionRuntime.shared.entries
    }
    private func importClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { status = "剪贴板没有文本"; return }
        do { _ = try ProviderDefinitionRuntime.shared.install(source: text, sourceLabel: "clipboard"); status = "已从剪贴板安装"; reload() }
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
                status = "已从网址安装"; reload()
            } catch { status = "网址导入失败：\(error.localizedDescription)" }
        }
    }
    private func installTemplate() {
        let source = "// Minis 服务商定义模板：在请求发送前改写请求。\n// 可访问完整请求（含凭据）；只安装你信任的代码。\nfunction onRequest(request) {\n  console.log('处理 ' + request.method + ' ' + request.url);\n  var headers = request.headers || {};\n  headers['X-Provider-Definition'] = 'minis-template-v1';\n  return { headers: headers };\n}\n"
        do { _ = try ProviderDefinitionRuntime.shared.install(source: source, name: "Minis 请求改写示例", sourceLabel: "template"); status = "示例模板已安装。请在服务商页面关联后使用。"; reload() }
        catch { status = "模板安装失败：\(error.localizedDescription)" }
    }
}
