import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor struct R25GatewaySettingsView: View {
    @StateObject private var controller = R25GatewayController.shared
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var portText = "8765"
    @State private var confirmLAN = false
    @State private var confirmReset = false
    @State private var notice: String?
    @State private var choices: [R25Region: [String]] = [:]
    @State private var accountNames: [String: String] = [:]
    @State private var grants: [R25Region: String] = [:]

    private var subscriptionAccounts: some View {
        ForEach(R25Region.allCases, id: \.self) { region in
            if let ids = choices[region], !ids.isEmpty {
                Section {
                    Picker(region == .cn ? R20UIStrings.text("WorkBuddy 国内版", "WorkBuddy China") : R20UIStrings.text("WorkBuddy 国际版", "WorkBuddy Global"),
                           selection: Binding(get: { grants[region] ?? "" }, set: { id in
                        guard id.isEmpty || ids.contains(id) else { return }
                        let next = id.isEmpty ? nil : id
                        controller.setRegionalAccount(next, region: region)
                        grants[region] = next
                    })) {
                        Text(R20UIStrings.text("不共享", "Not shared")).tag("")
                        ForEach(ids, id: \.self) { id in
                            Text(verbatim: accountNames[id] ?? String(id.prefix(8)).uppercased()).tag(id)
                        }
                    }
                } footer: {
                    Text(R20UIStrings.text("先选网关账号，再勾选该账号的共享模型。WorkBuddy 仅支持流式 Chat Completions。切换账号需重新勾选。", "Choose a gateway account, then select its models. WorkBuddy requires streaming Chat Completions. Changing accounts clears the selection."))
                }
            }
        }
    }

    private func loadGrantChoices() async {
        let regions = Set(store.instances.compactMap { R26Pool.region($0.id) })
        guard !regions.isEmpty else { return }
        guard let accounts = try? await R25Vault.shared.accounts(), !Task.isCancelled else { return }
        accountNames = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, R25AccountsView.accountLabel($0)) })
        for region in regions {
            let ids = accounts.filter { R26Pool.isLocallyUsable($0, region: region) }.map(\.id)
            choices[region] = ids
            if let id = R26GatewayGrants.selected(region), ids.contains(id) { grants[region] = id }
        }
    }

    private var baseURL: String {
        if controller.lan {
            guard let address = controller.boundHost else { return "—" }
            return "http://\(address):\(controller.port)/v1"
        }
        return "http://127.0.0.1:\(controller.port)/v1"
    }

    var body: some View {
        Form {
            Section {
                Toggle(R20UIStrings.text("启用本机网关", "Enable local gateway"), isOn: Binding(get: { controller.enabled }, set: { controller.setEnabled($0) }))
                Picker(R20UIStrings.text("运行模式", "Run mode"), selection: Binding(get: { controller.mode }, set: { controller.setMode($0) })) {
                    Text(R20UIStrings.text("手动", "Manual")).tag(R25GatewayController.Mode.manual)
                    Text(R20UIStrings.text("启动时", "On launch")).tag(R25GatewayController.Mode.launch)
                    Text(R20UIStrings.text("后台尽力", "Best effort in background")).tag(R25GatewayController.Mode.background)
                    Text(R20UIStrings.text("节能", "Economy")).tag(R25GatewayController.Mode.economy)
                }
                HStack {
                    Circle().fill(controller.running ? Color.green : Color.secondary).frame(width: 8, height: 8)
                    Text(controller.running ? R20UIStrings.text("监听中", "Listening") : (controller.starting ? R20UIStrings.text("正在启动…", "Starting…") : R20UIStrings.text("未监听", "Not listening")))
                    Spacer()
                    if controller.mode == .manual {
                        Button(controller.running || controller.starting ? R20UIStrings.text("停止", "Stop") : R20UIStrings.text("启动", "Start")) {
                            if controller.running || controller.starting { controller.stop() } else { controller.start() }
                        }.disabled(!controller.enabled)
                    }
                }
                if let problem = controller.problem {
                    Text(problem == "token" ? R20UIStrings.text("无法安全读取或保存本机令牌。", "Could not securely read or save the local token.") : R20UIStrings.text("无法启动监听器；请检查端口是否被占用。", "Could not start listening. Check whether the port is in use."))
                        .font(.footnote).foregroundStyle(.red)
                }
            } footer: {
                Text(R20UIStrings.text("手动模式不会自动启动。后台尽力模式只在已有请求时使用系统有限后台时间，不会空转保活；系统随时可能终止请求。", "Manual mode never starts automatically. Best-effort background mode requests limited system background time only for an active request; it never stays alive idly and the system may end a request."))
            }

            Section {
                HStack {
                    Text(R20UIStrings.text("端口", "Port")); Spacer()
                    TextField("8765", text: $portText).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 76)
                        .onChange(of: portText) { value in
                            let digits = String(value.filter { $0.isNumber }.prefix(5))
                            if digits != value { portText = digits }
                        }
                    Button(R20UIStrings.text("应用", "Apply")) { applyPort() }
                        .disabled(UInt16(portText).map { $0 == 0 || $0 == controller.port } ?? true)
                }
                Button { if controller.lan { controller.setLAN(false) } else { confirmLAN = true } } label: {
                    Label(controller.lan ? R20UIStrings.text("关闭局域网访问", "Turn off LAN access") : R20UIStrings.text("允许局域网访问…", "Allow LAN access…"), systemImage: controller.lan ? "network.slash" : "network")
                }
                LabeledContent(R20UIStrings.text("Base URL", "Base URL")) {
                    Text(baseURL).font(.footnote.monospaced()).textSelection(.enabled)
                }
                Button { UIPasteboard.general.setItems([[UTType.plainText.identifier: baseURL]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]); notice = R20UIStrings.text("Base URL 已复制。", "Base URL copied.") } label: {
                    Label(R20UIStrings.text("复制 Base URL", "Copy Base URL"), systemImage: "doc.on.doc")
                }
                .disabled(controller.lan && controller.boundHost == nil)
                Text(R20UIStrings.text("仅接受 Bearer 或 x-api-key 鉴权。", "Bearer or x-api-key authentication is required."))
                    .font(.footnote).foregroundStyle(.secondary)
            } header: { Text(R20UIStrings.text("连接", "Connection")) } footer: {
                Text(R20UIStrings.text("局域网 HTTP 不加密，令牌与对话内容可能被同一网络上的设备读取。每次启动应用都会关闭局域网访问；如需再次开启，必须重新确认。", "LAN HTTP is unencrypted: devices on the same network may read the token and conversation contents. LAN access is off on every app launch and must be explicitly confirmed again."))
            }

            Section(R20UIStrings.text("本机访问令牌", "Local access token")) {
                Button { notice = controller.copyToken() ? R20UIStrings.text("令牌已复制（剪贴板两分钟后过期）。", "Token copied (clipboard expires in two minutes).") : R20UIStrings.text("无法读取或创建本机令牌。", "Could not read or create the local token.") } label: {
                    Label(R20UIStrings.text("复制令牌", "Copy token"), systemImage: "doc.on.doc")
                }
                Button(role: .destructive) { confirmReset = true } label: { Label(R20UIStrings.text("重置令牌…", "Reset token…"), systemImage: "arrow.clockwise") }
                Text(R20UIStrings.text("令牌仅保存在此设备的 Keychain，不经 iCloud 同步；客户端请使用 Authorization: Bearer <token> 或 x-api-key。重置会立即使旧令牌失效。", "The token is stored only in this device Keychain and is not synced via iCloud. Clients may send Authorization: Bearer <token> or x-api-key. Reset immediately invalidates the previous token."))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            subscriptionAccounts

            R27SharedModels(controller: controller, store: store, grants: grants)

            Section(R20UIStrings.text("API 路由", "API routes")) {
                LabeledContent("GET", value: "/v1/models")
                LabeledContent("POST", value: "/v1/chat/completions")
                LabeledContent("POST", value: "/v1/messages")
                LabeledContent("POST", value: "/v1/responses")
            }
        }
        .navigationTitle(R20UIStrings.text("本机网关", "Local gateway"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadGrantChoices() }
        .onAppear { portText = String(controller.port) }
        .onChange(of: controller.port) { portText = String($0) }
        .confirmationDialog(R20UIStrings.text("允许局域网明文访问？", "Allow unencrypted LAN access?"), isPresented: $confirmLAN, titleVisibility: .visible) {
            Button(R20UIStrings.text("我了解风险，允许局域网访问", "I understand the risk; allow LAN access"), role: .destructive) { controller.setLAN(true) }
            Button(R20UIStrings.text("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(R20UIStrings.text("局域网连接没有 TLS。网络中的其他设备可能截获访问令牌及请求内容。仅允许 RFC1918 IPv4 私网；应用下次启动时会自动关闭。", "LAN connections have no TLS. Other devices on the network may intercept the access token and request contents. Access is limited to RFC1918 IPv4 private networks and is automatically disabled at the next app launch."))
        }
        .confirmationDialog(R20UIStrings.text("重置本机令牌？", "Reset local token?"), isPresented: $confirmReset, titleVisibility: .visible) {
            Button(R20UIStrings.text("重置并使旧令牌失效", "Reset and invalidate old token"), role: .destructive) {
                controller.resetToken()
                notice = controller.problem == nil ? R20UIStrings.text("本机令牌已重置。", "Local token reset.") : R20UIStrings.text("无法安全重置令牌。", "Could not securely reset the token.")
            }
            Button(R20UIStrings.text("取消", "Cancel"), role: .cancel) {}
        } message: { Text(R20UIStrings.text("使用旧令牌的客户端将无法继续连接。", "Clients using the old token will no longer be able to connect.")) }
        .alert(R20UIStrings.text("本机网关", "Local gateway"), isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button(R20UIStrings.text("好", "OK"), role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    private func applyPort() {
        guard let port = UInt16(portText), port > 0 else { return }
        controller.setPort(port)
    }
}

/// Group by the complete upstream identifier, not editable display names.
/// Each source retains its own API model ID and independent grant.
struct R27SharedModelGroup: Identifiable {
    let id: String
    let title: String
    let sources: [ModelEntry]

    static func make(_ entries: [ModelEntry]) -> [Self] {
        let grouped = Dictionary(grouping: entries, by: { $0.baseModel.id })
        return grouped.compactMap { key, rows -> Self? in
            guard !key.isEmpty, let first = rows.first else { return nil }
            return Self(id: key, title: first.model.displayName, sources: rows)
        }.sorted { a, b in
            a.title == b.title ? a.id < b.id : a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    func sharedCount(in allowed: Set<String>) -> Int {
        sources.reduce(0) { $0 + (allowed.contains($1.id) ? 1 : 0) }
    }
}

@MainActor private struct R27SharedModels: View {
    @ObservedObject var controller: R25GatewayController
    @ObservedObject var store: ProviderConfigStore
    let grants: [R25Region: String]
    @State private var groups: [R27SharedModelGroup] = []
    @State private var names: [String: String] = [:]
    @State private var expanded = Set<String>()
    @State private var search = ""
    @State private var copied: String?

    private func rebuild() {
        let ids = R25Bridge.eligibleModelIDs()
        let config = store.config
        names = Dictionary(config.instances.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        groups = R27SharedModelGroup.make(config.modelEntries.filter { ids.contains($0.id) })
    }

    private func label(_ group: R27SharedModelGroup) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: group.title).foregroundColor(.primary)
            if group.id != group.title { Text(verbatim: group.id).font(.caption).foregroundColor(.secondary) }
        }
    }

    private func source(_ entry: ModelEntry, single: Bool) -> some View {
        let name = names[entry.providerInstanceId] ?? entry.providerInstanceId
        return Toggle(isOn: Binding(get: { controller.allowed.contains(entry.id) }, set: { controller.setAllowed(entry.id, $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: single ? entry.model.displayName : name)
                Text(verbatim: single ? name + " · " + entry.baseModel.id : entry.model.displayName)
                    .font(.caption).foregroundColor(.secondary)
                if copied == entry.id { Text(R20UIStrings.text("已复制完整模型 ID", "Full model ID copied")).font(.caption) }
            }
        }.contextMenu {
            Button {
                UIPasteboard.general.setItems([[UTType.plainText.identifier: entry.id]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                copied = entry.id
            } label: { Label(R20UIStrings.text("复制完整模型 ID", "Copy full model ID"), systemImage: "doc.on.doc") }
            Text(verbatim: entry.id)
        }
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = groups.filter { group in
            query.isEmpty || group.id.localizedCaseInsensitiveContains(query) || group.title.localizedCaseInsensitiveContains(query) ||
                group.sources.contains { (names[$0.providerInstanceId] ?? "").localizedCaseInsensitiveContains(query) }
        }
        return Section {
            if groups.count > 5 || !search.isEmpty {
                TextField(R20UIStrings.text("搜索模型或服务商", "Search models or providers"), text: $search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if visible.isEmpty {
                Text(R20UIStrings.text("没有匹配的可共享模型。", "No matching models available to share.")).foregroundStyle(.secondary)
            }
            ForEach(visible) { group in
                if group.sources.count == 1, let entry = group.sources.first {
                    source(entry, single: true)
                } else {
                    DisclosureGroup(isExpanded: Binding(get: { expanded.contains(group.id) }, set: { open in
                        if open { expanded.insert(group.id) } else { expanded.remove(group.id) }
                    })) {
                        if expanded.contains(group.id) {
                            ForEach(group.sources) { entry in source(entry, single: false) }
                        }
                    } label: {
                        HStack {
                            label(group)
                            Spacer()
                            Text(String(group.sharedCount(in: controller.allowed)) + " / " + String(group.sources.count))
                                .monospacedDigit().font(.subheadline).foregroundColor(.secondary)
                        }
                    }
                }
            }
        } header: { Text(R20UIStrings.text("共享模型", "Shared models")) } footer: {
            Text(R20UIStrings.text("仅供持有网关令牌的客户端调用，Minis 自己聊天无需开启。相同模型按服务商分别授权，数字为已共享来源 / 总来源。长按来源复制完整模型 ID。", "Only for clients with your gateway token. Minis chats do not require sharing. Expand a model to select providers independently. Counts show shared / total sources. Hold a source to copy its full model ID."))
        }
        .onAppear(perform: rebuild)
        .onChange(of: store.configRevision) { _ in rebuild() }
        .onChange(of: grants) { _ in rebuild() }
    }
}
