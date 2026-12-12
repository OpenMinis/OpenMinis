import XCTest
@testable import Minis

/// [FIX-261024-04] TG Open Minis 95907: replaying tool history over Chat
/// Completions sent an assistant `tool_calls` message with no `content` key,
/// which some OpenAI-compatible servers reject. Every message must carry the
/// key, "" (not null) for a tool-only assistant turn.
final class ChatCompletionsContentKeyTests: XCTestCase {

    private let gpt = LLMModel(id: "gpt-4o", displayName: "gpt", provider: "OpenAI")

    private func flatten(_ messages: [AgentMessage]) -> [[String: Any]] {
        OpenAIAgentProvider(provider: OpenAIProvider(apiKey: "no-network", model: gpt))
            .flattenChatCompletionsMessages(messages)
    }

    private func toolOnly(_ id: String) -> AgentMessage {
        AgentMessage(role: .assistant, parts: [.toolUse(id: id, name: "shell_execute", input: ["command": "ls"])])
    }

    private func textAndTool(_ id: String) -> AgentMessage {
        AgentMessage(role: .assistant, parts: [
            .text("let me look"),
            .toolUse(id: id, name: "shell_execute", input: ["command": "ls"]),
        ])
    }

    private func result(_ id: String) -> AgentMessage {
        AgentMessage(role: .user, parts: [.toolResult(id: id, name: "shell_execute", content: "a\nb", isError: false)])
    }

    func testToolOnlyAssistantCarriesEmptyContent() {
        let rows = flatten([AgentMessage(role: .user, parts: [.text("hi")]), toolOnly("c1"), result("c1")])
        XCTAssertEqual(rows[1]["role"] as? String, "assistant")
        XCTAssertNotNil(rows[1]["tool_calls"])
        XCTAssertEqual(rows[1]["content"] as? String, "", "content key present, empty string")
    }

    func testTextAndToolCallsAssistantKeepsText() {
        let rows = flatten([AgentMessage(role: .user, parts: [.text("hi")]), textAndTool("c1"), result("c1")])
        XCTAssertEqual(rows[1]["content"] as? String, "let me look")
        XCTAssertEqual((rows[1]["tool_calls"] as? [[String: Any]])?.count, 1)
    }

    func testToolResultMessageCarriesContent() {
        let rows = flatten([AgentMessage(role: .user, parts: [.text("hi")]), toolOnly("c1"), result("c1")])
        XCTAssertEqual(rows[2]["role"] as? String, "tool")
        XCTAssertEqual(rows[2]["tool_call_id"] as? String, "c1")
        XCTAssertEqual(rows[2]["content"] as? String, "a\nb")
    }

    func testMultiTurnReplayEveryMessageHasContent() throws {
        let rows = flatten([
            AgentMessage(role: .user, parts: [.text("hi")]),
            toolOnly("c1"), result("c1"),
            textAndTool("c2"), result("c2"),
            toolOnly("c3"), result("c3"),
            AgentMessage(role: .assistant, parts: [.text("done")]),
            AgentMessage(role: .user, parts: [.text("again")]),
        ])
        XCTAssertEqual(rows.compactMap { $0["role"] as? String },
                       ["user", "assistant", "tool", "assistant", "tool", "assistant", "tool", "assistant", "user"])
        for (i, row) in rows.enumerated() {
            XCTAssertNotNil(row["content"], "message \(i) has no content key")
            XCTAssertFalse(row["content"] is NSNull, "message \(i) content is null")
        }
        // The serialized body a server sees has the key too.
        let data = try JSONSerialization.data(withJSONObject: rows[5], options: [.sortedKeys])
        let wire = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(wire.contains("\"content\":\"\""), wire)
    }
}
