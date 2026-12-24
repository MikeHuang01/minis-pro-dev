//
//  MarketplaceView.swift
//  Minis
//
//  [T-marketplace] Browse-and-install screen with two tabs:
//
//  • MCP Servers — the official MCP registry
//    (GET https://registry.modelcontextprotocol.io/v0/servers?limit=50&search=…,
//    paginated through `metadata.nextCursor` → `&cursor=`). Only entries whose
//    official `_meta` marks them `isLatest` (or that carry no such flag) are
//    listed, de-duplicated by name. A server installs either as a remote
//    (streamable-http / sse URL + optional headers) or as a STDIO package
//    (npm → `npx -y id@version`, PyPI → `uvx id==version`, env vars from the
//    registry's `environmentVariables`). The result is a plain
//    `MCPServerConfig` handed to `MCPStore.add`, exactly like the manual form.
//
//  • Skills — a GitHub repository laid out as a skills marketplace (default
//    `anthropics/skills`). Skill folders come from the repo's
//    `.claude-plugin/marketplace.json` (`plugins[].source` + `plugins[].skills`);
//    without one, the GitHub contents API lists `skills/` (or the root). Each
//    SKILL.md is fetched from raw.githubusercontent.com for its name and
//    description, and installs through `SkillStore.commitGitHubImport`, which
//    also pulls the sibling files (scripts/, references/, …).
//
//  Pushed inside an existing navigation stack; iOS 14 APIs / Compat14 helpers only.
//

import SwiftUI
import Combine

/// Holds references without touching either singleton in a View initializer.
/// Once a Marketplace screen is actually shown, it attaches to the stores and
/// forwards their change notifications so the installed marks remain live.
@MainActor
private final class MarketplaceStoreObserver: ObservableObject {
    @Published private(set) var mcp: MCPStore?
    @Published private(set) var skills: SkillStore?
    private var cancellables: Set<AnyCancellable> = []

    func loadMCP() {
        guard mcp == nil else { return }
        let store = MCPStore.shared
        mcp = store
        cancellables.insert(store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        })
    }

    func loadSkills() {
        guard skills == nil else { return }
        let store = SkillStore.shared
        skills = store
        cancellables.insert(store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        })
    }
}

// MARK: - Networking  // [T-marketplace]

enum MarketplaceError: LocalizedError {
    case http(Int)
    case invalidURL
    case invalidSource
    case noSkills

    var errorDescription: String? {
        switch self {
        case .http(let code):
            if code == 403 || code == 429 {
                return AppLocalized("The server is rate-limiting requests. Try again in a few minutes.")
            }
            return AppLocalized("Request failed (HTTP \(code)).")
        case .invalidURL:
            return AppLocalized("Invalid URL.")
        case .invalidSource:
            return AppLocalized("Enter a GitHub repository as owner/repo, owner/repo@branch or a github.com link.")
        case .noSkills:
            return AppLocalized("No skills were found in this repository.")
        }
    }
}

enum MarketplaceNet {
    /// GET `url`; returns the body and the HTTP status (0 when not HTTP).
    static func get(_ url: URL, accept: String? = nil) async throws -> (data: Data, status: Int) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        if let accept = accept {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        // [R19.5 E3] Marketplace discovery/skill fetches follow the shared
        // network lease and the configured route (plain() == shared when
        // direct, so behaviour is unchanged on a direct network).
        let (data, response) = try await HeavyResourceScheduler.shared.withLease(.network) {
            try await NetworkSessionFactory.plain().compat14Data(for: request)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }
}

/// Dynamic coding key, used for `_meta`'s namespaced keys.
struct MarketplaceAnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Decodes `T` or swallows the error, so one malformed registry entry does not
/// fail the whole page.
struct MarketplaceLossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

// MARK: - MCP registry models  // [T-marketplace]

/// An `environmentVariables[]` entry of a package, or a `headers[]` entry of a remote.
struct MarketplaceMCPInput: Decodable {
    let name: String?
    let description: String?
    let isRequired: Bool
    let isSecret: Bool
    let defaultValue: String?
    let value: String?

    private enum CodingKeys: String, CodingKey {
        case name, description, isRequired, isSecret, value
        case defaultValue = "default"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        isRequired = (try? c.decodeIfPresent(Bool.self, forKey: .isRequired)) ?? false
        isSecret = (try? c.decodeIfPresent(Bool.self, forKey: .isSecret)) ?? false
        defaultValue = try? c.decodeIfPresent(String.self, forKey: .defaultValue)
        value = try? c.decodeIfPresent(String.self, forKey: .value)
    }

    /// What the input field starts with: a header's value template
    /// ("Bearer {api_key}") or the variable's default.
    var initialValue: String { value ?? defaultValue ?? "" }
}

struct MarketplaceMCPServer: Decodable, Identifiable {
    struct Remote: Decodable {
        let type: String?
        let url: String?
        let headers: [MarketplaceMCPInput]

        private enum CodingKeys: String, CodingKey { case type, url, headers }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            url = try? c.decodeIfPresent(String.self, forKey: .url)
            let raw: [MarketplaceLossy<MarketplaceMCPInput>] =
                (try? c.decodeIfPresent([MarketplaceLossy<MarketplaceMCPInput>].self, forKey: .headers)) ?? []
            headers = raw.compactMap { $0.value }
        }
    }

    struct Package: Decodable {
        let registryType: String?
        let identifier: String?
        let version: String?
        let transportType: String?
        let environmentVariables: [MarketplaceMCPInput]

        private enum CodingKeys: String, CodingKey {
            case registryType, identifier, version, transport, environmentVariables
        }

        private struct Transport: Decodable {
            let type: String?
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            registryType = try? c.decodeIfPresent(String.self, forKey: .registryType)
            identifier = try? c.decodeIfPresent(String.self, forKey: .identifier)
            version = try? c.decodeIfPresent(String.self, forKey: .version)
            let transport: Transport? = try? c.decodeIfPresent(Transport.self, forKey: .transport)
            transportType = transport?.type
            let raw: [MarketplaceLossy<MarketplaceMCPInput>] =
                (try? c.decodeIfPresent([MarketplaceLossy<MarketplaceMCPInput>].self,
                                        forKey: .environmentVariables)) ?? []
            environmentVariables = raw.compactMap { $0.value }
        }
    }

    private struct Repository: Decodable {
        let url: String?
    }

    let name: String
    let title: String?
    let description: String?
    let version: String?
    let websiteURL: String?
    let repositoryURL: String?
    let remotes: [Remote]
    let packages: [Package]

    var id: String { name }

    private enum CodingKeys: String, CodingKey {
        case name, title, description, version, remotes, packages, repository
        case websiteURL = "websiteUrl"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        version = try? c.decodeIfPresent(String.self, forKey: .version)
        websiteURL = try? c.decodeIfPresent(String.self, forKey: .websiteURL)
        let repo: Repository? = try? c.decodeIfPresent(Repository.self, forKey: .repository)
        repositoryURL = repo?.url
        let rawRemotes: [MarketplaceLossy<Remote>] =
            (try? c.decodeIfPresent([MarketplaceLossy<Remote>].self, forKey: .remotes)) ?? []
        remotes = rawRemotes.compactMap { $0.value }
        let rawPackages: [MarketplaceLossy<Package>] =
            (try? c.decodeIfPresent([MarketplaceLossy<Package>].self, forKey: .packages)) ?? []
        packages = rawPackages.compactMap { $0.value }
    }
}

/// One `servers[]` element: `{ "server": {…}, "_meta": {…} }`.
struct MarketplaceRegistryEntry: Decodable {
    let server: MarketplaceMCPServer
    /// `_meta["io.modelcontextprotocol.registry/official"].isLatest`; nil when absent.
    let isLatest: Bool?

    private enum CodingKeys: String, CodingKey {
        case server
        case meta = "_meta"
    }

    private struct Official: Decodable {
        let isLatest: Bool?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.decode(MarketplaceMCPServer.self, forKey: .server)
        if let meta = try? c.nestedContainer(keyedBy: MarketplaceAnyKey.self, forKey: .meta),
           let official = try? meta.decode(Official.self,
                                           forKey: MarketplaceAnyKey("io.modelcontextprotocol.registry/official")) {
            isLatest = official.isLatest
        } else {
            isLatest = nil
        }
    }
}

struct MarketplaceRegistryPage: Decodable {
    let entries: [MarketplaceRegistryEntry]
    let nextCursor: String?

    private enum CodingKeys: String, CodingKey { case servers, metadata }

    private struct Metadata: Decodable {
        let nextCursor: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode([MarketplaceLossy<MarketplaceRegistryEntry>].self, forKey: .servers)
        entries = raw.compactMap { $0.value }
        let metadata: Metadata? = try? c.decodeIfPresent(Metadata.self, forKey: .metadata)
        let cursor = metadata?.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        nextCursor = cursor.isEmpty ? nil : cursor
    }
}

// MARK: - Install options  // [T-marketplace]

/// One way to install a registry server: a remote endpoint or a STDIO package.
struct MarketplaceMCPInstallOption {
    enum Kind { case remote, package }

    /// Stable key ("r0", "p1") used to keep each option's input values apart.
    let key: String
    let kind: Kind
    let label: String
    /// URL (remote) or the command line (package), shown under the picker.
    let detail: String
    let inputs: [MarketplaceMCPInput]
    /// nil when Minis can install it; otherwise why not.
    let unsupportedReason: String?
    let url: String?
    let command: String?
    let args: [String]

    var isSupported: Bool { unsupportedReason == nil }
}

extension MarketplaceMCPServer {
    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return name.split(separator: "/").last.map(String.init) ?? name
    }

    /// servers.json key suggested for this server: the part after the
    /// namespace ("io.github.acme/weather" → "weather"), limited to
    /// letters, digits, "-", "_" and ".".
    var suggestedID: String {
        let leaf = name.split(separator: "/").last.map(String.init) ?? name
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var out = ""
        for scalar in leaf.unicodeScalars {
            out.unicodeScalars.append(allowed.contains(scalar) ? scalar : "-")
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "mcp-server" : trimmed
    }

    /// Short labels for the list row ("Remote", "npm", "PyPI", …).
    var badges: [String] {
        var out: [String] = []
        if remotes.contains(where: { !($0.url ?? "").isEmpty }) {
            out.append(AppLocalized("Remote"))
        }
        for package in packages {
            let label = Self.registryLabel(package.registryType)
            if !out.contains(label) { out.append(label) }
        }
        return out
    }

    static func registryLabel(_ type: String?) -> String {
        switch (type ?? "").lowercased() {
        case "npm": return "npm"
        case "pypi": return "PyPI"
        case "oci": return "Docker"
        case "nuget": return "NuGet"
        case "mcpb": return "MCPB"
        case "": return AppLocalized("Package")
        default: return type ?? ""
        }
    }

    static func transportLabel(_ type: String?) -> String {
        switch (type ?? "").lowercased() {
        case "streamable-http": return "Streamable HTTP"
        case "sse": return "SSE"
        case "": return "HTTP"
        default: return type ?? "HTTP"
        }
    }

    var installOptions: [MarketplaceMCPInstallOption] {
        var options: [MarketplaceMCPInstallOption] = []

        for (index, remote) in remotes.enumerated() {
            let url = (remote.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { continue }
            var reason: String?
            if !(url.lowercased().hasPrefix("https://") || url.lowercased().hasPrefix("http://")) {
                reason = AppLocalized("Only http(s) endpoints are supported.")
            } else if MarketplaceText.hasPlaceholder(url) {
                reason = AppLocalized("This endpoint URL contains placeholders that must be filled in by hand.")
            }
            options.append(MarketplaceMCPInstallOption(
                key: "r\(index)",
                kind: .remote,
                label: AppLocalized("Remote") + " · " + Self.transportLabel(remote.type),
                detail: url,
                inputs: remote.headers.filter { !($0.name ?? "").isEmpty },
                unsupportedReason: reason,
                url: url,
                command: nil,
                args: []))
        }

        for (index, package) in packages.enumerated() {
            let identifier = (package.identifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty else { continue }
            let version = (package.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let registry = (package.registryType ?? "").lowercased()
            let transport = (package.transportType ?? "stdio").lowercased()

            var command: String?
            var args: [String] = []
            var reason: String?
            switch registry {
            case "npm":
                command = "npx"
                args = ["-y", version.isEmpty ? identifier : "\(identifier)@\(version)"]
            case "pypi":
                command = "uvx"
                args = [version.isEmpty ? identifier : "\(identifier)==\(version)"]
            default:
                reason = AppLocalized("Minis can only run npm and PyPI packages.")
            }
            if reason == nil && transport != "stdio" {
                reason = AppLocalized("Only packages that use the STDIO transport are supported.")
            }
            let commandLine = ([command ?? ""] + args).filter { !$0.isEmpty }.joined(separator: " ")
            options.append(MarketplaceMCPInstallOption(
                key: "p\(index)",
                kind: .package,
                label: Self.registryLabel(package.registryType) + " · " + identifier,
                detail: commandLine.isEmpty ? identifier : commandLine,
                inputs: package.environmentVariables.filter { !($0.name ?? "").isEmpty },
                unsupportedReason: reason,
                url: nil,
                command: command,
                args: args))
        }

        // Installable options first, keeping registry order otherwise.
        return options.filter { $0.isSupported } + options.filter { !$0.isSupported }
    }

    /// True when servers.json already holds this server: same key, same
    /// remote URL, or a STDIO entry launching the same package.
    func isInstalled(in configs: [MCPServerConfig]) -> Bool {
        let urls = Set(remotes.compactMap { $0.url?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })
        let identifiers = packages.compactMap { $0.identifier }.filter { !$0.isEmpty }
        let key = suggestedID
        return configs.contains { config in
            if config.id == key { return true }
            if let url = config.url, urls.contains(url) { return true }
            if let args = config.args {
                return args.contains { arg in
                    identifiers.contains { id in
                        arg == id || arg.hasPrefix(id + "@") || arg.hasPrefix(id + "==")
                    }
                }
            }
            return false
        }
    }
}

enum MarketplaceText {
    /// `{name}`-style template placeholder still present.
    static func hasPlaceholder(_ text: String) -> Bool {
        text.range(of: "\\{[^{}]+\\}", options: .regularExpression) != nil
    }

    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - MCP model  // [T-marketplace]

@MainActor
final class MarketplaceMCPModel: ObservableObject {
    @Published var query: String = "" {
        didSet {
            if query != oldValue { start(debounce: 0.4) }
        }
    }
    @Published private(set) var servers: [MarketplaceMCPServer] = []
    @Published private(set) var nextCursor: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorText: String?
    @Published private(set) var hasLoaded = false

    private var searchTask: Task<Void, Never>?
    private var moreTask: Task<Void, Never>?
    private var generation = 0
    private var activeSearch = ""
    private var seenNames: Set<String> = []

    func loadIfNeeded() {
        if !hasLoaded && !isLoading { start(debounce: 0) }
    }

    func reload() {
        start(debounce: 0)
    }

    func loadMore() {
        guard let cursor = nextCursor, !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        errorText = nil
        let gen = generation
        let search = activeSearch
        moreTask = Task { [weak self] in
            do {
                let page = try await MarketplaceMCPModel.fetchPage(search: search, cursor: cursor)
                guard let self = self, gen == self.generation else { return }
                self.append(page)
                self.isLoadingMore = false
            } catch {
                guard let self = self, gen == self.generation else { return }
                if !Task.isCancelled { self.errorText = error.localizedDescription }
                self.isLoadingMore = false
            }
        }
    }

    private func start(debounce: Double) {
        searchTask?.cancel()
        moreTask?.cancel()
        generation += 1
        let gen = generation
        let search = MarketplaceText.trimmed(query)
        isLoading = true
        isLoadingMore = false
        errorText = nil
        searchTask = Task { [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
                if Task.isCancelled { return }
            }
            do {
                let page = try await MarketplaceMCPModel.fetchPage(search: search, cursor: nil)
                guard let self = self, gen == self.generation else { return }
                self.activeSearch = search
                self.servers = []
                self.seenNames = []
                self.append(page)
                self.isLoading = false
                self.hasLoaded = true
            } catch {
                guard let self = self, gen == self.generation else { return }
                if !Task.isCancelled {
                    self.errorText = error.localizedDescription
                    self.servers = []
                    self.nextCursor = nil
                }
                self.isLoading = false
                self.hasLoaded = true
            }
        }
    }

    private func append(_ page: MarketplaceRegistryPage) {
        var added: [MarketplaceMCPServer] = []
        for entry in page.entries where entry.isLatest != false {
            let name = entry.server.name
            guard !seenNames.contains(name) else { continue }
            seenNames.insert(name)
            added.append(entry.server)
        }
        servers.append(contentsOf: added)
        nextCursor = page.nextCursor
    }

    nonisolated static func fetchPage(search: String, cursor: String?) async throws -> MarketplaceRegistryPage {
        guard var components = URLComponents(string: "https://registry.modelcontextprotocol.io/v0/servers") else {
            throw MarketplaceError.invalidURL
        }
        var items = [URLQueryItem(name: "limit", value: "50")]
        if !search.isEmpty { items.append(URLQueryItem(name: "search", value: search)) }
        if let cursor = cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        components.queryItems = items
        // URLComponents leaves "+" alone, which servers read as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw MarketplaceError.invalidURL }
        let result = try await MarketplaceNet.get(url, accept: "application/json")
        guard result.status == 200 else { throw MarketplaceError.http(result.status) }
        return try JSONDecoder().decode(MarketplaceRegistryPage.self, from: result.data)
    }
}

// MARK: - Skills source + model  // [T-marketplace]

struct MarketplaceGitHubSource: Equatable {
    let owner: String
    let repo: String
    let branch: String?

    var display: String {
        branch.map { "\(owner)/\(repo)@\($0)" } ?? "\(owner)/\(repo)"
    }

    /// Accepts "owner/repo", "owner/repo@branch", "github.com/owner/repo",
    /// "https://github.com/owner/repo[.git]" and ".../tree/<branch>".
    static func parse(_ text: String) -> MarketplaceGitHubSource? {
        var s = MarketplaceText.trimmed(text)
        for prefix in ["https://", "http://"] where s.lowercased().hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        for prefix in ["www.github.com/", "github.com/"] where s.lowercased().hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        let parts = s.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        var branch: String?
        if let at = repo.firstIndex(of: "@") {
            let b = String(repo[repo.index(after: at)...])
            repo = String(repo[..<at])
            branch = b.isEmpty ? nil : b
        }
        if repo.lowercased().hasSuffix(".git") { repo = String(repo.dropLast(4)) }
        if parts.count >= 4, parts[2] == "tree" || parts[2] == "blob" {
            branch = parts[3]
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !owner.isEmpty, !repo.isEmpty,
              owner.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              repo.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return MarketplaceGitHubSource(owner: owner, repo: repo, branch: branch)
    }

    func rawURL(branch: String, path: String) -> URL? {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encoded)")
    }

    func skillMDURL(branch: String, dir: String) -> URL? {
        rawURL(branch: branch, path: dir.isEmpty ? "SKILL.md" : dir + "/SKILL.md")
    }

    /// github.com link of a skill folder; what SkillStore's GitHub import takes.
    func treeURL(branch: String, dir: String) -> String {
        let base = "https://github.com/\(owner)/\(repo)/tree/\(branch)"
        return dir.isEmpty ? base : base + "/" + dir
    }
}

struct MarketplaceSkillItem: Identifiable {
    var id: String { path }
    let path: String
    let name: String
    let description: String
    let group: String?
    let content: String
    let body: String
    let sourceURL: String
    let slug: String
}

/// Network side of skill discovery; runs off the main actor.
enum MarketplaceSkillsFetcher {
    struct Ref {
        let path: String
        let group: String?
    }

    struct Discovery {
        let branch: String
        let refs: [Ref]
    }

    struct Fetched {
        let ref: Ref
        let content: String
    }

    static func normalize(_ path: String) -> String {
        var out: [String] = []
        for part in path.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if !out.isEmpty { out.removeLast() }
                continue
            }
            out.append(String(part))
        }
        return out.joined(separator: "/")
    }

    /// Skill folders listed by `.claude-plugin/marketplace.json`.
    static func parseMarketplaceJSON(_ data: Data) -> [Ref] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let plugins = object["plugins"] as? [[String: Any]] else { return [] }
        var refs: [Ref] = []
        var seen: Set<String> = []
        for plugin in plugins {
            // Object sources point at other repositories; only local ones are browsable here.
            let source: String
            if let s = plugin["source"] as? String {
                source = s
            } else if plugin["source"] == nil {
                source = "./"
            } else {
                continue
            }
            guard let skills = plugin["skills"] as? [String] else { continue }
            let group = plugin["name"] as? String
            for skill in skills {
                let path = normalize(source + "/" + skill)
                guard !seen.contains(path) else { continue }
                seen.insert(path)
                refs.append(Ref(path: path, group: group))
            }
        }
        return refs
    }

    static func defaultBranch(_ source: MarketplaceGitHubSource) async -> String? {
        guard let url = URL(string: "https://api.github.com/repos/\(source.owner)/\(source.repo)"),
              let result = try? await MarketplaceNet.get(url, accept: "application/vnd.github+json"),
              result.status == 200,
              let object = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any] else {
            return nil
        }
        return object["default_branch"] as? String
    }

    static func discover(_ source: MarketplaceGitHubSource) async throws -> Discovery {
        // 1. marketplace.json on the given branch, else main / master.
        let candidates = source.branch.map { [$0] } ?? ["main", "master"]
        var lastStatus = 0
        for branch in candidates {
            guard let url = source.rawURL(branch: branch, path: ".claude-plugin/marketplace.json") else { continue }
            let result = try await MarketplaceNet.get(url)
            lastStatus = result.status
            if result.status == 200 {
                let refs = parseMarketplaceJSON(result.data)
                if !refs.isEmpty { return Discovery(branch: branch, refs: refs) }
            }
        }

        // 2. GitHub contents API: skills/ first, then the repository root.
        var branch = source.branch
        if branch == nil { branch = await defaultBranch(source) }
        let resolvedBranch = branch ?? "main"
        for dir in ["skills", ""] {
            var urlString = "https://api.github.com/repos/\(source.owner)/\(source.repo)/contents"
            if !dir.isEmpty { urlString += "/" + dir }
            urlString += "?ref=" + (resolvedBranch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? resolvedBranch)
            guard let url = URL(string: urlString) else { continue }
            let result = try await MarketplaceNet.get(url, accept: "application/vnd.github+json")
            lastStatus = result.status
            if result.status == 403 || result.status == 429 { throw MarketplaceError.http(result.status) }
            guard result.status == 200,
                  let list = try? JSONSerialization.jsonObject(with: result.data) as? [[String: Any]] else { continue }
            if list.contains(where: { ($0["type"] as? String) == "file" && ($0["name"] as? String) == "SKILL.md" }) {
                return Discovery(branch: resolvedBranch, refs: [Ref(path: dir, group: nil)])
            }
            let dirs: [Ref] = list.compactMap { entry in
                guard (entry["type"] as? String) == "dir",
                      let name = entry["name"] as? String, !name.hasPrefix("."),
                      let path = entry["path"] as? String else { return nil }
                return Ref(path: path, group: nil)
            }
            if !dirs.isEmpty { return Discovery(branch: resolvedBranch, refs: dirs) }
        }
        if lastStatus != 0 && lastStatus != 200 && lastStatus != 404 {
            throw MarketplaceError.http(lastStatus)
        }
        throw MarketplaceError.noSkills
    }

    /// Fetches each folder's SKILL.md concurrently; folders without one are dropped.
    static func fetchSkillFiles(_ source: MarketplaceGitHubSource, discovery: Discovery) async -> [Fetched] {
        let refs = Array(discovery.refs.prefix(120))
        let contents: [Int: String] = await withTaskGroup(of: (Int, String?).self) { group in
            for (index, ref) in refs.enumerated() {
                let url = source.skillMDURL(branch: discovery.branch, dir: ref.path)
                group.addTask {
                    guard let url = url,
                          let result = try? await MarketplaceNet.get(url),
                          result.status == 200,
                          let text = String(data: result.data, encoding: .utf8),
                          !MarketplaceText.trimmed(text).isEmpty else {
                        return (index, nil)
                    }
                    return (index, text)
                }
            }
            var out: [Int: String] = [:]
            for await pair in group {
                if let text = pair.1 { out[pair.0] = text }
            }
            return out
        }
        var fetched: [Fetched] = []
        for (index, ref) in refs.enumerated() {
            if let text = contents[index] {
                fetched.append(Fetched(ref: ref, content: text))
            }
        }
        return fetched
    }
}

@MainActor
final class MarketplaceSkillsModel: ObservableObject {
    nonisolated static let defaultSource = "anthropics/skills"

    @Published var sourceText: String = MarketplaceSkillsModel.defaultSource
    @Published var filter: String = ""
    @Published private(set) var items: [MarketplaceSkillItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var loadedSource: MarketplaceGitHubSource?
    @Published private(set) var hasLoaded = false

    private var loadTask: Task<Void, Never>?
    private var generation = 0

    var filteredItems: [MarketplaceSkillItem] {
        let q = MarketplaceText.trimmed(filter).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.name.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
                || $0.path.lowercased().contains(q)
                || ($0.group ?? "").lowercased().contains(q)
        }
    }

    func loadIfNeeded() {
        if !hasLoaded && !isLoading { load() }
    }

    func resetToDefault() {
        sourceText = Self.defaultSource
        load()
    }

    func load() {
        loadTask?.cancel()
        generation += 1
        let gen = generation
        guard let source = MarketplaceGitHubSource.parse(sourceText) else {
            errorText = MarketplaceError.invalidSource.errorDescription
            items = []
            hasLoaded = true
            return
        }
        isLoading = true
        errorText = nil
        items = []
        loadTask = Task { [weak self] in
            do {
                let discovery = try await MarketplaceSkillsFetcher.discover(source)
                let fetched = await MarketplaceSkillsFetcher.fetchSkillFiles(source, discovery: discovery)
                guard let self = self, gen == self.generation else { return }
                let built = fetched.map { self.makeItem($0, source: source, branch: discovery.branch) }
                self.items = built.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                self.loadedSource = source
                self.errorText = built.isEmpty ? MarketplaceError.noSkills.errorDescription : nil
                self.isLoading = false
                self.hasLoaded = true
            } catch {
                guard let self = self, gen == self.generation else { return }
                if !Task.isCancelled { self.errorText = error.localizedDescription }
                self.isLoading = false
                self.hasLoaded = true
            }
        }
    }

    private func makeItem(_ fetched: MarketplaceSkillsFetcher.Fetched,
                          source: MarketplaceGitHubSource,
                          branch: String) -> MarketplaceSkillItem {
        let parsed = SkillStore.parse(skillMD: fetched.content)
        let folder = fetched.ref.path.split(separator: "/").last.map(String.init) ?? source.repo
        let name = parsed.name == SkillStore.defaultSkillName ? folder : parsed.name
        return MarketplaceSkillItem(
            path: fetched.ref.path,
            name: name,
            description: parsed.description,
            group: fetched.ref.group,
            content: fetched.content,
            body: parsed.body,
            sourceURL: source.treeURL(branch: branch, dir: fetched.ref.path),
            slug: SkillStore.slugify(name))
    }
}

// MARK: - MarketplaceView  // [T-marketplace]

struct MarketplaceView: View {
    private enum Tab: Hashable {
        case mcp, skills
    }

    @State private var tab: Tab = .mcp
    @State private var visitedTabs: Set<Tab> = []
    @StateObject private var mcpModel = MarketplaceMCPModel()
    @StateObject private var skillsModel = MarketplaceSkillsModel()
    // Singleton initialization opens SQLite, migrates and scans skill files.
    // This observer itself is cheap; its stores attach only in onAppear.
    @StateObject private var stores = MarketplaceStoreObserver()

    init() {}

    var body: some View {
        VStack(spacing: 0) {
            Picker(AppLocalized("Marketplace"), selection: $tab) {
                Text(AppLocalized("MCP Servers")).tag(Tab.mcp)
                Text(AppLocalized("Skills")).tag(Tab.skills)
            }
            .pickerStyle(SegmentedPickerStyle())
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if tab == .mcp {
                mcpList
            } else {
                skillsList
            }
        }
        .background(Color(UIColor.systemGroupedBackground).edgesIgnoringSafeArea(.all))
        .navigationTitle(Text(AppLocalized("Marketplace")))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button {
                    if tab == .mcp { mcpModel.reload() } else { skillsModel.load() }
                } label: {
                    Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                }
                .disabled(tab == .mcp ? mcpModel.isLoading : skillsModel.isLoading)
                .accessibilityLabel(Text(AppLocalized("Reload")))
            }
        }
        .onAppear {
            loadTabIfNeeded(tab)
        }
        .onChange(of: tab) { newTab in
            loadTabIfNeeded(newTab)
        }
    }

    private func loadTabIfNeeded(_ selectedTab: Tab) {
        guard visitedTabs.insert(selectedTab).inserted else { return }
        switch selectedTab {
        case .mcp:
            stores.loadMCP()
            stores.mcp?.load()
            mcpModel.loadIfNeeded()
        case .skills:
            stores.loadSkills()
            stores.skills?.reload()
            skillsModel.loadIfNeeded()
        }
    }

    // MARK: MCP tab

    private var mcpList: some View {
        List {
            Section {
                MarketplaceSearchField(prompt: AppLocalized("Search MCP servers"), text: $mcpModel.query)
            }

            if let error = mcpModel.errorText {
                Section {
                    MarketplaceErrorRow(message: error) { mcpModel.reload() }
                }
            }

            if mcpModel.isLoading && mcpModel.servers.isEmpty {
                Section {
                    MarketplaceLoadingRow(text: AppLocalized("Loading servers…"))
                }
            } else if mcpModel.hasLoaded && mcpModel.servers.isEmpty && mcpModel.errorText == nil {
                Section {
                    MarketplaceEmptyRow(symbol: "puzzlepiece.extension",
                                        title: AppLocalized("No Servers Found"),
                                        message: AppLocalized("Try a different search term."))
                }
            }

            if !mcpModel.servers.isEmpty {
                Section(footer: Text(AppLocalized("Listed from the official MCP Registry (registry.modelcontextprotocol.io). Servers are published by third parties; review them before installing."))) {
                    ForEach(mcpModel.servers) { server in
                        // 使用尾随构建器，详情页只在用户点击时创建；旧式
                        // destination 参数会在 List 评估每一行时同步构造所有详情。
                        NavigationLink {
                            MarketplaceMCPDetailView(server: server)
                        } label: {
                            MarketplaceMCPRow(server: server,
                                              installed: server.isInstalled(in: stores.mcp?.servers ?? []))
                        }
                    }
                    if mcpModel.nextCursor != nil {
                        loadMoreRow
                    }
                }
            }
        }
        .compatInsetGroupedList()
    }

    private var loadMoreRow: some View {
        HStack {
            Spacer()
            if mcpModel.isLoadingMore || mcpModel.isLoading {
                ProgressView()
            } else {
                Button(AppLocalized("Load More")) { mcpModel.loadMore() }
                    .buttonStyle(BorderlessButtonStyle())
            }
            Spacer()
        }
        .padding(.vertical, 4)
        // 不在 onAppear 自动翻页。List 会反复重建/预取这个行，自动调用会在
        // 游标尚未稳定时连续请求所有页面，造成内存和主线程工作无界增长。
    }

    // MARK: Skills tab

    private var skillsList: some View {
        List {
            Section(header: Text(AppLocalized("Source")),
                    footer: Text(AppLocalized("A GitHub repository with skill folders, read from its .claude-plugin/marketplace.json or its skills/ folder. Example: anthropics/skills"))) {
                HStack(spacing: 8) {
                    Image(systemName: CompatSymbol.resolve("shippingbox"))
                        .foregroundColor(.secondary)
                    TextField(AppLocalized("owner/repo"), text: $skillsModel.sourceText)
                        .disableAutocorrection(true)
                        .compat14TextInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .compat14OnSubmit { skillsModel.load() }
                    Button(AppLocalized("Load")) { skillsModel.load() }
                        .buttonStyle(BorderlessButtonStyle())
                        .disabled(skillsModel.isLoading
                                  || MarketplaceText.trimmed(skillsModel.sourceText).isEmpty)
                }
                if MarketplaceText.trimmed(skillsModel.sourceText) != MarketplaceSkillsModel.defaultSource {
                    Button(AppLocalized("Use Default Source")) { skillsModel.resetToDefault() }
                        .disabled(skillsModel.isLoading)
                }
            }

            if !skillsModel.items.isEmpty {
                Section {
                    MarketplaceSearchField(prompt: AppLocalized("Filter skills"), text: $skillsModel.filter)
                }
            }

            if let error = skillsModel.errorText {
                Section {
                    MarketplaceErrorRow(message: error) { skillsModel.load() }
                }
            }

            if skillsModel.isLoading {
                Section {
                    MarketplaceLoadingRow(text: AppLocalized("Loading skills…"))
                }
            } else if !skillsModel.items.isEmpty {
                let visible = skillsModel.filteredItems
                Section(header: Text(verbatim: skillsModel.loadedSource?.display ?? ""),
                        footer: Text(AppLocalized("Installed skills appear in Skills and can be updated from their source URL."))) {
                    if visible.isEmpty {
                        Text(AppLocalized("No skills match the filter."))
                            .foregroundColor(.secondary)
                    }
                    ForEach(visible) { item in
                        // 与 MCP 行保持同样的惰性目标，避免预先构造全部预览页。
                        NavigationLink {
                            MarketplaceSkillDetailView(item: item)
                        } label: {
                            MarketplaceSkillRow(item: item,
                                                installed: stores.skills?.skills.contains { $0.id == item.slug } ?? false)
                        }
                    }
                }
            }
        }
        .compatInsetGroupedList()
    }
}

// MARK: - Shared rows  // [T-marketplace]

private struct MarketplaceSearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                .foregroundColor(.secondary)
            TextField(prompt, text: $text)
                .disableAutocorrection(true)
                .compat14TextInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(BorderlessButtonStyle())
                .accessibilityLabel(Text(AppLocalized("Clear")))
            }
        }
    }
}

private struct MarketplaceLoadingRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct MarketplaceErrorRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(message)
                    .font(.subheadline)
            } icon: {
                Image(systemName: CompatSymbol.resolve("exclamationmark.triangle"))
                    .foregroundColor(.orange)
            }
            Button(AppLocalized("Try Again"), action: retry)
                .buttonStyle(BorderlessButtonStyle())
        }
        .padding(.vertical, 4)
    }
}

private struct MarketplaceEmptyRow: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve(symbol))
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

private struct MarketplaceBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }
}

private struct MarketplaceInstalledMark: View {
    var body: some View {
        Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
            .foregroundColor(.green)
            .accessibilityLabel(Text(AppLocalized("Installed")))
    }
}

private struct MarketplaceMCPRow: View {
    let server: MarketplaceMCPServer
    let installed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(server.displayTitle)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if installed { MarketplaceInstalledMark() }
                Spacer(minLength: 0)
            }
            Text(server.name)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let description = server.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                ForEach(server.badges, id: \.self) { badge in
                    MarketplaceBadge(text: badge)
                }
                if let version = server.version, !version.isEmpty {
                    Text(verbatim: "v" + version)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct MarketplaceSkillRow: View {
    let item: MarketplaceSkillItem
    let installed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if installed { MarketplaceInstalledMark() }
                Spacer(minLength: 0)
                if let group = item.group, !group.isEmpty {
                    MarketplaceBadge(text: group)
                }
            }
            if !item.description.isEmpty {
                Text(item.description)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - MCP detail  // [T-marketplace]

struct MarketplaceMCPDetailView: View {
    let server: MarketplaceMCPServer

    @StateObject private var stores = MarketplaceStoreObserver()
    @State private var serverID: String
    @State private var optionIndex: Int = 0
    /// Input values keyed "<option key>|<input name>".
    @State private var values: [String: String]
    @State private var showReplace = false
    @State private var showInstalled = false

    init(server: MarketplaceMCPServer) {
        self.server = server
        var initial: [String: String] = [:]
        for option in server.installOptions {
            for input in option.inputs {
                if let name = input.name {
                    initial[option.key + "|" + name] = input.initialValue
                }
            }
        }
        _serverID = State(initialValue: server.suggestedID)
        _values = State(initialValue: initial)
    }

    private var options: [MarketplaceMCPInstallOption] { server.installOptions }

    private var selectedOption: MarketplaceMCPInstallOption? {
        let all = options
        guard !all.isEmpty else { return nil }
        return all[min(max(optionIndex, 0), all.count - 1)]
    }

    private var trimmedID: String { MarketplaceText.trimmed(serverID) }

    private var idTaken: Bool { stores.mcp?.servers.contains { $0.id == trimmedID } ?? false }

    private func binding(for key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }

    private func usableValue(_ option: MarketplaceMCPInstallOption, _ input: MarketplaceMCPInput) -> String? {
        guard let name = input.name else { return nil }
        let value = MarketplaceText.trimmed(values[option.key + "|" + name] ?? "")
        if value.isEmpty || MarketplaceText.hasPlaceholder(value) { return nil }
        return value
    }

    private var missingRequired: [String] {
        guard let option = selectedOption else { return [] }
        return option.inputs.compactMap { input in
            guard input.isRequired, usableValue(option, input) == nil else { return nil }
            return input.name
        }
    }

    private var canInstall: Bool {
        guard let option = selectedOption, option.isSupported else { return false }
        return !trimmedID.isEmpty && missingRequired.isEmpty
    }

    var body: some View {
        List {
            infoSection
            installSection
            if let option = selectedOption, option.isSupported {
                Section(header: Text(AppLocalized("Server Name")),
                        footer: Text(idTaken
                                     ? AppLocalized("A server with this name exists and will be replaced.")
                                     : AppLocalized("The name the agent uses for this server."))) {
                    TextField(AppLocalized("Server name"), text: $serverID)
                        .disableAutocorrection(true)
                        .compat14TextInputAutocapitalization(.never)
                }
                if !option.inputs.isEmpty {
                    inputsSection(option)
                }
            }
            Section(footer: footerText) {
                Button {
                    if idTaken { showReplace = true } else { install() }
                } label: {
                    HStack {
                        Spacer()
                        Text(idTaken ? AppLocalized("Replace Server") : AppLocalized("Add Server"))
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                }
                .disabled(!canInstall)
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(Text(verbatim: server.displayTitle))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { stores.loadMCP() }
        .compatAlert(AppLocalized("Replace Existing Server?"),
                     isPresented: $showReplace,
                     message: AppLocalized("“\(trimmedID)” is already configured. Its settings will be overwritten.")) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            CompatAlertAction(AppLocalized("Replace"), role: .destructive) { install() }
        }
        .compatAlert(AppLocalized("Server Added"),
                     isPresented: $showInstalled,
                     message: AppLocalized("“\(trimmedID)” was added to MCP Integrations and is available to the agent.")) {
            CompatAlertAction(AppLocalized("OK")) {}
        }
    }

    private var footerText: Text {
        if selectedOption == nil {
            return Text(AppLocalized("This server publishes no remote endpoint or package that Minis can install."))
        }
        let missing = missingRequired
        if !missing.isEmpty {
            return Text(AppLocalized("Required: ") + missing.joined(separator: ", "))
        }
        return Text(AppLocalized("Values are saved in this server's configuration. You can edit it later in MCP Integrations."))
    }

    private var infoSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(server.displayTitle)
                        .font(.headline)
                if server.isInstalled(in: stores.mcp?.servers ?? []) { MarketplaceInstalledMark() }
                }
                Text(server.name)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                if let version = server.version, !version.isEmpty {
                    Text(verbatim: "v" + version)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let description = server.description, !description.isEmpty {
                    Text(description)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
            if let link = server.repositoryURL, let url = URL(string: link) {
                Link(destination: url) {
                    Label(AppLocalized("Repository"), systemImage: CompatSymbol.resolve("chevron.left.forwardslash.chevron.right"))
                }
            }
            if let link = server.websiteURL, let url = URL(string: link) {
                Link(destination: url) {
                    Label(AppLocalized("Website"), systemImage: CompatSymbol.resolve("safari"))
                }
            }
        }
    }

    private var installSection: some View {
        let all = options
        return Section(header: Text(AppLocalized("Install As"))) {
            if all.count > 1 {
                Picker(AppLocalized("Install As"), selection: $optionIndex) {
                    ForEach(all.indices, id: \.self) { index in
                        Text(all[index].label).tag(index)
                    }
                }
            }
            if let option = selectedOption {
                VStack(alignment: .leading, spacing: 4) {
                    if all.count == 1 {
                        Text(option.label)
                            .font(.subheadline)
                    }
                    Text(option.detail)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                    if let reason = option.unsupportedReason {
                        Label {
                            Text(reason)
                                .font(.caption)
                        } icon: {
                            Image(systemName: CompatSymbol.resolve("exclamationmark.triangle"))
                                .foregroundColor(.orange)
                        }
                    }
                }
                .padding(.vertical, 2)
            } else {
                Text(AppLocalized("No installable endpoint or package."))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func inputsSection(_ option: MarketplaceMCPInstallOption) -> some View {
        Section(header: Text(option.kind == .remote
                             ? AppLocalized("Headers")
                             : AppLocalized("Environment Variables")),
                footer: Text(AppLocalized("Replace any {placeholder} with your own value. Optional fields left empty are not saved."))) {
            ForEach(Array(option.inputs.enumerated()), id: \.offset) { pair in
                let input = pair.element
                let name = input.name ?? ""
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(name)
                            .font(.system(.caption, design: .monospaced))
                        if input.isRequired {
                            Text(AppLocalized("Required"))
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.orange)
                        }
                    }
                    if input.isSecret {
                        SecureField(AppLocalized("Value"), text: binding(for: option.key + "|" + name))
                    } else {
                        TextField(AppLocalized("Value"), text: binding(for: option.key + "|" + name))
                            .disableAutocorrection(true)
                            .compat14TextInputAutocapitalization(.never)
                    }
                    if let description = input.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func install() {
        guard canInstall, let option = selectedOption else { return }
        var collected: [String: String] = [:]
        for input in option.inputs {
            if let name = input.name, let value = usableValue(option, input) {
                collected[name] = value
            }
        }
        var config = MCPServerConfig(id: trimmedID, enabled: true)
        var note = AppLocalized("From the MCP Registry") + ": " + server.name
        if let version = server.version, !version.isEmpty { note += " v" + version }
        config.note = note
        switch option.kind {
        case .remote:
            config.url = option.url
            config.headers = collected.isEmpty ? nil : collected
        case .package:
            config.command = option.command
            config.args = option.args.isEmpty ? nil : option.args
            config.env = collected.isEmpty ? nil : collected
            // First launch downloads the package; give it longer than the 60s default.
            config.startupTimeoutSeconds = 180
        }
        guard let store = stores.mcp else { return }
        store.add(config)
        showInstalled = true
    }
}

// MARK: - Skill detail  // [T-marketplace]

struct MarketplaceSkillDetailView: View {
    let item: MarketplaceSkillItem

    @StateObject private var stores = MarketplaceStoreObserver()
    @State private var isInstalling = false
    @State private var showReplace = false
    @State private var showInstalled = false
    @State private var showError = false
    @State private var errorMessage = ""

    private static let previewLimit = 4000

    private var isInstalled: Bool { stores.skills?.skills.contains { $0.id == item.slug } ?? false }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.headline)
                        if isInstalled { MarketplaceInstalledMark() }
                        Spacer(minLength: 0)
                        if let group = item.group, !group.isEmpty {
                            MarketplaceBadge(text: group)
                        }
                    }
                    Text(item.path.isEmpty ? "/" : item.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                    if !item.description.isEmpty {
                        Text(item.description)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
                if let url = URL(string: item.sourceURL) {
                    Link(destination: url) {
                        Label(AppLocalized("View on GitHub"), systemImage: CompatSymbol.resolve("safari"))
                    }
                }
            }

            Section(footer: Text(AppLocalized("SKILL.md and the files next to it (scripts, references, assets) are downloaded into Skills."))) {
                Button {
                    if isInstalled { showReplace = true } else { install() }
                } label: {
                    HStack {
                        Spacer()
                        if isInstalling {
                            ProgressView()
                        } else {
                            Text(isInstalled ? AppLocalized("Reinstall Skill") : AppLocalized("Install Skill"))
                                .font(.body.weight(.semibold))
                        }
                        Spacer()
                    }
                }
                .disabled(isInstalling)
            }

            let preview = previewText
            if !preview.isEmpty {
                Section(header: Text(verbatim: "SKILL.md")) {
                    Text(preview)
                        .font(.system(.caption, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(Text(verbatim: item.name))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { stores.loadSkills() }
        .compatAlert(AppLocalized("Replace Installed Skill?"),
                     isPresented: $showReplace,
                     message: AppLocalized("“\(item.name)” is already installed. Its SKILL.md will be replaced with this version.")) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            CompatAlertAction(AppLocalized("Replace"), role: .destructive) { install() }
        }
        .compatAlert(AppLocalized("Skill Installed"),
                     isPresented: $showInstalled,
                     message: AppLocalized("“\(item.name)” was added to Skills. Supporting files keep downloading in the background.")) {
            CompatAlertAction(AppLocalized("OK")) {}
        }
        .compatAlert(AppLocalized("Install Failed"),
                     isPresented: $showError,
                     message: errorMessage) {
            CompatAlertAction(AppLocalized("OK")) {}
        }
    }

    private var previewText: String {
        let body = MarketplaceText.trimmed(item.body)
        guard body.count > Self.previewLimit else { return body }
        return String(body.prefix(Self.previewLimit)) + "\n…"
    }

    private func install() {
        guard !isInstalling else { return }
        isInstalling = true
        let item = self.item
        Task { @MainActor in
            do {
                _ = try await SkillStore.shared.commitGitHubImport(urlString: item.sourceURL,
                                                                    content: item.content)
                isInstalling = false
                showInstalled = true
            } catch {
                isInstalling = false
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }
}
