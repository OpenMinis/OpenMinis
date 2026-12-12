//
//  PlayerOffloadBridge.swift
//  MinisApp
//
//  Swift bridge for apple-player offload — manages playback sessions
//  using the shared UI components (MinisAudioPreviewView, MinisVideoFullscreenPlayer).
//
//  [FEAT-261108-03] M4: a session belongs to the chat whose shell ran
//  `apple-player play` (from the caller's fs_context). Its video AVPlayer is
//  held by FloatingMediaSessionStore, so the full-screen player, a floating
//  window and "sound only" share one player. How the session is on screen is
//  a PlayerPresenter (a modal controller or a floating window), so stop
//  closes whichever it is.
//

import Foundation
import AVFoundation
import AVKit
import SwiftUI
import UIKit

private let logger = AppLogger(category: "PlayerOffloadBridge")

// MARK: - Player Session

private class PlayerSession {
    let id: String
    let fileURL: URL
    let guestPath: String
    let mediaType: MediaType
    let createdAt: Date
    /// The chat whose shell started this session (nil: none could be named).
    let chatKey: String?
    var presenter: PlayerPresenter?

    /// Video sessions own their AVPlayer; audio sessions delegate to GlobalAudioPlayer.
    var videoPlayer: AVPlayer?

    /// True once this session has called `suspendSilentAudioForMedia()` and
    /// not yet called the matching resume. Cleared by stopSession /
    /// cleanupSession, and used by `deinit` as a last-ditch resume so the
    /// silent-audio suspendCount doesn't leak when ARC drops the session
    /// without a full stop.
    var didSuspendSilentAudio = false
    /// [FEAT-261108-03] The full-screen player's floating window button
    /// moved this session into a floating window: the modal going away is
    /// that move, not the user closing the player.
    var floatingHandoff = false

    enum MediaType: String {
        case video
        case audio
    }

    init(id: String, fileURL: URL, guestPath: String, mediaType: MediaType, chatKey: String?) {
        self.id = id
        self.fileURL = fileURL
        self.guestPath = guestPath
        self.mediaType = mediaType
        self.chatKey = chatKey
        self.createdAt = Date()
    }

    deinit {
        videoPlayer?.pause()
        // Last-resort: if stopSession / cleanupSession never ran (e.g. user
        // dismissed the hosting controller in a way that bypassed both
        // entry points), balance the suspend count here so the keep-alive
        // can re-engage. MainActor hop because BackgroundKeepAliveManager
        // is @MainActor.
        if didSuspendSilentAudio {
            Task { @MainActor in
                BackgroundKeepAliveManager.shared.resumeSilentAudioForMedia(caller: "PlayerSession.deinit")
            }
        }
    }
}

// MARK: - Presenter

/// How a player session is on screen. `dismissPlayerUI` is what
/// `apple-player stop` (or deleting the chat) does to it.
@MainActor
protocol PlayerPresenter: AnyObject {
    func dismissPlayerUI()
}

/// The modal sheet / cover the bridge presented (the pre-floating behaviour).
@MainActor
private final class ModalPlayerPresenter: PlayerPresenter {
    weak var controller: UIViewController?
    init(_ controller: UIViewController) { self.controller = controller }
    func dismissPlayerUI() { controller?.dismiss(animated: true) }
}

/// [FEAT-261108-03] The modal player's controller. Calls back once when it
/// is dismissed, whoever dismissed it: the user closing the player (pull
/// down, the close button) used to leave the session behind, with its
/// AVPlayer and the silent-audio keep-alive still suspended.
private final class ModalPlayerHostingController<Content: View>: UIHostingController<Content> {
    var onDismissed: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        let callback = onDismissed
        onDismissed = nil
        callback?()
    }
}

/// A floating window of the session's chat.
@MainActor
private final class FloatingPlayerPresenter: PlayerPresenter {
    let windowId: UUID
    init(_ windowId: UUID) { self.windowId = windowId }
    func dismissPlayerUI() { FloatingWindowStore.shared.close(windowId) }
}

// MARK: - Bridge

@MainActor @objc public class PlayerOffloadBridge: NSObject {

    private static var sessions: [String: PlayerSession] = [:]

    // MARK: - File Type Detection

    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "avi", "mkv", "webm", "ts", "mts", "3gp", "3g2"
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "aif", "wma", "caf"
    ]

    private static func detectMediaType(for url: URL) -> PlayerSession.MediaType {
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        return .audio
    }

    // MARK: - Open Player

    /// `float`: show it in a floating window of the calling chat instead of
    /// a modal player (falls back to the modal one when floating windows are
    /// off or no chat could be named). `fsContext` names the calling chat.
    @objc public static func openPlayer(
        withUrl url: URL,
        guestPath: String,
        float: Bool,
        fsContext: UInt64,
        completion: @escaping (NSDictionary?, NSString?) -> Void
    ) {
        installChatObserversOnce()
        let sessionId = UUID().uuidString.prefix(8).lowercased()
        let mediaType = detectMediaType(for: url)
        let caller = ISHExecutionCoordinator.callerSessionId(fsContext: fsContext)
        logger.info("[PlayerOffload] play: sessionId=\(sessionId) caller=\(caller.sid?.prefix(8) ?? "nil") via=\(caller.source) float=\(float)")

        let session = PlayerSession(
            id: String(sessionId),
            fileURL: url,
            guestPath: guestPath,
            mediaType: mediaType,
            chatKey: caller.sid
        )
        sessions[session.id] = session

        if mediaType == .audio {
            openAudioSession(session, float: float, completion: completion)
        } else {
            openVideoSession(session, float: float, completion: completion)
        }
    }

    // MARK: - Audio (delegates to GlobalAudioPlayer + MinisAudioPreviewView)

    private static func openAudioSession(_ session: PlayerSession, float: Bool, completion: @escaping (NSDictionary?, NSString?) -> Void) {
        // Use GlobalAudioPlayer for playback
        GlobalAudioPlayer.shared.play(url: session.fileURL)

        // Build metadata from GlobalAudioPlayer
        let durationSecs = GlobalAudioPlayer.shared.duration

        let data: NSDictionary = [
            "session_id": session.id,
            "file": session.guestPath,
            "media_type": "audio",
            "duration": durationSecs,
            "codec": "unknown",
            "width": 0,
            "height": 0,
            "status": "playing",
            "chat_session": session.chatKey ?? "",
        ]

        // Present MinisAudioPreviewView, or a floating audio bar
        if !(float && presentFloatingAudio(for: session)) {
            presentAudioUI(for: session)
        }
        completion(data, nil)
    }

    // MARK: - Video (own AVPlayer + MinisVideoFullscreenPlayer)

    private static func openVideoSession(_ session: PlayerSession, float: Bool, completion: @escaping (NSDictionary?, NSString?) -> Void) {
        // Suspend silent audio keep-alive for full volume
        logger.info("[PlayerOffload] play: sessionId=\(session.id) url=\(session.fileURL.lastPathComponent) suspendingSilentAudio")
        BackgroundKeepAliveManager.shared.suspendSilentAudioForMedia()
        session.didSuspendSilentAudio = true

        // Configure audio session. .mixWithOthers so we don't yank the
        // system audio session away from external apps (Spotify, Apple
        // Music, etc.) — taking it away triggers an interruption chain
        // that can kill our background keepalive when they reclaim it.
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)

        // Owned by FloatingMediaSessionStore so a floating window and the
        // full-screen player share it.
        let player = FloatingMediaSessionStore.shared.makePlayer(id: session.id, url: session.fileURL,
                                                                 chatKey: session.chatKey)
        session.videoPlayer = player
        player.play()

        // Get metadata async
        let asset = player.currentItem!.asset
        Task {
            var durationSecs: Double = 0
            var codec = "unknown"
            var width: Int = 0
            var height: Int = 0

            if let dur = try? await asset.load(.duration) {
                durationSecs = CMTimeGetSeconds(dur)
                if durationSecs.isNaN || durationSecs.isInfinite { durationSecs = 0 }
            }
            if let tracks = try? await asset.load(.tracks) {
                for track in tracks {
                    if let descs = try? await track.load(.formatDescriptions),
                       let desc = descs.first {
                        let mediaSubType = CMFormatDescriptionGetMediaSubType(desc)
                        codec = fourCCToString(mediaSubType)
                    }
                    if track.mediaType == .video {
                        if let size = try? await track.load(.naturalSize) {
                            width = Int(size.width)
                            height = Int(size.height)
                        }
                    }
                }
            }

            let data: NSDictionary = [
                "session_id": session.id,
                "file": session.guestPath,
                "media_type": "video",
                "duration": durationSecs,
                "codec": codec,
                "width": width,
                "height": height,
                "status": "playing",
                "chat_session": session.chatKey ?? "",
            ]

            await MainActor.run {
                let aspect: CGFloat? = width > 0 && height > 0 ? CGFloat(width) / CGFloat(height) : nil
                if !(float && presentFloatingVideo(for: session, aspect: aspect)) {
                    presentVideoUI(for: session)
                }
                completion(data, nil)
            }
        }
    }

    // MARK: - Session Control

    @objc public static func pauseSession(_ sessionId: String, error: UnsafeMutablePointer<NSString?>) -> NSDictionary? {
        guard let session = sessions[sessionId] else {
            error.pointee = "Session '\(sessionId)' not found" as NSString
            return nil
        }
        if session.mediaType == .audio {
            let player = GlobalAudioPlayer.shared
            if player.isPlaying { player.togglePlayPause() }
            return [
                "session_id": sessionId,
                "status": "paused",
                "current_time": player.currentTime,
            ]
        } else {
            session.videoPlayer?.pause()
            return [
                "session_id": sessionId,
                "status": "paused",
                "current_time": CMTimeGetSeconds(session.videoPlayer?.currentTime() ?? .zero),
            ]
        }
    }

    @objc public static func resumeSession(_ sessionId: String, error: UnsafeMutablePointer<NSString?>) -> NSDictionary? {
        guard let session = sessions[sessionId] else {
            error.pointee = "Session '\(sessionId)' not found" as NSString
            return nil
        }
        if session.mediaType == .audio {
            let player = GlobalAudioPlayer.shared
            if !player.isPlaying { player.togglePlayPause() }
            return [
                "session_id": sessionId,
                "status": "playing",
                "current_time": player.currentTime,
            ]
        } else {
            session.videoPlayer?.play()
            return [
                "session_id": sessionId,
                "status": "playing",
                "current_time": CMTimeGetSeconds(session.videoPlayer?.currentTime() ?? .zero),
            ]
        }
    }

    @objc public static func seekSession(_ sessionId: String, toSeconds seconds: Double, error: UnsafeMutablePointer<NSString?>) -> NSDictionary? {
        guard let session = sessions[sessionId] else {
            error.pointee = "Session '\(sessionId)' not found" as NSString
            return nil
        }
        if session.mediaType == .audio {
            GlobalAudioPlayer.shared.seek(to: seconds)
            return [
                "session_id": sessionId,
                "status": GlobalAudioPlayer.shared.isPlaying ? "playing" : "paused",
                "current_time": seconds,
            ]
        } else {
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            session.videoPlayer?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            return [
                "session_id": sessionId,
                "status": (session.videoPlayer?.rate ?? 0) > 0 ? "playing" : "paused",
                "current_time": seconds,
            ]
        }
    }

    @objc public static func statusForSession(_ sessionId: String, error: UnsafeMutablePointer<NSString?>) -> NSDictionary? {
        guard let session = sessions[sessionId] else {
            error.pointee = "Session '\(sessionId)' not found" as NSString
            return nil
        }
        if session.mediaType == .audio {
            let player = GlobalAudioPlayer.shared
            return [
                "session_id": sessionId,
                "file": session.guestPath,
                "media_type": "audio",
                "status": player.isPlaying ? "playing" : "paused",
                "current_time": player.currentTime,
                "duration": player.duration,
                "rate": player.rate,
                "chat_session": session.chatKey ?? "",
            ]
        } else {
            guard let vp = session.videoPlayer else {
                error.pointee = "Video player not available" as NSString
                return nil
            }
            let currentTime = CMTimeGetSeconds(vp.currentTime())
            let duration = CMTimeGetSeconds(vp.currentItem?.duration ?? .zero)
            let rate = vp.rate

            var status = "paused"
            if rate > 0 { status = "playing" }
            if vp.currentItem?.status == .failed { status = "error" }

            return [
                "session_id": sessionId,
                "file": session.guestPath,
                "media_type": "video",
                "status": status,
                "current_time": currentTime.isNaN ? 0 : currentTime,
                "duration": duration.isNaN ? 0 : duration,
                "rate": rate,
                "chat_session": session.chatKey ?? "",
            ]
        }
    }

    @objc public static func stopSession(_ sessionId: String, error: UnsafeMutablePointer<NSString?>) -> NSDictionary? {
        guard let session = sessions[sessionId] else {
            error.pointee = "Session '\(sessionId)' not found" as NSString
            return nil
        }
        endSession(session, label: "stop", dismissUI: true)
        return [
            "session_id": sessionId,
            "status": "stopped",
        ]
    }

    @objc public static func listSessions() -> NSDictionary {
        var items: [[String: Any]] = []
        for (_, session) in sessions {
            if session.mediaType == .audio {
                let player = GlobalAudioPlayer.shared
                items.append([
                    "session_id": session.id,
                    "file": session.guestPath,
                    "media_type": "audio",
                    "status": player.isPlaying ? "playing" : "paused",
                    "current_time": player.currentTime,
                    "duration": player.duration,
                ])
            } else if let vp = session.videoPlayer {
                let currentTime = CMTimeGetSeconds(vp.currentTime())
                let duration = CMTimeGetSeconds(vp.currentItem?.duration ?? .zero)
                items.append([
                    "session_id": session.id,
                    "file": session.guestPath,
                    "media_type": "video",
                    "status": vp.rate > 0 ? "playing" : "paused",
                    "current_time": currentTime.isNaN ? 0 : currentTime,
                    "duration": duration.isNaN ? 0 : duration,
                ])
            }
        }
        return [
            "sessions": items,
            "count": items.count,
        ]
    }

    // MARK: - Cleanup (called when user dismisses UI)

    /// The session's UI went away by itself (its floating window closed, or
    /// the user closed the modal video player).
    static func cleanupSession(_ sessionId: String) {
        guard let session = sessions[sessionId] else { return }
        endSession(session, label: "cleanup", dismissUI: false)
    }

    /// Stops playback, forgets the session, re-engages the silent-audio
    /// keep-alive after the last video, and (stop / chat deleted) closes its UI.
    /// The session leaves `sessions` before its UI is dismissed, so a floating
    /// window's close callback (cleanupSession) finds nothing to do.
    private static func endSession(_ session: PlayerSession, label: String, dismissUI: Bool) {
        let sessionId = session.id
        sessions.removeValue(forKey: sessionId)
        if session.mediaType == .audio {
            GlobalAudioPlayer.shared.stop()
        } else {
            session.videoPlayer?.pause()
            FloatingMediaSessionStore.shared.release(sessionId)
        }
        if dismissUI { session.presenter?.dismissPlayerUI() }
        if session.mediaType == .video && !sessions.values.contains(where: { $0.mediaType == .video }) {
            logger.info("[PlayerOffload] \(label): sessionId=\(sessionId) resumingSilentAudio wasActive=true")
            BackgroundKeepAliveManager.shared.resumeSilentAudioForMedia()
            session.didSuspendSilentAudio = false
        } else {
            logger.info("[PlayerOffload] \(label): sessionId=\(sessionId) mediaType=\(session.mediaType.rawValue) (no resume — other video sessions still active or audio session)")
        }
    }

    // MARK: - Chat ownership

    private static var chatObservers: [NSObjectProtocol] = []

    /// Deleting or clearing a chat ends its sessions, as `apple-player stop`.
    private static func installChatObserversOnce() {
        guard chatObservers.isEmpty else { return }
        for name in [Notification.Name.chatSessionDidDelete, .chatSessionDidClear] {
            chatObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { note in
                guard let sid = note.object as? String else { return }
                MainActor.assumeIsolated {
                    for session in sessions.values where session.chatKey == sid {
                        endSession(session, label: "chat-gone", dismissUI: true)
                    }
                }
            })
        }
    }

    /// The full-screen player's "floating window" button: the same session
    /// (and AVPlayer) continues in a floating window of its chat. The caller
    /// dismisses the full-screen player. False when it cannot float.
    static func moveToFloatingWindow(mediaId: String, aspect: CGFloat?) -> Bool {
        guard let session = sessions[mediaId], session.mediaType == .video else { return false }
        let store = FloatingWindowStore.shared
        guard FloatingWindowSettings.isEnabled,
              let key = session.chatKey ?? store.activeSessionKey else { return false }
        session.floatingHandoff = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard sessions[mediaId] != nil else { return }
            let content = floatingVideoContent(for: session, aspect: aspect)
            if let windowId = store.open(content, sessionKey: key) {
                session.presenter = FloatingPlayerPresenter(windowId)
            } else {
                // The modal is already gone and no window came: end it.
                endSession(session, label: "float-failed", dismissUI: false)
            }
        }
        return true
    }

    // MARK: - UI Presentation

    private static func floatingVideoContent(for session: PlayerSession, aspect: CGFloat?) -> FloatingVideoContent {
        let id = session.id
        return FloatingVideoContent(mediaId: id, title: session.fileURL.lastPathComponent, aspect: aspect,
                                    onClose: { PlayerOffloadBridge.cleanupSession(id) })
    }

    /// A floating window of the calling chat; shown now if that chat is on
    /// screen, otherwise when the user opens it. False: present modally.
    private static func presentFloatingVideo(for session: PlayerSession, aspect: CGFloat?) -> Bool {
        guard let key = session.chatKey, FloatingWindowSettings.isEnabled,
              let windowId = FloatingWindowStore.shared.open(floatingVideoContent(for: session, aspect: aspect),
                                                             sessionKey: key) else { return false }
        session.presenter = FloatingPlayerPresenter(windowId)
        return true
    }

    private static func presentFloatingAudio(for session: PlayerSession) -> Bool {
        let id = session.id
        let content = FloatingAudioContent(fileURL: session.fileURL,
                                           onClose: { PlayerOffloadBridge.cleanupSession(id) })
        guard let key = session.chatKey, FloatingWindowSettings.isEnabled,
              let windowId = FloatingWindowStore.shared.open(content, sessionKey: key) else { return false }
        session.presenter = FloatingPlayerPresenter(windowId)
        return true
    }

    private static func presentAudioUI(for session: PlayerSession) {
        guard let topVC = topViewController() else { return }

        let view = MinisAudioPreviewView(fileURL: session.fileURL)
        let hostingVC = UIHostingController(rootView: view)
        hostingVC.modalPresentationStyle = .pageSheet
        if let sheet = hostingVC.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }

        session.presenter = ModalPlayerPresenter(hostingVC)
        topVC.present(hostingVC, animated: true)
    }

    private static func presentVideoUI(for session: PlayerSession) {
        guard let topVC = topViewController() else { return }
        guard let player = session.videoPlayer else { return }

        let view = MinisVideoFullscreenPlayer(fileURL: session.fileURL, externalPlayer: player)
        let hostingVC = ModalPlayerHostingController(rootView: view)
        hostingVC.modalPresentationStyle = .overFullScreen
        hostingVC.modalTransitionStyle = .crossDissolve

        let presenter = ModalPlayerPresenter(hostingVC)
        session.presenter = presenter
        // [FEAT-261108-03] Closed by the user: end the session as `stop`
        // would (its UI is already gone). Not after a move into a floating
        // window, and not when stop / a deleted chat ended it first (it has
        // left `sessions` by then).
        let id = session.id
        hostingVC.onDismissed = { [weak presenter] in
            guard let current = sessions[id], !current.floatingHandoff,
                  let presenter, current.presenter === presenter else { return }
            endSession(current, label: "modal-closed", dismissUI: false)
        }
        topVC.present(hostingVC, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return nil
        }
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        return topVC
    }

    // MARK: - Helpers

    private static func fourCCToString(_ code: FourCharCode) -> String {
        let chars: [Character] = [
            Character(UnicodeScalar((code >> 24) & 0xFF)!),
            Character(UnicodeScalar((code >> 16) & 0xFF)!),
            Character(UnicodeScalar((code >> 8)  & 0xFF)!),
            Character(UnicodeScalar( code        & 0xFF)!),
        ]
        return String(chars).trimmingCharacters(in: .whitespaces)
    }
}
