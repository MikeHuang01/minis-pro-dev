import Foundation
import UIKit
import SafariServices
import CryptoKit
import os.log

private let logger = AppLogger(category: "ClaudeOAuth")

@MainActor
final class ClaudeOAuthManager: NSObject, ObservableObject {

    static let shared = ClaudeOAuthManager()

    // MARK: - OAuth Config

    private let authURL = "https://claude.ai/oauth/authorize"
    // [T-oauth-cloudflare-403 issue #360] `claude.ai`, not the legacy
    // `console.anthropic.com`. The console host is the endpoint the CLI moved
    // off; requests to it are fronted by a Cloudflare policy that answers a
    // client failing the bot check with 403 + an HTML "Just a moment…" challenge
    // rather than JSON, so token exchange and silent refresh both dead-ended.
    private let tokenURL = "https://claude.ai/v1/oauth/token"
    private let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private let callbackPort: UInt16 = 54545
    private var redirectURI: String { "http://localhost:\(callbackPort)/callback" }
    private let scopes = "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"

    private let refreshBuffer: TimeInterval = 5 * 60

    // MARK: - Published State

    @Published private(set) var isAuthenticating = false

    // MARK: - Private

    private var callbackServer: OAuthCallbackServer?
    private weak var safariVC: SFSafariViewController?

    /// [T-oauth-refresh-race] Single-flight dedup: at most one in-flight refresh
    /// per provider instance. Anthropic rotates the refresh token on every
    /// refresh, so two concurrent refreshes (e.g. parallel tool calls in one
    /// turn) would fire with the SAME refresh token — the first rotates it and
    /// writes new credentials, the second then hits `invalid_grant` on the now-
    /// stale token and (pre-fix) deleted the freshly-written token, logging the
    /// user out ~45 min after login. Concurrent callers await/reuse the same
    /// Task here instead. Keyed by instanceId; entry cleared when the task
    /// settles. Safe without a lock: @MainActor serializes the check-and-insert
    /// (both happen before the first `await`).
    private var inFlightRefreshes: [String: Task<ClaudeTokenStorage, Error>] = [:]

    private override init() {
        super.init()
    }

    // MARK: - Public API (per-instance)

    func isAuthenticated(instanceId: String) -> Bool {
        ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: ClaudeTokenStorage.self)?.accessToken != nil
    }

    func maskedToken(instanceId: String) -> String? {
        guard let token = ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: ClaudeTokenStorage.self)?.accessToken else { return nil }
        return Self.maskToken(token)
    }

    static func maskToken(_ token: String) -> String {
        let len = token.count
        guard len > 4 else { return String(repeating: "*", count: len) }
        let edge = min(10, len / 3)
        return "\(token.prefix(edge))\(String(repeating: "*", count: 10))\(token.suffix(edge))"
    }

    func login(instanceId: String) async throws {
        logger.info("=== OAuth login started (instance: \(instanceId)) ===")
        // Defensive cleanup: stop any leftover server from a previous failed attempt
        callbackServer?.stop()
        callbackServer = nil
        isAuthenticating = true
        defer {
            isAuthenticating = false
            callbackServer?.stop()
            callbackServer = nil
            safariVC?.dismiss(animated: true)
            safariVC = nil
        }

        let (verifier, challenge) = generatePKCE()
        let state = generateState()

        // 1. Start local HTTP server
        let server = OAuthCallbackServer(port: callbackPort)
        self.callbackServer = server
        try server.start()
        logger.info("Callback server started on port \(self.callbackPort)")

        // 2. Build authorization URL
        var components = URLComponents(string: authURL)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        let authorizationURL = components.url!

        // 3. Open in-app Safari
        presentSafariViewController(url: authorizationURL)
        logger.info("Opened in-app Safari for authorization")

        // 4. Wait for callback (5 min timeout)
        logger.info("Waiting for callback...")
        let result = try await server.waitForCallback(timeout: 300)

        // 5. Validate state
        guard result.state == state else {
            logger.error("OAuth state mismatch")
            throw LLMError.providerError(message: "OAuth state mismatch")
        }

        // 6. Exchange code for token
        logger.info("Exchanging code for token...")
        let token = try await exchangeCode(result.code, verifier: verifier, state: state)
        #if DEBUG
        // [T-log-redaction] Length only - never a token prefix.
        logger.info("Token exchange successful")
        #else
        logger.info("Token exchange successful")
        #endif
        logger.info("Has refresh_token: \(token.refreshToken != nil), expires: \(String(describing: token.expireDate))")

        ProviderKeychainHelper.saveOAuthToken(token, instanceId: instanceId)
        logger.info("=== OAuth login complete (instance: \(instanceId)) ===")
    }

    func logout(instanceId: String) {
        logger.info("Logout — clearing token (instance: \(instanceId))")
        ProviderKeychainHelper.deleteOAuthToken(instanceId: instanceId)
    }

    /// [FEAT-261021-14] A refresh here serves this instance's requests, so it
    /// follows the instance's route in Settings > Network. Sign-in does not
    /// (it runs before the user picks a route): it stays on the default route.
    func validAccessToken(instanceId: String) async throws -> String {
        try await NetworkSessionFactory.withProvider(instanceId) {
            try await validAccessTokenUnrouted(instanceId: instanceId)
        }
    }

    private func validAccessTokenUnrouted(instanceId: String) async throws -> String {
        guard var storage = ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: ClaudeTokenStorage.self) else {
            throw LLMError.invalidAPIKey(detail: "Claude: no OAuth token found for instance \(instanceId)")
        }

        let needsRefresh = storage.refreshToken != nil
            && (storage.expireDate.map({ $0.timeIntervalSinceNow <= refreshBuffer }) ?? false)

        if needsRefresh {
            storage = try await refreshSingleFlight(
                instanceId: instanceId,
                staleRefreshToken: storage.refreshToken!,
                existingStorage: storage,
                perform: { [weak self] token in
                    guard let self else { throw LLMError.providerError(message: "OAuth manager deallocated") }
                    return try await self.performRefresh(refreshToken: token)
                }
            )
        }

        guard let token = Optional(storage.accessToken), !token.isEmpty else {
            throw LLMError.invalidAPIKey(detail: "Claude: access token is empty for instance \(instanceId)")
        }
        return token
    }

    /// [T-oauth-refresh-race] Runs the refresh under instance-level single-flight
    /// and applies compare-before-delete on `invalid_grant`. Extracted so the
    /// concurrency + delete-guard logic is unit-testable with an injected
    /// `perform` (no real network / no URLSession.shared dependency).
    ///
    /// - `staleRefreshToken`: the refresh token this caller observed as current.
    /// - `existingStorage`: the caller's already-loaded storage (used to decide
    ///   whether a still-valid access token can survive a transient failure).
    /// - `perform`: does the actual token-endpoint round trip for a refresh token.
    ///
    /// Returns the storage to use going forward (freshly rotated, or — when a
    /// concurrent winner already rotated — whatever is now persisted).
    func refreshSingleFlight(
        instanceId: String,
        staleRefreshToken: String,
        existingStorage: ClaudeTokenStorage,
        perform: @escaping (String) async throws -> ClaudeTokenStorage
    ) async throws -> ClaudeTokenStorage {
        // Join an existing in-flight refresh for this instance if one is running,
        // so N concurrent callers only ever fire ONE network refresh. The
        // check-and-insert below is atomic on the MainActor (no await between).
        if let existing = inFlightRefreshes[instanceId] {
            logger.info("Joining in-flight refresh (instance: \(instanceId))")
            do {
                return try await existing.value
            } catch {
                // The winner failed; fall through to re-evaluate from current
                // persisted state (it may still have written a usable token, or
                // the failure may be genuinely fatal — handled uniformly below).
                return try Self.resolveAfterRefreshFailure(
                    instanceId: instanceId,
                    staleRefreshToken: staleRefreshToken,
                    existingStorage: existingStorage,
                    error: error,
                    isFatal: { [weak self] in self?.isRefreshTokenInvalid($0) ?? false }
                )
            }
        }

        logger.info("Refreshing token on-demand (instance: \(instanceId))...")
        let task = Task<ClaudeTokenStorage, Error> {
            let refreshed = try await perform(staleRefreshToken)
            ProviderKeychainHelper.saveOAuthToken(refreshed, instanceId: instanceId)
            return refreshed
        }
        inFlightRefreshes[instanceId] = task
        defer { inFlightRefreshes[instanceId] = nil }

        do {
            return try await task.value
        } catch {
            return try Self.resolveAfterRefreshFailure(
                instanceId: instanceId,
                staleRefreshToken: staleRefreshToken,
                existingStorage: existingStorage,
                error: error,
                isFatal: { [weak self] in self?.isRefreshTokenInvalid($0) ?? false }
            )
        }
    }

    /// [T-oauth-refresh-race] Thin wrapper over the pure
    /// `ClaudeOAuthRefreshCoordinator.resolveAfterRefreshFailure` (compare-before-
    /// delete). Wires the real keychain I/O and this manager's logger; the
    /// decision logic itself lives in the UIKit-free coordinator so it's unit-
    /// tested directly.
    private static func resolveAfterRefreshFailure(
        instanceId: String,
        staleRefreshToken: String,
        existingStorage: ClaudeTokenStorage,
        error: Error,
        isFatal: (LLMError) -> Bool
    ) throws -> ClaudeTokenStorage {
        try ClaudeOAuthRefreshCoordinator.resolveAfterRefreshFailure(
            staleRefreshToken: staleRefreshToken,
            existingStorage: existingStorage,
            error: error,
            isFatal: isFatal,
            loadCurrent: { ProviderKeychainHelper.loadOAuthToken(instanceId: instanceId, as: ClaudeTokenStorage.self) },
            markNeedsReauth: { ProviderKeychainHelper.markOAuthNeedsReauth(instanceId: instanceId) },
            log: { logger.info($0) }
        )
    }

    /// Returns true when the refresh error indicates the refresh token itself
    /// is invalid (revoked, expired, already used) vs a transient network issue.
    /// [T-oauth-refresh-race-classify] Structured classification (HTTP status +
    /// parsed JSON `error` code) via the shared classifier — replaces the old
    /// substring match that could misread a body number/word as a fatal signal.
    private func isRefreshTokenInvalid(_ error: LLMError) -> Bool {
        OAuthRefreshErrorClassifier.isTokenInvalid(
            error,
            fatalErrorCodes: ["invalid_grant", "invalid_token", "invalid_request", "unauthorized_client"]
        )
    }

    // MARK: - Legacy singleton Keychain (for migration)

    static let legacyKeychainService = "com.openminis.app.claude-oauth"
    static let legacyKeychainAccount = "token"

    static func loadLegacyToken() -> ClaudeTokenStorage? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ClaudeTokenStorage.self, from: data)
    }

    static func deleteLegacyToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyKeychainService,
            kSecAttrAccount as String: legacyKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - PKCE

    private func generatePKCE() -> (verifier: String, challenge: String) {
        var bytes = [UInt8](repeating: 0, count: 96)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URLEncoded()

        let hash = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(hash).base64URLEncoded()

        return (verifier, challenge)
    }

    private func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncoded()
    }

    // MARK: - Token Exchange

    private func exchangeCode(_ code: String, verifier: String, state: String) async throws -> ClaudeTokenStorage {
        let body: [String: String] = [
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
            "state": state,
        ]

        return try await postTokenRequest(body: body, context: "Token exchange")
    }

    private func performRefresh(refreshToken: String) async throws -> ClaudeTokenStorage {
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": refreshToken,
        ]

        var storage = try await postTokenRequest(body: body, context: "Token refresh")
        // Anthropic may not return a new refresh token on every refresh;
        // preserve the existing one so subsequent refreshes keep working.
        if storage.refreshToken == nil {
            storage = ClaudeTokenStorage(
                accessToken: storage.accessToken,
                refreshToken: refreshToken,
                expireDate: storage.expireDate,
                lastRefresh: storage.lastRefresh
            )
        }
        return storage
    }

    private func postTokenRequest(body: [String: String], context: String) async throws -> ClaudeTokenStorage {
        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // [T-oauth-cloudflare-403 issue #360] The token path sent NO mimicry
        // headers, while the chat path has sent them since the OAuth transport
        // was written. Cloudflare Bot Management decides from exactly this set
        // whether the caller looks like the official CLI, so on a network it
        // scores as suspicious the asymmetry read to the user as "chat works but
        // I can't log in" — a 403 challenge page where JSON was expected.
        //
        // Shared with the chat path (OAuthHTTPClient.swift) rather than copied,
        // so the two cannot drift apart again. `anthropic-beta` is deliberately
        // absent: it negotiates message-API features and has no meaning here.
        ClaudeCLIMimicry.apply(to: &request)

        let jsonData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = jsonData

        logger.info("\(context) POST \(self.tokenURL)")
        logger.info("\(context) Content-Type: application/json")
        // [T-oauth-no-secret-in-log] Keys only. The full body (refresh_token /
        // authorization code) used to be logged in Debug builds - into log
        // files that are exported and readable through the debug server.
        logger.info("\(context) Body keys: \(body.keys.sorted().joined(separator: ", "))")

        // [R19.5 E3] Deliberately NOT wrapped in a second `.network` lease:
        // the chat path calls this token refresh from inside OAuthHTTPClient's
        // tokenProvider while the enclosing Anthropic exchange already holds
        // the shared lease, and a nested acquire can self-deadlock when every
        // network slot is held by requests waiting on their own refresh. The
        // outer exchange lease covers this exchange transitively; the quota
        // path (outside any exchange lease) takes a lease at credentialSource
        // in QuotaStore before calling validAccessToken.
        let (data, response) = try await NetworkSessionFactory.plain().compat14Data(for: request)
        let http = response as? HTTPURLResponse
        let statusCode = http?.statusCode ?? -1
        let responseBody = String(data: data, encoding: .utf8) ?? "<binary>"

        logger.info("\(context) Response status: \(statusCode)")

        guard (200..<300).contains(statusCode) else {
            logger.error("\(context) FAILED — status \(statusCode)")
            // [T-oauth-refresh-race-classify] Embed the real HTTP status so
            // isRefreshTokenInvalid classifies structurally, not by scraping
            // digits/substrings out of the body.
            throw LLMError.providerError(message: "\(context) failed: " + OAuthRefreshErrorClassifier.makeErrorMessage(status: statusCode, body: responseBody))
        }

        return try parseTokenResponse(data)
    }

    private func parseTokenResponse(_ data: Data) throws -> ClaudeTokenStorage {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]

        guard let accessToken = json["access_token"] as? String else {
            logger.error("parseTokenResponse — missing access_token in: \(json.keys.joined(separator: ", "))")
            throw LLMError.decodingError(underlying: NSError(domain: "OAuth", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Missing access_token"]))
        }

        let refreshToken = json["refresh_token"] as? String
        let expiresIn = json["expires_in"] as? TimeInterval
        let expireDate = expiresIn.map { Date().addingTimeInterval($0) }

        return ClaudeTokenStorage(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expireDate: expireDate,
            lastRefresh: Date()
        )
    }

    // MARK: - In-App Safari

    private func presentSafariViewController(url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        var topVC = root
        while let presented = topVC.presentedViewController { topVC = presented }
        let vc = SFSafariViewController(url: url)
        topVC.present(vc, animated: true)
        self.safariVC = vc
    }
}

// MARK: - Local HTTP Callback Server

struct OAuthCallbackResult {
    let code: String
    let state: String?
}

/// Minimal HTTP server on localhost that listens for the OAuth callback.
final class OAuthCallbackServer: @unchecked Sendable {

    private let port: UInt16
    private let callbackPath: String
    /// Lowercased hosts allowed to trigger a CORS preflight (OPTIONS) reply.
    /// Empty set → OPTIONS requests are answered with 404 (legacy behavior).
    private let optionsCORSAllowedHosts: Set<String>
    static let cancellationMessage = "OAuth callback cancelled"
    static let timeoutMessage = "OAuth callback timeout"

    private let queue = DispatchQueue(label: "oauth.callback.server")
    // All socket references and the one-shot result are protected by stateLock.
    // The accept loop owns the descriptors; cancellation only shuts them down.
    private var listenSocket: Int32 = -1
    private var clientSocket: Int32 = -1
    private var continuation: CheckedContinuation<OAuthCallbackResult, Error>?
    private let stateLock = NSLock()
    private var finished = false
    private var pendingResult: Result<OAuthCallbackResult, Error>?

    init(
        port: UInt16,
        callbackPath: String = "/callback",
        optionsCORSAllowedHosts: Set<String> = []
    ) {
        self.port = port
        self.callbackPath = callbackPath
        self.optionsCORSAllowedHosts = Set(optionsCORSAllowedHosts.map { $0.lowercased() })
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LLMError.providerError(message: "Failed to create socket")
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw LLMError.providerError(message: "Failed to bind port \(port): errno \(errno)")
        }

        guard listen(fd, 1) == 0 else {
            close(fd)
            throw LLMError.providerError(message: "Failed to listen on port \(port)")
        }

        stateLock.lock()
        guard !finished, listenSocket < 0 else {
            stateLock.unlock()
            close(fd)
            throw LLMError.providerError(message: Self.cancellationMessage)
        }
        listenSocket = fd
        stateLock.unlock()
        logger.info("[Server] Listening on port \(self.port)")

        queue.async { self.acceptLoop(fd) }
    }

    func waitForCallback(timeout: TimeInterval) async throws -> OAuthCallbackResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                stateLock.lock()
                if let pending = pendingResult {
                    pendingResult = nil
                    stateLock.unlock()
                    cont.resume(with: pending)
                    return
                }
                guard !finished, continuation == nil else {
                    stateLock.unlock()
                    cont.resume(throwing: LLMError.providerError(message: Self.cancellationMessage))
                    return
                }
                continuation = cont
                stateLock.unlock()

                // The listener queue may be blocked in accept() or read().
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(LLMError.providerError(message: Self.timeoutMessage)), abortConnection: true)
                }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()), abortConnection: true)
        }
    }

    /// Publish exactly one outcome, including when it arrives before the waiter.
    /// Shut down (rather than close) descriptors to wake blocking I/O without
    /// racing a reused descriptor. Do not interrupt a callback that already won.
    private func finish(
        _ result: Result<OAuthCallbackResult, Error>,
        abortConnection: Bool = false,
        beforeResume: (() -> Void)? = nil
    ) {
        stateLock.lock()
        guard !finished else {
            stateLock.unlock()
            return
        }
        finished = true
        if listenSocket >= 0 { _ = shutdown(listenSocket, SHUT_RDWR) }
        if abortConnection, clientSocket >= 0 { _ = shutdown(clientSocket, SHUT_RDWR) }
        let cont = continuation
        continuation = nil
        if cont == nil { pendingResult = result }
        stateLock.unlock()
        beforeResume?()
        cont?.resume(with: result)
    }

    func stop() {
        finish(.failure(LLMError.providerError(message: Self.cancellationMessage)), abortConnection: true)
    }

    // MARK: - Private

    private func acceptLoop(_ fd: Int32) {
        defer {
            stateLock.lock()
            listenSocket = -1
            close(fd)
            stateLock.unlock()
        }
        while true {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(fd, sockPtr, &addrLen)
                }
            }
            guard clientFd >= 0 else { return }

            stateLock.lock()
            guard !finished else {
                stateLock.unlock()
                close(clientFd)
                return
            }
            clientSocket = clientFd
            stateLock.unlock()

            // Cancellation may close the peer while a response is being sent.
            var noSigPipe: Int32 = 1
            setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            logger.info("[Server] Accepted connection")
            handleConnection(clientFd)

            stateLock.lock()
            clientSocket = -1
            close(clientFd)
            let done = finished
            stateLock.unlock()
            if done { return }
        }
    }

    private func handleConnection(_ fd: Int32) {

        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = read(fd, &buffer, buffer.count)
        guard bytesRead > 0 else { return }

        let requestString = String(bytes: buffer[0..<bytesRead], encoding: .utf8) ?? ""
        let lines = requestString.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first else { return }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        if method == "OPTIONS" {
            handleOptionsPreflight(fd: fd, headerLines: lines.dropFirst())
            return
        }

        if method == "GET", path == callbackPath || path.hasPrefix(callbackPath + "?") {
            handleCallback(fd: fd, path: path)
        } else {
            let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = response.withCString { write(fd, $0, strlen($0)) }
        }
    }

    /// CORS preflight reply. Some OAuth providers (e.g. xAI auth.x.ai) probe the
    /// redirect_uri before navigating to it. We accept it only when the Origin
    /// belongs to an explicitly trusted host list passed at server init time.
    private func handleOptionsPreflight(fd: Int32, headerLines: ArraySlice<Substring>) {
        var origin: String?
        for line in headerLines {
            if line.isEmpty { break }
            let kv = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            if kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "origin" {
                origin = kv[1].trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let allowOrigin: String
        if !optionsCORSAllowedHosts.isEmpty,
           let originStr = origin,
           let originHost = URL(string: originStr)?.host?.lowercased(),
           optionsCORSAllowedHosts.contains(originHost) {
            allowOrigin = originStr
        } else {
            allowOrigin = "null"
        }
        let response = "HTTP/1.1 204 No Content\r\n" +
            "Access-Control-Allow-Origin: \(allowOrigin)\r\n" +
            "Access-Control-Allow-Methods: GET, OPTIONS\r\n" +
            "Access-Control-Allow-Headers: *\r\n" +
            "Access-Control-Max-Age: 600\r\n" +
            "Content-Length: 0\r\n" +
            "Connection: close\r\n\r\n"
        _ = response.withCString { write(fd, $0, strlen($0)) }
    }

    private func handleCallback(fd: Int32, path: String) {
        guard let components = URLComponents(string: "http://localhost\(path)") else {
            sendErrorPage(fd: fd, message: "Invalid callback URL")
            return
        }

        let queryItems = components.queryItems ?? []
        let code = queryItems.first(where: { $0.name == "code" })?.value
        let state = queryItems.first(where: { $0.name == "state" })?.value

        logger.info("[Server] Callback — code present: \(code != nil), state present: \(state != nil)")

        guard let code, !code.isEmpty else {
            let denied = queryItems.contains { $0.name == "error" && $0.value == "access_denied" }
            let errorMsg = denied ? "access_denied" : "Authorization was not completed"
            logger.error("[Server] Authorization failed")
            finish(.failure(LLMError.providerError(message: "OAuth error: \(errorMsg)"))) {
                self.sendErrorPage(fd: fd, message: errorMsg)
            }
            return
        }

        // Claim the outcome before Safari can close on the success page.
        finish(.success(OAuthCallbackResult(code: code, state: state))) {
            self.sendSuccessPage(fd: fd)
        }
    }

    private func sendSuccessPage(fd: Int32) {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"><title>Authorization Successful</title>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
            body { font-family: -apple-system, sans-serif; display: flex;
                   justify-content: center; align-items: center; height: 100vh;
                   margin: 0; background: #f5f5f7; }
            .card { text-align: center; padding: 40px; background: white;
                    border-radius: 16px; box-shadow: 0 2px 10px rgba(0,0,0,0.1); }
            h1 { color: #1a1a1a; font-size: 24px; }
            p { color: #666; margin-top: 8px; }
        </style>
        </head>
        <body>
        <div class="card">
            <h1>Authorization Successful</h1>
            <p>You can close this tab and return to the app.</p>
        </div>
        </body>
        </html>
        """
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        _ = response.withCString { write(fd, $0, strlen($0)) }
    }

    private func sendErrorPage(fd: Int32, message: String) {
        let html = "<html><body><h1>Authorization Failed</h1><p>\(message)</p></body></html>"
        let response = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        _ = response.withCString { write(fd, $0, strlen($0)) }
    }
}

// MARK: - Helpers

private extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
