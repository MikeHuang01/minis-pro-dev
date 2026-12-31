import Foundation
import Network

typealias R25Handler = @Sendable (String, Data, R25ResponseWriter) async -> Void

@MainActor
final class R25Listener {
    private let connectionLimit = 8
    private let rejectionReserve = 2
    private var listener: NWListener?
    private var generation: UUID?
    private var startup: Task<Void, Never>?
    private var clients: [UUID: R25ListenerClient] = [:]
    private var rate = R25ListenerRateLimit(capacity: 24, perSecond: 8, now: 0)

    private(set) var isReady = false
    private(set) var boundHost: String?
    var onReady: (() -> Void)?
    var onFailure: ((String) -> Void)?

    init() {}

    enum StartError: LocalizedError {
        case alreadyRunning, invalidPort, invalidSecret, noPrivateLAN

        var errorDescription: String? {
            switch self {
            case .alreadyRunning: return "网关监听已启动。"
            case .invalidPort: return "监听端口必须非零。"
            case .invalidSecret: return "网关专用密钥必须为 32–128 个 URL-safe ASCII 字符。"
            case .noPrivateLAN: return "未找到具有私网 IPv4 地址的 Wi-Fi 或有线网卡。"
            }
        }
    }

    func start(port: UInt16, lan: Bool, secret: String, handler: @escaping R25Handler) throws {
        guard listener == nil else { throw StartError.alreadyRunning }
        guard port != 0, let nwPort = NWEndpoint.Port(rawValue: port) else { throw StartError.invalidPort }
        let key = Array(secret.utf8)
        guard R25HTTP.validSecret(key) else { throw StartError.invalidSecret }
        let binding: R25ListenerBinding
        if lan {
            guard let selected = R25ListenerBinding.lan() else { throw StartError.noPrivateLAN }
            binding = selected
        } else {
            binding = .loopback
        }

        // Match the app’s PeerBridge setup. The listener is bound to exactly one
        // address (never a wildcard); admission also validates the numeric peer.
        // Do not request an extra NECP local-only policy: on Simulator this can
        // reset even a connection made by our own process before delivery.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(binding.address), port: nwPort)
        parameters.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: parameters)
        let id = UUID()
        let authorities = binding.authorities(port: port)
        generation = id
        listener = newListener
        rate = R25ListenerRateLimit(capacity: 24, perSecond: 8, now: ProcessInfo.processInfo.systemUptime)

        newListener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.generation == id else { return }
                switch state {
                case .ready:
                    guard !self.isReady else { return }
                    guard self.listener?.port == nwPort else {
                        self.fail("网关实际监听端口与配置不符。")
                        return
                    }
                    self.boundHost = String(describing: binding.address)
                    self.isReady = true
                    self.startup?.cancel()
                    self.startup = nil
                    self.onReady?()
                case .failed, .waiting, .cancelled:
                    self.fail("无法维持网关监听；请检查端口、网络及本地网络权限。")
                default: break
                }
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            // Network.framework delivers this callback on the main queue passed to start.
            // Apply admission synchronously instead of queueing one Task per inbound socket.
            MainActor.assumeIsolated {
                guard let self, self.generation == id, self.isReady, binding.admits(connection.endpoint) else {
                    connection.cancel()
                    return
                }
                self.accept(connection, authorities: authorities, key: key, handler: handler)
            }
        }
        startup = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard !Task.isCancelled, let self, self.generation == id else { return }
            self.fail("网关监听启动超时。")
        }
        newListener.start(queue: .main)
    }

    func stop() {
        boundHost = nil
        isReady = false
        generation = nil
        startup?.cancel()
        startup = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let active = Array(clients.values)
        for client in active { client.close() }
    }

    private func fail(_ message: String) {
        stop()
        onFailure?(message)
    }

    private func accept(_ connection: NWConnection, authorities: Set<String>, key: [UInt8], handler: @escaping R25Handler) {
        let withinRate = rate.take(now: ProcessInfo.processInfo.systemUptime)
        guard clients.count < connectionLimit + rejectionReserve else { connection.cancel(); return }
        let rejection: R25HTTP.Rejection?
        if !withinRate {
            rejection = .init(429, extra: "Retry-After: 1\r\n")
        } else if clients.count >= connectionLimit {
            rejection = .init(503, extra: "Retry-After: 1\r\n")
        } else {
            rejection = nil
        }
        let id = UUID()
        let client = R25ListenerClient(connection: connection, authorities: authorities, key: key, handler: handler) { [weak self] in
            self?.clients.removeValue(forKey: id)
        }
        // At most two simultaneous rejection connections, even if the regular slots are empty.
        if rejection != nil && clients.values.lazy.filter(\.isAdmissionRejection).count >= rejectionReserve {
            connection.cancel()
            return
        }
        clients[id] = client
        client.start(rejection: rejection)
    }

    deinit {
        startup?.cancel()
        listener?.cancel()
        let active = Array(clients.values)
        Task { @MainActor in for client in active { client.close() } }
    }
}
