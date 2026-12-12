import Foundation

/// [T-ios-dsml-leak] Detects a DeepSeek tool call that leaked into the
/// reasoning channel. Port of Android `provider/DsmlLeak.kt` (4093454d6);
/// keep the two in step — `DsmlLeakTests` compares the marker lists.
///
/// DeepSeek serializes tool calls in its own markup (DSML in V4:
/// `<｜DSML｜invoke>` / `<｜DSML｜parameter>`; `<｜tool▁calls▁begin｜>` in V3/R1).
/// The server parses that markup into `tool_calls` only after the model closes
/// its thinking. When the model writes the call while still thinking,
/// everything stays in `reasoning_content`: the opening tags are swallowed,
/// the closing tags and the argument body show up as "reasoning", `tool_calls`
/// is empty and the turn ends with `finish_reason=stop`. To the loop that
/// looks like an empty turn.
///
/// Measured on the official API (Android sid 41295a4c turn 45 replayed from a
/// Mac): 5/25 identical requests leaked, each ending in
/// `</｜｜DSML｜｜ parameter>` with completion − reasoning = 82..83 tokens (the
/// swallowed tags). It is random per request and most likely while the model
/// writes a long tool argument (a document written in chunks), so a resend
/// usually works.
///
/// No app dependencies on purpose: the Standalone test compiles this file on
/// its own.
enum DsmlLeak {

    /// Substrings only DeepSeek's tool-call serialization produces. Kept as one
    /// list so a new variant is a one-line change.
    static let markers: [String] = [
        "｜DSML｜", // V4, fullwidth bars; also matches the doubled ｜｜DSML｜｜ form
        "|DSML|", // ASCII-degraded form some relays emit
        "<｜tool▁calls▁begin｜>", // V3 / R1 special tokens (U+2581 separators)
        "<｜tool▁call▁begin｜>",
        "<｜tool▁sep｜>",
        "<｜tool▁call▁end｜>",
        "<｜tool▁calls▁end｜>",
        "tool_calls_begin", // the same tokens written with ASCII underscores
        "tool_call_begin",
    ]

    /// Resends of the same request before the loop gives up and asks the user.
    static let maxRetries = 2

    /// Shown when both resends leaked too; Resume is offered with it. Android
    /// `chat_error_dsml_tool_call_leak`, same wording in every locale.
    /// StaticString: it is the catalog key (`AppLocalized` StaticString overload).
    static let giveUpNotice: StaticString = "The model's tool call came back malformed (it ended up inside its reasoning), and 2 automatic retries failed too. Tap Resume to try again."

    /// The first marker found in `reasoning`, or nil.
    static func marker(_ reasoning: String?) -> String? {
        guard let reasoning, !reasoning.isEmpty else { return nil }
        return markers.first { reasoning.contains($0) }
    }

    /// True when a finished turn is a tool call lost in the reasoning channel:
    /// no text this turn, no tool call, a clean stop (`endedNormally`: the
    /// provider reported stop / end_turn — not length, tool_calls, a refusal
    /// or no finish reason at all), and DeepSeek tool-call markup in the
    /// reasoning.
    static func isLeak(turnHasText: Bool, hasToolCalls: Bool, endedNormally: Bool, reasoning: String?) -> Bool {
        if turnHasText || hasToolCalls { return false }
        guard endedNormally else { return false }
        return marker(reasoning) != nil
    }

    enum Step: Equatable {
        /// Resend the same request; `attempt` is 1-based.
        case retry(attempt: Int)
        /// Retries spent: show the notice and offer Resume.
        case giveUp
    }

    static func next(retriesSoFar: Int) -> Step {
        retriesSoFar < maxRetries ? .retry(attempt: retriesSoFar + 1) : .giveUp
    }
}
