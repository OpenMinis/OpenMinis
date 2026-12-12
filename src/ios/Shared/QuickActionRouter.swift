//
//  QuickActionRouter.swift
//  MinisApp
//
//  Home-screen Quick Actions (long-press app icon → "New Chat",
//  "Chat with Voice", "Chat with Camera").
//
//  Two responsibilities:
//   1. Register the three `UIApplicationShortcutItem`s once at app
//      launch (dynamic registration so they can be added / removed
//      without touching Info.plist).
//   2. Receive `UIApplicationShortcutItem` events from the AppDelegate
//      (both cold-launch via launchOptions and warm tap via
//      `application(_:performActionFor:completionHandler:)`) and route
//      them to the rest of the app:
//        - All three open a new chat session by posting
//          `.newChatRequested` (the existing ContentView observer).
//        - Voice + Camera also stash a pending `ChatLaunchAction` that
//          `AIChatView.onAppear` consumes once to start speech /
//          present the camera sheet.
//

import Foundation

private let logger = AppLogger(category: "QuickAction")

@MainActor
final class QuickActionRouter: ObservableObject {
    static let shared = QuickActionRouter()

    /// Monotonically incremented whenever a shortcut requests a new
    /// chat. ContentView observes this so it can react to cold-launch
    /// shortcuts where `.newChatRequested` may post before the
    /// `.onReceive` subscription is attached. Notifications + this
    /// counter form a belt-and-braces wakeup path.
    @Published private(set) var newChatTrigger: Int = 0

    private init() {}

    // MARK: - Shortcut item types (also referenced from AppDelegate)

    enum ShortcutType {
        static let newChat = "me.wsen.minis.newChat"
        static let voiceChat = "me.wsen.minis.voiceChat"
        static let cameraChat = "me.wsen.minis.cameraChat"
    }

    /// Run a Quick Action. Shared by the long-press menu and
    /// `minis://action/<name>` ([T-deeplink-quick-action]), so both get the
    /// same cold-launch handling: `QuickActionWorkflow` holds the follow-up
    /// (voice / camera) until the new chat is on screen, and `newChatTrigger`
    /// is observed by ContentView both on change and on appear.
    func perform(_ action: MinisQuickAction, source: String) {
        logger.info("perform action=\(action.rawValue) source=\(source)")
        switch action {
        case .newChat:
            QuickActionWorkflow.shared.reset(reason: "newChat (\(source)) — no follow-up action")
            postNewChat()
        case .voiceChat:
            QuickActionWorkflow.shared.start(.startVoice)
            postNewChat()
        case .cameraChat:
            QuickActionWorkflow.shared.start(.openCamera)
            postNewChat()
        }
    }

    private func postNewChat() {
        // Bump the @Published counter — ContentView's `.onChange(of:
        // newChatTrigger)` + `.onAppear` belt-and-braces drives the
        // session creation. Do NOT also post `.newChatRequested`: that
        // legacy notification is consumed by a separate observer in
        // ContentView, so posting both makes `handleNewChatRequest`
        // run twice with two different fresh session ids — the
        // workflow's attached target then doesn't match the AIChatView
        // that actually ends up visible.
        newChatTrigger &+= 1
        logger.info("postNewChat trigger=\(newChatTrigger)")
    }
}
