import Foundation
import Network

@MainActor
final class R25ResponseWriter: Sendable {
    private weak var client: R25ListenerClient?

    fileprivate init(client: R25ListenerClient) { self.client = client }

    func start(status: Int, contentType: String) async throws {
        try Task.checkCancellation()
        guard let client else { throw CancellationError() }
        try await client.beginResponse(status: status, contentType: contentType)
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        guard let client else { throw CancellationError() }
        try await client.writeResponse(data)
    }
}

@MainActor
final class R25ListenerClient {
    private enum Phase { case headers, body, handling, finishing, closed }
    private enum Response { case unstarted, streaming, empty }
    private enum WriterError: Error { case invalidHeaders, invalidState }

    private let connection: NWConnection
    private let authorities: Set<String>
    private let key: [UInt8]
    private let handler: R25Handler
    private let onClose: () -> Void
    private var phase = Phase.headers
    private var response = Response.unstarted
    private var inbound = Data()
    private var request: R25HTTP.Request?
    private var deadline: Task<Void, Never>?
    private var handling: Task<Void, Never>?
    private var handlerRunning = false
    private var finalizing: Task<Void, Never>?
    private var writeDeadline: Task<Void, Never>?
    private var pendingSend: CheckedContinuation<Void, Error>?
    private var writing = false
    private(set) var isAdmissionRejection = false

    init(connection: NWConnection, authorities: Set<String>, key: [UInt8], handler: @escaping R25Handler, onClose: @escaping () -> Void) {
        self.connection = connection
        self.authorities = authorities
        self.key = key
        self.handler = handler
        self.onClose = onClose
    }

    func start(rejection: R25HTTP.Rejection?) {
        isAdmissionRejection = rejection != nil
        armDeadline(seconds: rejection == nil ? 10 : 2)
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .headers else {
                    if case .failed = state { self?.close() }
                    if case .cancelled = state { self?.close() }
                    return
                }
                switch state {
                case .ready:
                    if let rejection { self.reject(rejection) } else { self.receive() }
                case .failed, .cancelled: self.close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    func close() {
        guard phase != .closed else { return }
        phase = .closed
        deadline?.cancel()
        deadline = nil
        writeDeadline?.cancel()
        writeDeadline = nil
        handling?.cancel()
        finalizing?.cancel()
        finalizing = nil
        let continuation = pendingSend
        pendingSend = nil
        continuation?.resume(throwing: CancellationError())
        inbound = Data()
        request = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        // A cooperative cancellation does not free an admission slot until the handler exits.
        if !handlerRunning { onClose() }
    }

    private func handlerExited() {
        handlerRunning = false
        handling = nil
        if phase == .closed { onClose() }
    }

    private func armDeadline(seconds: UInt64) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard !Task.isCancelled, let self else { return }
            switch self.phase {
            case .headers, .body:
                if self.isAdmissionRejection { self.close() } else { self.reject(.init(408)) }
            case .handling where self.response == .unstarted && !self.writing:
                self.handling?.cancel()
                self.reject(.init(503))
            default: self.close()
            }
        }
    }

    private func receive() {
        let maximum: Int
        switch phase {
        case .headers: maximum = min(4096, R25HTTP.headerLimit + R25HTTP.delimiter.count - inbound.count)
        case .body:
            guard let request else { close(); return }
            maximum = min(64 * 1024, request.length - inbound.count)
        default: return
        }
        guard maximum > 0 else { reject(.init(400)); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .headers || self.phase == .body else { return }
                guard error == nil, !complete else { self.close(); return }
                guard let data, !data.isEmpty else { self.close(); return }
                self.consume(data)
            }
        }
    }

    private func consume(_ data: Data) {
        inbound.append(data)
        if phase == .headers {
            if let split = inbound.range(of: R25HTTP.delimiter) {
                do {
                    let parsed = try R25HTTP.parse(Data(inbound[..<split.lowerBound]), secret: key, authorities: authorities)
                    inbound = Data(inbound[split.upperBound...])
                    request = parsed
                    phase = .body
                    armDeadline(seconds: 20)
                } catch let rejection as R25HTTP.Rejection {
                    reject(rejection)
                    return
                } catch {
                    reject(.init(400))
                    return
                }
            } else {
                if inbound.count >= R25HTTP.headerLimit + R25HTTP.delimiter.count { reject(.init(431)) } else { receive() }
                return
            }
        }
        guard let request, inbound.count <= request.length else { reject(.init(400)); return }
        if inbound.count < request.length { receive(); return }
        let body = inbound
        inbound = Data()
        self.request = nil
        phase = .handling
        armDeadline(seconds: 180)
        watchForDisconnect()
        let writer = R25ResponseWriter(client: self)
        let handler = self.handler
        handlerRunning = true
        handling = Task { [weak self] in
            defer { self?.handlerExited() }
            guard !Task.isCancelled else { return }
            await handler(request.path, body, writer)
            guard !Task.isCancelled else { return }
            await self?.finishResponse()
        }
    }

    private func watchForDisconnect() {
        // Do not accept another request on this socket. EOF (including client half-close),
        // a receive failure, or trailing traffic all cancel an active handler promptly.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            Task { @MainActor [weak self] in self?.close() }
        }
    }

    fileprivate func beginResponse(status: Int, contentType: String) async throws {
        guard phase == .handling, response == .unstarted, !writing else { throw WriterError.invalidState }
        guard (200...599).contains(status), !contentType.isEmpty, contentType.utf8.count <= 256,
              contentType.utf8.allSatisfy({ (32...126).contains($0) }) else { throw WriterError.invalidHeaders }
        let empty = status == 204 || status == 205 || status == 304
        let framing = empty ? (status == 205 ? "Content-Length: 0\r\n" : "") : "Transfer-Encoding: chunked\r\n"
        let message = "HTTP/1.1 \(status) \(R25HTTP.reason(status))\r\nContent-Type: \(contentType)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\(framing)\r\n"
        writing = true
        response = empty ? .empty : .streaming
        defer { writing = false }
        try await send(Data(message.utf8))
    }

    fileprivate func writeResponse(_ data: Data) async throws {
        guard phase == .handling, response == .streaming, !writing else { throw WriterError.invalidState }
        writing = true
        defer { writing = false }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: min(64 * 1024, data.endIndex - offset))
            try await send(R25HTTP.chunk(Data(data[offset..<end])))
            offset = end
        }
    }

    private func finishResponse() async {
        guard phase == .handling else { return }
        guard !writing else { close(); return }
        phase = .finishing
        switch response {
        case .unstarted: await finishWire(R25HTTP.empty(500))
        case .streaming: await finishWire(Data("0\r\n\r\n".utf8))
        case .empty: await finishWire(nil)
        }
    }

    private func reject(_ rejection: R25HTTP.Rejection) {
        guard phase != .closed, phase != .finishing else { return }
        phase = .finishing
        inbound = Data()
        request = nil
        handling?.cancel()
        finalizing = Task { [weak self] in
            await self?.finishWire(R25HTTP.empty(rejection.status, extra: rejection.extra))
        }
    }

    private func finishWire(_ data: Data?) async {
        // A TCP final message half-closes the send side after enqueued response bytes.
        // Do not immediately abort the socket after the send completion.
        armDeadline(seconds: 2)
        do { try await send(data, final: true) } catch { close() }
    }

    private func send(_ data: Data?, final: Bool = false) async throws {
        try Task.checkCancellation()
        guard phase != .closed, pendingSend == nil else { throw WriterError.invalidState }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pendingSend = continuation
            writeDeadline = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                self?.close()
            }
            // contentProcessed applies transport backpressure; at most one bounded chunk is in flight from us.
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, let continuation = self.pendingSend else { return }
                    self.pendingSend = nil
                    self.writeDeadline?.cancel()
                    self.writeDeadline = nil
                    if let error {
                        continuation.resume(throwing: error)
                        self.close()
                    } else {
                        continuation.resume()
                    }
                }
            })
        }
        try Task.checkCancellation()
    }
}
