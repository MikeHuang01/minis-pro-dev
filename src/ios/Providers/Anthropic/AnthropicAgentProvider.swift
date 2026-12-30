import Foundation
import SwiftAnthropic
import UIKit
import os.log

private let logger = AppLogger(category: "AnthropicAgent")

/// [T-thinking-rules-phase2] Shared category with the OpenAI path so one grep shows
/// every provider's thinking resolution (design §8).
private let thinkingLogger = AppLogger(category: "Thinking")

/// AgentProvider implementation that wraps AnthropicProvider for the unified agent loop.
final class AnthropicAgentProvider: AgentProvider {

    let provider: AnthropicProvider

    var name: String { provider.name }
    var model: LLMModel { provider.model }
    var defaultMaxTokens: Int { 64_000 }

    /// Max transparent retries when OPENING the stream fails with a transient
    /// network error. 2 retries = up to 3 total attempts, with 1s + 2s backoff.
    private static let maxStreamConnectRetries = 2

    /// True for transient connection drops that are safe to retry transparently:
    /// the request never reached the server intent (or the socket died before any
    /// bytes), so re-issuing it can't duplicate work. Scoped to NSURLError codes
    /// only — auth (401), rate-limit (429), and HTTP 4xx/5xx are NOT in
    /// NSURLErrorDomain (the SDK surfaces them as decoding/provider errors), so
    /// they never match here and continue to flow to mapError() → group fallback.
    private static func isTransientNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorNetworkConnectionLost,   // -1005 (the observed mid/post-turn drop)
             NSURLErrorNotConnectedToInternet:  // -1009
            return true
        default:
            return false
        }
    }

    /// Images attached to tool results, keyed by tool_use_id.
    /// Populated during `convertMessages()`, consumed by `RequestBodyPatcher`.
    private var pendingToolResultImages: [String: (data: Data, mimeType: String)] = [:]

    /// [T-sysprompt-split] The static half of the assembled system prompt, as
    /// registered by the agent loop for this run (see
    /// `applySystemPromptStablePrefix`). nil means this provider was built
    /// outside the loop — keep-alive warm-up, a one-shot call — and the prompt
    /// goes out as a single block, exactly as before the split.
    private(set) var systemPromptStablePrefix: String?

    /// [T-sysprompt-split] Called by the loop (and by the fallback / retry
    /// ladders, which rebuild the prompt) before the requests that should carry
    /// the split. Storing the prefix rather than a snapshot of both halves is
    /// deliberate: the dynamic half is then cut from the prompt actually being
    /// sent, so a mid-run rebuild cannot desync the two blocks from the string
    /// the rest of the app measures.
    func applySystemPromptStablePrefix(_ stable: String?) {
        systemPromptStablePrefix = stable
    }

    /// [T-sysprompt-split] The system blocks this request will carry:
    /// `(static, dynamic)` when the loop registered the static half, and
    /// `(nil, whole)` — the single-block form — when it did not (no prefix
    /// registered, or a prompt assembled by a path that does not start with it).
    /// The dynamic half is cut from the string being sent, so a prompt rebuilt
    /// mid-run (group fallback, model switch) stays in sync with it.
    ///
    /// [T-cache-breakpoint-budget] The result feeds `agentSystemPrompt`, and
    /// `AnthropicCacheBudget.plan` reads the block count back to size the
    /// message breakpoints, so the two tasks meet here: the split decides the
    /// head, the budget decides the tail.
    func systemBlocks(for assembled: String?) -> (stable: String?, dynamic: String?) {
        guard let assembled, !assembled.isEmpty else { return (nil, nil) }
        guard let stable = systemPromptStablePrefix, !stable.isEmpty,
              assembled.hasPrefix(stable) else { return (nil, assembled) }
        let tail = String(assembled.dropFirst(stable.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stable, tail.isEmpty ? nil : tail)
    }

    init(provider: AnthropicProvider) {
        self.provider = provider
    }

    func streamAgentMessageClamped(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        thinkingLevel: ThinkingLevel
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        pendingToolResultImages.removeAll()
        #if DEBUG
        AgentRequestTrace.shared.step("anthropic.convertMessages", detail: "input messages=\(messages.count)")
        #endif
        let anthropicMessages = try convertMessages(messages)
        let anthropicTools = convertTools(tools)
        // [T-cache-breakpoint-budget] Breakpoints are spent in messageParameter,
        // where the resolved system prompt says how many slots the head needs.

        // [T-anthropic-toolimages-cross-request] Tool-result images travel to the
        // URLProtocol patcher through process-global storage, so they must be
        // addressed to THIS request. Without a token the patcher consumed
        // whatever was set last, and with several sessions streaming at once
        // that is routinely another conversation's payload — see
        // RequestBodyPatcher.setToolResultImages.
        //
        // The token rides on a header that the protocol strips before the
        // request leaves the device, the same mechanism X-Minis-OAuth-UUID
        // already uses.
        let requestToken = stageToolResultImages()
        // [T-agent-concurrency-probe] One line per outgoing Anthropic stream, so
        // the interleaving of concurrent sessions is visible in a device log
        // instead of being inferred from thread ids after a crash.
        logger.info("[AgentConcurrency] stream START token=\(requestToken.prefix(8)) model=\(self.model.id) msgs=\(messages.count) images=\(self.pendingToolResultImages.count)")

        // Set thinking config for RequestBodyPatcher injection (SDK doesn't support thinking natively).
        //
        // Claude 4.6+ uses *adaptive* thinking (output_config.effort), which silently
        // ignores legacy budget_tokens and produces empty thinking on the wire — the
        // exact "thinking enabled but no thoughts" symptom that surfaced in 4.7.
        // Older Claude models still take budget_tokens. Pick the right one per model.
        // [T-thinking-rules-phase2] WHICH shape this model takes is decided by
        // ThinkingRuleResolver.anthropicThinkingShape — one place now owns every
        // vendor's thinking contract. This site still performs the injection, because
        // Anthropic's thinking is applied by RequestBodyPatcher rather than written
        // into the body dictionary the way the OpenAI path does. Behaviour is
        // byte-for-byte unchanged, pinned by
        // ThinkingWireGeminiAnthropicSnapshotTests (182 rows from the OLD code).
        stageThinkingConfig(level: thinkingLevel, maxTokens: maxTokens)

        // Anthropic-compat proxies (e.g. DeepSeek's deepseek-v4-pro endpoint
        // that speaks the Anthropic protocol) reject history requests where a
        // previous assistant turn produced thinking but the field isn't echoed
        // back: `content[].thinking in the thinking mode must be passed back
        // to the API`. The official Anthropic API enforces this with signed
        // thinking blocks we never carry, so leave it alone there. Stash a
        // chronological array of reasoningContent values per assistant turn
        // for the patcher to splice back in as synthesized thinking blocks.
        //
        // Gate mirrors OpenAIAgentProvider.flattenChatCompletionsMessages's
        // three-signal echo:
        //   echo = (thinkingLevel on  OR  model always reasons)  AND  model may reason
        // `thinkingLevel.isEnabled` alone is not enough — DeepSeek V4 produces
        // thinking blocks even when we don't send `thinking` in the request, so
        // catalog-level `supportsReasoning == true` must also flip the gate on.
        // `injectPlaceholder` covers turns whose reasoningContent is nil/empty
        // (interrupted streams, history loaded from before thinking captured,
        // or cross-provider sessions) — without it the compat-proxy still 400s.
        // Echo of unsigned `thinking` blocks is only safe on proxies that
        // *require* history to carry interleaved reasoning (DeepSeek V4 /
        // GLM-4.5+ / Kimi K2.5+ / Nemotron etc.) — those proxies don't
        // verify the `signature` field, so an unsigned block is accepted.
        // Strict Anthropic-compat proxies (and the real api.anthropic.com)
        // reject unsigned thinking with `messages.X.content.0.thinking.
        // signature: invalid_request_error`. Since we never capture the
        // signature off the wire, we must NOT echo for Claude-class models
        // even when supportsReasoning=true — they speak the standard
        // signed-thinking-block protocol. Gate by the model's catalog-level
        // `interleavedReasoningField`, which is set only on models that
        // need (and tolerate) interleaved unsigned echo.
        //
        // DeepSeek V4 produces thinking blocks even when we don't send
        // `thinking` in the request, so we trigger echo whenever the model
        // requires interleave — independent of the user-facing thinking
        // level toggle.
        let modelMayReason          = model.supportsReasoning ?? true
        let modelRequiresInterleave = model.interleavedReasoningField != nil
        let echoReasoning           = modelMayReason && modelRequiresInterleave
        let injectPlaceholder       = echoReasoning
        if echoReasoning,
           !provider.isOfficialAnthropicEndpoint,
           messages.contains(where: { $0.role == .assistant }) {
            // Use the same normalized turn boundaries as convertMessages so
            // removing orphan-only user messages cannot shift patcher indexes.
            var history: [String?] = []
            var lastRole: AgentMessage.Role?
            let reasoningMessages = (try? Self.normalizeToolResultTurns(messages)) ?? messages
            for msg in reasoningMessages {
                if msg.role == .assistant {
                    if lastRole == .assistant {
                        let prev = history.last ?? nil
                        let merged: String?
                        switch (prev, msg.reasoningContent) {
                        case (nil, nil): merged = nil
                        case (let p?, nil): merged = p
                        case (nil, let r?): merged = r
                        case (let p?, let r?): merged = p + "\n" + r
                        }
                        if !history.isEmpty { history[history.count - 1] = merged }
                    } else {
                        history.append(msg.reasoningContent)
                    }
                }
                lastRole = msg.role
            }
            RequestBodyPatcher.setReasoningHistory(history, injectPlaceholder: injectPlaceholder)
            logger.info("Compat-proxy thinking echo: queued \(history.compactMap { $0 }.count) reasoning block(s) across \(history.count) assistant turn(s), placeholder=\(injectPlaceholder)")
        }

        let parameter = messageParameter(messages: anthropicMessages, tools: anthropicTools,
                                         systemPrompt: systemPrompt, maxTokens: maxTokens)

        #if DEBUG
        // Note: request body is captured by the URLProtocol layer (OAuthURLProtocol / EagerStreamingURLProtocol).
        // Do NOT call JSONEncoder().encode(parameter) here — MessageParameter can contain
        // non-Encodable or deeply nested content that triggers a runtime trap (EXC_BREAKPOINT).
        AgentRequestTrace.shared.step("anthropic.streamMessage.prepare")
        provider.logRequestParameter(parameter)
        #endif

        #if DEBUG
        AgentRequestTrace.shared.step("anthropic.streamMessage", detail: "calling provider.service.streamMessage")
        #endif
        // Bounded transparent retry for transient network drops while OPENING the
        // stream. A `-1005` (NetworkConnectionLost) / `-1009` (NotConnectedToInternet)
        // here means the connection died before any event was yielded to the
        // consumer, so retrying is invisible — nothing has been emitted to replay.
        // Retries are intentionally confined to this establishment phase: a drop
        // mid-stream (after deltas have been yielded, see the consumer Task below)
        // CANNOT be transparently retried without duplicating content, so that
        // path stays terminal. Only transient NSURLError codes are retried; auth
        // (401), rate-limit (429), 4xx/5xx and any non-network error fall straight
        // through to mapError() → group fallback, unchanged. [diag-0800 Q2 / -1005]
        let stream: AsyncThrowingStream<MessageStreamResponse, Error>
        var establishAttempt = 0
        let inheritedBudget = LogicalRequestBudgetContext.current
        let budget = inheritedBudget ?? AttemptBudget.begin(maxAttempts: Self.maxStreamConnectRetries + 1)
        if inheritedBudget == nil {
            let decision = budget.reserve(.direct, cancelled: Task.isCancelled)
            if let stop = RetryRuntime.stopError(for: decision) { throw stop }
        }
        while true {
            do {
                // R19 E3: each establishment attempt (including the transient
                // network retries below) opens the stream under the shared
                // `.network` quota. The backoff sleep and body consumption are
                // outside the lease, so no quota is held while waiting.
                stream = try await HeavyResourceScheduler.shared.withLease(.network) {
                    try await provider.service.streamMessage(parameter)
                }
                if establishAttempt > 0 {
                    logger.info("streamMessage recovered after \(establishAttempt) network retry(ies)")
                }
                break
            } catch {
                if RetryRuntime.isCancellation(error) { throw CancellationError() }
                // Transparent retry only for transient network drops, capped.
                if Self.isTransientNetworkError(error), establishAttempt < Self.maxStreamConnectRetries {
                    if budget.isCommittedTool { throw RetryRuntimeError.committedTool }
                    guard budget.remainingAttempts > 0 else { throw RetryRuntimeError.budgetExhausted }
                    try Task.checkCancellation()
                    budget.recordServiceFailure(cancelled: Task.isCancelled)
                    establishAttempt += 1
                    let delay = RetryRuntime.delay(after: LLMError.networkError(underlying: error), nominal: pow(2, Double(establishAttempt - 1)), budget: budget)
                    do { try await TaskRetryClock().sleep(seconds: delay) }
                    catch { throw CancellationError() }
                    try Task.checkCancellation()
                    let decision = budget.reserve(.retry, cancelled: Task.isCancelled)
                    if let stop = RetryRuntime.stopError(for: decision) { throw stop }
                    logger.warning("streamMessage transient network error (\((error as NSError).code)) — retry \(establishAttempt)/\(Self.maxStreamConnectRetries) after \(String(format: "%.2f", delay))s")
                    continue
                }
                // Capture failed request for debug server / Copy Requests
                let errorDesc = (error as NSError).localizedDescription
                logger.error("streamMessage failed: \(errorDesc)")
                #if DEBUG
                let debugBody = "// ERROR: \(errorDesc.prefix(500))\n// model: \(model.id)\n// maxTokens: \(maxTokens)\n// messages: \(anthropicMessages.count)\n// tools: \(anthropicTools.count)"
                LastAPIRequestBody.shared.set(debugBody, provider: "Anthropic")
                LastAPIRequestBody.shared.setRequestMeta(
                    url: "anthropic:///v1/messages",
                    method: "POST",
                    headers: nil
                )
                #endif
                #if DEBUG
                AgentRequestTrace.shared.step("anthropic.error", detail: "\(error)")
                AgentRequestTrace.shared.finish(error: "\(error)")
                #endif
                throw provider.mapError(error)
            }
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                // Track current tool for accumulating partial JSON.
                // We accumulate chunks in an array and lazy-join only when we
                // actually yield a delta — `String += String` reallocates and
                // copies the entire prefix on every chunk (Anthropic
                // eager_input_streaming = ~150–200 chunks/sec for large tool
                // payloads), turning a 50KB Edit's old_string into ~25MB of
                // memcpy at the provider layer alone.
                var currentToolId: String?
                var currentToolSlot: String?
                var currentToolName: String?
                var currentToolJsonChunks: [String] = []
                var currentToolJsonByteCount: Int = 0
                var lastToolJoined: String = ""
                var lastToolJoinedAtCount: Int = 0
                var lastToolYieldAt: Date = .distantPast
                // Yield throttle: 80ms gives the consumer at most ~12 events/sec
                // even when SSE chunks land at 200/sec. The consumer
                // (AIChatViewModel.toolInputDelta) further throttles to
                // 200ms / 1s, so dropped intermediate yields are by design.
                let toolYieldInterval: TimeInterval = 0.08
                func currentToolJsonJoined() -> String {
                    if lastToolJoinedAtCount == currentToolJsonChunks.count {
                        return lastToolJoined
                    }
                    let joined = currentToolJsonChunks.joined()
                    lastToolJoined = joined
                    lastToolJoinedAtCount = currentToolJsonChunks.count
                    return joined
                }
                var isThinkingBlock = false
                var thinkingContent = ""

                do {
                    for try await response in stream {
                        guard let event = response.streamEvent else { continue }

                        switch event {
                        case .contentBlockStart:
                            if let block = response.contentBlock {
                                if block.type == "tool_use" {
                                    let id = block.id ?? UUID().uuidString
                                    let name = block.name ?? "unknown"
                                    // [T-ios-concurrent-toolcall-dup-id] Log
                                    // the SSE-level raw id + content-block
                                    // index so we can verify the upstream is
                                    // emitting unique ids for parallel calls.
                                    logger.info("[AnthropicStream] contentBlockStart tool_use raw_id=\(block.id ?? "<NIL→\(id)>") name=\(name) index=\(response.index ?? -1)")
                                    currentToolId = id
                                    currentToolSlot = "anthropic:\(response.index ?? -1)"
                                    currentToolName = name
                                    currentToolJsonChunks.removeAll(keepingCapacity: true)
                                    currentToolJsonByteCount = 0
                                    lastToolJoined = ""
                                    lastToolJoinedAtCount = 0
                                    lastToolYieldAt = .distantPast
                                    isThinkingBlock = false
                                    continuation.yield(.contentBlockStart(.toolUse(id: id, name: name, slot: currentToolSlot)))
                                } else if block.type == "thinking" {
                                    isThinkingBlock = true
                                } else if block.type == "text" {
                                    isThinkingBlock = false
                                    continuation.yield(.contentBlockStart(.text))
                                }
                            }

                        case .contentBlockDelta:
                            if let delta = response.delta {
                                if isThinkingBlock {
                                    // Thinking block: SDK exposes thinking content via delta.thinking
                                    let thinkText = delta.thinking ?? delta.text ?? ""
                                    if !thinkText.isEmpty {
                                        thinkingContent += thinkText
                                        if thinkingLevel.isEnabled {
                                            continuation.yield(.thinkingDelta(thinkText))
                                        }
                                    }
                                } else if let text = delta.text {
                                    continuation.yield(.textDelta(text))
                                } else if let partialJson = delta.partialJson {
                                    currentToolJsonChunks.append(partialJson)
                                    currentToolJsonByteCount += partialJson.utf8.count
                                    if let name = currentToolName {
                                        let now = Date()
                                        if now.timeIntervalSince(lastToolYieldAt) >= toolYieldInterval {
                                            lastToolYieldAt = now
                                            continuation.yield(.toolInputDelta(id: currentToolId, name: name, accumulated: currentToolJsonJoined(), slot: currentToolSlot))
                                        }
                                    }
                                }
                            }

                        case .contentBlockStop:
                            if let toolId = currentToolId, let toolName = currentToolName {
                                let finalJson = currentToolJsonJoined()
                                let args = Self.parseJsonToDict(finalJson)
                                if args.isEmpty {
                                    // [ToolArgsProbe] Diagnose Kimi/etc. empty-args bug
                                    // — distinguish never-received-delta vs literal "{}"
                                    // vs truncated JSON. See OpenAIAgentProvider.diagEmptyToolArgs
                                    // for the same probe used on the OpenAI path.
                                    // Raw payload logged UNTRUNCATED — empty-args is rare.
                                    let utf8Bytes = finalJson.utf8.count
                                    let trimmed = finalJson.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let parseOk = (try? JSONSerialization.jsonObject(with: Data(finalJson.utf8), options: [])) != nil
                                    let hexPreview = finalJson.utf8.prefix(80).map { String(format: "%02x", $0) }.joined()
                                    AppLogger(category: "ToolArgsProbe").warning("[ToolArgsProbe] EMPTY ARGS source=anthropic.contentBlockStop model=\(self.model.id) tool=\(toolName) id=\(toolId) bytes=\(utf8Bytes) chunks=\(currentToolJsonChunks.count) trimmedEmpty=\(trimmed.isEmpty ? 1 : 0) literalEmptyObj=\(trimmed == "{}" ? 1 : 0) parseOk=\(parseOk ? 1 : 0) hex80=\(hexPreview) raw=<<<\(finalJson)>>>")
                                }
                                continuation.yield(.toolCallComplete(
                                    id: toolId, name: toolName, args: args, metadata: nil, slot: currentToolSlot
                                ))
                                currentToolId = nil
                                currentToolSlot = nil
                                currentToolName = nil
                                currentToolJsonChunks.removeAll(keepingCapacity: true)
                                currentToolJsonByteCount = 0
                                lastToolJoined = ""
                                lastToolJoinedAtCount = 0
                            }

                        case .messageDelta:
                            if let usage = response.usage {
                                continuation.yield(.usage(usage.toLLMUsage()))
                            }
                            if let stopReason = response.delta?.stopReason {
                                if !thinkingContent.isEmpty {
                                    continuation.yield(.reasoningContent(thinkingContent))
                                }
                                let reason: AgentStopReason = switch stopReason {
                                case "tool_use": .toolUse
                                case "max_tokens": .maxTokens
                                // Fable 5 / Opus 4.7+ safety classifier declines land here as a
                                // 200 with stop_reason="refusal" and empty content. Map to a
                                // dedicated case so the agent loop reports it as a refusal (and
                                // does not blindly retry) instead of a generic empty endTurn.
                                case "refusal": .refusal
                                default: .endTurn
                                }
                                continuation.yield(.done(stopReason: reason))
                            }

                        case .messageStart:
                            // [T-agent-model-identity] `message.model` is the
                            // model the API says is answering — surfaced so an
                            // agent's parent can show the effective model.
                            if let reported = response.message?.model, !reported.isEmpty {
                                continuation.yield(.responseModel(reported))
                            }
                            if let usage = response.message?.usage {
                                continuation.yield(.usage(usage.toLLMUsage()))
                            }

                        case .messageStop:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    // Terminal: a drop HERE is mid-stream. Even a transient
                    // network error (-1005/-1009) is NOT auto-retried at this
                    // point — deltas may already have been yielded to the
                    // consumer, and re-issuing the request would duplicate the
                    // partial assistant content. Transparent retry is confined to
                    // the establishment phase above (pre-yield). This surfaces to
                    // the agent loop, which attaches the error to the assistant
                    // bubble and lets the group's fallback / Resume handle it.
                    let errorDesc = (error as NSError).localizedDescription
                    logger.error("Stream error: \(errorDesc)")
                    // Try appending to the most recent captured request (from URLProtocol),
                    // and also create a standalone error entry as fallback.
                    #if DEBUG
                    let errorNote = "\n\n// STREAM ERROR: \(errorDesc.prefix(1000))"
                    LastAPIRequestBody.shared.appendResponseBody(errorNote)
                    // Standalone entry so Copy Requests always shows something
                    let debugBody = "// STREAM ERROR (model: \(self.model.id))\n// \(errorDesc.prefix(1500))"
                    LastAPIRequestBody.shared.set(debugBody, provider: "Anthropic")
                    #endif
                    continuation.finish(throwing: self.provider.mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Thinking Config

    /// Compute thinking budget for Anthropic models based on level.
    /// Returns 0 if the model doesn't support thinking.
    static func thinkingBudget(for model: LLMModel, maxTokens: Int, level: ThinkingLevel = .medium) -> Int {
        guard model.supportsReasoning ?? false else { return 0 }
        // [T-cache-stable-budget] The budget is part of the cache key for every
        // message block ("changing the thinking budget invalidates message
        // cache breakpoints"). It used to follow `maxTokens`, which the agent
        // loop shrinks to `contextWindow - inputTokens` once a conversation gets
        // long — so on High and above the budget changed on EVERY request and
        // every turn re-wrote the whole history instead of reading it, exactly
        // when the history is largest.
        //
        // The target now comes from the model's STATIC output limit (the same
        // 128K ceiling as AIChatViewModel.globalMaxTokensCeiling), and only
        // steps down — by halving — when it no longer fits under this request's
        // max_tokens. A conversation therefore sees a handful of budget values
        // over its whole life instead of a new one per turn.
        let staticLimit = min(128_000, model.maxOutputTokens ?? maxTokens)
        let levelCap: Int = switch level {
        case .off: 0
        case .low: 8192
        case .medium: 32768
        case .high: 65536
        case .xhigh, .max, .ultra: Int.max
        }
        let target = min(levelCap, staticLimit - 1)
        guard target > 0, maxTokens > 1 else { return 0 }
        // Anthropic requires budget_tokens < max_tokens (strict inequality) and
        // at least 1024.
        let minimumBudget = 1024
        var budget = target
        while budget >= maxTokens, budget / 2 >= minimumBudget {
            budget /= 2
        }
        if budget >= maxTokens {
            // Too little room for even the minimum: old behaviour (the request
            // is about to need compaction anyway).
            return maxTokens - 1
        }
        return budget
    }

    /// Map our ThinkingLevel onto Anthropic adaptive thinking effort strings.
    /// Used for Claude 4.6+ which take `output_config.effort` instead of
    /// `thinking.budget_tokens`.
    ///
    /// xhigh maps to "max" to match Anthropic's nomenclature (low/medium/high/max);
    /// CLIProxyAPI's models.json shows opus 4.7 advertises levels
    /// `[low, medium, high, xhigh, max]` so both `xhigh` and `max` are accepted,
    /// but `max` is the more universally recognized token across 4.6 and 4.7.
    static func thinkingEffort(for level: ThinkingLevel) -> String {
        switch level {
        case .off: return "low"  // never reached: caller checks isEnabled first
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh, .max, .ultra: return "max"
        }
    }

    // MARK: - Message Conversion

    private func convertMessages(_ messages: [AgentMessage]) throws -> [MessageParameter.Message] {
        // Two complementary self-healing passes, both on a value-typed copy so
        // the caller's stored history is untouched:
        // Result blocks are normalized across one assistant turn and its
        // immediately contiguous user segment before provider serialization.
        let cleaned = try Self.normalizeToolResultTurns(messages)
        var wireIds: [String: String] = [:]
        var wireIdGeneration = 0
        for message in cleaned {
            if message.role == .assistant { wireIdGeneration += 1 }
            let ids = message.parts.compactMap { part -> String? in
                switch part {
                case .toolUse(let id, _, _, _), .toolResult(let id, _, _, _, _, _, _, _, _):
                    return "\(wireIdGeneration):\(id)"
                default: return nil
                }
            }
            for (original, safe) in ToolWireIdentity.map(ids) { wireIds[original] = safe }
        }
        var assistantOrdinal = 0
        let mapped: [MessageParameter.Message] = cleaned.map { msg in
            if msg.role == .assistant { assistantOrdinal += 1 }
            let role: MessageParameter.Message.Role = msg.role == .user ? .user : .assistant
            let objects: [MessageParameter.Message.Content.ContentObject] = msg.parts.compactMap { part in
                switch part {
                case .text(let text):
                    return .text(text)
                case .toolUse(let id, let name, let input, _):
                    return .toolUse(wireIds["\(assistantOrdinal):\(id)"] ?? ToolWireIdentity.sanitize(id), name, convertToInput(input))
                case .toolResult(let id, _, let content, let isError, let imageData, let imageMimeType, _, _, _):
                    let safeId = wireIds["\(max(assistantOrdinal - (msg.role == .user ? 0 : 1), 0)):\(id)"] ?? ToolWireIdentity.sanitize(id)
                    if let data = imageData {
                        // Downscale to Anthropic's recommended 1568px to avoid
                        // "many-image" dimension errors in long conversations.
                        // downscaleForAnthropic always returns JPEG data, so force
                        // the mime type to match — prevents media_type/data mismatch
                        // when restored sessions have PNG data sniffed as image/png.
                        let downscaled = Self.downscaleForAnthropic(data)
                        let finalData = downscaled ?? data
                        let finalMime = downscaled != nil ? "image/jpeg" : (imageMimeType ?? "image/jpeg")
                        self.pendingToolResultImages[safeId] = (data: finalData, mimeType: finalMime)
                    }
                    return .toolResult(safeId, content, isError: isError)
                case .imageData(let data, let mimeType, _):
                    let finalData = Self.downscaleForAnthropic(data) ?? data
                    let base64 = finalData.base64EncodedString()
                    let mediaType: MessageParameter.Message.Content.ImageSource.MediaType
                    switch mimeType {
                    case "image/png": mediaType = .png
                    case "image/gif": mediaType = .gif
                    case "image/webp": mediaType = .webp
                    default: mediaType = .jpeg
                    }
                    return .image(.init(type: .base64, mediaType: mediaType, data: base64))
                }
            }
            return MessageParameter.Message(role: role, content: .list(objects))
        }

        // Merge consecutive messages with the same role. Retry, cancel, and
        // provider-switch flows can produce adjacent assistant (or user) messages.
        // Anthropic API requires tool_result immediately after tool_use — if an
        // intervening same-role message splits them, the request returns 400.
        return Self.mergeConsecutiveSameRole(mapped)
    }

    /// Ensure every `tool_use` is answered by a `tool_result` in the message
    /// directly after its assistant turn. Anthropic rejects a request with 400
    /// (`tool_use ids were found without tool_result blocks immediately after`)
    /// when any tool_use is left dangling.
    ///
    /// A tool_use can end up unanswered when the stream was interrupted while
    /// the tool was still executing (network drop, VM/session torn down mid
    /// tool, app backgrounded then the request retried, or a model-group
    /// fallback re-sending a turn whose tool_result was never committed to
    /// agentHistory). The startup-time orphan sweep in `runAgentLoop` only
    /// catches dangling tool_uses present *before* the loop began — one
    /// produced mid-run (then re-sent on fallback) slips past it. Healing here,
    /// at the provider boundary, covers every outbound payload regardless of
    /// how the dangle arose.
    ///
    /// For each assistant message, any tool_use id not satisfied by a
    /// tool_result in the immediately-following user message gets a synthetic
    /// error tool_result spliced into a user message right after the assistant
    /// turn. Operates on a value-typed copy; stored history is untouched.
    private static func normalizeToolResultTurns(_ messages: [AgentMessage]) throws -> [AgentMessage] {
        enum NormalizationError: Error { case conflictingResult(id: String) }
        var result: [AgentMessage] = []
        result.reserveCapacity(messages.count)
        var i = 0
        while i < messages.count {
            let msg = messages[i]
            guard msg.role == .assistant else {
                let kept = msg.parts.filter { part in
                    if case .toolResult = part { return false }
                    return true
                }
                if !kept.isEmpty { result.append(AgentMessage(role: .user, parts: kept)) }
                i += 1
                continue
            }
            var end = i + 1
            while end < messages.count && messages[end].role == .user { end += 1 }
            let uses = msg.parts.compactMap { part -> (id: String, name: String, input: [String: Any])? in
                if case .toolUse(let id, let name, let input, _) = part { return (id, name, input) }
                return nil
            }
            guard !uses.isEmpty else { result.append(msg); i += 1; continue }
            guard Set(uses.map { $0.id }).count == uses.count else {
                throw NormalizationError.conflictingResult(id: uses.first?.id ?? "")
            }
            var resultByID: [String: (part: AgentContentPart, committed: Bool)] = [:]
            var normal: [AgentContentPart] = []
            for userIndex in (i + 1)..<end {
                for part in messages[userIndex].parts {
                    if case .toolResult(let id, let name, let content, let isError, let image, let mime, let pageURL, let linuxPath, let readback) = part {
                        let committed = messages[userIndex].dbMessageId != nil
                        if let old = resultByID[id] {
                            guard case .toolResult(_, let oldName, let oldContent, let oldError, let oldImage, let oldMime, let oldPageURL, let oldLinuxPath, let oldReadback) = old.part,
                                  oldName == name, oldContent == content, oldError == isError,
                                  oldImage == image, oldMime == mime, oldPageURL == pageURL,
                                  oldLinuxPath == linuxPath, oldReadback == readback else {
                                if committed && !old.committed {
                                    resultByID[id] = (part, true)
                                    continue
                                } else if old.committed && !committed {
                                    continue
                                } else {
                                    throw NormalizationError.conflictingResult(id: id)
                                }
                            }
                            if committed && !old.committed {
                                resultByID[id] = (part, true)
                            }
                        } else { resultByID[id] = (part, committed) }
                    } else { normal.append(part) }
                }
            }
            var ordered: [AgentContentPart] = []
            for (id, name, input) in uses.map({ ($0.id, $0.name, $0.input) }) {
                if let found = resultByID[id] { ordered.append(found.part) }
                else {
                    guard msg.isInterrupted, !input.isEmpty else {
                        throw NormalizationError.conflictingResult(id: id)
                    }
                    ordered.append(.toolResult(id: id, name: name,
                        content: "Tool execution was interrupted before a result was returned. Verify the operation state before retrying.", isError: true))
                }
            }
            ordered += normal
            result.append(msg)
            if !ordered.isEmpty { result.append(AgentMessage(role: .user, parts: ordered)) }
            i = end
        }
        return result
    }

    /// Merge adjacent messages that share the same role into a single message
    /// by concatenating their content blocks.  Retry, cancel, and provider-switch
    /// flows can produce consecutive assistant (or user) messages.  Anthropic API
    /// requires tool_result immediately after tool_use — merging prevents 400 errors.
    ///
    /// For assistant messages, content blocks are reordered so text/image/cache
    /// appear before tool_use.  Anthropic rejects requests where text follows
    /// tool_use within the same assistant message.
    private static func mergeConsecutiveSameRole(_ messages: [MessageParameter.Message]) -> [MessageParameter.Message] {
        guard !messages.isEmpty else { return messages }
        var roles: [String] = []
        var contents: [MessageParameter.Message.Content] = []
        for msg in messages {
            if let lastRole = roles.last, lastRole == msg.role {
                contents[contents.count - 1] = concatContent(contents[contents.count - 1], msg.content)
            } else {
                roles.append(msg.role)
                contents.append(msg.content)
            }
        }
        return zip(roles, contents).map { role, content in
            let r: MessageParameter.Message.Role = role == "user" ? .user : .assistant
            let ordered: MessageParameter.Message.Content
            if role == "assistant" {
                ordered = reorderAssistantContent(content)
            } else {
                ordered = reorderUserContent(content)
            }
            return MessageParameter.Message(role: r, content: ordered)
        }
    }

    /// Reorder user content blocks: tool_result blocks first, everything else
    /// after. Anthropic requires the user message following an assistant
    /// `tool_use` to lead with the matching `tool_result`; if the user typed a
    /// plain text message while the tool was still running, the merged user
    /// turn would otherwise put text before tool_result and trip a 400.
    private static func reorderUserContent(_ content: MessageParameter.Message.Content) -> MessageParameter.Message.Content {
        guard case .list(let objects) = content, objects.count > 1 else { return content }
        var hasToolResult = false
        var firstNonToolResultIdx: Int? = nil
        for (idx, obj) in objects.enumerated() {
            if case .toolResult = obj {
                hasToolResult = true
                if let nonIdx = firstNonToolResultIdx, idx > nonIdx {
                    // tool_result follows a non-tool_result block → reorder.
                    var toolResults: [MessageParameter.Message.Content.ContentObject] = []
                    var others: [MessageParameter.Message.Content.ContentObject] = []
                    for o in objects {
                        if case .toolResult = o { toolResults.append(o) }
                        else { others.append(o) }
                    }
                    return .list(toolResults + others)
                }
            } else if firstNonToolResultIdx == nil {
                firstNonToolResultIdx = idx
            }
        }
        _ = hasToolResult
        return content
    }

    /// Reorder assistant content blocks: text/image/cache first, tool_use last.
    /// Anthropic API rejects assistant messages where text appears after tool_use.
    private static func reorderAssistantContent(_ content: MessageParameter.Message.Content) -> MessageParameter.Message.Content {
        guard case .list(let objects) = content, objects.count > 1 else { return content }

        // Check if reordering is needed (any text/image/cache after a tool_use?)
        var sawToolUse = false
        var needsReorder = false
        for obj in objects {
            if case .toolUse = obj { sawToolUse = true }
            else if sawToolUse {
                needsReorder = true
                break
            }
        }
        guard needsReorder else { return content }

        // Partition: non-tool_use blocks first, tool_use blocks last
        var nonToolUse: [MessageParameter.Message.Content.ContentObject] = []
        var toolUse: [MessageParameter.Message.Content.ContentObject] = []
        for obj in objects {
            if case .toolUse = obj { toolUse.append(obj) }
            else { nonToolUse.append(obj) }
        }
        return .list(nonToolUse + toolUse)
    }

    /// Concatenate two Message.Content values into a single .list.
    private static func concatContent(
        _ a: MessageParameter.Message.Content,
        _ b: MessageParameter.Message.Content
    ) -> MessageParameter.Message.Content {
        var objects: [MessageParameter.Message.Content.ContentObject] = []
        switch a {
        case .text(let t): objects.append(.text(t))
        case .list(let list): objects.append(contentsOf: list)
        @unknown default: break
        }
        switch b {
        case .text(let t): objects.append(.text(t))
        case .list(let list): objects.append(contentsOf: list)
        @unknown default: break
        }
        return .list(objects)
    }

    /// Convert `[String: Any]` to the SDK's `MessageResponse.Content.Input` type.
    private func convertToInput(_ dict: [String: Any]) -> MessageResponse.Content.Input {
        AnthropicToolInputConverter.input(dict)
    }

    // MARK: - Image Helpers

    /// Anthropic supports up to 8000×8000 / 5MB; we standardize at 2000 long edge
    /// across attachments / browser / read_image. Returns nil if already within bounds.
    /// [R19.6 P6] Content-addressed decoded inputs share the bounded native
    /// media cache. Keep this synchronous adapter because message conversion
    /// is synchronous; its decode is still protected by the shared lease.
    ///
    /// convertMessages runs over the WHOLE history on every turn, so an image
    /// sent in turn 1 was decoded, redrawn through CoreGraphics and re-JPEG'd
    /// again on turns 2, 3, 4 … — 2.7 G cycles in the profiled trace, growing
    /// with conversation length for a result that is byte-identical each time.
    ///
    private static func downscaleForAnthropic(_ data: Data, maxLongEdge: CGFloat = 2000) -> Data? {
        // Hash the bytes rather than the whole Data as a key: identical image
        // payloads recur across turns, and Data's own hashing already digests
        // the contents.
        var hasher = Hasher()
        hasher.combine(data)
        hasher.combine(maxLongEdge)
        let fingerprint = "anthropic:\(hasher.finalize())"
        guard let sourceMax = ThumbnailSizing.maxPixelSize(for: data), sourceMax > maxLongEdge else { return nil }
        guard let image = NativeMediaImageCache.shared.loadSharedDecodedImageSync(
            forData: data, fingerprint: fingerprint, maxPixelSize: maxLongEdge
        ) else { return nil }
        return image.jpegData(compressionQuality: 0.85)
    }

    private static func computeDownscaleForAnthropic(_ data: Data, maxLongEdge: CGFloat) -> Data? {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else { return nil }
        let pixelW = CGFloat(cgImage.width)
        let pixelH = CGFloat(cgImage.height)
        let longest = max(pixelW, pixelH)
        guard longest > maxLongEdge else { return nil }
        let scale = maxLongEdge / longest
        let newSize = CGSize(width: pixelW * scale, height: pixelH * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: 0.85)
    }

    // MARK: - Tool Conversion

    /// [T-user-ask] Render a nested schema with the SDK's types. Objects appear
    /// only as array items (Property has no `properties`); item `required`
    /// lists cannot be expressed here, so the tool's parser enforces them.
    static func anthropicProperty(_ node: AgentSchemaNode, description: String? = nil) -> JSONSchema.Property {
        switch node {
        case .string(let d, let e):
            return .init(type: .string, description: description ?? d, enumValues: e)
        case .integer(let d):
            return .init(type: .integer, description: description ?? d)
        case .boolean(let d):
            return .init(type: .boolean, description: description ?? d)
        case .array(let d, let items, let minItems, let maxItems):
            return .init(type: .array, description: description ?? d, items: anthropicItems(items),
                         minItems: minItems, maxItems: maxItems)
        case .object(let d, _, _):
            // Not reachable for our schemas; degrade to a described string.
            return .init(type: .string, description: description ?? d)
        }
    }

    static func anthropicItems(_ node: AgentSchemaNode) -> JSONSchema.Items {
        switch node {
        case .object(_, let props, _):
            var p: [String: JSONSchema.Property] = [:]
            for (name, n) in props { p[name] = anthropicProperty(n) }
            return .init(type: .object, properties: p)
        case .string(_, let e): return .init(type: .string, enumValues: e)
        case .integer: return .init(type: .integer)
        case .boolean: return .init(type: .boolean)
        case .array: return .init(type: .array)
        }
    }

    private func convertTools(_ tools: [AgentToolDefinition]) -> [MessageParameter.Tool] {
        tools.map { tool in
            var properties: [String: JSONSchema.Property] = [:]
            for (name, param) in tool.parameters {
                // [T-user-ask] A structured param renders its nested schema.
                if let schema = param.schema {
                    properties[name] = Self.anthropicProperty(schema, description: param.description)
                    continue
                }
                let type: JSONSchema.JSONType = switch param.type {
                case .string: .string
                case .integer: .integer
                case .boolean: .boolean
                case .array: .array
                }
                properties[name] = JSONSchema.Property(
                    type: type,
                    description: param.description,
                    enumValues: param.enumValues
                )
            }
            return MessageParameter.Tool.function(
                name: tool.name,
                description: tool.description,
                inputSchema: JSONSchema(
                    type: .object,
                    properties: properties,
                    required: tool.required
                )
            )
        }
    }

    // MARK: - Prompt Caching

    /// Cache breakpoint budget (4 breakpoints max per Anthropic API).
    ///
    /// The layout, in prefix order — the system prompt first, then the tail of
    /// the conversation. `tools` is not part of it any more:
    /// `RequestBodyPatcher.injectToolsCacheControl` is gone, because a tool
    /// definition is already inside the cached prefix the system block covers
    /// and the slot is worth more on the message tail.
    ///
    /// Split system prompt (stable/dynamic merge present):
    ///   1. system[static]     — text that does not change per turn
    ///   2. system[dynamic]    — the per-turn part
    ///   3. messages[N-2 user] — penultimate user message
    ///   4. messages[N-1 user] — last user message (current turn)
    ///
    /// Single-block system prompt (today's `resolveSystemPrompt`):
    ///   1. system[0]          — the one block
    ///   2. messages[N-3 user] — the user message before the penultimate one
    ///   3. messages[N-2 user] — penultimate user message
    ///   4. messages[N-1 user] — last user message
    /// so the three-slot tail is kept without spending a slot on tools.
    ///
    /// The Claude Code OAuth identifier prompt is `system[0]` on that route: it
    /// stays first, carries `cacheControl: nil`, and is not counted.
    ///
    /// `AnthropicCacheBudget.plan` computes the message count from the number
    /// of system blocks actually present, so the split landing (or not landing)
    /// changes nothing here. `RequestBodyPatcher.applyCacheBreakpointBudget`
    /// enforces the same order on the wire and caps the total at four.
    ///
    /// During agent loop iterations each turn appends assistant tool_use + user
    /// tool_result. A breakpoint on the penultimate user message creates a
    /// prefix the next iteration can cache-hit (it becomes the new N-3, still
    /// within the 20-block lookback window); the last one caches the tail.
    private func messagesWithCacheBreakpoints(_ messages: [MessageParameter.Message],
                                              count: Int = 2) -> [MessageParameter.Message] {
        guard count > 0, !messages.isEmpty else { return messages }

        var result = messages
        let cacheControl = MessageParameter.CacheControl(type: .ephemeral)

        // Scan backwards from the end to find the most recent messages where
        // cache_control can be injected (user messages with .toolResult or .text content).
        // This is more robust than blindly picking the last N user messages, since
        // some user messages may only contain content types that don't support cache_control.
        var injectedCount = 0
        for i in stride(from: result.count - 1, through: 0, by: -1) {
            guard result[i].role == MessageParameter.Message.Role.user.rawValue else { continue }
            let (injected, success) = tryInjectCacheControl(on: result[i], cacheControl: cacheControl)
            if success {
                result[i] = injected
                injectedCount += 1
                #if DEBUG
                logger.debug("cache breakpoint [\(i)/\(result.count)] injected (#\(injectedCount))")
                #endif
                if injectedCount >= count { break }
            } else {
                #if DEBUG
                logger.debug("cache breakpoint [\(i)/\(result.count)] SKIP contentTypes=\(Self.contentTypesSummary(result[i]))")
                #endif
            }
        }

        return result
    }

    #if DEBUG
    private static func contentTypesSummary(_ message: MessageParameter.Message) -> String {
        switch message.content {
        case .list(let objects):
            let types = objects.map { obj -> String in
                switch obj {
                case .text: return "text"
                case .toolResult: return "toolResult"
                case .toolUse: return "toolUse"
                case .image: return "image"
                case .cache: return "cache"
                @unknown default: return "unknown"
                }
            }
            return ".list([\(types.joined(separator: ", "))])"
        case .text: return ".text"
        }
    }
    #endif

    /// Try to inject cache_control on a cacheable content object of a user message.
    /// Returns (message, true) if injection succeeded, (original, false) if no cacheable object found.
    /// Scans backwards from the last object to find one that supports cache_control
    /// (.toolResult or .text), since other types like .toolUse cannot carry it.
    private func tryInjectCacheControl(on message: MessageParameter.Message,
                                       cacheControl: MessageParameter.CacheControl) -> (MessageParameter.Message, Bool) {
        switch message.content {
        case .list(let objects) where !objects.isEmpty:
            var newObjects = objects
            // Scan backwards to find a cacheable content object
            for i in stride(from: newObjects.count - 1, through: 0, by: -1) {
                switch newObjects[i] {
                case .toolResult(let id, let content, let isError, _):
                    newObjects[i] = .toolResult(id, content, isError: isError,
                        cacheControl: cacheControl)
                    return (.init(role: .user, content: .list(newObjects)), true)
                case .text(let text):
                    newObjects[i] = .cache(MessageParameter.Cache(
                        text: text, cacheControl: cacheControl))
                    return (.init(role: .user, content: .list(newObjects)), true)
                default:
                    continue
                }
            }
            return (message, false)

        case .text(let text):
            return (.init(role: .user, content: .list([
                .cache(MessageParameter.Cache(
                    text: text, cacheControl: cacheControl))
            ])), true)

        default:
            return (message, false)
        }
    }

    // MARK: - Thinking config staging

    /// Hand this request's thinking configuration to `RequestBodyPatcher`
    /// (the SDK has no native thinking field). Returns the legacy
    /// `budget_tokens` when that shape was chosen, so a caller sizing
    /// `max_tokens` around it (the keep-alive warm-up) can keep
    /// `budget_tokens < max_tokens`.
    ///
    /// [T-cache-warmup-thinking] Shared by the streaming path and
    /// `sendWarmupRequest`: Anthropic keys message-level cache entries on the
    /// thinking configuration, so a warm-up only refreshes what the next real
    /// request reads if it stages exactly the same one.
    @discardableResult
    private func stageThinkingConfig(level thinkingLevel: ThinkingLevel, maxTokens: Int) -> Int? {
        var stagedBudget: Int?
        let thinkShape = ThinkingRuleResolver.anthropicThinkingShape(
            modelId: model.id,
            supportsReasoning: model.supportsReasoning,
            level: thinkingLevel,
            maxTokens: maxTokens
        )
        thinkingLogger.info("[resolve] provider=anthropic model=\(model.id) level=\(thinkingLevel.rawValue) shape=[\(thinkShape.keys.sorted().joined(separator: ","))]")
        if let effort = thinkShape["effort"] as? String {
            RequestBodyPatcher.setThinkingEffort(effort)
            logger.info("Thinking enabled (adaptive): effort=\(effort)")
        } else if let budget = thinkShape["budget_tokens"] as? Int {
            RequestBodyPatcher.setThinkingBudget(budget)
            stagedBudget = budget
            logger.info("Thinking enabled (budget): budget_tokens=\(budget)")
        } else if thinkShape["disabled"] != nil {
            // Adaptive-generation models (4.6+/5) think by DEFAULT when the
            // request carries no thinking field at all — "off" must be sent
            // explicitly, or small-maxTokens calls burn the whole budget on
            // thinking_tokens and return zero text (observed: voice-correction
            // call with max_tokens=256 → stop_reason=max_tokens,
            // thinking_tokens=256/256, empty body). Legacy (<=4.5) models
            // default to no thinking, so absence is fine there.
            // [T-ios-thinking-flag-cross-request] Stamp the model this intent
            // belongs to — the flag is process-global and another Anthropic
            // request (e.g. title generation, also `.off`, possibly a different
            // model) may reach the wire between this set and its take.
            RequestBodyPatcher.setThinkingDisabled(modelId: model.id)
            logger.info("Thinking OFF intent (adaptive model, level=off) model=\(self.model.id) wire=\(AnthropicProvider.offThinking(for: self.model.id))")
        }
        return stagedBudget
    }

    // MARK: - Warmup (Cache Keep-Alive)

    /// Send a minimal `max_tokens:1` request that replicates the same prefix as
    /// real requests so the Anthropic prompt cache TTL is refreshed.
    func sendWarmupRequest(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        thinkingLevel: ThinkingLevel = .off,
        realMaxTokens: Int = 0
    ) async throws -> LLMUsage {
        pendingToolResultImages.removeAll()
        let anthropicMessages = try convertMessages(messages)
        let anthropicTools = convertTools(tools)

        // [T-anthropic-toolimages-cross-request] Same per-request addressing as
        // the streaming path; a warm-up must not consume another turn's images.
        let warmupToken = UUID().uuidString
        RequestBodyPatcher.setRequestToken(warmupToken)
        if !pendingToolResultImages.isEmpty {
            RequestBodyPatcher.setToolResultImages(pendingToolResultImages, requestToken: warmupToken)
        }

        // Append a lightweight user message to form a valid request
        let warmupUserMsg = MessageParameter.Message(
            role: .user,
            content: .list([.text("keepalive")])
        )
        let allMessages = anthropicMessages + [warmupUserMsg]

        logger.info("🔥 warmup request: model=\(self.model.id) messages=\(allMessages.count) (original=\(messages.count) + 1 keepalive) tools=\(anthropicTools.count) systemPromptLen=\(systemPrompt?.count ?? 0) thinking=\(thinkingLevel.rawValue) temp=0")

        // [T-cache-breakpoint-budget] Same four-slot layout as a real turn —
        // the keepalive message is the tail, so the warm-up refreshes exactly
        // the prefixes the next real request reads.
        //
        // [T-sysprompt-split] Same split as a real request when this provider
        // was registered by the agent loop (the warm-up exists to refresh the
        // cache for the exact prefix the next request will send); a provider
        // built outside the loop keeps the single-block form.
        let warmupHalves = systemBlocks(for: systemPrompt)
        let warmupSystem = provider.agentSystemPrompt(systemPrompt,
                                                      stable: warmupHalves.stable,
                                                      dynamic: warmupHalves.dynamic)
        let warmupPlan = AnthropicCacheBudget.plan(system: warmupSystem,
                                                   isClaudeCode: provider.isClaudeCode)
        // [T-cache-warmup-thinking] Same thinking configuration as the session's
        // real requests (same clamp as `streamAgentMessage`). Without it the
        // warm-up's message-level entries were keyed on a different thinking
        // config and the next real request missed them. A legacy budget needs
        // `max_tokens > budget_tokens`; adaptive effort / explicit off keep the
        // one-token warm-up.
        let warmupLevel = min(thinkingLevel, model.catalogMaxThinkingLevel)
        let stagedBudget = stageThinkingConfig(
            level: warmupLevel,
            maxTokens: realMaxTokens > 0 ? realMaxTokens : defaultMaxTokens
        )
        let warmupMaxTokens = stagedBudget.map { $0 + 1 } ?? 1
        let parameter = MessageParameter(
            model: .other(model.id),
            messages: messagesWithCacheBreakpoints(allMessages, count: warmupPlan.messageBreakpoints),
            maxTokens: warmupMaxTokens,
            system: warmupSystem,
            temperature: provider.effectiveTemperature(0),
            tools: anthropicTools
        )

        let response = try await HeavyResourceScheduler.shared.withLease(.network) {
            try await provider.service.createMessage(parameter)
        }
        let usage = response.usage.toLLMUsage()

        let responseText = response.content.compactMap { block -> String? in
            if case .text(let str, _) = block { return str }
            return nil
        }.joined()
        logger.info("🔥 warmup response: stopReason=\(response.stopReason ?? "nil") responseLen=\(responseText.count) input=\(usage.inputTokens) output=\(usage.outputTokens) cache_read=\(usage.cacheReadInputTokens ?? 0) cache_create=\(usage.cacheCreationInputTokens ?? 0)")

        return usage
    }

    // MARK: - Helpers

    private static func parseJsonToDict(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }
}

// BEGIN AnthropicToolInputConverter
/// [T-anthropic-tool-input-lossless] Replays a stored tool call's arguments as
/// the `input` of an outbound `tool_use` block.
///
/// The previous converter copied only strings and numbers, so arrays, nested
/// objects and nulls vanished and every non-integer was truncated to an Int.
/// `user_ask` takes a single array (`questions`), so each earlier call reached
/// the model as `tool_use user_ask input={}` followed by a real result like
/// `approved`: the model read that as "empty parameters were approved" and
/// then imitated it, sending `{}` calls that preflight rejected.
///
/// The conversion must be lossless: the request has to show the model exactly
/// the arguments it sent.
enum AnthropicToolInputConverter {
    typealias Value = MessageResponse.Content.DynamicContent

    static func input(_ dict: [String: Any]) -> MessageResponse.Content.Input {
        dict.mapValues(value)
    }

    static func value(_ raw: Any) -> Value {
        switch raw {
        case let s as String:
            return .string(s)
        // Before any numeric cast: an NSNumber from JSONSerialization bridges
        // to Bool/Int/Double alike, so the boxed type is the only reliable
        // signal. CFBoolean tells `true` apart from `1`.
        case let n as NSNumber:
            return number(n)
        case let dict as [String: Any]:
            return .dictionary(input(dict))
        case let array as [Any]:
            return .array(array.map(value))
        case is NSNull:
            return .null
        case Optional<Any>.none:
            return .null
        default:
            return .string(jsonFallback(raw))
        }
    }

    private static func number(_ n: NSNumber) -> Value {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
        switch String(cString: n.objCType) {
        case "c", "s", "i", "l", "q", "C", "S", "I", "L":
            return .integer(n.intValue)
        case "Q":
            // An unsigned value past Int.max must not wrap negative.
            if let i = Int(exactly: n.uint64Value) { return .integer(i) }
            return .double(n.doubleValue)
        default:
            // "d", "f" and NSDecimalNumber: keep the fraction.
            let d = n.doubleValue
            return d.isFinite ? .double(d) : .string(n.stringValue)
        }
    }

    /// A value JSON cannot carry as itself (a Date, Data, …) still reaches the
    /// model as text rather than being dropped.
    private static func jsonFallback(_ raw: Any) -> String {
        // isValidJSONObject first: JSONSerialization raises an Objective-C
        // exception, which Swift cannot catch, on an invalid object.
        guard JSONSerialization.isValidJSONObject([raw]),
              let data = try? JSONSerialization.data(withJSONObject: [raw]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2 else { return String(describing: raw) }
        return String(wrapped.dropFirst().dropLast())
    }
}
// END AnthropicToolInputConverter

// MARK: - Cache breakpoint budget [T-cache-breakpoint-budget]

/// Anthropic accepts at most four prompt-cache breakpoints per request, and
/// they are *ordered*: everything in front of a breakpoint is that cached
/// prefix, so the four marks have to be decided as one layout instead of by
/// each call site on its own. This type owns the decision;
/// `RequestBodyPatcher.applyCacheBreakpointBudget` (OAuthHTTPClient.swift)
/// enforces it on the wire.
enum AnthropicCacheBudget {

    /// Hard API limit — a fifth breakpoint is rejected.
    static let maxBreakpoints = 4

    /// How the four slots are spent. `systemBreakpoints` are the system blocks
    /// that receive a mark (static, plus dynamic when the prompt is split);
    /// `messageBreakpoints` is how many trailing user messages the agent path
    /// marks.
    struct Plan: Equatable {
        let systemBreakpoints: Int
        let messageBreakpoints: Int

        var total: Int { systemBreakpoints + messageBreakpoints }
    }

    /// Decide the split from the resolved system prompt.
    ///
    /// The only input that matters is how many blocks the system prompt came
    /// back with — which is exactly what the stable/dynamic split changes:
    ///
    ///   - 0 cacheable blocks (no system prompt) → 0 + 4 message breakpoints
    ///   - 1 block (single-block prompt today)   → 1 + 3 (`system`, N-3, N-2, N)
    ///   - 2+ blocks (split prompt)              → 2 + 2 (static, dynamic, N-2, N)
    ///
    /// `isClaudeCode` subtracts the required identifier prompt: it is block 0
    /// on that route, must stay first and uncached, and never consumes a slot.
    static func plan(system: MessageParameter.System?, isClaudeCode: Bool) -> Plan {
        let blockCount = blockCount(of: system)
        let prefixBlocks = (isClaudeCode && blockCount > 0) ? 1 : 0
        let cacheable = max(0, blockCount - prefixBlocks)

        let systemSlots: Int
        switch cacheable {
        case 0: systemSlots = 0
        case 1: systemSlots = 1
        default: systemSlots = 2      // static + dynamic; more would be wasted slots
        }
        return Plan(systemBreakpoints: systemSlots,
                    messageBreakpoints: max(0, maxBreakpoints - systemSlots))
    }

    /// Blocks that can carry a `cache_control`. A `.text` system prompt is
    /// serialized as a bare JSON string, which cannot hold one.
    static func blockCount(of system: MessageParameter.System?) -> Int {
        guard let system, case .list(let blocks) = system else { return 0 }
        return blocks.count
    }
}

extension AnthropicProvider {
    /// The agent path's system prompt: the one place that knows whether the
    /// stable/dynamic split exists yet.
    ///
    /// [T-cache-breakpoint-budget] Compatibility with the split task:
    /// `resolveSystemPrompt` may hand back a split list
    /// (`[prefix(nil), stable, dynamic]` on the Claude Code OAuth route,
    /// `[stable, dynamic]` on an API key) or the single block it returns today.
    /// Both are accepted unchanged — `AnthropicCacheBudget.plan` reads the block
    /// count and resizes the message breakpoints, so nothing here assumes the
    /// split has been merged.
    ///
    /// A caller that does have the two halves passes them through `stable:` /
    /// `dynamic:`. Both are optional and default to nil, so this call site
    /// compiles and behaves exactly as before the split lands, and starts
    /// sending two blocks the day a caller supplies them. When they are
    /// supplied the blocks are built here, which keeps the Claude Code prefix
    /// first and uncached.
    func agentSystemPrompt(_ prompt: String?,
                           stable: String? = nil,
                           dynamic: String? = nil) -> MessageParameter.System? {
        // [T-sysprompt-split] One implementation of the block layout:
        // `resolveSystemPrompt(stable:dynamic:)` keeps the Claude Code
        // identifier block first and uncached (it is not part of the budget) and
        // returns the single-block form when `stable` is nil. With no split the
        // old single-block resolution is used, verbatim.
        if let stable, !stable.isEmpty {
            return resolveSystemPrompt(stable: stable, dynamic: dynamic)
        }
        return resolveSystemPrompt(prompt)
    }
}

// MARK: - The request body, without sending it [T-image-real-seams]

// BEGIN AnthropicRequestBody
/// Which URLProtocol a request goes through, which decides its body patches:
/// `.oauth` (OAuthURLProtocol) or `.keyAuth` (EagerStreamingURLProtocol for an
/// API key, DualAuthURLProtocol for a manual token on a proxy).
enum AnthropicBodyRoute {
    case oauth
    case keyAuth
}

// MARK: - Reasoning echo gate [T-ctx-count-reasoning]

extension AnthropicAgentProvider {
    /// Unsigned `thinking` blocks are replayed only to compat proxies whose
    /// model needs interleaved reasoning (DeepSeek V4, GLM, Kimi ...). The
    /// official endpoint uses signed blocks this app never carries.
    /// Keep in step with `echoReasoning` in streamAgentMessageClamped.
    func echoesReasoningContent(thinkingLevel: ThinkingLevel) -> Bool {
        let modelMayReason = model.supportsReasoning ?? true
        let modelRequiresInterleave = model.interleavedReasoningField != nil
        return modelMayReason && modelRequiresInterleave && !provider.isOfficialAnthropicEndpoint
    }
}

extension AnthropicAgentProvider {
    /// The SDK parameter for converted messages and tools; shared by
    /// streamAgentMessageClamped and requestBody.
    ///
    /// [T-cache-breakpoint-budget] This is the single place the agent path
    /// spends its cache breakpoints: the system prompt is resolved first (the
    /// provider may or may not have split it — see `agentSystemPrompt`), the
    /// plan reads how many blocks came back, and the message breakpoints are
    /// sized to fit the same four-slot budget.
    ///
    /// [T-sysprompt-split] The two halves come from `systemBlocks(for:)` —
    /// i.e. from the stable prefix the loop registered for this run — unless a
    /// caller passes them explicitly (`stableSystem`/`dynamicSystem`, the retry
    /// and fallback ladders that rebuild the prompt themselves). Either way the
    /// split lands as two cacheable blocks, and `AnthropicCacheBudget.plan`
    /// gives the message tail the two slots that are left.
    func messageParameter(messages cachedMessages: [MessageParameter.Message],
                          tools anthropicTools: [MessageParameter.Tool],
                          systemPrompt: String?, maxTokens: Int,
                          stableSystem: String? = nil,
                          dynamicSystem: String? = nil) -> MessageParameter {
        let halves: (stable: String?, dynamic: String?) = stableSystem != nil
            ? (stable: stableSystem, dynamic: dynamicSystem)
            : systemBlocks(for: systemPrompt)
        let system = provider.agentSystemPrompt(systemPrompt,
                                                stable: halves.stable,
                                                dynamic: halves.dynamic)
        let plan = AnthropicCacheBudget.plan(system: system, isClaudeCode: provider.isClaudeCode)
        let budgeted = messagesWithCacheBreakpoints(cachedMessages, count: plan.messageBreakpoints)
        return MessageParameter(
            model: .other(model.id),
            messages: budgeted,
            maxTokens: maxTokens,
            system: system,
            temperature: provider.effectiveTemperature(0.7),
            tools: anthropicTools,
            toolChoice: .init(type: .auto)
        )
    }

    /// Hand the tool-result images collected by convertMessages to the
    /// RequestBodyPatcher under a fresh request token, and return the token.
    /// See [T-anthropic-toolimages-cross-request] at the call in
    /// streamAgentMessageClamped.
    func stageToolResultImages() -> String {
        let requestToken = UUID().uuidString
        RequestBodyPatcher.setRequestToken(requestToken)
        if !pendingToolResultImages.isEmpty {
            RequestBodyPatcher.setToolResultImages(pendingToolResultImages, requestToken: requestToken)
            #if DEBUG
            AgentRequestTrace.shared.step("anthropic.setToolResultImages", detail: "ids=\(Array(pendingToolResultImages.keys)) token=\(requestToken.prefix(8))")
            #endif
        }
        return requestToken
    }

    /// The JSON body this provider puts on the wire for `messages`, without
    /// any network: the same conversion, cache breakpoints, parameter and image
    /// staging as streamAgentMessageClamped; the SwiftAnthropic request encoding
    /// (streamMessage sets stream = true; Endpoint encodes with snake_case keys);
    /// then the body patches of the URLProtocol `route` names. Thinking flags are
    /// per-request state set by streamAgentMessageClamped and are not staged here,
    /// so their patches are no-ops unless something else set them.
    func requestBody(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition],
                     maxTokens: Int, route: AnthropicBodyRoute) throws -> Data? {
        pendingToolResultImages.removeAll()
        let anthropicMessages = try convertMessages(messages)
        let anthropicTools = convertTools(tools)
        _ = stageToolResultImages()
        var parameter = messageParameter(messages: anthropicMessages, tools: anthropicTools,
                                         systemPrompt: systemPrompt, maxTokens: maxTokens)
        parameter.stream = true
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let request = NSMutableURLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = try encoder.encode(parameter)
        switch route {
        case .oauth: RequestBodyPatcher.applyOAuthBodyPatches(to: request)
        case .keyAuth: RequestBodyPatcher.applyKeyAuthBodyPatches(to: request)
        }
        return request.httpBody
    }
}
// END AnthropicRequestBody
