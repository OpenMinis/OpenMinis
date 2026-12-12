import Foundation
import CryptoKit

private let logger = AppLogger(category: "ToolLoopDetector")

// MARK: - Public types

struct ToolCallRecord {
    let toolName: String
    let argsHash: String
    var resultHash: String?
    let unknownToolName: String?
    let toolCallId: String?
    let timestamp: TimeInterval
    /// [FIX-261030-18] Class of an argument-validation error, or nil.
    var validationSignature: String? = nil
}

enum LoopLevel: Equatable {
    case none
    case warning
    case critical
}

struct LoopCheckResult: Equatable {
    let level: LoopLevel
    let message: String?
    let warningKey: String?

    static let pass = LoopCheckResult(level: .none, message: nil, warningKey: nil)
}

struct ToolLoopConfig {
    var historySize: Int
    var warningThreshold: Int
    var unknownToolThreshold: Int
    var criticalThreshold: Int
    var globalCircuitBreakerThreshold: Int
    /// [T-tool-title-reminder] Remind about a missing `tool_title` on the 1st,
    /// (N+1)th, (2N+1)th… missing-title call: prompt the first time, then at
    /// most once per N more, to keep the token cost negligible.
    var toolTitleReminderEvery: Int
    /// [FIX-261030-18] repeated_validation_error: the same argument-validation
    /// error from one tool this many times in a row (arguments may differ)
    /// appends a stop warning, again on every further multiple.
    var repeatedValidationErrorThreshold: Int

    init(
        historySize: Int = 30,
        warningThreshold: Int = 10,
        unknownToolThreshold: Int = 10,
        criticalThreshold: Int = 20,
        globalCircuitBreakerThreshold: Int = 30,
        toolTitleReminderEvery: Int = 10,
        repeatedValidationErrorThreshold: Int = 3
    ) {
        // Auto-correct ordering so warning < critical < globalCircuitBreaker.
        let w = max(1, warningThreshold)
        let c = max(w + 1, criticalThreshold)
        let g = max(c + 1, globalCircuitBreakerThreshold)
        // Ensure history window is large enough to hold the highest threshold.
        let h = max(historySize, g)
        self.warningThreshold = w
        self.criticalThreshold = c
        self.globalCircuitBreakerThreshold = g
        self.unknownToolThreshold = max(1, unknownToolThreshold)
        self.historySize = h
        self.toolTitleReminderEvery = max(1, toolTitleReminderEvery)
        self.repeatedValidationErrorThreshold = max(1, repeatedValidationErrorThreshold)
    }
}

// MARK: - Detector

final class ToolLoopDetector {
    private let config: ToolLoopConfig
    private var history: [ToolCallRecord] = []
    /// Map<warningKey, lastBucket> — used to throttle repeated warnings to once per N triggers.
    private var warningBuckets: [String: Int] = [:]
    /// [T-tool-title-reminder] Cumulative count of titled tool calls that came
    /// back without a `tool_title`. Cumulative, not windowed like `history`,
    /// and cleared by `reset()` with everything else.
    private var missingTitleCount = 0
    /// [T-loop-reminder-scheduled-exempt] 1 after a scheduled-task fire, until
    /// the next recorded call consumes it. Never above 1, never below 0.
    private var scheduledFireExemption = 0
    private let lock = NSLock()

    init(config: ToolLoopConfig = ToolLoopConfig()) {
        self.config = config
    }

    /// Called BEFORE tool execution. Returns critical when execution must be blocked.
    /// Caller must short-circuit on `.critical` and inject the message as the tool result.
    func check(toolName: String, params: [String: Any]) -> LoopCheckResult {
        lock.lock()
        defer { lock.unlock() }

        let argsHash = argsHashFor(toolName, params)

        // Strategy 1: unknown_tool_repeat — highest priority.
        let unknownStreak = countUnknownStreakFromTail(toolName: toolName)
        if unknownStreak >= config.unknownToolThreshold {
            let msg = "[LOOP BLOCKED] CRITICAL: attempted unavailable tool '\(toolName)' \(unknownStreak) times. Stop retrying that missing tool and answer without it."
            logger.error("loop-detector: unknown_tool_repeat critical tool=\(toolName) streak=\(unknownStreak)")
            return LoopCheckResult(level: .critical, message: msg, warningKey: nil)
        }

        // Strategy 2: global_circuit_breaker — backstop, runs before poll-specific check.
        let noProgressStreak = getNoProgressStreak(toolName: toolName, argsHash: argsHash)
        if noProgressStreak >= config.globalCircuitBreakerThreshold {
            let msg = "[LOOP BLOCKED] CRITICAL: \(toolName) has repeated identical no-progress outcomes \(noProgressStreak) times. Session execution blocked by global circuit breaker."
            logger.error("loop-detector: global_circuit_breaker critical tool=\(toolName) streak=\(noProgressStreak)")
            return LoopCheckResult(level: .critical, message: msg, warningKey: nil)
        }

        // Strategy 3: known_poll_no_progress — dual threshold for known polling tools.
        if isPollTool(toolName, params) {
            if noProgressStreak >= config.criticalThreshold {
                let msg = "[LOOP BLOCKED] CRITICAL: Called \(toolName) \(noProgressStreak) times with identical no-progress results. Session execution blocked."
                logger.error("loop-detector: poll_no_progress critical tool=\(toolName) streak=\(noProgressStreak)")
                return LoopCheckResult(level: .critical, message: msg, warningKey: nil)
            }
            if noProgressStreak >= config.warningThreshold {
                let key = "poll:\(toolName):\(argsHash)"
                if shouldEmitWarning(warningKey: key, currentCount: noProgressStreak) {
                    let msg = "[LOOP WARNING] You have called \(toolName) \(noProgressStreak) times with no progress. Stop polling and either (1) increase wait time, or (2) report the task as failed."
                    logger.warning("loop-detector: poll_no_progress warning tool=\(toolName) streak=\(noProgressStreak)")
                    return LoopCheckResult(level: .warning, message: msg, warningKey: key)
                }
            }
        }

        // Strategy 4: generic_repeat — non-poll tools, total occurrences (not necessarily contiguous).
        if !isPollTool(toolName, params) {
            let totalCount = history.reduce(0) { acc, r in
                (r.toolName == toolName && r.argsHash == argsHash) ? acc + 1 : acc
            }
            if totalCount >= config.warningThreshold {
                let key = "repeat:\(toolName):\(argsHash)"
                if shouldEmitWarning(warningKey: key, currentCount: totalCount) {
                    let msg = "[LOOP WARNING] You have called \(toolName) \(totalCount) times with identical arguments. If this is not making progress, stop retrying and report the task as failed."
                    logger.warning("loop-detector: generic_repeat warning tool=\(toolName) count=\(totalCount)")
                    return LoopCheckResult(level: .warning, message: msg, warningKey: key)
                }
            }
        }

        return .pass
    }

    /// Called AFTER tool execution. Records the call and back-fills resultHash.
    /// Returns a warning result when post-hoc state crossed a warning threshold —
    /// caller should append `result.message` to the tool output for the model to see.
    @discardableResult
    func record(
        toolName: String,
        params: [String: Any],
        result: String?,
        errorMessage: String? = nil,
        toolCallId: String? = nil
    ) -> LoopCheckResult {
        lock.lock()
        defer { lock.unlock() }

        // [T-loop-reminder-scheduled-exempt] A scheduled fire's call is its
        // expected repeat (the poll it exists to run): not counted, so fire
        // after fire of the same command never adds up to a loop warning.
        if scheduledFireExemption > 0 {
            scheduledFireExemption -= 1
            logger.info("loop-detector: \(toolName) exempted (scheduled fire) — not counted")
            return .pass
        }

        let argsHash = argsHashFor(toolName, params)
        let resultHash = resultHashFor(result: result, errorMessage: errorMessage)
        let unknown = extractUnknownToolName(errorMessage: errorMessage)
        let validationSignature = validationSignatureFor(toolName: toolName, result: result, errorMessage: errorMessage)

        let record = ToolCallRecord(
            toolName: toolName,
            argsHash: argsHash,
            resultHash: resultHash,
            unknownToolName: unknown,
            toolCallId: toolCallId,
            timestamp: Date().timeIntervalSince1970,
            validationSignature: validationSignature
        )
        appendHistory(record)

        // [FIX-261030-18] repeated_validation_error. GH #493: user_ask rejected
        // a confirm's filler `options` and the model rephrased the payload
        // again and again; every retry differed a little, so generic_repeat
        // (identical arguments) never fired.
        if let signature = validationSignature {
            let streak = countValidationStreakFromTail(toolName: toolName, signature: signature)
            if streak % config.repeatedValidationErrorThreshold == 0 {
                logger.info("loop-detector: repeated_validation_error tool=\(toolName) streak=\(streak)")
                return LoopCheckResult(
                    level: .warning,
                    message: "[LOOP WARNING] \(toolName) rejected the same field \(streak) times in a row; stop rephrasing the payload and report the problem instead.",
                    warningKey: "validation:\(toolName):\(sha256(signature).prefix(16))"
                )
            }
        }

        // Re-evaluate post-hoc: if generic_repeat / poll_no_progress threshold is now hit,
        // surface a warning so the caller can append it to this tool's result.
        if isPollTool(toolName, params) {
            let streak = getNoProgressStreak(toolName: toolName, argsHash: argsHash)
            if streak >= config.warningThreshold && streak < config.criticalThreshold {
                let key = "poll:\(toolName):\(argsHash)"
                if shouldEmitWarning(warningKey: key, currentCount: streak) {
                    let msg = "[LOOP WARNING] You have called \(toolName) \(streak) times with no progress. Stop polling and either (1) increase wait time, or (2) report the task as failed."
                    return LoopCheckResult(level: .warning, message: msg, warningKey: key)
                }
            }
        } else {
            let totalCount = history.reduce(0) { acc, r in
                (r.toolName == toolName && r.argsHash == argsHash) ? acc + 1 : acc
            }
            if totalCount >= config.warningThreshold {
                let key = "repeat:\(toolName):\(argsHash)"
                if shouldEmitWarning(warningKey: key, currentCount: totalCount) {
                    let msg = "[LOOP WARNING] You have called \(toolName) \(totalCount) times with identical arguments. If this is not making progress, stop retrying and report the task as failed."
                    return LoopCheckResult(level: .warning, message: msg, warningKey: key)
                }
            }
        }

        return .pass
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        history.removeAll()
        warningBuckets.removeAll()
        missingTitleCount = 0
        scheduledFireExemption = 0
    }

    /// [T-loop-reminder-scheduled-exempt] Called when a scheduled task (a
    /// `minis-scheduled` timer / loop) fires into this session. Polling on a
    /// schedule repeats the same call by design — e.g. reading the iTerm2
    /// screen every 2 minutes — and each fire used to add one identical call,
    /// so ten fires raised "[LOOP WARNING] … identical arguments" (and enough
    /// unchanged screens a no-progress block): a false positive that also
    /// polluted the model's context.
    ///
    /// Decrements the repeat count by one per fire, floored at zero: the next
    /// recorded call is not counted. The exemption does not stack, so fires
    /// that make no tool call cannot bank credit for later user turns, and a
    /// fire that runs away within itself is still caught from its second call.
    func exemptNextCallForScheduledFire() {
        lock.lock()
        defer { lock.unlock() }
        scheduledFireExemption = 1
    }

    /// [T-tool-title-reminder] Called after a tool ran, next to `record(...)`.
    /// Counts calls of a tool that declares `tool_title` but arrived without a
    /// usable one, and returns the soft reminder when one is due: on the 1st,
    /// 11th, 21st… missing-title call (`config.toolTitleReminderEvery`). The
    /// caller appends it to the model-facing tool result exactly like a loop
    /// warning. Same lock, same `warningBuckets` throttle, same `reset()`
    /// lifecycle as the loop warnings — no separate per-session state.
    ///
    /// [FIX-261031-16] A call that put its title under `title` gets the
    /// wrong-key note every time instead, and is not counted as missing: the
    /// model did write a title, and a note on every 10th call did not stop
    /// DeepSeek drifting to `title` for the rest of a session.
    func recordToolTitle(params: [String: Any], titleDeclared: Bool) -> String? {
        guard titleDeclared, ToolTitleReminder.isMissingTitle(params) else { return nil }
        if ToolTitleReminder.usesWrongKey(params) {
            logger.info("loop-detector: tool_title under the wrong key (title) — reminder due")
            return ToolTitleReminder.wrongKeyText
        }
        lock.lock()
        defer { lock.unlock() }
        missingTitleCount += 1
        guard shouldEmitEvery(warningKey: "title:missing", count: missingTitleCount,
                              period: config.toolTitleReminderEvery) else { return nil }
        logger.info("loop-detector: tool_title missing count=\(missingTitleCount) — soft reminder due")
        return ToolTitleReminder.text
    }

    /// Test-only inspection. Not part of production callers.
    func _historySnapshot() -> [ToolCallRecord] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }

    // MARK: - Private helpers

    private func appendHistory(_ r: ToolCallRecord) {
        history.append(r)
        if history.count > config.historySize {
            history.removeFirst(history.count - config.historySize)
        }
    }

    /// Throttle: emit a warning once per `warningThreshold` increments of currentCount.
    /// Returns true if this call should emit; updates the bucket pointer.
    private func shouldEmitWarning(warningKey: String, currentCount: Int) -> Bool {
        let bucket = currentCount / config.warningThreshold
        if let last = warningBuckets[warningKey], last >= bucket { return false }
        warningBuckets[warningKey] = bucket
        return true
    }

    /// [T-tool-title-reminder] Like `shouldEmitWarning`, but first-hit based:
    /// buckets are `(count - 1) / period`, so it fires on counts 1, period+1,
    /// 2·period+1… (the loop warnings fire on the threshold itself, 10, 20…).
    private func shouldEmitEvery(warningKey: String, count: Int, period: Int) -> Bool {
        let bucket = (count - 1) / max(1, period)
        if let last = warningBuckets[warningKey], last >= bucket { return false }
        warningBuckets[warningKey] = bucket
        return true
    }

    /// Stable JSON serialization with sorted keys (recursively).
    private func stableJson(_ value: Any) -> String {
        let normalized = normalizeForStableJson(value)
        guard let data = try? JSONSerialization.data(
            withJSONObject: normalized,
            options: [.sortedKeys, .fragmentsAllowed]
        ),
        let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Recursively normalize so we never feed un-serializable types to JSONSerialization.
    private func normalizeForStableJson(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = normalizeForStableJson(v) }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { normalizeForStableJson($0) }
        }
        if value is NSNull { return NSNull() }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n }
        if let b = value as? Bool { return b }
        // Fallback: stringify unknown types so we still get a stable representation.
        return String(describing: value)
    }

    private func sha256(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// UI/telemetry-only fields that the model freely varies (e.g. counter-suffixed
    /// titles like "Read /etc/hostname #1") and which must NOT contribute to the
    /// args hash — otherwise identical logical calls look unique to the detector.
    private static let argsHashIgnoredKeys: Set<String> = [
        "tool_title",
    ]

    private func argsHashFor(_ toolName: String, _ params: [String: Any]) -> String {
        var filtered = params
        for k in Self.argsHashIgnoredKeys { filtered.removeValue(forKey: k) }
        return sha256("\(toolName):\(stableJson(filtered))")
    }

    /// Hash only the "did the world change" facets of a tool's outcome.
    /// We strip volatile fields (timestamps, request IDs, elapsed, durations)
    /// before hashing so that genuinely identical outcomes collapse to one hash.
    private func resultHashFor(result: String?, errorMessage: String?) -> String {
        if let err = errorMessage, !err.isEmpty {
            return sha256("ERR:\(stripVolatile(err))")
        }
        let payload = result ?? ""
        return sha256("OK:\(stripVolatile(payload))")
    }

    private func stripVolatile(_ s: String) -> String {
        var out = s
        // Drop ISO 8601 timestamps: 2025-01-02T03:04:05(.123)?(Z|±HH:MM)?
        out = out.replacingOccurrences(
            of: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})?"#,
            with: "<TS>",
            options: .regularExpression
        )
        // Drop "elapsed: 1.234s" / "duration=1.2s" / "took 12ms" patterns.
        out = out.replacingOccurrences(
            of: #"(?i)\b(elapsed|duration|took)\b[^\d]{0,4}\d+(\.\d+)?\s?(ms|s)\b"#,
            with: "<DUR>",
            options: .regularExpression
        )
        // Drop request id / call id style noise.
        out = out.replacingOccurrences(
            of: #"(?i)\b(request[_-]?id|call[_-]?id|trace[_-]?id)["']?\s*[:=]\s*["']?[A-Za-z0-9_-]+["']?"#,
            with: "<ID>",
            options: .regularExpression
        )
        // Collapse whitespace runs so cosmetic re-flows don't change the hash.
        out = out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func extractUnknownToolName(errorMessage: String?) -> String? {
        guard let msg = errorMessage, !msg.isEmpty else { return nil }
        let patterns = [
            #"unknown tool[:\s]+["']?([a-zA-Z0-9_.-]+)["']?"#,
            #"tool\s+["']?([a-zA-Z0-9_.-]+)["']?\s+(?:not found|is not available)"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(msg.startIndex..., in: msg)
                if let m = regex.firstMatch(in: msg, options: [], range: range),
                   m.numberOfRanges >= 2,
                   let r = Range(m.range(at: 1), in: msg) {
                    return String(msg[r])
                }
            }
        }
        return nil
    }

    /// [FIX-261030-18] Consecutive tail records of `toolName` carrying
    /// `signature`. Other tools' records are skipped (concurrent calls
    /// interleave); a record of this tool with no or another signature (a
    /// success, a different error) ends the streak.
    private func countValidationStreakFromTail(toolName: String, signature: String) -> Int {
        var streak = 0
        for rec in history.reversed() {
            guard rec.toolName == toolName else { continue }
            guard rec.validationSignature == signature else { break }
            streak += 1
        }
        return streak
    }

    /// [FIX-261030-18] The class of an argument-validation error, or nil for
    /// any other outcome. Only errors that are validation by construction:
    /// an offload's `"code":"invalid_args"` envelope (any tool, e.g. a
    /// shell_execute running apple-healthkit), classed by its message; and a
    /// user_ask failure, which is always its parser rejecting the call.
    /// Array indices and numbers are folded so `questions[0]` and
    /// `questions[1]` hitting the same rule are one class; names (fields,
    /// options) are kept, so a different field is a different class. Ordinary
    /// failures (a non-zero exit, a missing file) never match.
    private func validationSignatureFor(toolName: String, result: String?, errorMessage: String?) -> String? {
        guard let text = errorMessage ?? result else { return nil }
        let message: String
        if text.range(of: #""code"\s*:\s*"invalid_args""#, options: .regularExpression) != nil {
            var envelopeMessage = ""
            if let regex = try? NSRegularExpression(pattern: #""message"\s*:\s*"((?:[^"\\]|\\.)*)""#),
               let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text) {
                envelopeMessage = String(text[r])
            }
            message = "invalid_args:" + envelopeMessage
        } else if toolName == "user_ask", let err = errorMessage, err.hasPrefix("Error: ") {
            message = "user_ask:" + err.dropFirst("Error: ".count)
        } else {
            return nil
        }
        return message
            .replacingOccurrences(of: #"\[\d+\]"#, with: "[]", options: .regularExpression)
            .replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
    }

    private func isPollTool(_ toolName: String, _ params: [String: Any]) -> Bool {
        if toolName == "command_status" { return true }
        if toolName == "process" {
            if let action = params["action"] as? String,
               action == "poll" || action == "log" {
                return true
            }
        }
        return false
    }

    /// Walk the history backwards. For records that match (toolName, argsHash),
    /// require `resultHash` to be identical and non-nil — once it changes, stop.
    /// Records of unrelated tools are skipped (they neither contribute nor reset).
    private func getNoProgressStreak(toolName: String, argsHash: String) -> Int {
        var streak = 0
        var pinnedHash: String?
        for rec in history.reversed() {
            guard rec.toolName == toolName, rec.argsHash == argsHash else { continue }
            guard let rh = rec.resultHash else {
                // Missing resultHash means we cannot prove no-progress; stop here.
                break
            }
            if let pinned = pinnedHash {
                if rh != pinned { break }
            } else {
                pinnedHash = rh
            }
            streak += 1
        }
        // Predict the upcoming call: callers invoke `check(...)` before recording.
        // Returning `streak` is the count of *prior* identical no-progress outcomes.
        return streak
    }

    /// Walk history backwards; count contiguous unknown-tool errors for `toolName`.
    /// We rely on the historical record's `unknownToolName` matching `toolName`.
    /// Returns the streak +1 to model "this is the (n+1)-th attempt about to fire".
    private func countUnknownStreakFromTail(toolName: String) -> Int {
        var streak = 0
        for rec in history.reversed() {
            guard let unknown = rec.unknownToolName, unknown == toolName,
                  rec.toolName == toolName else { break }
            streak += 1
        }
        // The check() call models "if we let this fire, that would be the (streak+1)-th".
        return streak + 1
    }
}
