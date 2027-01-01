import SwiftUI
import UIKit
import Security
import UniformTypeIdentifiers

@MainActor final class R25GatewayController: ObservableObject {
    static let shared = R25GatewayController()
    enum Mode: String, CaseIterable { case manual, launch, background, economy }
    @Published private(set) var enabled = false
    var boundHost: String? { running ? listener.boundHost : nil }
    @Published private(set) var running = false
    @Published private(set) var starting = false
    @Published private(set) var lan = false
    @Published private(set) var mode: Mode = .manual
    @Published private(set) var port: UInt16 = 8765
    @Published private(set) var allowed: Set<String> = []
    @Published private(set) var problem: String?
    private let defaults = UserDefaults.standard
    private let prefix = "R25.gateway."
    private let listener = R25Listener()
    private var observers: [NSObjectProtocol] = []
    private var bootstrapped = false
    private var foreground = true
    private var requested = false
    private var generation = UUID()
    private var active = 0
    private var grant: UIBackgroundTaskIdentifier = .invalid
    private var grantID: UUID?

    private init() {}

    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        enabled = defaults.bool(forKey: prefix + "enabled")
        mode = Mode(rawValue: defaults.string(forKey: prefix + "mode") ?? "") ?? .manual
        port = UInt16(exactly: defaults.integer(forKey: prefix + "port")).flatMap { $0 == 0 ? nil : $0 } ?? 8765
        allowed = Set(defaults.stringArray(forKey: prefix + "allowed") ?? [])
        foreground = UIApplication.shared.applicationState != .background
        observe(UIApplication.didEnterBackgroundNotification) { $0.enterBackground() }
        observe(UIApplication.willEnterForegroundNotification) { $0.enterForeground() }
        observe(Notification.Name.NSProcessInfoPowerStateDidChange) { $0.reconcile() }
        requested = enabled && mode != .manual
        reconcile()
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor @Sendable (R25GatewayController) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        defaults.set(enabled, forKey: prefix + "enabled")
        requested = enabled && mode != .manual
        if !enabled { lan = false }
        reconcile()
    }

    func setMode(_ mode: Mode) {
        self.mode = mode
        defaults.set(mode.rawValue, forKey: prefix + "mode")
        requested = enabled && mode != .manual
        reconcile()
    }

    func setPort(_ port: UInt16) {
        guard port != 0, port != self.port else { return }
        stopListener()
        self.port = port
        defaults.set(Int(port), forKey: prefix + "port")
        reconcile()
    }

    func setLAN(_ confirmed: Bool) {
        guard enabled, lan != confirmed else { return }
        stopListener()
        lan = confirmed
        reconcile()
    }

    func setRegionalAccount(_ id: String?, region: R25Region) {
        guard R26GatewayGrants.selected(region) != id else { return }
        stopListener()
        let entries = ProviderConfigStore.shared.entries(for: R26Pool.instanceID(region))
        allowed.subtract(entries.map(\.id))
        defaults.set(allowed.sorted(), forKey: prefix + "allowed")
        R26GatewayGrants.set(id, region: region)
        reconcile()
    }

    func setAllowed(_ id: String, _ publish: Bool) {
        if publish {
            guard R25Bridge.eligibleModelIDs().contains(id) else { return }
            allowed.insert(id)
        } else {
            allowed.remove(id)
            // Cancel in-flight requests so revocation also applies to existing connections.
            stopListener()
        }
        defaults.set(allowed.sorted(), forKey: prefix + "allowed")
        reconcile()
    }

    func start() { requested = enabled; reconcile() }
    func stop() { requested = false; stopListener(); lan = false; problem = nil }

    func copyToken() -> Bool {
        do {
            let secret = try R25GatewayToken.loadOrCreate()
            UIPasteboard.general.setItems([[UTType.plainText.identifier: secret]], options: [
                .localOnly: true, .expirationDate: Date().addingTimeInterval(120)
            ])
            return true
        } catch { problem = "token"; return false }
    }

    func resetToken() {
        stopListener()
        do {
            try R25GatewayToken.rotate()
            problem = nil
            reconcile()
        } catch {
            requested = false
            lan = false
            problem = "token"
        }
    }

    private func reconcile() {
        guard enabled, requested else { stopListener(); return }
        guard foreground else { return }
        guard mode != .economy || !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            stopListener()
            return
        }
        guard !running, !starting else { return }
        let secret: String
        do { secret = try R25GatewayToken.loadOrCreate() }
        catch { problem = "token"; return }
        let current = UUID()
        generation = current
        listener.onFailure = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.stopListener()
                self.lan = false
                self.problem = "listen"
            }
        }
        listener.onReady = { [weak self] in
            guard let self, self.generation == current else { return }
            self.starting = false
            self.running = true
            self.problem = nil
        }
        do {
            try listener.start(port: port, lan: lan, secret: secret) { [weak self] path, body, writer in
                guard let self else { return }
                await self.handle(path: path, body: body, writer: writer, generation: current)
            }
            starting = true
            running = false
            problem = nil
        } catch {
            stopListener()
            lan = false
            problem = "listen"
        }
    }

    private func handle(path: String, body: Data, writer: R25ResponseWriter, generation: UUID) async {
        guard running, self.generation == generation, !Task.isCancelled else { return }
        guard foreground else {
            if (try? await writer.start(status: 503, contentType: "application/json")) != nil {
                try? await writer.write(Data(#"{"error":{"message":"gateway_in_background"}}"#.utf8))
            }
            return
        }
        active += 1
        // The bridge intersects the allowlist with live eligible entries once.
        await R25Bridge.handle(path: path, body: body, writer: writer, allowed: allowed)
        guard self.generation == generation else { return }
        active -= 1
        if !foreground, active == 0 {
            // The listener finalizes the response after this handler returns.
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, !self.foreground, self.active == 0 else { return }
                self.stopListener()
            }
        }
    }

    private func enterBackground() {
        foreground = false
        guard running, mode == .background, active > 0 else { stopListener(); return }
        guard grant == .invalid else { return }
        let id = UUID()
        grantID = id
        grant = UIApplication.shared.beginBackgroundTask(withName: "R25GatewayRequest") { [weak self] in
            Task { @MainActor in
                guard let self, self.grantID == id else { return }
                self.stopListener()
            }
        }
        if grant == .invalid { stopListener() }
    }

    private func enterForeground() {
        foreground = true
        endGrant()
        reconcile()
    }

    private func endGrant() {
        let previous = grant
        grant = .invalid
        grantID = nil
        if previous != .invalid { UIApplication.shared.endBackgroundTask(previous) }
    }

    private func stopListener() {
        generation = UUID()
        listener.onFailure = nil
        listener.onReady = nil
        listener.stop()
        running = false
        starting = false
        active = 0
        endGrant()
    }
}

private enum R25GatewayToken {
    private enum Failure: Error { case keychain, random }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Minis") + ".R25Gateway.LocalOnly",
         kSecAttrAccount as String: "gateway-token-v1",
         kSecAttrSynchronizable as String: false]
    }

    static func loadOrCreate() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return try rotate() }
        guard status == errSecSuccess, let data = value as? Data,
              let secret = String(data: data, encoding: .utf8), secret.utf8.count == 43,
              secret.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 })
        else { throw Failure.keychain }
        return secret
    }

    @discardableResult static func rotate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.random }
        let secret = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let data = Data(secret.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.keychain }
        } else if updated != errSecSuccess { throw Failure.keychain }
        return secret
    }
}
