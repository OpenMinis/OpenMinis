import Foundation
import AVFoundation

/// The audio session as shared code sees it, on iOS and macOS.
///
/// iOS: forwards to `AudioSessionCoordinator` (which owns the shared
/// `AVAudioSession`) and to `AVAudioSession` for the few direct uses
/// (interruption notifications, microphone permission, dictation). Behavior is
/// exactly what calling them directly did.
///
/// macOS has no `AVAudioSession`: there is no category to set or session to
/// activate, so `begin` / `end` only record which intents are active, and the
/// interruption / route-change notifications are never posted. Microphone
/// permission goes through `AVAudioApplication` (macOS 14).
enum AudioSessionPlatform {
    #if os(iOS)
    typealias Intent = AudioSessionCoordinator.Intent
    #else
    /// Same cases as `AudioSessionCoordinator.Intent`.
    enum Intent: Int {
        case backgroundKeepAlive = 0
        case replyTTS = 1
        case mediaAttachment = 2
        case capture = 3
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var active: Set<Intent> = []
    #endif

    // MARK: Intents

    @MainActor
    static func begin(_ intent: Intent) {
        #if os(iOS)
        AudioSessionCoordinator.shared.begin(intent)
        #else
        lock.lock(); active.insert(intent); lock.unlock()
        #endif
    }

    /// Begins the intent and waits until the session is configured. macOS:
    /// nothing to wait for.
    @MainActor
    static func beginAndWait(_ intent: Intent, timeout: TimeInterval = 1.0) -> Bool {
        #if os(iOS)
        AudioSessionCoordinator.shared.beginAndWait(intent, timeout: timeout)
        #else
        begin(intent)
        return true
        #endif
    }

    @MainActor
    static func end(_ intent: Intent) {
        #if os(iOS)
        AudioSessionCoordinator.shared.end(intent)
        #else
        lock.lock(); active.remove(intent); lock.unlock()
        #endif
    }

    @MainActor
    static var isCapturing: Bool {
        #if os(iOS)
        AudioSessionCoordinator.shared.isCapturing
        #else
        lock.lock(); defer { lock.unlock() }
        return active.contains(.capture)
        #endif
    }

    /// The last error applying the session configuration. macOS: none.
    static var lastApplyError: Error? {
        #if os(iOS)
        AudioSessionCoordinator.lastApplyError
        #else
        nil
        #endif
    }

    /// Posted when a higher-priority intent took the session from reply TTS.
    static let replyTTSPreemptedNotification = Notification.Name("AudioSession.replyTTSPreempted")

    // MARK: External pause (another app's audio)

    /// "none", "hint" (secondary-audio hint) or "interruption". macOS: "none";
    /// other apps' audio never pauses ours there.
    @MainActor
    static var externalPauseKind: String {
        #if os(iOS)
        AudioSessionCoordinator.shared.externalPauseKind
        #else
        "none"
        #endif
    }

    @MainActor
    static func revalidateExternalPause(reason: String) -> Bool {
        #if os(iOS)
        AudioSessionCoordinator.shared.revalidateExternalPause(reason: reason)
        #else
        false
        #endif
    }

    @MainActor
    @discardableResult
    static func clearExternalPauseLatch(reason: String) -> Bool {
        #if os(iOS)
        AudioSessionCoordinator.shared.clearExternalPauseLatch(reason: reason)
        #else
        false
        #endif
    }

    // MARK: Interruptions and route changes

    enum Interruption {
        case began
        case ended(shouldResume: Bool)
    }

    #if os(iOS)
    static let interruptionNotification = AVAudioSession.interruptionNotification
    static let routeChangeNotification = AVAudioSession.routeChangeNotification
    #else
    /// Never posted on macOS.
    static let interruptionNotification = Notification.Name("MinisAudioSessionInterruption")
    /// Never posted on macOS.
    static let routeChangeNotification = Notification.Name("MinisAudioSessionRouteChange")
    #endif

    /// Reads an `interruptionNotification`'s type and resume option.
    static func interruption(_ note: Notification) -> Interruption? {
        #if os(iOS)
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        switch type {
        case .began: return .began
        case .ended:
            let opts = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map {
                AVAudioSession.InterruptionOptions(rawValue: $0)
            } ?? []
            return .ended(shouldResume: opts.contains(.shouldResume))
        @unknown default: return nil
        }
        #else
        return nil
        #endif
    }

    // MARK: Microphone permission

    enum RecordPermission { case granted, denied, undetermined }

    static var recordPermission: RecordPermission {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            return map(AVAudioApplication.shared.recordPermission)
        }
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return .granted
        case .denied: return .denied
        case .undetermined: return .undetermined
        @unknown default: return .undetermined
        }
        #else
        return map(AVAudioApplication.shared.recordPermission)
        #endif
    }

    @available(iOS 17.0, macOS 14.0, *)
    private static func map(_ p: AVAudioApplication.recordPermission) -> RecordPermission {
        switch p {
        case .granted: return .granted
        case .denied: return .denied
        case .undetermined: return .undetermined
        @unknown default: return .undetermined
        }
    }

    static func requestRecordPermission() async -> Bool {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        }
        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        #else
        return await AVAudioApplication.requestRecordPermission()
        #endif
    }

    // MARK: Dictation

    /// Configures the session for live dictation (record, measurement mode).
    /// macOS: nothing to configure.
    static func activateForDictation() throws {
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement)
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
    }

    static func deactivateAfterDictation() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
