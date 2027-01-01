import SwiftUI
import SafariServices

/// Interactive regional authorization only. No pasted state, custom server, embedded cookie jar or external callback.
enum R29BuddySignIn {
    enum Failure: Error { case refused, malformed, expired, wrongUser, duplicate, unavailable }
    private static func host(_ region: R25Region) -> String { region == .cn ? "www.codebuddy.cn" : "www.workbuddy.ai" }
    static func browserURL(_ candidate: String?, region: R25Region, state: String) throws -> URL {
        guard (16...256).contains(state.utf8.count), state.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,95].contains($0)
        }) else { throw Failure.malformed }
        let expected = host(region)
        var components = URLComponents()
        components.scheme = "https"; components.host = expected; components.path = "/login"
        components.queryItems = [URLQueryItem(name: "platform", value: "workbuddy"), URLQueryItem(name: "state", value: state)]
        if let candidate, !candidate.isEmpty {
            guard let page = URLComponents(string: candidate), page.scheme == "https", page.host == expected,
                  page.port == nil, page.user == nil, page.password == nil, page.fragment == nil,
                  page.path == "/login", page.queryItems?.filter({ $0.name == "state" }).count == 1,
                  page.queryItems?.first(where: { $0.name == "state" })?.value == state else { throw Failure.malformed }
        }
        guard let url = components.url else { throw Failure.malformed }
        return url
    }

    private static func value(_ object: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let s = object[key] as? String, !s.isEmpty { return s }
            if let n = object[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
        }
        return nil
    }

    private static func request(_ session: URLSession, _ region: R25Region, _ path: String,
                                query: [URLQueryItem] = [], authorization: String? = nil,
                                polling: Bool = false) async throws -> [String: Any] {
        try Task.checkCancellation()
        var c = URLComponents(); c.scheme = "https"; c.host = host(region); c.path = "/v2/plugin/" + path
        if !query.isEmpty { c.queryItems = query }
        guard let url = c.url else { throw Failure.malformed }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if path == "auth/state" {
            req.httpMethod = "POST"; req.httpBody = Data("{}".utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let authorization { req.setValue("Bearer " + authorization, forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.host == host(region) else { throw Failure.refused }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 128 * 1024 else { throw Failure.malformed }
            data.append(byte)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.malformed }
        if let code = value(json, ["code", "Code"]), !["0", "200"].contains(code) {
            if polling && !["401", "403", "429"].contains(code) { return [:] }
            throw Failure.refused
        }
        return (json["data"] ?? json["Data"]) as? [String: Any] ?? json
    }

    static func authorize(region: R25Region, present: @MainActor (URL) -> Void) async throws -> R25Account {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: R25Buddy.NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let start = try await request(session, region, "auth/state", query: [.init(name: "platform", value: "workbuddy")])
        guard let state = value(start, ["state", "State"]) else { throw Failure.malformed }
        let page = try browserURL(value(start, ["authUrl", "auth_url", "url", "Url"]), region: region, state: state)
        try Task.checkCancellation()
        let deadline = ProcessInfo.processInfo.systemUptime + 600
        await present(page)
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let reply = try await request(session, region, "auth/token", query: [.init(name: "state", value: state)], polling: true)
            guard let access = value(reply, ["accessToken", "access_token", "AccessToken"]) else { continue }
            guard R25Account.validToken(access), value(reply, ["state", "State"]).map({ $0 == state }) ?? true else { throw Failure.malformed }
            let profile = try await request(session, region, "account", authorization: access)
            guard let uid = value(profile, ["uid", "Uid", "userId", "UserID"]), R25Account.validUID(uid), !uid.contains(access) else { throw Failure.malformed }
            if let domain = value(reply, ["domain", "Domain"]), R25Transfer.region(ofDomain: domain) != region || domain.lowercased().contains("codebuddy.ai") { throw Failure.refused }
            let ttl = value(reply, ["expiresIn", "expires_in"]).flatMap { Double($0) }
            let expiry = ttl.flatMap { $0.isFinite && $0 > 0 && $0 <= 315360000 ? Date().addingTimeInterval($0) : nil }
            let nickname = value(profile, ["nickname", "NickName", "ScreenName"]) ?? ""
            let label = nickname.contains(access) || nickname.utf8.count > 128 ? "" : nickname
            var account = R25Account(region: region, uid: uid, label: label, accessToken: access, refreshToken: nil, expiresAt: expiry, isAPIKey: false)
            account.transferDomain = host(region)
            if region == .global { account.enterpriseID = R25Account.organization(value(profile, ["enterpriseId"])) }
            account.webAuthorized = true
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.expired }
            return account
        }
        throw Failure.expired
    }
}

private struct R29Browser: UIViewControllerRepresentable {
    let page: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: page) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

@MainActor struct R29BuddyLoginRow: View {
    let region: R25Region
    var replacing: String? = nil
    var saved: (String) -> Void
    @State private var page: URL?
    @State private var showing = false
    @State private var intent: UUID?
    @State private var job: Task<Void, Never>?
    @State private var note: String?
    @State private var pending: R25Account?
    @State private var saving = false
    private func t(_ zh: String, _ en: String) -> String { R20UIStrings.text(zh, en) }
    var body: some View {
        Section {
            if let pending {
                Button { save(pending) } label: {
                    Label((replacing == nil ? t("确认添加", "Confirm add") : t("确认更新授权", "Confirm update")) + " · " + String(pending.id.prefix(8)).uppercased(), systemImage: "person.crop.circle.badge.checkmark")
                }.disabled(saving)
            } else if job == nil {
                Button { begin() } label: {
                    Label(region == .cn ? t("国内版网页登录", "Sign in · China") : t("国际版网页登录", "Sign in · Global"), systemImage: "safari")
                }
            } else {
                HStack { ProgressView(); Text(t("等待网页确认…", "Waiting for approval…")) }
                if page != nil { Button(t("重新打开登录页", "Reopen sign-in page")) { showing = true } }
            }
            if intent != nil { Button(t("取消", "Cancel"), role: .cancel) { cancel() }.disabled(saving) }
            if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text(t("第三方兼容登录，每次仅添加一个本人账号。请在浏览器中确认，授权仅存本机钥匙串。服务不支持时可改用 JSON。", "Third-party sign-in for one account at a time. Approve in the browser. Authorization stays in the local Keychain. JSON import remains available."))
        }
        .sheet(isPresented: $showing) { if let page { R29Browser(page: page).ignoresSafeArea() } }
        .onDisappear { if !saving && !showing { cancel() } }
    }
    private func cancel() {
        intent = nil; job?.cancel(); job = nil; page = nil; showing = false; pending = nil
    }
    private func begin() {
        guard job == nil else { return }
        let id = UUID(); intent = id; note = nil
        job = Task {
            do {
                let result = try await R29BuddySignIn.authorize(region: region) { url in
                    if intent == id { page = url; showing = true }
                }
                guard intent == id, !Task.isCancelled else { return }
                guard replacing == nil || result.id == replacing else { throw R29BuddySignIn.Failure.wrongUser }
                let existing = try await R25Vault.shared.accounts()
                if replacing == nil && existing.contains(where: { $0.id == result.id }) { throw R29BuddySignIn.Failure.duplicate }
                guard intent == id, !Task.isCancelled else { return }
                pending = result; showing = false; page = nil; job = nil
            } catch {
                guard intent == id else { return }; cancel()
                switch error {
                case R29BuddySignIn.Failure.duplicate: note = t("已有此账号，请左滑更新授权。", "Account already exists. Swipe to renew.")
                case R29BuddySignIn.Failure.wrongUser: note = t("登录的账号不匹配，未修改。", "Account mismatch. No change was made.")
                case R29BuddySignIn.Failure.expired: note = t("登录已超时，请重新开始。", "Sign-in timed out. Start again.")
                default: note = t("网页登录未完成，请检查区域或使用 JSON 导入。", "Could not complete sign-in. Check the region or import JSON.")
                }
            }
        }
    }
    private func save(_ account: R25Account) {
        guard !saving, intent != nil, pending?.id == account.id, account.region == region else { return }
        saving = true
        Task {
            defer { saving = false; cancel() }
            do {
                if let replacing {
                    guard replacing == account.id else { throw R29BuddySignIn.Failure.wrongUser }
                    try await R25Vault.shared.replaceExisting(account)
                } else {
                    guard try await R25Vault.shared.insertNew([account]) == 1 else { throw R29BuddySignIn.Failure.duplicate }
                }
                note = t("账号已保存。", "Account saved."); saved(account.id)
            } catch { note = t("无法保存，请确认账号及设备解锁状态。", "Could not save. Check the account and device lock.") }
        }
    }
}
