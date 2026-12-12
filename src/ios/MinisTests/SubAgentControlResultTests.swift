import XCTest
@testable import Minis

/// [FIX-261105-01] A sub agent control call's detail shows what came back.
/// A status answer has no `result` field, so the delegation path read it as
/// "No deliverable was returned" (Windows 6c3fc1dc8 `tools::control_result`).
final class SubAgentControlResultTests: XCTestCase {

    func testStatusAnswerIsShownIndented() {
        let content = #"{"agents":[{"job_id":"abc","status":"running"}]}"#
        XCTAssertEqual(
            HelperBlockInfo.controlResultText(content),
            """
            {
              "agents" : [
                {
                  "job_id" : "abc",
                  "status" : "running"
                }
              ]
            }
            """
        )
    }

    func testNothingWhileThereIsNoResultYet() {
        XCTAssertNil(HelperBlockInfo.controlResultText(""))
        XCTAssertNil(HelperBlockInfo.controlResultText("  \n"))
        XCTAssertNil(HelperBlockInfo.controlResultText("◐ checking"))
    }

    func testNonJSONTextIsShownAsIs() {
        XCTAssertEqual(HelperBlockInfo.controlResultText(" Error: no such job \n"), "Error: no such job")
    }
}
