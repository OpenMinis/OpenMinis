import Foundation

// BEGIN SilentAudioWatchdog
/// [T-bka-audio-dead-watchdog] What to do about the keep-alive audio right now.
enum SilentAudioWatchdog {
    enum Action: Equatable {
        /// Nothing to do: not wanted, or really playing.
        case none
        /// Marked active but the engine is not running: tear down and restart.
        case restart
        /// Wanted but not started: run the normal evaluation.
        case evaluate
    }

    /// - wantsKeepAlive: backgrounded, sessions busy, background audio allowed
    ///   and not suspended for reply speech or media.
    /// - markedActive: our own flag (`silentAudioActive`).
    /// - engineRunning: what the engine reports (`AVAudioEngine.isRunning`).
    static func decide(wantsKeepAlive: Bool, markedActive: Bool, engineRunning: Bool) -> Action {
        guard wantsKeepAlive else { return .none }
        if markedActive { return engineRunning ? .none : .restart }
        return .evaluate
    }
}

/// [T-bka-audio-dead-expiry] What the finite UIKit background task's expiry
/// handler does.
enum BGTaskExpiryPolicy {
    enum Action: Equatable {
        /// A continued-processing task holds the app: end this task, keep running.
        case endOnly
        /// Keep-alive audio is really playing: take a fresh task, keep running.
        case rearm
        /// Nothing holds the app: stop the shell, end the task, resume in the
        /// foreground. The only safe answer - the system kills an app that is
        /// still holding a task when the time runs out.
        case suspend
    }

    /// - keepAliveConfigured: the settings allow background audio keep-alive.
    /// - silentAudioPlaying: the engine is running NOW. The setting alone is
    ///   not enough: with the audio dead, the "re-armed" task is granted only
    ///   the seconds that were left.
    static func decide(continuedTaskRunning: Bool, keepAliveConfigured: Bool, silentAudioPlaying: Bool) -> Action {
        if continuedTaskRunning { return .endOnly }
        if keepAliveConfigured && silentAudioPlaying { return .rearm }
        return .suspend
    }
}
// END SilentAudioWatchdog
