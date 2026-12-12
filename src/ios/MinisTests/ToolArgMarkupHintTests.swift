import XCTest
@testable import Minis

/// [FIX-261105-01] Some GLM-family serving stacks leave raw
/// `<arg_key>K</arg_key><arg_value>V` markup inside a tool argument string.
/// Owner decision (option C): only the error of a call that ALREADY failed
/// argument validation changes; arguments, tool results and any call that
/// passes validation are left exactly as sent.
final class ToolArgMarkupHintTests: XCTestCase {

    private let leaked: [String: Any] = [
        "action": "execute_js<arg_key>script</arg_key><arg_value>return 1</arg_value>",
    ]

    func testHintIsAppendedToAValidationErrorKeepingTheOriginalText() {
        let error = "Error: Invalid browser_use input. Required: 'action' parameter."
        let hinted = ToolArgMarkupHint.appending(to: error, name: "browser_use", args: leaked, raw: nil)
        XCTAssertEqual(
            hinted,
            "Error: Invalid browser_use input. Required: 'action' parameter. "
                + "The arguments contain raw <arg_key>/<arg_value> markup; resend each one as its own JSON field."
        )
        XCTAssertEqual(
            ToolArgMarkupHint.appending(to: hinted, name: "browser_use", args: leaked, raw: nil), hinted,
            "appended once"
        )
    }

    func testMarkupInAKeyANestedValueOrOnlyTheRawStreamCounts() {
        let error = "Error: Missing required 'command' parameter"
        let cases: [([String: Any], String?)] = [
            (["tool_title<arg_key>command</arg_key>": "ls"], nil),
            (["a": [["b": "<arg_value>x"]]], nil),
            ([:], #"{"command<arg_key>x"#),
        ]
        for (args, raw) in cases {
            XCTAssertTrue(
                ToolArgMarkupHint.appending(to: error, name: "shell_execute", args: args, raw: raw)
                    .hasSuffix(ToolArgMarkupHint.text),
                "\(args) \(raw ?? "nil")"
            )
        }
    }

    func testPreflightRefusalGetsTheHint() {
        let refusal = "Error: Tool call rejected before execution. Tool 'shell_execute' is missing required parameter(s): command."
        let args: [String: Any] = ["tool_title": "List<arg_key>command</arg_key><arg_value>ls</arg_value>"]
        XCTAssertEqual(
            ToolArgMarkupHint.appending(to: refusal, name: "shell_execute", args: args, raw: nil),
            refusal + " " + ToolArgMarkupHint.text
        )
    }

    func testRuntimeFailuresAndCleanArgumentsAreLeftAlone() {
        let runtime = "Error: JavaScript timed out after 5s."
        XCTAssertEqual(ToolArgMarkupHint.appending(to: runtime, name: "browser_use", args: leaked, raw: nil), runtime)
        let clean = "Error: Missing required 'path' parameter"
        XCTAssertEqual(
            ToolArgMarkupHint.appending(to: clean, name: "file_read", args: ["path": ""], raw: #"{"path":""}"#),
            clean
        )
    }

    /// A valid execute_js whose script holds literal `<arg_key>` text is
    /// parsed with the script untouched and passes preflight, so it runs as
    /// sent; the hint path is only reached by a failed call.
    func testValidCallWithLiteralMarkupRunsUntouched() {
        let script = "return '<arg_key>k</arg_key><arg_value>v</arg_value>'"
        let json = #"{"action":"execute_js","script":"return '<arg_key>k</arg_key><arg_value>v</arg_value>'"}"#
        let input = BrowserActionInput.parse(from: json)
        XCTAssertEqual(input?.action, .executeJS)
        XCTAssertEqual(input?.script, script)
        let tools = [
            AgentToolDefinition(
                name: "browser_use",
                description: "Browser",
                parameters: [
                    "action": AgentToolParam(type: .string, description: "Action"),
                    "script": AgentToolParam(type: .string, description: "Script"),
                ],
                required: ["action"]
            ),
        ]
        XCTAssertNil(AIChatViewModel.preflightValidateToolCall(
            name: "browser_use", args: ["action": "execute_js", "script": script], tools: tools
        ))
        // The leaked shape still fails to parse; the turn adds the hint.
        let leakedJSON = #"{"action":"execute_js<arg_key>script</arg_key><arg_value>return 1</arg_value>"}"#
        XCTAssertNil(BrowserActionInput.parse(from: leakedJSON))
    }
}
