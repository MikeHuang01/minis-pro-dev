import Foundation

/// Injectable model transport for daily-memory extraction. Implementations must
/// perform a real request; this module never fabricates a successful response.
protocol R20DailyMemoryModelTransport: Sendable {
    func extractDailyMemory(prompt: String) async throws -> String
}

/// Production adapter over the same provider path used by the agent loop.
/// It deliberately accepts only a complete text response; transport errors or
/// tool/thinking-only responses never become a memory write.
struct R20AgentProviderMemoryTransport: @unchecked Sendable, R20DailyMemoryModelTransport {
    let provider: any AgentProvider
    let maxTokens: Int

    func extractDailyMemory(prompt: String) async throws -> String {
        let message = AgentMessage(role: .user, parts: [.text(prompt)])
        let stream = try await provider.streamAgentMessage(
            messages: [message], systemPrompt: "Return strict JSON only.", tools: [],
            maxTokens: maxTokens, thinkingLevel: .off)
        var text = ""
        for try await event in stream {
            if case .textDelta(let delta) = event { text += delta }
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw R20DailyMemoryExtraction.Error.invalidResponse
        }
        return text
    }
}

enum R20DailyMemoryExtraction {
    enum Error: Swift.Error {
        case disabled
        case emptyTranscript
        case invalidResponse
        case stalePolicy
    }

    struct Request: Codable, Sendable {
        let dateKey: String
        let transcript: String
    }

    private struct Response: Decodable {
        let entries: [R20DailyMemory.WireEntry]
    }

    /// Requests extraction through the injected transport and commits only after
    /// every policy check succeeds. The repository remains the single writer and
    /// preserves lossless local bytes and idempotency.
    @MainActor
    @discardableResult
    static func extractAndCommit(
        dateKey: String,
        transcript: String,
        transport: any R20DailyMemoryModelTransport,
        repository: MemoryRepository = .shared,
        destination: URL,
        canUseMemory: @escaping () -> Bool,
        promptBuilder: @escaping (Request) -> String = defaultPrompt
    ) async throws -> Bool {
        guard R20DailyMemory.validDay(dateKey), !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Error.emptyTranscript
        }
        guard canUseMemory() else { throw Error.disabled }
        let request = Request(dateKey: dateKey, transcript: transcript)
        let payload = try await transport.extractDailyMemory(prompt: promptBuilder(request))
        guard canUseMemory() else { throw Error.stalePolicy }
        guard let response = decodeResponse(payload) else {
            throw Error.invalidResponse
        }
        // A valid empty extraction is a successful no-op, not a fabricated
        // write. This lets the model explicitly say that no durable memory was
        // found while keeping the repository untouched.
        guard !response.entries.isEmpty else { return false }
        guard canUseMemory() else { throw Error.stalePolicy }
        return try repository.mergeDaily(at: destination, dateKey: dateKey,
                                         incoming: response.entries,
                                         validate: canUseMemory)
    }

    private static func decodeResponse(_ payload: String) -> Response? {
        let candidates = [payload]
            + [payload.replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)]
        for candidate in candidates {
            if let data = candidate.data(using: .utf8),
               let response = try? JSONDecoder().decode(Response.self, from: data) {
                return response
            }
        }
        // Permit a short explanatory prefix/suffix only when the bounded slice
        // itself is valid JSON. No fields are invented and malformed payloads
        // still fail closed.
        guard let first = payload.firstIndex(of: "{"), let last = payload.lastIndex(of: "}"), first < last else {
            return nil
        }
        let slice = String(payload[first...last])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Response.self, from: data)
    }

    static func defaultPrompt(_ request: Request) -> String {
        "Extract only durable user preferences, facts, and reusable project conventions from this transcript. Return JSON exactly as {\"entries\":[{\"timestamp\":\"\",\"content\":\"...\"}]}; return an empty array when nothing is durable. Do not include secrets or transient chatter. Date: \(request.dateKey)\nTranscript:\n\(request.transcript)"
    }
}
