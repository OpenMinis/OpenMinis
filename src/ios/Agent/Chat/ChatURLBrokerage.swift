import AVFoundation
import Foundation

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Speech Finished Delegate

/// Restarts silent audio keep-alive after TTS finishes speaking,
/// so the background audio session stays active between utterances.
final class SpeechFinishedDelegate: NSObject, AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            let mgr = KeepAlive.self
            if mgr.backgroundSpeakEnabled && mgr.isActive {
                mgr.evaluateSilentAudioFromDelegate()
            }
        }
    }
}

// MARK: - Minis URL Capture Broker

/// Shared broker for URLs captured from shell tool stdout via the OSC
/// MinisOpenURL marker (emitted by /usr/local/bin/minis-open). Both
/// `AIChatView` and `ToolLiveSheet` observe `pendingURL`; ToolLiveSheet
/// wins when presented (it's topmost), otherwise AIChatView wins. Whoever
/// handles it calls `consume()` which nils out `pendingURL` so the other
/// observer doesn't fire a second sheet.
///
/// [FEAT-261108-03] Each URL carries the chat that ran the command (`nil`
/// for the interactive terminal). Only a URL for the chat on screen (or one
/// without an owner) is published to `pendingURL`; a URL from a chat that is
/// not on screen is kept for that chat (see `deferred`) instead of popping
/// up over whichever chat the user is reading. It used to: `pendingURL` was
/// one global slot and the frontmost subscriber took it.
@MainActor
final class MinisOpenURLBroker: ObservableObject {
    static let shared = MinisOpenURLBroker()
    /// The chat whose command emitted `pendingURL`; nil for the terminal.
    /// Set before `pendingURL`, so a subscriber reads the matching value.
    private(set) var pendingOwnerSessionId: String?
    /// `minis-open --float`: the URL asks for a floating window.
    private(set) var pendingFloat = false
    @Published var pendingURL: URL?
    /// True while `ToolLiveSheet` is on-screen. When set, `AIChatView`
    /// skips auto-presenting *web* URLs so ToolLiveSheet can show the
    /// preview nested on top of itself instead. `minis://` resource
    /// previews are still dispatched by AIChatView because ToolLiveSheet
    /// cannot host image/markdown/QuickLook sheets.
    @Published var toolSheetVisible: Bool = false
    /// True while the full-screen interactive iSH terminal
    /// (`ISHTerminalView` under `.fullScreenCover`) is on-screen. AIChatView
    /// skips auto-presenting web URLs when this is set so its own
    /// `.sheet(item: $safariURL)` doesn't fight the fullScreenCover (which
    /// would dismiss the terminal before presenting). The terminal has its
    /// own `.sheet(item: $linkPreviewURL)` which takes responsibility.
    @Published var terminalVisible: Bool = false
    private init() {
        NotificationCenter.default.addObserver(forName: .chatSessionDidDelete, object: nil, queue: .main) { note in
            guard let sid = note.object as? String else { return }
            MainActor.assumeIsolated { MinisOpenURLBroker.shared.deferred[sid] = nil }
        }
    }

    typealias Request = MinisOpenRouting.Request

    /// Requests of chats that were not on screen, by chat (see
    /// MinisOpenRouting.enqueue for what is kept).
    private(set) var deferred: [String: [Request]] = [:]

    /// Takes floating requests of background chats as they arrive (the iOS
    /// floating window store registers them unseen). When it returns false
    /// or is unset, the request waits in `deferred` like a plain one.
    var deferredFloatHandler: ((Request) -> Bool)?

    /// `ownerSessionId`: the chat whose command emitted the URL; nil for the
    /// interactive terminal (no chat), which keeps the old behaviour.
    func offer(_ url: URL, ownerSessionId: String? = nil, float: Bool = false,
               activeSessionId: String? = AIChatViewModel.activeSessionId) {
        switch MinisOpenRouting.route(owner: ownerSessionId, active: activeSessionId) {
        case .present:
            pendingOwnerSessionId = ownerSessionId
            pendingFloat = float
            pendingURL = url
        case .deferToOwner:
            guard let owner = ownerSessionId else { return }
            let request = Request(url: url, ownerSessionId: owner, float: float, createdAt: Date())
            if float, let handler = deferredFloatHandler, handler(request) { return }
            deferred[owner] = MinisOpenRouting.enqueue(request, into: deferred[owner] ?? [])
            logger.info("[MinisOpen] deferred for session=\(owner.prefix(8)) float=\(float) (active=\(activeSessionId?.prefix(8) ?? "nil"))")
        }
    }

    func consume() {
        pendingURL = nil
        pendingOwnerSessionId = nil
        pendingFloat = false
    }

    /// The requests waiting for `sessionId`, removed from the queue; expired
    /// plain URLs are dropped.
    func takeDeferred(for sessionId: String, now: Date = Date()) -> [Request] {
        guard let list = deferred.removeValue(forKey: sessionId) else { return [] }
        return MinisOpenRouting.live(list, now: now)
    }

    /// Schemes that `minis-open` may emit and that the host knows how to
    /// route. `http`/`https`/`about` → WKWebView preview, `minis` → built-in
    /// file preview via `handleMinisURLTap`.
    nonisolated static func isSupportedScheme(_ scheme: String?) -> Bool {
        guard let s = scheme?.lowercased() else { return false }
        return s == "http" || s == "https" || s == "about" || s == "minis"
    }

    /// True for schemes that render as an in-chat WKWebView (safariURL /
    /// ToolLiveSheet.linkPreviewURL). `minis://` resources render as
    /// full-screen file previews instead and must be dispatched by
    /// AIChatView even when a tool sheet is on top.
    nonisolated static func isWebScheme(_ scheme: String?) -> Bool {
        guard let s = scheme?.lowercased() else { return false }
        return s == "http" || s == "https" || s == "about"
    }
}

// BEGIN MinisOpenRouting
/// [FEAT-261108-03] Where a minis-open URL goes, by the chat that emitted it.
enum MinisOpenRouting {
    /// A URL waiting for its chat to come on screen.
    struct Request: Equatable {
        let url: URL
        let ownerSessionId: String
        let float: Bool
        let createdAt: Date
    }

    enum Route: Equatable {
        /// Publish it: the chat on screen (or the terminal) takes it.
        case present
        /// Keep it for the chat that emitted it.
        case deferToOwner
    }

    /// A plain (not floating) URL older than this is not opened any more
    /// when its chat comes on screen.
    static let deferredLifetime: TimeInterval = 5 * 60

    /// No owner (the terminal) or the owner on screen: present. Otherwise
    /// the URL waits for its chat - it must never open over another one.
    static func route(owner: String?, active: String?) -> Route {
        guard let owner else { return .present }
        return owner == active ? .present : .deferToOwner
    }

    /// Floating requests kept per chat: a chat shows at most 3 windows.
    static let maxDeferredFloats = 3

    /// The queue of one chat after `request`: a plain URL replaces the plain
    /// one before it (only the latest is worth opening later); floating
    /// requests are kept up to `maxDeferredFloats`, newest last.
    static func enqueue(_ request: Request, into list: [Request]) -> [Request] {
        var out = list
        if request.float {
            while out.filter(\.float).count >= maxDeferredFloats,
                  let oldest = out.firstIndex(where: \.float) {
                out.remove(at: oldest)
            }
        } else {
            out.removeAll { !$0.float }
        }
        out.append(request)
        return out
    }

    /// What is still worth opening at `now`.
    static func live(_ list: [Request], now: Date) -> [Request] {
        list.filter { $0.float || now.timeIntervalSince($0.createdAt) <= deferredLifetime }
    }
}
// END MinisOpenRouting

// MARK: - Minis URL Marker Parser

/// Recognises the OSC 1337 `MinisOpenURL` escape sequence emitted by the
/// rootfs shim at `/usr/local/bin/minis-open` (see default_mount). The shim
/// replaces `xdg-open`, `sensible-browser`, etc. Whenever an in-sandbox
/// command tries to open a URL, it prints:
///
///     ESC ] 1337 ; MinisOpenURL = <url> BEL
///
/// which this parser strips from the displayed shell output and returns
/// as a list of URLs to present in the in-app WKWebView preview.
enum MinisURLMarker {
    /// ESC ] 1337 ; MinisOpenURL = ... BEL
    /// Also accepts ST (ESC \) as terminator for robustness.
    /// [FEAT-261108-03] `minis-open --float` emits the key `MinisOpenFloat`.
    static let pattern = "\u{1B}\\]1337;MinisOpen(URL|Float)=([^\u{07}\u{1B}]*)(?:\u{07}|\u{1B}\\\\)"

    /// One captured URL and whether it asked for a floating window.
    struct Capture: Equatable {
        let url: String
        let float: Bool
    }

    /// Returns (cleaned text with markers removed, captured URL strings).
    static func extract(from text: String) -> (cleaned: String, urls: [String]) {
        let (cleaned, captures) = extractCaptures(from: text)
        return (cleaned, captures.map(\.url))
    }

    /// Returns (cleaned text with markers removed, captured URLs with their
    /// float flag).
    static func extractCaptures(from text: String) -> (cleaned: String, captures: [Capture]) {
        guard text.contains("MinisOpenURL=") || text.contains("MinisOpenFloat="),
              let regex = try? NSRegularExpression(pattern: pattern) else {
            return (text, [])
        }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: text, range: range)
        guard !matches.isEmpty else { return (text, []) }

        var urls: [Capture] = []
        var cleaned = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                cleaned += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            if m.numberOfRanges >= 3 {
                let keyRange = m.range(at: 1), urlRange = m.range(at: 2)
                if urlRange.location != NSNotFound {
                    let isFloat = keyRange.location != NSNotFound && ns.substring(with: keyRange) == "Float"
                    urls.append(Capture(url: ns.substring(with: urlRange), float: isFloat))
                }
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            cleaned += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return (cleaned, urls)
    }
}
