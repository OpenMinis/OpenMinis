import Foundation

enum LLMError: LocalizedError {
    case invalidAPIKey(detail: String = "")
    case networkError(underlying: Error)
    case providerError(message: String)
    /// Transient server-side errors (HTTP 500/502/503/504/529) that should be
    /// retried on the same model rather than triggering a group fallback.
    ///
    /// [T-fallback-503-budget] `statusCode` is the HTTP status the mapping site
    /// actually saw, and is nil for transient conditions with no HTTP response
    /// of their own (stall/TTFB timeouts, empty responses, compaction breaches).
    /// It exists so the fallback planner can tell "the upstream answered 503,
    /// this model has no capacity" from "our link/stream misbehaved" WITHOUT
    /// substring-matching a body that may legitimately contain "503".
    case transientError(message: String, statusCode: Int? = nil)
    case decodingError(underlying: Error)
    /// [FIX-261029-08] HTTP 429. Carries what the server said (Retry-After,
    /// a redacted summary of its body) and, when the 429 answered a re-send,
    /// what made that re-send necessary - so the user is not left with a bare
    /// "Rate limited" after a timeout was the real problem (GH #503).
    case rateLimited(RateLimitInfo = RateLimitInfo())
    case cancelled
    case unknown(underlying: Error?)

    var errorDescription: String? {
        switch self {
        case .invalidAPIKey(let detail):
            return detail.isEmpty ? "Invalid API key" : "Invalid API key: \(detail)"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .providerError(let message):
            return "Provider error: \(message)"
        case .transientError(let message, _):
            return "Service temporarily unavailable: \(message)"
        case .decodingError(let error):
            return "Decoding error: \(error.localizedDescription)"
        case .rateLimited(let info):
            return info.message
        case .cancelled:
            return "Request was cancelled"
        case .unknown(let error):
            return "Unknown error: \(error?.localizedDescription ?? "no details")"
        }
    }

    var isNetworkError: Bool {
        if case .networkError = self { return true }
        return false
    }

    /// Errors that should be retried with countdown on the same provider.
    /// Includes both network errors and transient server-side errors (5xx).
    var isRetryable: Bool {
        switch self {
        case .networkError, .transientError:
            return true
        case .invalidAPIKey, .providerError, .decodingError, .rateLimited, .cancelled, .unknown:
            return false
        }
    }

    /// Errors that indicate the provider itself cannot serve this request
    /// (rate limit, invalid key, permanent provider-side rejection). These trigger
    /// an immediate fallback to the next model in a group, without retry countdown.
    ///
    /// Note: transientError and networkError are also fallbackable — after
    /// auto-retry is exhausted on the current model, group fallback kicks in.
    var fallbackReason: String {
        switch self {
        case .rateLimited: return "Rate limited"
        case .invalidAPIKey: return "Invalid API key"
        case .providerError(let msg): return "Provider error: \(String(msg.prefix(60)))"
        default: return "Error"
        }
    }

    var isFallbackable: Bool {
        switch self {
        case .rateLimited, .invalidAPIKey, .providerError:
            return true
        case .transientError, .networkError, .decodingError, .cancelled, .unknown:
            return false
        }
    }

    /// [T-fallback-503-budget] The HTTP status this error was mapped from, when
    /// the mapping site had one. nil for every non-HTTP condition.
    var httpStatusCode: Int? {
        if case .transientError(_, let code) = self { return code }
        return nil
    }

    /// A transient error the SERVER produced with a 5xx status — i.e. this
    /// model/deployment has no capacity right now, which another group member
    /// may well have. Distinct from a local/link transient (nil status), where
    /// switching models fixes nothing.
    var isServerCapacityTransient: Bool {
        guard let code = httpStatusCode else { return false }
        return (500...599).contains(code)
    }

    /// [FIX-261029-08] This error as the cause of a later one: a transient's
    /// own message without the "Service temporarily unavailable" prefix, a
    /// 429's cause if it already has one.
    var causeText: String {
        switch self {
        case .transientError(let message, _): return message
        case .rateLimited(let info): return info.cause ?? info.message
        default: return errorDescription ?? String(describing: self)
        }
    }

    /// [FIX-261029-08] A 429 that answered a re-send, with what made the
    /// re-send necessary. Any other error, or a 429 that already names a
    /// cause, is returned unchanged.
    func withRateLimitCause(_ prior: Error?) -> LLMError {
        guard case .rateLimited(var info) = self, info.cause == nil, let prior else { return self }
        if let llm = prior as? LLMError {
            if case .rateLimited(let priorInfo) = llm {
                guard let c = priorInfo.cause else { return self }
                info.cause = c
            } else {
                info.cause = llm.causeText
            }
        } else {
            info.cause = prior.localizedDescription
        }
        return .rateLimited(info)
    }

    var rateLimitInfo: RateLimitInfo? {
        if case .rateLimited(let info) = self { return info }
        return nil
    }
}

// BEGIN RateLimitInfo
/// [FIX-261029-08] What an HTTP 429 said, and what to do about it.
///
/// A 429 is the same status whether it comes from a cloud quota or from a
/// local inference server that refuses a second generation while it is
/// still releasing the one before (GH #503: a request cancelled after a
/// 120 s timeout was re-sent 70 ms later, got 429, was re-sent again as
/// its own "fallback" 1.6 s later, got 429 again, and the run ended with
/// "Rate limited - please try again later" - the timeout that started it
/// was gone from the message). So:
///   - the wait comes from the server's Retry-After when it sends one;
///   - without a model group the same model is tried once more after that
///     wait (`sameModelRetryDelay`); with a group the next member takes over
///     at once, as before;
///   - the message keeps the cause and a short, redacted summary of the body.
struct RateLimitInfo: Sendable, Equatable {
    /// Seconds from the Retry-After header (delta-seconds or an HTTP date).
    var retryAfterSeconds: Int? = nil
    /// The server's own words, summarized by `summarize(body:)`.
    var detail: String? = nil
    /// What made the request that got the 429 necessary (a timeout, say).
    var cause: String? = nil
    /// [FEAT-261104-08] A likely fix the server's words do not say (a GLM
    /// Coding Plan key on the pay-as-you-go endpoint). Shown after the status.
    var hint: String? = nil

    /// The longest Retry-After the same model is retried after.
    static let maxSameModelWait = 30
    /// The wait when the server sends no Retry-After.
    static let defaultSameModelWait = 5

    /// Seconds to wait before the one retry on the same model, or nil when
    /// the server asked for longer than `maxSameModelWait`: a retry before
    /// the server's own time would only be refused again.
    var sameModelRetryDelay: Int? {
        guard let ra = retryAfterSeconds else { return Self.defaultSameModelWait }
        return ra <= Self.maxSameModelWait ? max(1, ra) : nil
    }

    var message: String {
        var status = "HTTP 429"
        if let ra = retryAfterSeconds { status += ", retry after \(ra) s" }
        if let detail { status += ": \(detail)" }
        if let cause {
            // A cause that ends a sentence would read "answering.; the retry".
            let trimmed = cause.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".。")))
            return "\(trimmed); the retry was rate limited (\(status))" + (hint.map { " \($0)" } ?? "")
        }
        return "Rate limited — please try again later (\(status))" + (hint.map { " \($0)" } ?? "")
    }

    /// The info for a 429 `response` with `body`.
    static func from(response: URLResponse?, body: String) -> RateLimitInfo {
        let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
        return RateLimitInfo(retryAfterSeconds: parseRetryAfter(retryAfter), detail: summarize(body: body),
                             hint: zhipuCodingPlanHint(url: response?.url, body: body))
    }

    /// [FEAT-261104-08] Zhipu (open.bigmodel.cn / api.z.ai) answers a GLM
    /// Coding Plan key used on the pay-as-you-go endpoint with HTTP 429 and
    /// error code 1113, "insufficient balance" - which reads like an empty
    /// wallet, not a wrong endpoint. Say what to try. Only on the
    /// pay-as-you-go path: on the Coding Plan path the same code means the
    /// plan itself has run out. No retry is made either way.
    static func zhipuCodingPlanHint(url: URL?, body: String) -> String? {
        guard let url, let host = url.host?.lowercased(),
              host == "open.bigmodel.cn" || host == "api.z.ai",
              !url.path.lowercased().contains("/coding/") else { return nil }
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = json["error"] as? [String: Any] else { return nil }
        let code = (err["code"] as? String) ?? (err["code"] as? Int).map(String.init)
        guard code == "1113" else { return nil }
        return AppLocalized("This may be a GLM Coding Plan key, which works only on the Coding Plan endpoint: edit the provider's base URL to …/api/coding/paas/v4, or add it again from the Zhipu template with the Coding Plan option.", comment: "Zhipu 429 code 1113 hint")
    }

    /// Retry-After as seconds from `now`: "120", or an HTTP date
    /// ("Wed, 21 Oct 2026 07:28:00 GMT"). nil when absent or unreadable;
    /// a date in the past is 0.
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> Int? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let secs = Int(raw) { return max(0, secs) }
        if let secs = Double(raw), secs.isFinite { return max(0, Int(secs.rounded(.up))) }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "GMT")
        for pattern in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            fmt.dateFormat = pattern
            if let date = fmt.date(from: raw) {
                return max(0, Int(date.timeIntervalSince(now).rounded(.up)))
            }
        }
        return nil
    }

    /// A one-line summary of a 429 body for the error message: the JSON
    /// `error.message` (or `error` / `message` string) when there is one,
    /// else the text; credentials-looking runs redacted, whitespace
    /// collapsed, at most `limit` characters. nil for an empty body.
    static func summarize(body: String, limit: Int = 200) -> String? {
        var text = body
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let m = err["message"] as? String {
                text = m
            } else if let m = json["error"] as? String {
                text = m
            } else if let m = json["message"] as? String {
                text = m
            }
        }
        text = redact(text)
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        if text.count > limit { text = String(text.prefix(limit)) + "…" }
        return text
    }

    /// Bearer tokens, API keys (sk-…, key-…, AIza…) and long opaque
    /// key=value secrets become "[redacted]".
    static func redact(_ text: String) -> String {
        let patterns = [
            #"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#,
            #"\b(sk|pk|rk|key|sess)-[A-Za-z0-9_-]{8,}"#,
            #"\bAIza[0-9A-Za-z_-]{20,}"#,
            #"(?i)(api[_-]?key|access[_-]?token|secret|password)(["']?\s*[:=]\s*["']?)[^\s"',&}]+"#,
        ]
        var out = text
        for (i, p) in patterns.enumerated() {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            let range = NSRange(out.startIndex..., in: out)
            let template = i == 3 ? "$1$2[redacted]" : "[redacted]"
            out = re.stringByReplacingMatches(in: out, range: range, withTemplate: template)
        }
        return out
    }
}
// END RateLimitInfo
