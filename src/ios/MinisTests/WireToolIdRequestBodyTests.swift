import XCTest
@testable import Minis

/// [B02-wire-tool-id] A session that ran tools on an OpenAI Responses model
/// stores combined ids (`call_<24>|fc_<hex>`). After a switch to an Anthropic
/// or Chat Completions model those ids must leave the device without `|`,
/// within 40 chars, and still paired - while the stored history keeps the raw
/// id so switching back to Responses can split it again.
///
/// These tests encode the same Responses-origin history with the real
/// providers and assert on the request body, then check the shipping
/// `wireToolId` against the cross-platform vectors in
/// src/shared/tool-id/wire_tool_id_vectors.json.
final class WireToolIdRequestBodyTests: XCTestCase {

    private static let fc = "fc_" + String(repeating: "0123456789abcdef", count: 3)
    /// Three Responses calls; A and B share a call_id (different fc_id), C has
    /// a call_id longer than 40.
    private static let idA = "call_Ab3dE5fG7hI9jK1lM3nO5pQ7|" + fc
    private static let idB = "call_Ab3dE5fG7hI9jK1lM3nO5pQ7|fc_second"
    private static let idC = String(repeating: "c", count: 41) + "|" + fc

    private func history() -> [AgentMessage] {
        [
            AgentMessage(role: .user, parts: [.text("list the files, twice")]),
            AgentMessage(role: .assistant, parts: [
                .toolUse(id: Self.idA, name: "shell_execute", input: ["command": "ls"]),
                .toolUse(id: Self.idB, name: "shell_execute", input: ["command": "ls -a"]),
            ]),
            AgentMessage(role: .user, parts: [
                .toolResult(id: Self.idA, name: "shell_execute", content: "result-A", isError: false),
                .toolResult(id: Self.idB, name: "shell_execute", content: "result-B", isError: false),
            ]),
            AgentMessage(role: .assistant, parts: [
                .toolUse(id: Self.idC, name: "shell_execute", input: ["command": "pwd"]),
            ]),
            AgentMessage(role: .user, parts: [
                .toolResult(id: Self.idC, name: "shell_execute", content: "result-C", isError: false),
            ]),
        ]
    }

    private let claude = LLMModel(id: "claude-sonnet-4-5", displayName: "claude", provider: "Anthropic")
    private let gpt = LLMModel(id: "gpt-5.4", displayName: "gpt", provider: "OpenAI")

    /// (tool call id, tool name or nil) and (result id, result content), in body order.
    private struct Pairs { var calls: [String] = []; var results: [(id: String, content: String)] = [] }

    private func anthropicPairs() throws -> Pairs {
        let provider = AnthropicAgentProvider(provider: AnthropicProvider(apiKey: "no-network", model: claude))
        let data = try XCTUnwrap(provider.requestBody(messages: history(), systemPrompt: "test", tools: [],
                                                      maxTokens: 1024, route: .keyAuth))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var p = Pairs()
        for msg in (body["messages"] as? [[String: Any]]) ?? [] {
            for block in (msg["content"] as? [[String: Any]]) ?? [] {
                switch block["type"] as? String {
                case "tool_use": p.calls.append(block["id"] as? String ?? "<nil>")
                case "tool_result":
                    let content: String
                    if let s = block["content"] as? String { content = s }
                    else { content = ((block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()) ?? "" }
                    p.results.append((block["tool_use_id"] as? String ?? "<nil>", content))
                default: break
                }
            }
        }
        return p
    }

    private func chatPairs() -> Pairs {
        let rows = OpenAIAgentProvider(provider: OpenAIProvider(apiKey: "no-network", model: gpt))
            .flattenChatCompletionsMessages(history())
        var p = Pairs()
        for row in rows {
            for call in (row["tool_calls"] as? [[String: Any]]) ?? [] { p.calls.append(call["id"] as? String ?? "<nil>") }
            if row["role"] as? String == "tool" {
                p.results.append((row["tool_call_id"] as? String ?? "<nil>", row["content"] as? String ?? ""))
            }
        }
        return p
    }

    private func assertWireShape(_ p: Pairs, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p.calls.count, 3, "\(name): three tool calls", file: file, line: line)
        XCTAssertEqual(Set(p.calls).count, p.calls.count, "\(name): tool call ids are unique \(p.calls)", file: file, line: line)
        for id in p.calls + p.results.map(\.id) {
            XCTAssertFalse(id.contains("|"), "\(name): no pipe in \(id)", file: file, line: line)
            XCTAssertLessThanOrEqual(id.count, 40, "\(name): \(id) within 40", file: file, line: line)
            XCTAssertNotNil(id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression), "\(name): charset \(id)", file: file, line: line)
        }
        // Each call is answered by ITS OWN result: the order of results follows
        // the order of calls, so call i must carry result-A/B/C.
        let expected = ["result-A", "result-B", "result-C"]
        for (i, call) in p.calls.enumerated() {
            let answer = p.results.first { $0.id == call }
            XCTAssertEqual(answer?.content, expected[i], "\(name): \(call) answered by its own result", file: file, line: line)
        }
    }

    func testAnthropicBodyHasWireIdsPairedAndDistinct() throws {
        let p = try anthropicPairs()
        assertWireShape(p, "anthropic")
        XCTAssertEqual(p.calls.first, "call_Ab3dE5fG7hI9jK1lM3nO5pQ7", "the first call keeps its plain call_id")
    }

    func testChatCompletionsBodyHasWireIdsPairedAndDistinct() {
        let p = chatPairs()
        assertWireShape(p, "chat")
        XCTAssertEqual(p.calls.first, "call_Ab3dE5fG7hI9jK1lM3nO5pQ7", "the first call keeps its plain call_id")
    }

    func testBothProtocolsSendTheSameIds() throws {
        XCTAssertEqual(try anthropicPairs().calls, chatPairs().calls)
    }

    func testStoredHistoryKeepsTheRawIds() throws {
        let h = history()
        _ = try anthropicPairs(); _ = chatPairs()
        guard case .toolUse(let id, _, _, _) = h[1].parts[0] else { return XCTFail("shape") }
        XCTAssertEqual(id, Self.idA, "encoding never rewrites the stored id")
    }

    // MARK: - Cross-platform vectors

    private struct Vector: Decodable { let name: String; let input: String; let expected: String }
    private struct VectorFile: Decodable { let cap: Int; let vectors: [Vector] }

    func testShippingWireToolIdMatchesTheSharedVectors() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/tool-id/wire_tool_id_vectors.json")
        let file = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url))
        XCTAssertEqual(file.cap, wireToolIdMaxLength)
        for v in file.vectors {
            XCTAssertEqual(wireToolId(v.input), v.expected, v.name)
        }
    }
}
