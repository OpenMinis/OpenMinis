import Foundation
import SwiftAnthropic
import os.log

private let logger = AppLogger(category: "AnthropicProvider")

/// Strips a trailing "/v1" segment (with or without trailing slashes) so the
/// SwiftAnthropic SDK can safely append "/v1/messages" itself. Slash hygiene
/// (collapsing multiple `/` into one) is also handled here — the SDK does a
/// raw string concat, so passing `https://x/anthropic/` would produce
/// `https://x/anthropic//v1/messages`.
private func stripV1Suffix(_ base: String) -> String {
    var s = base
    while s.hasSuffix("/") { s = String(s.dropLast()) }
    if s.hasSuffix("/v1") { s = String(s.dropLast(3)) }
    while s.hasSuffix("/") { s = String(s.dropLast()) }
    return s
}

final class AnthropicProvider: LLMProvider {
    let name = "Anthropic"
    var model: LLMModel

    /// The underlying SDK service — exposed for direct tool-use calls.
    let service: AnthropicService

    /// Whether this provider uses Claude Code OAuth credentials.
    let isClaudeCode: Bool

    /// [FEAT-261031-01] Record only (StreamTrace): the route tag and host,
    /// to match a request's wire trace to its stream. Never read for a request.
    private(set) var traceTag = "default"
    private(set) var traceHost: String?

    /// Beta headers sent with each request (for debug logging).
    let betaHeaders: [String]?

    /// True when the resolved base path is the official Anthropic API.
    /// Third-party Anthropic-compat proxies (e.g. DeepSeek's
    /// `eai.dpinfra.com/anthropic` `deepseek-v4-pro` endpoint) require
    /// the previous turn's `thinking` block to be echoed back when
    /// thinking is on, but lack the cryptographic signature the real
    /// API would emit — so we synthesize a thinking block locally for
    /// those endpoints only, and leave the official endpoint alone
    /// where signature-less thinking blocks are rejected.
    let isOfficialAnthropicEndpoint: Bool

    /// Required system prompt prefix for Claude Code OAuth credentials.
    ///
    /// The value is not hardcoded here: at build time the "Generate Provider
    /// Customization" script phase reads the `ANTHROPIC_OAUTH_IDENTIFIER_PROMPT`
    /// build setting (sourced from `Configs/ProviderCustomization.xcconfig`) and
    /// emits `ProviderCustomizationGenerated.anthropicOAuthIdentifierPrompt`,
    /// which is compiled into the binary. The value is deliberately NOT stored
    /// in Info.plist. That xcconfig is tracked in the private repo (filled in)
    /// but excluded from the public mirror, which ships only
    /// `ProviderCustomization.xcconfig.example` with an empty value — so a build
    /// there generates an empty string and fails here the first time an OAuth
    /// (Claude Code) request needs the prompt, by design.
    static let claudeCodeSystemPrompt: String = {
        let value = ProviderCustomizationGenerated.anthropicOAuthIdentifierPrompt
        guard !value.isEmpty else {
            fatalError(
                "ANTHROPIC_OAUTH_IDENTIFIER_PROMPT is not configured. Copy "
                + "Configs/ProviderCustomization.xcconfig.example to "
                + "Configs/ProviderCustomization.xcconfig and set "
                + "ANTHROPIC_OAUTH_IDENTIFIER_PROMPT before building with Claude Code OAuth."
            )
        }
        return value
    }()

    /// Parse the `-<major>-<minor>` (or `-<major>.<minor>`) version out of a Claude model id.
    /// The minor segment is optional: a single-segment version (`claude-fable-5`,
    /// `claude-opus-5`) parses as `(major, 0)`. Returns nil for non-Claude ids or
    /// ids without any version segment.
    ///
    /// TWO POSITIONAL BUGS FIXED (mirrored on Android AnthropicProvider.kt):
    ///
    /// 1. The minor group is capped at 1-2 digits. It was uncapped and greedy, so
    ///    a SINGLE-segment version followed by a snapshot stamp swallowed the
    ///    stamp: `claude-sonnet-4-20250514` (Claude Sonnet 4.0) parsed as
    ///    (4, 20250514) and was therefore treated as >= 4.6 — temperature
    ///    dropped, adaptive effort sent, `thinking.type=disabled` sent, none of
    ///    which a 4.0 model accepts. Two shipping catalog ids hit this
    ///    (claude-sonnet-4-20250514, claude-opus-4-20250514, plus their
    ///    `anthropic/` forms). No real Claude version has ever had a 3+ digit
    ///    minor, and a version PAIR is unaffected either way
    ///    (`claude-opus-4-8-20260115` -> (4,8)) because the pair consumes the
    ///    separator first.
    ///
    /// 2. The search STARTS AFTER the word "claude". It used to take the first
    ///    version-shaped run anywhere in the id, so a namespace carrying digits
    ///    before the family name won: `v2-gateway/claude-opus-5` parsed as (2, 0),
    ///    and `inst-53/claude-haiku-4-5` as (53, 0). Both would then take
    ///    `temperature` plus legacy budget thinking — the exact 400 and silent
    ///    no-op this commit family exists to prevent. Only digits AFTER the
    ///    family name can be the version.
    static func parseClaudeVersion(_ modelId: String) -> (major: Int, minor: Int)? {
        let lower = modelId.lowercased()
        guard let claudeRange = lower.range(of: "claude") else { return nil }
        // Accepts `claude-opus-4-7`, `claude-sonnet-4-6-thinking`,
        // `anthropic/claude-opus-4.7`, `claude-fable-5`, `claude-opus-5`, etc.
        // The minor group is optional but greedy, so `claude-3-5-sonnet` still
        // parses its first PAIR as (3,5) — never (3,0).
        let pattern = #"[-/]?(\d+)(?:[-.](\d{1,2}))?(?:\b|[^0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(claudeRange.upperBound..<lower.endIndex, in: lower)
        guard let match = regex.firstMatch(in: lower, range: range),
              match.numberOfRanges >= 3,
              let majorRange = Range(match.range(at: 1), in: lower),
              let major = Int(lower[majorRange]) else {
            return nil
        }
        // Group 2 (minor) is absent for single-segment versions → minor 0.
        let minor: Int
        if let minorRange = Range(match.range(at: 2), in: lower),
           let parsed = Int(lower[minorRange]) {
            minor = parsed
        } else {
            minor = 0
        }
        return (major, minor)
    }

    /// Claude models from 4.6 onward reject the `temperature` parameter.
    /// Returns true if the given model id is a Claude model whose version is >= 4.6.
    static func modelRejectsTemperature(_ modelId: String) -> Bool {
        guard let v = parseClaudeVersion(modelId) else { return false }
        return v.major > 4 || (v.major == 4 && v.minor >= 6)
    }

    /// [FIX-261029-20] Claude 4.7 and later take `output_config.effort = "xhigh"`;
    /// 4.6 has no such tier.
    static func supportsXhighEffort(_ modelId: String) -> Bool {
        guard let v = parseClaudeVersion(modelId) else { return false }
        return v.major > 4 || (v.major == 4 && v.minor >= 7)
    }

    /// Claude 4.6 and later use *adaptive* thinking — `thinking.type="adaptive"` plus
    /// `output_config.effort = "low"|"medium"|"high"|"xhigh"|"max"` — and silently
    /// ignore the older `thinking.type="enabled" + budget_tokens` form. Older Claude
    /// models still need the budget-based form.
    static func modelUsesAdaptiveThinking(_ modelId: String) -> Bool {
        guard let v = parseClaudeVersion(modelId) else { return false }
        return v.major > 4 || (v.major == 4 && v.minor >= 6)
    }

    /// How "thinking off" is encoded on the wire for this model.
    ///
    /// Per-model vendor contract, from the model table in Anthropic's
    /// "Troubleshooting thinking" doc:
    ///
    ///     model                      no thinking field   type "disabled"   lowest setting
    ///     <= 4.5                     off                 -                 omit the field
    ///     4.6 - 4.x                  off / on            accepted          disabled
    ///     Sonnet 5                   ON                  accepted          disabled
    ///     Sonnet 5.5                 ON                  400               between_tools
    ///     Opus 5                     ON                  accepted <= high  adaptive + low (below)
    ///     Opus 5.5, Fable/Mythos 5+  always on           400               adaptive + low
    ///
    /// [T-ios-claude5-thinking-disabled-400] Fable 5 400'd on `disabled`, which led to
    /// sending NO field for every 5+ model. But an absent field is not off on Claude
    /// 5: it is adaptive thinking at the model's default effort (high; medium on Opus
    /// 5.5). [T-claude5-thinking-off] Voice correction on Sonnet 5.5 thought ~4.4s with
    /// no field and hit its 5s budget before emitting a single text token.
    ///
    /// Opus 5 does accept `disabled`, but the vendor warns that with thinking disabled
    /// it leaks tool calls and `<thinking>` tags into text on tool-heavy workloads and
    /// recommends low effort instead, so it takes `.lowEffort`. An unknown future 5+
    /// model takes `.lowEffort` too: every adaptive model accepts adaptive thinking,
    /// while `disabled` and `between_tools` are per-model and 400 where unsupported.
    enum OffThinking: Equatable {
        /// Send no thinking field (legacy models, where off is already the default).
        case omit
        /// `thinking: {"type": "disabled"}`.
        case disabled
        /// `thinking: {"type": "between_tools"}` - no up-front thinking. Sonnet 5.5 only.
        case betweenTools
        /// `thinking: {"type": "adaptive"}` + `output_config.effort: "low"` - thinking
        /// cannot be switched off, so ask for as little as the model allows.
        case lowEffort
    }

    static func offThinking(for modelId: String) -> OffThinking {
        guard let v = parseClaudeVersion(modelId) else { return .omit }
        if v.major < 4 || (v.major == 4 && v.minor < 6) { return .omit }
        if v.major == 4 { return .disabled }
        if v.major == 5, modelId.lowercased().contains("sonnet") {
            if v.minor == 0 { return .disabled }
            if v.minor == 5 { return .betweenTools }
        }
        return .lowEffort
    }

    /// Applies the per-model temperature policy: returns nil if the model rejects temperature.
    func effectiveTemperature(_ temperature: Double?) -> Double? {
        if Self.modelRejectsTemperature(model.id) { return nil }
        return temperature
    }

    /// True iff the resolved base path is the official Anthropic API host.
    /// Used to decide whether to synthesize signature-less `thinking` content
    /// blocks for Anthropic-compat proxies that demand the field but don't
    /// produce real signatures.
    static func isOfficialEndpoint(_ base: String) -> Bool {
        guard let url = URL(string: base), let host = url.host?.lowercased() else { return false }
        return host == "api.anthropic.com" || host.hasSuffix(".anthropic.com")
    }

    /// `networkTag`: [T-net-ios-phase3] Settings > Network policy tag ("prov:<instanceId>").
    init(apiKey: String, model: LLMModel = .claudeHaiku45, basePath: String? = nil, appendV1Suffix: Bool = true, customUserAgent: String? = nil, networkTag: String = "default") {
        self.model = model
        self.isClaudeCode = false
        self.traceTag = networkTag
        self.traceHost = URL(string: basePath ?? "https://api.anthropic.com")?.host
        self.betaHeaders = nil
        let resolvedBase = appendV1Suffix
            ? stripV1Suffix(basePath ?? "https://api.anthropic.com")
            : (basePath ?? "https://api.anthropic.com")
        self.isOfficialAnthropicEndpoint = Self.isOfficialEndpoint(resolvedBase)
        self.service = AnthropicServiceFactory.service(
            apiKey: apiKey,
            basePath: resolvedBase,
            betaHeaders: nil,
            httpClient: EagerStreamingHTTPClient(customUserAgent: customUserAgent, networkTag: networkTag)
        )
    }

    /// Manual token constructor: sends both `x-api-key` and `Authorization: Bearer` headers
    /// for maximum compatibility with third-party proxies and Coding Plan endpoints.
    init(manualToken: String, model: LLMModel = .claudeHaiku45, basePath: String? = nil, appendV1Suffix: Bool = true, customUserAgent: String? = nil, networkTag: String = "default") {
        self.model = model
        self.isClaudeCode = false
        self.traceTag = networkTag
        self.traceHost = URL(string: basePath ?? "https://api.anthropic.com")?.host
        self.betaHeaders = nil
        let resolvedBase = appendV1Suffix
            ? stripV1Suffix(basePath ?? "https://api.anthropic.com")
            : (basePath ?? "https://api.anthropic.com")
        self.isOfficialAnthropicEndpoint = Self.isOfficialEndpoint(resolvedBase)
        self.service = AnthropicServiceFactory.service(
            apiKey: manualToken,
            basePath: resolvedBase,
            betaHeaders: nil,
            httpClient: DualAuthHTTPClient(customUserAgent: customUserAgent, networkTag: networkTag)
        )
    }

    init(
        oauthTokenProvider: @escaping @Sendable () async throws -> String,
        model: LLMModel = .claudeHaiku45,
        basePath: String? = nil,
        appendV1Suffix: Bool = true,
        quotaInstanceId: String? = nil,
        networkTag: String = "default"
    ) {
        let headers = ["oauth-2025-04-20"]
        self.model = model
        self.isClaudeCode = true
        self.traceTag = networkTag
        self.traceHost = URL(string: basePath ?? "https://api.anthropic.com")?.host
        self.betaHeaders = headers
        let resolvedBase = appendV1Suffix
            ? stripV1Suffix(basePath ?? "https://api.anthropic.com")
            : (basePath ?? "https://api.anthropic.com")
        self.isOfficialAnthropicEndpoint = Self.isOfficialEndpoint(resolvedBase)
        self.service = AnthropicServiceFactory.service(
            apiKey: "oauth-placeholder",
            basePath: resolvedBase,
            betaHeaders: headers,
            // [T-quota-claude-subscription] Tags replies with the instance so their
            // usage headers update its quota.
            httpClient: OAuthHTTPClient(tokenProvider: oauthTokenProvider, quotaInstanceId: quotaInstanceId, networkTag: networkTag)
        )
    }

    /// Build the effective system prompt.
    /// For Claude Code OAuth, uses array format with the required prefix as a separate text block.
    /// This ensures Anthropic's server-side check sees the exact Claude Code prompt as the first block.
    func resolveSystemPrompt(_ userPrompt: String?) -> MessageParameter.System? {
        if isClaudeCode {
            // OAuth (Claude Code): two blocks — base system prompt + user system prompt with cache
            let base = MessageParameter.Cache(text: Self.claudeCodeSystemPrompt, cacheControl: nil)
            guard let extra = userPrompt, !extra.isEmpty else {
                return .list([base])
            }
            let userBlock = MessageParameter.Cache(text: extra,
                cacheControl: .init(type: .ephemeral))
            return .list([base, userBlock])
        }
        // API key (including Anthropic-compatible proxies): single block with cache_control
        // so prompt caching works on all Anthropic-compatible endpoints
        guard let prompt = userPrompt, !prompt.isEmpty else { return nil }
        let block = MessageParameter.Cache(text: prompt,
            cacheControl: .init(type: .ephemeral))
        return .list([block])
    }

    func sendMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> LLMResponse {
        let parameter = MessageParameter(
            model: .other(model.id),
            messages: messages.map { $0.toAnthropicMessage() },
            maxTokens: maxTokens,
            system: resolveSystemPrompt(systemPrompt),
            temperature: effectiveTemperature(temperature)
        )

        #if DEBUG
        logRequestParameter(parameter)
        #endif

        let response: MessageResponse
        do {
            response = try await service.createMessage(parameter)
        } catch {
            logger.error("createMessage failed: \(String(describing: error))")
            #if DEBUG
            let debugBody = "// ERROR: \(String(describing: error).prefix(500))\n// model: \(model.id)"
            LastAPIRequestBody.shared.set(debugBody, provider: "Anthropic")
            LastAPIRequestBody.shared.setRequestMeta(url: "anthropic:///v1/messages", method: "POST", headers: nil)
            #endif
            throw mapError(error)
        }

        #if DEBUG
        logResponse(response)
        #endif

        let text = response.content.compactMap { block -> String? in
            if case .text(let str, _) = block { return str }
            return nil
        }.joined()

        return LLMResponse(
            text: text,
            stopReason: response.stopReason,
            usage: response.usage.toLLMUsage()
        )
    }

    func streamMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        let parameter = MessageParameter(
            model: .other(model.id),
            messages: messages.map { $0.toAnthropicMessage() },
            maxTokens: maxTokens,
            system: resolveSystemPrompt(systemPrompt),
            temperature: effectiveTemperature(temperature)
        )

        #if DEBUG
        logRequestParameter(parameter)
        #endif

        let stream: AsyncThrowingStream<MessageStreamResponse, Error>
        do {
            stream = try await service.streamMessage(parameter)
        } catch {
            logger.error("streamMessage failed: \(String(describing: error))")
            #if DEBUG
            let debugBody = "// ERROR: \(String(describing: error).prefix(500))\n// model: \(model.id)"
            LastAPIRequestBody.shared.set(debugBody, provider: "Anthropic")
            LastAPIRequestBody.shared.setRequestMeta(url: "anthropic:///v1/messages", method: "POST", headers: nil)
            #endif
            throw mapError(error)
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await response in stream {
                        #if DEBUG
                        self.logStreamEvent(response)
                        #endif
                        guard let event = response.streamEvent else { continue }
                        switch event {
                        case .messageStart:
                            continuation.yield(.started)
                            if let usage = response.message?.usage {
                                continuation.yield(.usage(usage.toLLMUsage()))
                            }
                        case .contentBlockDelta:
                            if let text = response.delta?.text {
                                continuation.yield(.text(text))
                            }
                        case .messageDelta:
                            if let usage = response.usage {
                                continuation.yield(.usage(usage.toLLMUsage()))
                            }
                            continuation.yield(.finished(stopReason: response.delta?.stopReason))
                        case .messageStop, .contentBlockStart, .contentBlockStop:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { termination in
                // [FIX-261107-01] Diagnostics only: the consumer cancelled this stream.
                if case .cancelled = termination { NetCancelLog.note(.streamCancelled, site: "AnthropicProvider.stream") }
                task.cancel()
            }
        }
    }

    // MARK: - Debug Logging

    #if DEBUG
    func logRequestParameter(_ parameter: MessageParameter) {
        var parts: [String] = []
        parts.append("📤 Anthropic Request")
        parts.append("  model: \(parameter.model)")
        parts.append("  maxTokens: \(parameter.maxTokens)")
        parts.append("  temperature: \(parameter.temperature.map { String($0) } ?? "nil")")
        parts.append("  stream: \(parameter.stream)")
        parts.append("  betaHeaders: \(betaHeaders?.joined(separator: ", ") ?? "none")")
        parts.append("  authMode: \(isClaudeCode ? "OAuth (Claude Code)" : "API Key")")
        parts.append("  messages: \(parameter.messages.count)")

        // System prompt — encode to JSON then extract text previews
        if let system = parameter.system {
            switch system {
            case .text(let text):
                let preview = String(text.prefix(200))
                parts.append("  system: .text(\"\(preview)\"" + (text.count > 200 ? "..." : "") + ")")
            case .list(let blocks):
                parts.append("  system: .list [\(blocks.count) block(s)]")
                if let data = try? JSONEncoder().encode(blocks),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for (i, dict) in arr.enumerated() {
                        let text = (dict["text"] as? String) ?? ""
                        let preview = String(text.prefix(200))
                        let cached = dict["cache_control"] != nil ? " [cached]" : ""
                        parts.append("    [\(i)] \"\(preview)\"" + (text.count > 200 ? "..." : "") + cached)
                    }
                }
            }
        } else {
            parts.append("  system: nil")
        }

        // [T-ios-listsessions-perf] Encode the parameter ONCE and reuse it for
        // both the tool-name list and the full-body dump. This used to run
        // JSONEncoder over the entire request — system prompt, every tool
        // schema and the whole message history — twice per logged request, on
        // the send path. 4 G cycles in the profiled trace.
        //
        // Note this whole function is already `#if DEBUG`, as are both of its
        // call sites, so none of it exists in a Release build; the trace that
        // measured it was a Debug build. This change is for developers running
        // Debug, not for shipped performance.
        let encodedParameter = try? JSONEncoder().encode(parameter)

        // Tools — read names out of the encoded form
        if let data = encodedParameter,
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tools = dict["tools"] as? [[String: Any]] {
            let names = tools.compactMap { $0["name"] as? String }
            parts.append("  tools: [\(names.joined(separator: ", "))]")
        }

        // [T-log-redaction] The request body by size and a short head only:
        // it is chat history, tool output and system prompt, and the log is
        // exported. debug.llmRequests still has the full captured body.
        parts.append("  Body: \(LogRedaction.bodySummary(encodedParameter))")

        // Messages summary (last 3)
        let recent = parameter.messages.suffix(3)
        for msg in recent {
            let contentPreview: String
            switch msg.content {
            case .text(let text):
                contentPreview = String(text.prefix(100)) + (text.count > 100 ? "..." : "")
            case .list(let objects):
                contentPreview = "\(objects.count) content block(s)"
            }
            parts.append("  [\(msg.role)] \(contentPreview)")
        }

        logger.debug("\(parts.joined(separator: "\n"))")
    }

    /// Log a non-streaming API response.
    func logResponse(_ response: MessageResponse) {
        var parts: [String] = ["📥 Anthropic Response"]
        parts.append("  stopReason: \(response.stopReason ?? "nil")")
        parts.append("  usage: in=\(response.usage.inputTokens ?? 0) out=\(response.usage.outputTokens)" +
                     " cache_create=\(response.usage.cacheCreationInputTokens ?? 0)" +
                     " cache_read=\(response.usage.cacheReadInputTokens ?? 0)")
        parts.append("  content blocks: \(response.content.count)")
        for (i, block) in response.content.enumerated() {
            switch block {
            case .text(let text, _):
                let preview = String(text.prefix(200))
                parts.append("    [\(i)] text(\(text.count) chars): \"\(preview)\"" + (text.count > 200 ? "..." : ""))
            case .toolUse(let toolUse):
                let inputStr = "\(toolUse.input)"
                parts.append("    [\(i)] tool_use: \(toolUse.name) (id: \(toolUse.id)) input: \(String(inputStr.prefix(200)))")
            default:
                parts.append("    [\(i)] \(block)")
            }
        }
        logger.debug("\(parts.joined(separator: "\n"))")
    }

    /// Log a streaming event from the Anthropic API.
    func logStreamEvent(_ response: MessageStreamResponse) {
        guard let event = response.streamEvent else { return }
        var parts: [String] = []
        switch event {
        case .messageStart:
            parts.append("📥 Anthropic Stream: messageStart")
            if let msg = response.message {
                parts.append("  model: \(msg.model)")
                parts.append("  usage: in=\(msg.usage.inputTokens ?? 0)")
            }
        case .contentBlockStart:
            if let block = response.contentBlock {
                if block.type == "tool_use" {
                    parts.append("📥 Anthropic Stream: contentBlockStart tool_use name=\(block.name ?? "?") id=\(block.id ?? "?")")
                } else {
                    parts.append("📥 Anthropic Stream: contentBlockStart type=\(block.type)")
                }
            }
        case .contentBlockDelta:
            if let delta = response.delta {
                if let text = delta.text {
                    let preview = String(text.prefix(80))
                    parts.append("📥 Anthropic Stream: contentBlockDelta text(\(text.count) chars): \"\(preview)\"" + (text.count > 80 ? "..." : ""))
                } else if let json = delta.partialJson {
                    let preview = String(json.prefix(120))
                    parts.append("📥 Anthropic Stream: contentBlockDelta partialJson(\(json.count) chars): \(preview)" + (json.count > 120 ? "..." : ""))
                }
            }
        case .contentBlockStop:
            parts.append("📥 Anthropic Stream: contentBlockStop")
        case .messageDelta:
            let stop = response.delta?.stopReason ?? "nil"
            parts.append("📥 Anthropic Stream: messageDelta stopReason=\(stop)")
            if let usage = response.usage {
                parts.append("  usage: out=\(usage.outputTokens)")
            }
        case .messageStop:
            parts.append("📥 Anthropic Stream: messageStop")
        }
        if !parts.isEmpty {
            logger.debug("\(parts.joined(separator: "\n"))")
        }
    }
    #endif

    func mapError(_ error: Error) -> LLMError {
        if error is CancellationError {
            return .cancelled
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == NSURLErrorCancelled { return .cancelled }
            return .networkError(underlying: error)
        }

        // Check for captured error body from URLProtocol (has the full JSON error)
        // [T-anthropic-status-not-substring] Take the STATUS along with the
        // body: it is the real `HTTPURLResponse.statusCode` recorded at the
        // capture site, so classification no longer depends on what digits
        // happen to appear in the SDK's description string.
        let captured = LastAPIErrorBody.shared.takeWithStatus()
        let capturedBody = captured.body
        let description = String(describing: error)

        func detail() -> String {
            Self.extractMessageFromBody(capturedBody)
                ?? Self.extractAPIErrorMessage(from: description)
        }

        // Preferred path: a real status code. Classify purely from it.
        if let status = captured.statusCode {
            switch status {
            case 401, 403:
                return .invalidAPIKey(detail: detail())
            case 429:
                return .rateLimited(RateLimitInfo(detail: RateLimitInfo.summarize(body: detail())))
            case 500, 502, 503, 504, 529:
                return .transientError(message: detail(), statusCode: status)
            default:
                // Every other 4xx (400 included) is a request the provider
                // rejected outright — `providerError` is `isFallbackable`, so
                // the group advances instead of retrying a doomed request.
                return .providerError(message: detail())
            }
        }

        // Fallback path: no status was captured (a transport-level failure that
        // never produced an HTTP response, or an SDK error raised before the
        // URLProtocol saw the reply). Parse the description, but ANCHORED —
        // `extractStatusCode` only accepts a leading `[503]`-style marker or an
        // explicit "status code: 503" phrase, never a bare digit run, so a body
        // mentioning `max_tokens: 8500` can no longer masquerade as a 5xx.
        if let status = Self.extractStatusCode(from: description) {
            switch status {
            case 401, 403:
                return .invalidAPIKey(detail: detail())
            case 429:
                return .rateLimited(RateLimitInfo(detail: RateLimitInfo.summarize(body: detail())))
            case 500, 502, 503, 504, 529:
                return .transientError(message: detail(), statusCode: status)
            default:
                return .providerError(message: detail())
            }
        }

        // No status anywhere. Fall back to the SDK's own wording, which is the
        // only signal left. Kept narrow: these two phrases are unambiguous,
        // unlike a numeric search.
        if description.lowercased().contains("authentication") {
            return .invalidAPIKey(detail: detail())
        }
        if description.lowercased().contains("rate limit") {
            return .rateLimited(RateLimitInfo(detail: RateLimitInfo.summarize(body: detail())))
        }

        // Try to extract a detailed message from the captured error body first,
        // then fall back to parsing the SDK's error description
        let detailedMessage = Self.extractMessageFromBody(capturedBody)
            ?? Self.extractAPIErrorMessage(from: description)
        return .providerError(message: detailedMessage)
    }

    /// Parse the JSON error body captured by the URLProtocol to extract the human-readable message.
    /// Supports both Anthropic format `{"error":{"type":"...","message":"..."}}` and
    /// proxy format `{"error":"string message"}`.
    static func extractMessageFromBody(_ body: String?) -> String? {
        guard let body, let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // Anthropic official format: error is a dict with type + message
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            let errorType = error["type"] as? String ?? "error"
            return "[\(errorType)] \(message)"
        }
        // Proxy format: error is a plain string
        if let message = json["error"] as? String {
            return message
        }
        // Generic: return raw body if it's short enough
        if body.count <= 500 {
            return body
        }
        return nil
    }

    /// [T-anthropic-status-not-substring] Extract the HTTP status from an SDK
    /// error description, ANCHORED so it can only ever read a real status
    /// marker.
    ///
    /// Two accepted shapes, both of which put the code at a fixed position:
    ///   * `responseUnsuccessful(description: "status code 503…")` — the
    ///     SwiftAnthropic form, where the code leads the inner string (the same
    ///     `^status code (\d+)` anchor `extractAPIErrorMessage` already relies
    ///     on to split code from message).
    ///   * a leading `[503] …` marker, the form our own
    ///     `extractAPIErrorMessage` emits and which can therefore come back
    ///     round through a re-wrapped error.
    ///
    /// Anything else yields nil. This is the whole point: the previous check
    /// asked `description.contains("503")`, which is true of `max_tokens: 8503`,
    /// of a request id, and of a token count — so a 400 that could never
    /// succeed was classified transient and retried on the same model instead
    /// of falling back.
    static func extractStatusCode(from description: String) -> Int? {
        func firstCapture(_ pattern: String, in s: String) -> Int? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let r = Range(m.range(at: 1), in: s) else { return nil }
            return Int(s[r])
        }
        // Unwrap `responseUnsuccessful(description: "…")` and anchor inside it.
        let innerPattern = #"responseUnsuccessful\(description:\s*"(.+?)"\)"#
        if let re = try? NSRegularExpression(pattern: innerPattern, options: [.dotMatchesLineSeparators]),
           let m = re.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
           let r = Range(m.range(at: 1), in: description) {
            let inner = String(description[r])
            if let code = firstCapture(#"^status code (\d{3})"#, in: inner) { return code }
            if let code = firstCapture(#"^\[(\d{3})\]"#, in: inner) { return code }
        }
        // Bare forms, still anchored to the start of the string.
        if let code = firstCapture(#"^status code (\d{3})"#, in: description) { return code }
        if let code = firstCapture(#"^\[(\d{3})\]"#, in: description) { return code }
        return nil
    }

    /// Extract a human-readable error message from SwiftAnthropic's error description.
    /// Input format: `responseUnsuccessful(description: "status code 400some error message")`
    /// Output: `"[400] some error message"` or the original string if parsing fails.
    static func extractAPIErrorMessage(from description: String) -> String {
        // Try to extract the description string from the enum case
        let pattern = #"responseUnsuccessful\(description:\s*"(.+?)"\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
              let range = Range(match.range(at: 1), in: description) else {
            return description
        }
        let inner = String(description[range])
        // The SDK concatenates: "status code NNN" + errorResponse.error.message
        let codePattern = #"^status code (\d+)"#
        guard let codeRegex = try? NSRegularExpression(pattern: codePattern),
              let codeMatch = codeRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)),
              let codeRange = Range(codeMatch.range(at: 1), in: inner) else {
            return inner
        }
        let code = String(inner[codeRange])
        let messageStart = inner.index(inner.startIndex, offsetBy: codeMatch.range.length)
        let message = String(inner[messageStart...]).trimmingCharacters(in: .whitespaces)
        if message.isEmpty {
            return "HTTP \(code)"
        }
        return "[\(code)] \(message)"
    }
}

// MARK: - Mapping Helpers

private extension LLMMessage {
    func toAnthropicMessage() -> MessageParameter.Message {
        let role: MessageParameter.Message.Role = self.role == .user ? .user : .assistant
        guard !images.isEmpty else {
            return MessageParameter.Message(role: role, content: .text(content))
        }
        // Build multi-part content with images + text
        typealias ContentObject = MessageParameter.Message.Content.ContentObject
        typealias ImageSource = MessageParameter.Message.Content.ImageSource
        var parts: [ContentObject] = []
        for img in images {
            let mediaType: ImageSource.MediaType
            switch img.mimeType {
            case "image/jpeg", "image/jpg": mediaType = .jpeg
            case "image/gif": mediaType = .gif
            case "image/webp": mediaType = .webp
            default: mediaType = .png
            }
            let source = ImageSource(
                type: .base64,
                mediaType: mediaType,
                data: img.data.base64EncodedString()
            )
            parts.append(.image(source))
        }
        if !content.isEmpty {
            parts.append(.text(content))
        }
        return MessageParameter.Message(role: role, content: .list(parts))
    }
}

extension MessageResponse.Usage {
    /// [T-usage-metrics] Absent stays absent: a `message_delta` that carries only
    /// `output_tokens` must not clear the input and cache `message_start`
    /// reported (TokenUsage.add merges field by field, spec §3). Anthropic's
    /// `input_tokens` already excludes the cache.
    func toLLMUsage() -> LLMUsage {
        LLMUsage(UsageChunk(
            input: inputTokens, cacheRead: cacheReadInputTokens,
            cacheWrite: cacheCreationInputTokens, output: outputTokens,
            reasoning: nil,
            cacheReported: cacheReadInputTokens != nil || cacheCreationInputTokens != nil))
    }
}
