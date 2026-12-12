import XCTest

/// [FIX-261030-10] [FIX-261030-14] Regression tests for how VoiceOver finds
/// the chat composer. Each test launches the app straight into a new, empty
/// chat (`-launchScreen 2`), so nothing depends on seeded conversations, a
/// particular session title or the window size: every geometric check is made
/// against other elements on the same page.
///
/// VoiceOver cannot run in the iOS Simulator (`UIAccessibility
/// .isVoiceOverRunning` stays false there), so the VoiceOver-on cases launch
/// with `MINIS_UITEST_FORCE_VOICEOVER=1`, which Debug builds honour in
/// `ComposerVoiceOverRuntime.isRunning()`. Real VoiceOver - touch hit testing,
/// the focus posts, double-tap activation - still needs a device check.
final class ComposerVoiceOverProbeUITests: XCTestCase {
    private static let forceVoiceOverKey = "MINIS_UITEST_FORCE_VOICEOVER"
    private static let stripId = "composerLandingStrip"
    private static let composerId = "composerTextView"

    override func setUp() {
        continueAfterFailure = false
    }

    /// Launches into a new chat and waits for its composer.
    @MainActor
    private func launchIntoNewChat(forceVoiceOver: Bool) throws -> XCUIApplication {
        let app = XCUIApplication()
        // The "Launch Session" preference set to New Chat, for this run only.
        app.launchArguments += ["-launchScreen", "2"]
        if forceVoiceOver { app.launchEnvironment[Self.forceVoiceOverKey] = "1" }
        app.launch()
        // The launch-session logic sometimes keeps Home (seen once in three
        // runs right after a test that ended there); open a new chat from it.
        if !app.textViews[Self.composerId].waitForExistence(timeout: 10) {
            let newChat = app.buttons.matching(NSPredicate(
                format: "label == 'New Chat' OR identifier == 'square.and.pencil'")).firstMatch
            if newChat.waitForExistence(timeout: 10) { newChat.tap() }
        }
        if !app.textViews[Self.composerId].waitForExistence(timeout: 20) {
            print("[ComposerVoiceOverProbe] no composer; tree:\n\(app.debugDescription)")
            XCTFail("the new chat's composer never appeared")
        }
        return app
    }

    @MainActor
    private func strip(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[Self.stripId]
    }

    /// The composer row's buttons, from one snapshot of the tree: just below
    /// the text field (closer than the keyboard's suggestion bar), within its
    /// horizontal span. The strip is excluded - having an action, it is
    /// reported as a button too. Nil when the snapshot does not resolve.
    @MainActor
    private func rowButtons(_ app: XCUIApplication, below composer: CGRect) -> [CGRect]? {
        guard let root = try? app.snapshot() else { return nil }
        var frames: [CGRect] = []
        func walk(_ s: XCUIElementSnapshot) {
            if s.elementType == .button, s.identifier != Self.stripId {
                let f = s.frame
                if f.width > 0, f.height > 0, f.minY >= composer.maxY - 1,
                   f.minX < composer.maxX, f.maxX > composer.minX,
                   f.minY < composer.maxY + 2 * composer.height + 20 {
                    frames.append(f)
                }
            }
            s.children.forEach(walk)
        }
        walk(root)
        return frames
    }

    /// Without VoiceOver the strip is not in the tree; with it, it is labelled
    /// and sits in the gap between the leading and trailing buttons, below the
    /// text field.
    @MainActor
    func testLandingStripOnlyUnderVoiceOver() throws {
        let plain = try launchIntoNewChat(forceVoiceOver: false)
        XCTAssertFalse(strip(plain).exists, "the VoiceOver-only strip leaked into the tree without VoiceOver")
        plain.terminate()

        let app = try launchIntoNewChat(forceVoiceOver: true)
        let landing = strip(app)
        XCTAssertTrue(landing.waitForExistence(timeout: 10), "no landing strip under VoiceOver")
        XCTAssertFalse(landing.label.isEmpty, "the landing strip has no label")

        let composer = app.textViews[Self.composerId].frame
        let s = landing.frame
        XCTAssertGreaterThanOrEqual(s.height, 34 - 0.5)
        // Below the text field, across the same horizontal span.
        XCTAssertGreaterThanOrEqual(s.minY, composer.maxY - 1)
        XCTAssertTrue(s.minX < composer.maxX && s.maxX > composer.minX, "strip not under the text field")

        // In the gap: the row's buttons are either left or right of it, at
        // least one on each side, none overlapping it.
        if let buttons = rowButtons(app, below: composer) {
            let row = buttons.filter { $0.maxY > s.minY && $0.minY < s.maxY }
            let left = row.filter { $0.maxX <= s.minX + 1 }
            let right = row.filter { $0.minX >= s.maxX - 1 }
            XCTAssertFalse(left.isEmpty, "no button left of the strip: \(s) row \(row)")
            XCTAssertFalse(right.isEmpty, "no button right of the strip: \(s) row \(row)")
            XCTAssertEqual(left.count + right.count, row.count, "a button overlaps the strip: \(s) row \(row)")
        }
    }

    /// FIX-261030-10: the composer comes before the message list in swipe
    /// order (the list exists even in an empty chat), and before the first
    /// message whenever there is one. The strip is read with the composer,
    /// before the list.
    @MainActor
    func testComposerPrecedesMessageListInSwipeOrder() throws {
        let app = try launchIntoNewChat(forceVoiceOver: true)
        XCTAssertTrue(strip(app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 10), "no message list")

        var order: [XCUIElementSnapshot] = []
        var listIndex: Int?
        var firstMessageIndex: Int?
        func walk(_ s: XCUIElementSnapshot, inList: Bool) {
            let index = order.count
            order.append(s)
            var inside = inList
            if s.elementType == .collectionView, listIndex == nil { listIndex = index; inside = true }
            if inList, firstMessageIndex == nil,
               s.elementType == .textView || s.elementType == .staticText, !s.label.isEmpty {
                firstMessageIndex = index
            }
            for c in s.children { walk(c, inList: inside) }
        }
        walk(try app.snapshot(), inList: false)

        let composer = try XCTUnwrap(order.firstIndex { $0.identifier == Self.composerId }, "composer not in the tree")
        let list = try XCTUnwrap(listIndex, "message list not in the tree")
        XCTAssertLessThan(composer, list, "VoiceOver reaches the composer only after the message list")
        if let firstMessageIndex {
            XCTAssertLessThan(composer, firstMessageIndex, "VoiceOver reaches the composer only after a message")
        }
        let stripIndex = try XCTUnwrap(order.firstIndex { $0.identifier == Self.stripId })
        XCTAssertGreaterThan(stripIndex, composer)
        XCTAssertLessThan(stripIndex, list, "the strip is read after the message list")
        // Adjacent: the first element VoiceOver can stop on after the text
        // field (its own parts - placeholder, scroll bars - aside) is the strip.
        let field = order[composer].frame
        let next = order[(composer + 1)...].first {
            [.button, .textView, .staticText, .image].contains($0.elementType)
                && !field.contains($0.frame) && ($0.frame.width > 0 && $0.frame.height > 0)
        }
        XCTAssertEqual(next?.identifier, Self.stripId,
                       "after the text field VoiceOver reads \(next.map { "\($0.elementType) '\($0.label)'" } ?? "nothing"), not the strip")
    }

    /// Leaving the chat takes the strip with it.
    @MainActor
    func testLandingStripGoneAfterLeavingChat() throws {
        let app = try launchIntoNewChat(forceVoiceOver: true)
        XCTAssertTrue(strip(app).waitForExistence(timeout: 10))

        // The vertical bar's back button, or the navigation bar's.
        let barBack = app.buttons["BackButton"].firstMatch
        let back = barBack.exists ? barBack : app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10), "no back button")
        back.tap()

        let composer = app.textViews[Self.composerId]
        XCTAssertTrue(composer.waitForNonExistence(timeout: 10), "still on the chat page after Back")
        XCTAssertFalse(strip(app).exists, "the strip outlived its chat page")
    }
}
