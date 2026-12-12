//
//  BrowserUseManager+HeadlessGate.swift
//  MinisApp
//
//  [FIX-261109-11] An agent browser tab nobody is looking at (on the hidden
//  composer / global anchor) must not put system UI over what the user is
//  doing. Every entry point a page or WebKit can raise UI from is answered
//  here without UI while the tab is headless, and keeps WebKit's usual flow
//  in a visible container the user opened (agent browser sheet / full screen /
//  floating window). There is no single WebKit switch for this:
//  isUserInteractionEnabled stops fingers, not page script or the agent's
//  evaluateJavaScript (which runs with a user gesture).
//
//  Headless is WebViewPlacement's state - the one the media suspension
//  (FIX-261108-06) and the permission answers (FIX-261109-08) use - read via
//  `WebViewPlacement.isHeadless(_:)`, never a second copy.
//
//  Covered here: file picker (in the agent-tab script, see below), print,
//  HTTP credential challenges, context menu / link preview, text interaction,
//  the keyboard, the Lockdown Mode first-use notice, clipboard reads (script).
//  Not here:
//  JS alert / confirm / prompt (always intercepted, T-ios-js-dialogs-256),
//  permissions (FIX-261109-08), media, downloads, window.open.
//

#if os(iOS)
import UIKit
import WebKit

private let logger = AppLogger(category: "WebAnchor")

// BEGIN HeadlessUIGateRules
/// The system UI an agent tab can raise, as it appears in the log.
enum HeadlessUIKind: String, CaseIterable {
    case filePicker = "file_picker"
    case print
    case httpAuth = "http_auth"
    case lockdownNotice = "lockdown_notice"
    case clipboard
    case keyboard
}

/// One log line per (kind, origin) per window, so a page that retries in a
/// loop cannot flood the log. The next line after a quiet window says how
/// many were left out.
struct HeadlessUILogThrottle {
    static let window: TimeInterval = 10
    private var last: [String: (at: TimeInterval, suppressed: Int)] = [:]

    /// nil = do not log; otherwise the number suppressed since the last line.
    mutating func admit(_ key: String, now: TimeInterval) -> Int? {
        if var entry = last[key], now - entry.at < Self.window {
            entry.suppressed += 1
            last[key] = entry
            return nil
        }
        let suppressed = last[key]?.suppressed ?? 0
        last[key] = (now, 0)
        return suppressed
    }
}

enum HeadlessUIRule {
    /// Challenges that ask for a user name and password. Server trust and
    /// client certificates are not in the list: TLS handling stays WebKit's.
    static let credentialMethods: Set<String> = [
        NSURLAuthenticationMethodHTTPBasic,
        NSURLAuthenticationMethodHTTPDigest,
        NSURLAuthenticationMethodNTLM,
    ]

    /// Headless credential challenge: cancel (nobody can answer it).
    /// Everything else, and every challenge in a visible container: WebKit's
    /// default handling, as before this delegate method existed.
    static func authDisposition(method: String, headless: Bool) -> URLSession.AuthChallengeDisposition {
        headless && credentialMethods.contains(method) ? .cancelAuthenticationChallenge : .performDefaultHandling
    }

    /// Link preview and text interaction (selection, loupe, edit menu) are
    /// for a person touching the page: on only in a visible container.
    static func touchUIEnabled(headless: Bool) -> Bool { !headless }

    /// The log's origin: the host only, never the full URL.
    static func origin(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "-" }
        return host
    }
}
// END HeadlessUIGateRules

@MainActor
enum HeadlessUIGate {
    private static var throttle = HeadlessUILogThrottle()

    static func isHeadless(_ webView: WKWebView) -> Bool {
        WebViewPlacement.shared.isHeadless(webView)
    }

    /// true = the tab is headless: the caller answers without UI. Logged.
    static func suppress(_ kind: HeadlessUIKind, in webView: WKWebView, host: String?) -> Bool {
        guard isHeadless(webView) else { return false }
        logSuppressed(kind, host: host)
        return true
    }

    static func logSuppressed(_ kind: HeadlessUIKind, host: String?) {
        let origin = HeadlessUIRule.origin(host)
        let now = Date().timeIntervalSinceReferenceDate
        guard let left = throttle.admit("\(kind.rawValue)|\(origin)", now: now) else { return }
        let more = left > 0 ? " (+\(left) more in the last \(Int(HeadlessUILogThrottle.window)) s)" : ""
        logger.info("[WebAnchor] ui suppressed kind=\(kind.rawValue) origin=\(origin) reason=headless\(more)")
    }

    /// WebViewPlacement switches an agent tab headless / visible (with the
    /// media switch, and again on every new document).
    static func apply(_ webView: WKWebView, headless: Bool) {
        let on = HeadlessUIRule.touchUIEnabled(headless: headless)
        if webView.allowsLinkPreview != on { webView.allowsLinkPreview = on }
        let prefs = webView.configuration.preferences
        if prefs.isTextInteractionEnabled != on { prefs.isTextInteractionEnabled = on }
        // Leaving a visible container while a field has the keyboard: let it
        // go, the web view can no longer take it back (AgentTabWebView).
        if headless { webView.endEditing(true) }
    }
}

/// An agent tab's web view. While headless it refuses to become first
/// responder, so a focused field (page autofocus, the agent's click or
/// execute_js - evaluateJavaScript runs with a user gesture) raises no
/// keyboard or form assistant bar over the app and takes no focus from the
/// composer. The DOM focus itself still happens: `document.activeElement`,
/// focus events and the agent's type action (value setter + events, no
/// keyboard) are unchanged. In a visible container it is a plain WKWebView.
final class AgentTabWebView: WKWebView {
    override var canBecomeFirstResponder: Bool {
        HeadlessUIGate.isHeadless(self) ? false : super.canBecomeFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        if HeadlessUIGate.suppress(.keyboard, in: self, host: url?.host) { return false }
        return super.becomeFirstResponder()
    }
}

/// Receives the agent-tab script's "answered while headless" reports (file
/// picker, clipboard). Stateless and shared, so the static web view factory
/// can register it on every agent tab without a retain cycle.
final class HeadlessUIReporter: NSObject, WKScriptMessageHandler {
    static let shared = HeadlessUIReporter()
    static let handlerName = "minisHeadlessUI"

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              let raw = message.body as? String,
              let kind = HeadlessUIKind(rawValue: raw) else { return }
        let host = message.frameInfo.securityOrigin.host
        MainActor.assumeIsolated {
            HeadlessUIGate.logSuppressed(kind, host: host)
        }
    }
}

// MARK: - Delegate callbacks

// No contextMenuConfigurationForElement here on purpose: implementing it
// replaces WebKit's link menu, and a configuration without providers shows no
// menu at all (seen on device - the link lifts, nothing opens). The headless
// side is `allowsLinkPreview = false` (HeadlessUIGate.apply); a tab on the
// hidden anchor gets no touches to long-press with anyway.
extension BrowserUseManager {
    /// Lockdown Mode's one-time notice. Headless: not shown, and WebKit asks
    /// again for the next web view, so the user still sees it once in a
    /// visible one. Visible: WebKit's default notice.
    func webView(_ webView: WKWebView,
                 showLockdownModeFirstUseMessage message: String,
                 completionHandler: @escaping @MainActor @Sendable (WKDialogResult) -> Void) {
        let headless = HeadlessUIGate.suppress(.lockdownNotice, in: webView, host: webView.url?.host)
        completionHandler(headless ? .askAgain : .showDefault)
    }

    /// HTTP Basic / Digest / NTLM: cancelled while headless.
    /// Server trust and everything in a visible container: default handling.
    func webView(_ webView: WKWebView,
                 didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let headless = HeadlessUIGate.isHeadless(webView)
        let disposition = HeadlessUIRule.authDisposition(method: space.authenticationMethod, headless: headless)
        if disposition == .cancelAuthenticationChallenge {
            HeadlessUIGate.logSuppressed(.httpAuth, host: space.host)
        }
        completionHandler(disposition, nil)
    }
}
#endif
