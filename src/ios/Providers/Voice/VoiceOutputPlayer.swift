import Foundation
import AVFoundation

// MARK: - Voice-output preference (persisted)

enum VoiceOutputPreferences {
    private static let key = "voice.output.readRepliesAloud"
    private static let speedKey = "voice.output.speedMultiplier"

    /// Whether agent replies should be read aloud via TTS.
    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// The speed steps the floating speaker button cycles through.
    static let speedSteps: [Float] = [1.0, 1.25, 1.5, 2.0]

    /// Playback speed multiplier for read-replies TTS (applies to subsequently
    /// generated/queued utterances). Persisted so it survives across replies.
    static var speedMultiplier: Float {
        get {
            let v = UserDefaults.standard.object(forKey: speedKey) as? Float ?? 1.0
            return speedSteps.contains(v) ? v : 1.0
        }
        set { UserDefaults.standard.set(newValue, forKey: speedKey) }
    }

    private static let mutedKey = "voice.output.muted"

    /// Whether read-replies is temporarily muted (persisted so it survives restart).
    static var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }

    private static let offXKey = "voiceCapsule.anchorOffset.dx"
    private static let offYKey = "voiceCapsule.anchorOffset.dy"

    /// Last dragged offset of the floating capsule RELATIVE to its default
    /// bottom-trailing resting corner. Window-size independent: the capsule
    /// keeps its distance from the anchor corner across rotation / iPad Stage
    /// Manager window resizes. (The previous scheme persisted an ABSOLUTE
    /// window-coordinate center, which landed mid-content once the window
    /// shrank.) nil = never dragged → default resting corner.
    static var capsuleAnchorOffset: CGSize? {
        get {
            let d = UserDefaults.standard
            guard d.object(forKey: offXKey) != nil, d.object(forKey: offYKey) != nil else { return nil }
            return CGSize(width: d.double(forKey: offXKey), height: d.double(forKey: offYKey))
        }
        set {
            let d = UserDefaults.standard
            if let o = newValue {
                d.set(Double(o.width), forKey: offXKey)
                d.set(Double(o.height), forKey: offYKey)
            } else {
                d.removeObject(forKey: offXKey)
                d.removeObject(forKey: offYKey)
                d.removeObject(forKey: windowHKey)
            }
        }
    }

    private static let windowHKey = "voiceCapsule.anchorOffset.windowH"

    /// [GH#399] Height of the window `capsuleAnchorOffset` was saved in. nil for
    /// offsets written before this key existed. Lets restore tell "this offset
    /// was bad where it was saved" (discard) from "the window changed since"
    /// (clamp, keep the user's position).
    static var capsuleAnchorWindowHeight: CGFloat? {
        get {
            let d = UserDefaults.standard
            guard d.object(forKey: windowHKey) != nil else { return nil }
            return CGFloat(d.double(forKey: windowHKey))
        }
        set {
            if let h = newValue { UserDefaults.standard.set(Double(h), forKey: windowHKey) }
            else { UserDefaults.standard.removeObject(forKey: windowHKey) }
        }
    }

    /// [T-readaloud-volume] The one read-aloud volume, applied to BOTH playback
    /// paths: the System voice's live utterances and this player's
    /// AVAudioPlayer (cloud models, and System voices rendered to WAV). See
    /// ReadAloudVolume.
    static var readAloudVolume: Float {
        get { ReadAloudVolume.read(UserDefaults.standard) }
        set { ReadAloudVolume.write(newValue, to: UserDefaults.standard) }
    }
}

// BEGIN ReadAloudVolume
/// [T-readaloud-volume] Read-aloud volume, 0...2, default 1.0 (= the behaviour
/// before the slider existed).
///
/// It is a GAIN on this app's own speech signal, which the system then scales by
/// the single media volume every app shares. Up to 1.0 the player's own volume
/// does it. [T-readaloud-boost] Above 1.0 (the slider goes to 200%) the player
/// cannot go: AVAudioPlayer and AVSpeechUtterance both stop at 1.0. The part
/// above is applied to the samples before they are played
/// (`ReadAloudBoost`), with a soft limiter so loud passages are rounded off
/// rather than clipped. (Other apps' audio is already ducked while reading
/// aloud: the replyTTS session profile carries `.duckOthers`.)
///
/// Stored under the existing "speechVolume" key, which the System voice already
/// read and the Settings > Enhanced Background > Speech > Volume slider (and the
/// `speech.volume` config path) already wrote - one value, so a user's earlier
/// choice carries over and the two controls never disagree or multiply.
/// Read through NSNumber: `as? Float` on a value stored as a Double (e.g. by a
/// config write) fails and silently fell back to 1.0.
enum ReadAloudVolume {
    static let key = "speechVolume"
    static let defaultValue: Float = 1.0
    /// 200%. A value stored by an older build (0...1) reads as it was.
    static let maxValue: Float = 2.0

    /// 0...2; NaN / infinity fall back to the default.
    static func clamp(_ v: Float) -> Float {
        guard v.isFinite else { return defaultValue }
        return min(maxValue, max(0, v))
    }

    /// The part a player's (or an utterance's) own `volume` carries: 0...1.
    static func playerVolume(_ v: Float) -> Float {
        min(1, clamp(v))
    }

    /// The part applied to the samples: 1 (nothing to do) up to 2.
    static func boostGain(_ v: Float) -> Float {
        max(1, clamp(v))
    }

    static func read(_ defaults: UserDefaults) -> Float {
        guard let n = defaults.object(forKey: key) as? NSNumber else { return defaultValue }
        return clamp(n.floatValue)
    }

    static func write(_ v: Float, to defaults: UserDefaults) {
        defaults.set(clamp(v), forKey: key)
    }

    /// Whole percent for the slider's label / accessibility value.
    static func percent(_ v: Float) -> Int {
        Int((clamp(v) * 100).rounded())
    }
}
// END ReadAloudVolume

// BEGIN ReadAloudBoost
/// [T-readaloud-boost] Read-aloud louder than 100%: the samples themselves are
/// amplified, since no player volume goes above 1.0.
///
/// A plain multiply would clip every peak that passes full scale, which is
/// heard as crackle. So the gain is followed by a soft limiter: below the knee
/// the signal is exactly `gain x sample`; above it the excess is folded into
/// the remaining headroom with tanh, approaching but never reaching full
/// scale. Speech synthesised by TTS models peaks well below full scale most
/// of the time, so most of it gets the full gain and only the loudest
/// syllables are rounded.
enum ReadAloudBoost {
    /// Where the limiter starts to bend, as a fraction of full scale.
    static let knee: Float = 0.8

    /// One sample through gain and limiter. Always within -1...1.
    static func shaped(_ sample: Float, gain: Float) -> Float {
        let x = sample * gain
        let magnitude = abs(x)
        guard magnitude > knee else { return x }
        let headroom = 1 - knee
        let folded = knee + headroom * tanh((magnitude - knee) / headroom)
        return x < 0 ? -folded : folded
    }

    /// `audio` (any format AVAudioFile reads: WAV, MP3, AAC...) amplified by
    /// `gain`, as 16-bit WAV at the same sample rate and channel count. `nil`
    /// when nothing is to be done (gain <= 1) or the audio cannot be decoded -
    /// the caller then plays the original, at 100%.
    static func amplified(_ audio: Data, gain: Float) -> Data? {
        guard gain > 1.0001 else { return nil }
        let directory = FileManager.default.temporaryDirectory
        let stem = "readaloud-boost-\(UUID().uuidString)"
        let source = directory.appendingPathComponent(stem + ".in")
        let target = directory.appendingPathComponent(stem + ".wav")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }
        do {
            try audio.write(to: source)
            let input = try AVAudioFile(forReading: source)
            let format = input.processingFormat          // deinterleaved Float32
            let frames = AVAudioFrameCount(input.length)
            guard frames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            try input.read(into: buffer)
            guard let channels = buffer.floatChannelData else { return nil }
            for channel in 0..<Int(format.channelCount) {
                let samples = channels[channel]
                for i in 0..<Int(buffer.frameLength) {
                    samples[i] = shaped(samples[i], gain: gain)
                }
            }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            // Scoped so the file is closed (its header finalised) before it
            // is read back.
            do {
                let output = try AVAudioFile(forWriting: target, settings: settings,
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
                try output.write(from: buffer)
            }
            return try Data(contentsOf: target)
        } catch {
            return nil
        }
    }
}
// END ReadAloudBoost

// MARK: - VoiceOutputPlayer
//
// Ordered, streaming TTS queue for reading replies aloud with a CONFIGURED cloud
// voice model (Groq/MiniMax/Doubao/…). Text units (sentences / titles / tool
// announcements) are enqueued in order; audio is generated ahead of time
// (pipelined, up to `maxPrefetch` concurrent synthesize requests) but PLAYED
// strictly in enqueue order, so playback stays gapless and correctly sequenced.
//
// The offline System provider is NOT handled here — the AIChatViewModel keeps its
// existing AVSpeechSynthesizer path for System (it already carries voice/rate/
// pitch/volume + background keep-alive). This player is the cloud-model path.

@MainActor
final class VoiceOutputPlayer: NSObject, ObservableObject {

    static let shared = VoiceOutputPlayer()

    @Published private(set) var isPlaying = false
    /// True while a cloud TTS network synthesis is in flight with nothing yet
    /// playing — drives the "…" loading animation on the speaker control so the
    /// user knows audio is being generated (not stuck).
    @Published private(set) var isSynthesizing = false
    /// Display name of the model that LAST successfully synthesized — set when a
    /// fail-over picks a different group member, so the speech control's capsule
    /// can show the model that's actually producing audio. nil = use the resolved
    /// default label.
    @Published private(set) var activeModelLabel: String?
    /// Bumped each time a unit fully fails (all candidates exhausted) — the speech
    /// control observes it to flash the speaker icon red for a few seconds.
    @Published private(set) var synthFailureTick = 0

    /// One ordered fail-over candidate.
    struct Candidate {
        let key: String          // ModelEntry.id (stable identity for stickiness)
        let modelId: String?
        /// [T-ios-tts-voice-never-sent] The voice to synthesize with — the SAME
        /// `ModelEntry.model.id` as `modelId`, because model entries double as
        /// voices in this architecture (see the note in `VoiceProviderTemplate`:
        /// the Azure catalog is a list of voice names, not models).
        ///
        /// Carried as its own field so it can be handed to `VoiceOutputRequest`
        /// as `voice:`. It used to travel only as `model:`, which meant every
        /// vendor that reads `request.voice` FIRST — Azure (`?? default`),
        /// Xunfei, Gemini, and the base-class OpenAI-compatible body — saw nil
        /// and silently fell back to its default voice. Azure's default is
        /// `zh-CN-XiaoxiaoNeural`, a female voice: exactly the reported
        /// "every voice tests fine but playback is always the default woman".
        let voiceId: String?
        let label: String
        let provider: any VoiceOutputCapable
        /// The entry's model, so providers can route by its catalog voice role.
        /// [T-openrouter-voice-catalog]
        var resolvedModel: LLMModel? = nil
    }
    /// STICKY cursor: the ModelEntry.id we're currently synthesizing with. Persists
    /// across units (and the whole reply) until that model fails, then advances.
    private var stickyCandidateKey: String?

    /// Recompute `isSynthesizing`: a unit is generating (task running, no audio
    /// yet) AND nothing is currently playing (so it reads as "loading", not as a
    /// background prefetch behind active playback).
    private func refreshSynthesizingState() {
        let generating = queue.contains { $0.task != nil && $0.audio == nil && !$0.failed }
        let next = generating && player == nil
        if next != isSynthesizing { isSynthesizing = next }
    }

    private let logger = AppLogger(category: "VoiceOutput")
    private var player: AVAudioPlayer?

    /// One queued unit: its order index, source text, and (once generated) audio.
    /// `ownerSessionId` records which chat session (or manual read-aloud source)
    /// enqueued it, so `stopSession` can clear ONE session's units without
    /// touching other concurrent sessions' queued speech.
    private final class Unit {
        let seq: Int
        let text: String
        let ownerSessionId: String
        var audio: Data?          // nil until synthesize completes
        var failed = false        // synthesize errored → skip on playback
        var task: Task<Void, Never>?
        init(seq: Int, text: String, ownerSessionId: String) {
            self.seq = seq; self.text = text; self.ownerSessionId = ownerSessionId
        }
    }

    private var queue: [Unit] = []      // pending + generating, in order
    private var nextSeq = 0
    private var playingSeq = -1         // seq currently playing (-1 = idle)
    /// Owner session of the unit currently playing (nil = idle).
    private var playingSessionId: String?

    /// Owner id used by non-session read-aloud entry points (long-press menu,
    /// markdown preview) — never collides with a real session id.
    static let manualOwnerId = "__manual__"

    // MARK: - Dynamic TTS window measurement
    // Exponentially-smoothed estimates from completed synth+play cycles, used to
    // recommend how many characters the next batch should accumulate so audio
    // never under-runs (next batch's audio ≥ time to synthesize it) but batches
    // aren't so large they risk a synth timeout.
    /// Seconds of AUDIO produced per source character (e.g. ~0.18 s/char for CJK).
    private var secPerChar: Double = 0.18
    /// Seconds of SYNTHESIS time per source character (network + model).
    private var synthSecPerChar: Double = 0.05
    /// Fixed synthesis latency per request (s) — connection + model warmup.
    private var synthLatency: Double = 0.6
    /// Safety factor (<1) applied to the computed minimum so accumulation stays
    /// slightly ahead of consumption instead of exactly matching it.
    private static let windowSafety: Double = 0.8
    /// Hard ceiling on a single batch's character count (avoid synth timeouts).
    static let maxBatchChars = 220
    /// Floor so we never recommend a uselessly tiny batch.
    static let minBatchChars = 8
    /// Retry the SAME text this many times before falling back to splitting it.
    static let synthRetriesSameText = 2
    /// Backoff between retries (seconds), grows per attempt.
    static let synthRetryBackoff = 0.4
    /// Sub-chunk size when a too-long / rejected batch is split for a final retry.
    static let synthSplitChunkChars = 60
    /// Max concurrent synthesize requests running ahead of playback.
    private static let maxPrefetch = 2

    // MARK: - Dynamic window

    /// Update the smoothed per-char audio / synth estimates from one cycle.
    private func recordSynthMetrics(chars: Int, synthTime: Double, wav: Data) {
        guard chars > 0 else { return }
        let audioDur = Self.wavDuration(wav)
        guard audioDur > 0.05, synthTime > 0.01 else { return }
        let a = 0.3   // smoothing
        secPerChar      += (audioDur / Double(chars)  - secPerChar)      * a
        synthSecPerChar += (synthTime / Double(chars) - synthSecPerChar) * a
        // Latency ≈ synthTime minus the per-char portion (floored at 0).
        let perCharPart = synthSecPerChar * Double(chars)
        synthLatency    += (max(0, synthTime - perCharPart) - synthLatency) * a
    }

    /// How many seconds of generated-but-not-yet-played audio are buffered now
    /// (the front unit's remaining time + all ready units behind it).
    private var bufferedAudioSeconds: Double {
        var total = 0.0
        if let p = player { total += max(0, p.duration - p.currentTime) }
        for u in queue where u.audio != nil && !u.failed {
            total += Self.wavDuration(u.audio!)
        }
        return total
    }

    /// Recommended minimum characters for the NEXT batch so audio doesn't
    /// under-run. Base requirement (no buffer): enough chars that the batch's
    /// audio duration covers the time to synthesize it —
    ///   N·secPerChar ≥ synthLatency + N·synthSecPerChar
    ///   ⇒ N ≥ synthLatency / (secPerChar − synthSecPerChar)
    /// Then ×0.8 (don't over-accumulate). When there's ALREADY buffered audio
    /// (mid/late reply), we can afford to wait for a LONGER, more coherent batch —
    /// grow the minimum proportionally to the buffer, capped at maxBatchChars.
    var recommendedMinChars: Int {
        let denom = max(0.02, secPerChar - synthSecPerChar)
        let base = (synthLatency / denom) * Self.windowSafety
        // Buffer headroom in seconds → extra chars we can wait to coalesce.
        let headroomChars = (bufferedAudioSeconds / max(0.01, secPerChar)) * Self.windowSafety
        let n = Int((base + headroomChars).rounded())
        return max(Self.minBatchChars, min(Self.maxBatchChars, n))
    }

    /// Whether the queue currently has any audio playing/ready (used by the caller
    /// to apply the "speak the first batch ASAP" rule when idle).
    var hasPendingAudio: Bool {
        player != nil || queue.contains { $0.audio != nil && !$0.failed }
    }

    private static func wavDuration(_ wav: Data) -> Double {
        guard wav.count > 44 else { return 0 }
        let byteRate = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) }
        let rate = UInt32(littleEndian: byteRate)
        guard rate > 0 else { return 0 }
        return Double(wav.count - 44) / Double(rate)
    }

    // MARK: - Public API

    /// Enqueue a text unit to be read aloud via the configured cloud TTS model.
    /// No-op when read-aloud is off or the text is blank. Order is preserved.
    /// `sessionId` tags the unit's owner so `stopSession` can clear one
    /// session's speech without touching concurrent sessions'.
    /// `ignoreGlobalSwitch`: [T-shortcut-speech-mode] the caller has already
    /// decided this unit may play although Read Replies is off (a Shortcut run
    /// set to read aloud). Mute and capture were checked by that caller.
    func enqueue(_ text: String, sessionId: String, ignoreGlobalSwitch: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ignoreGlobalSwitch || VoiceOutputPreferences.isEnabled, !trimmed.isEmpty else { return }

        // [T-tts-auto-read-silent] A new reading starting under a pause left over
        // from before it. Nothing else re-checks that pause for automatic reply
        // read-aloud, so without this every later reply stayed silent.
        if isPaused && queue.isEmpty && player == nil {
            liftStalePauseForNewReading()
        }

        let unit = Unit(seq: nextSeq, text: trimmed, ownerSessionId: sessionId); nextSeq += 1
        queue.append(unit)
        VoiceLog.log(String(format: "TTS enqueue #%d owner=%@ chars=%d queue=%d buffered=%.2fs paused=%@ est[sec/ch=%.3f synth/ch=%.3f lat=%.2f minChars=%d] \"%@\"",
            unit.seq, String(sessionId.prefix(8)), trimmed.count, queue.count, bufferedAudioSeconds,
            pauseStateLabel, secPerChar, synthSecPerChar, synthLatency, recommendedMinChars,
            String(trimmed.prefix(30))))
        pumpPrefetch()
        pumpPlayback()
        // [T-tts-auto-read-silent] Held by outside audio: say so in the UI. The
        // coordinator only mirrors the pause at the moment it latches, and only
        // while something was being read, so a pause latched while idle left the
        // capsule showing "reading" with nothing audible and no resume button.
        if isPaused && AudioSessionPlatform.externalPauseKind != "none" {
            VoiceOutputState.shared.reflectExternalPause(true)
        }
    }

    /// "no", "user", "external-hint" or "external-interruption", for logs.
    private var pauseStateLabel: String {
        guard isPaused else { return "no" }
        let kind = AudioSessionPlatform.externalPauseKind
        return kind == "none" ? "user" : "external-\(kind)"
    }

    /// [T-tts-auto-read-silent] Decide what a pause found at the start of a new
    /// reading still means. The queue is empty and nothing is playing, so the
    /// pause belongs to an earlier reading:
    /// - no external cause: a user pause whose units were all cleared since
    ///   (stopSession keeps `isPaused` when the playing unit was not the
    ///   stopped session's). The UI already shows "not paused" — drop it.
    /// - a secondary-audio hint: lift it if the hint is clear now (the matching
    ///   clear signal was missed); keep it if outside audio is still active.
    /// - an interruption: keep it; its `.ended` resumes, and the UI now shows
    ///   paused with a working resume button.
    private func liftStalePauseForNewReading() {
        let coordinator = AudioSessionPlatform.self
        let kind = coordinator.externalPauseKind
        switch kind {
        case "none":
            VoiceLog.log("TTS new reading — dropping a leftover pause (no outside audio, nothing queued)")
            isPaused = false
        case "hint":
            if coordinator.revalidateExternalPause(reason: "new reading") {
                VoiceLog.log("TTS new reading — leftover external-audio pause lifted, hint is clear")
            } else {
                VoiceLog.log("TTS new reading — held: outside audio still asks us to stay silent (hint=1)")
            }
        default:
            VoiceLog.log("TTS new reading — held by an unfinished audio interruption")
        }
        // Log the hold once for this reading, not once per process.
        loggedPauseHold = false
    }

    /// [T-tts-auto-read-silent] While queued audio is held by a hint-based
    /// pause, re-check the live hint every few seconds: iOS does not promise
    /// the notification that would lift it.
    private var holdRecheckTimer: Timer?
    private static let holdRecheckInterval: TimeInterval = 2

    private func scheduleHoldRecheck() {
        guard holdRecheckTimer == nil else { return }
        holdRecheckTimer = Timer.scheduledTimer(withTimeInterval: Self.holdRecheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.holdRecheckTick() }
        }
    }

    private func holdRecheckTick() {
        let coordinator = AudioSessionPlatform.self
        guard isPaused, !queue.isEmpty, coordinator.externalPauseKind == "hint" else {
            holdRecheckTimer?.invalidate()
            holdRecheckTimer = nil
            return
        }
        if coordinator.revalidateExternalPause(reason: "held-audio recheck") {
            VoiceLog.log("TTS held audio released — outside audio ended without a signal (queue=\(queue.count))")
            holdRecheckTimer?.invalidate()
            holdRecheckTimer = nil
        }
    }

    /// Sanitize, split into speech-sized segments using the streaming segmenter,
    /// and enqueue each segment. Used by long-press "Read Aloud" / markdown
    /// preview / "Read Selected" — same splitting as live streaming TTS.
    /// Non-session callers pass `VoiceOutputPlayer.manualOwnerId`.
    func enqueueSegmented(_ rawText: String, sessionId: String) {
        let sanitized = VoiceTextSanitizer.sanitize(rawText)
        guard !sanitized.isEmpty else { return }
        let segments = AIChatViewModel.splitIntoSpeechSegments(sanitized)
        for s in segments { enqueue(s, sessionId: sessionId) }
    }

    /// Stop everything: cancel in-flight synth, clear the queue, stop playback.
    func stopAll() {
        for u in queue { u.task?.cancel() }
        queue.removeAll()
        holdRecheckTimer?.invalidate()
        holdRecheckTimer = nil
        player?.stop()
        player = nil
        playingSeq = -1
        playingSessionId = nil
        isPlaying = false
        isPaused = false
        isSynthesizing = false
        releaseSessionIfSafe()
    }

    /// Clear ONE session's queued/synthesizing units. If the currently-playing
    /// unit belongs to that session, stop it and continue with the next unit
    /// from other sessions. Units owned by other sessions are untouched — this
    /// is what lets multiple concurrent chats share the queue without a new
    /// reply in one chat wiping another chat's pending speech.
    func stopSession(_ sessionId: String) {
        let owned = queue.filter { $0.ownerSessionId == sessionId }
        guard !owned.isEmpty || playingSessionId == sessionId else { return }
        for u in owned { u.task?.cancel() }
        queue.removeAll { $0.ownerSessionId == sessionId }
        VoiceLog.log("TTS stopSession owner=\(String(sessionId.prefix(8))) cleared=\(owned.count) remaining=\(queue.count) playingWasOurs=\(playingSessionId == sessionId) paused=\(pauseStateLabel)")
        if playingSessionId == sessionId {
            player?.stop()
            player = nil
            playingSeq = -1
            playingSessionId = nil
            isPaused = false
            pumpPlayback()   // continue with other sessions' queued content
        }
        refreshSynthesizingState()
        if queue.isEmpty && player == nil {
            isPlaying = false
            releaseSessionIfSafe()
        }
    }

    /// Clear the sticky fail-over cursor + active-model label. Call when the user
    /// MANUALLY changes the voice output selection so the capsule reflects the new
    /// choice instead of a stale failed-over model.
    func resetActiveModel() {
        stickyCandidateKey = nil
        activeModelLabel = nil
    }

    @Published private(set) var isPaused = false

    /// Apply a new playback rate to the CURRENTLY-playing cloud audio immediately
    /// (real-time speed change). New units pick it up from VoiceOutputPreferences.
    func setRate(_ rate: Float) {
        player?.enableRate = true
        player?.rate = rate
    }

    /// [T-readaloud-volume] Apply the read-aloud volume to the CURRENTLY-playing
    /// audio immediately; new units read it from VoiceOutputPreferences.
    /// [T-readaloud-boost] The part above 100% is in the samples, which were
    /// prepared when the unit started: a move between 100% and 200% is heard
    /// from the next sentence on.
    func setVolume(_ volume: Float) {
        player?.volume = ReadAloudVolume.playerVolume(volume)
    }

    /// Pause the currently-playing cloud audio (queue keeps filling in background).
    /// Sets `isPaused` even when there's no live `player` yet — an external
    /// recording can silence/stop our AVAudioPlayer BEFORE the pause signal
    /// arrives, and we still need `isPaused` latched so `pumpPlayback` won't
    /// start the next queued unit under the recorder, and so `resume()` knows to
    /// pick the queue back up. Playback stays gated on `!isPaused` in
    /// `pumpPlayback`.
    func pause() {
        if let p = player, p.isPlaying { p.pause() }
        isPaused = true
        loggedPauseHold = false
    }

    /// Resume paused cloud audio. Resumes the live player if one is paused, and
    /// ALWAYS kicks the pump so a queue that drained its player while paused
    /// (external recording stopped our AVAudioPlayer) starts its next unit.
    func resume() {
        // A resume is a user or coordinator decision to play again, so any
        // external-audio latch is stale from here on. Clearing it also re-arms
        // the coordinator: its pause path is idempotent on that latch and would
        // otherwise ignore the next real interruption.
        AudioSessionPlatform.clearExternalPauseLatch(reason: "resume")
        guard isPaused else { return }
        isPaused = false
        loggedPauseHold = false
        if let p = player { p.play() } else { pumpPlayback() }
    }

    /// [T-tts-external-pause-stuck] Explicit read-aloud (long-press "read reply",
    /// "read all", "read selection") must start playing even if an earlier
    /// external-audio pause was never lifted. Call before enqueueing.
    func clearPauseForExplicitReadAloud() {
        let hadLatch = AudioSessionPlatform.clearExternalPauseLatch(reason: "explicit read-aloud")
        guard isPaused || hadLatch else { return }
        VoiceLog.log("TTS explicit read-aloud — clearing latched pause (isPaused=\(isPaused) externalLatch=\(hadLatch))")
        resume()
    }

    /// Logs once per pause that ready audio is being held, so a "spins but never
    /// speaks" report shows the cause in the log.
    private var loggedPauseHold = false
    /// The unit whose stalled player was already logged.
    private var loggedStallSeq = -1

    /// The cloud TTS queue has drained — end the reply-TTS intent. The coordinator
    /// then re-applies the next-highest intent's profile (e.g. capture, keep-alive)
    /// or deactivates the session. No need to guard on capture here: the coordinator
    /// won't deactivate a session a higher-priority intent still owns.
    private func releaseSessionIfSafe() {
        AudioSessionPlatform.end(.replyTTS)
    }

    // MARK: - Pipeline

    /// Start synthesize for the earliest not-yet-generated units, up to maxPrefetch.
    private func pumpPrefetch() {
        let inFlight = queue.filter { $0.task != nil && $0.audio == nil && !$0.failed }.count
        var slots = Self.maxPrefetch - inFlight
        guard slots > 0 else { return }

        // Ordered fail-over candidates from the configured output group (override
        // first, then each usable group member). System voices are INCLUDED now —
        // SystemVoiceProvider.synthesize() returns a valid WAV, so a System candidate
        // plays through the same AVAudioPlayer path as any cloud model, which makes
        // mixed groups (e.g. [Doubao, System]) fail over cloud→System correctly.
        var candidates: [Candidate] =
            VoiceProviderResolver.resolvedOutputCandidates().compactMap { entry in
                guard let p = VoiceProviderResolver.outputProvider(for: entry) else { return nil }
                return Candidate(key: entry.id, modelId: entry.model.id,
                                 voiceId: entry.model.id,
                                 label: entry.model.displayName, provider: p,
                                 resolvedModel: entry.model)
            }
        guard !candidates.isEmpty else { return }
        // STICKY fail-over (mirrors the agent loop): once we've moved to a model,
        // keep using it for subsequent units — only advance when IT fails. We
        // realize this by moving the currently-active candidate to the FRONT, so
        // synthWithFailover tries it first and only walks forward on its failure.
        if let active = stickyCandidateKey,
           let i = candidates.firstIndex(where: { $0.key == active }), i > 0 {
            let c = candidates.remove(at: i)
            candidates.insert(c, at: 0)
        }
        // Drop a stale active label if the active model is no longer a candidate.
        if let active = stickyCandidateKey, !candidates.contains(where: { $0.key == active }) {
            stickyCandidateKey = nil
            activeModelLabel = nil
        }

        for unit in queue where unit.task == nil && unit.audio == nil && !unit.failed {
            guard slots > 0 else { break }
            slots -= 1
            let charCount = unit.text.count
            let seq = unit.seq
            unit.task = Task { [weak self] in
                guard let self else { return }
                let t0 = DispatchTime.now()
                do {
                    // Synthesize at 1× always; speed is applied at PLAYBACK via
                    // AVAudioPlayer.rate. Fails over across group models: each model
                    // gets same-text retries + a split fallback before the next.
                    let (data, used) = try await Self.synthWithFailover(
                        text: unit.text, candidates: candidates, seq: seq)
                    if Task.isCancelled { return }
                    let synthTime = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
                    await MainActor.run {
                        unit.audio = data
                        // Stick to the model that just worked; surface it on the capsule.
                        if self.stickyCandidateKey != used.key {
                            self.stickyCandidateKey = used.key
                            self.activeModelLabel = used.label
                            VoiceLog.log("TTS active model → \(used.label)")
                        }
                        self.recordSynthMetrics(chars: charCount, synthTime: synthTime, wav: data)
                        VoiceLog.log("TTS synth done #\(seq): \(data.count) bytes in \(String(format: "%.2f", synthTime))s")
                        self.pumpPlayback()
                        self.pumpPrefetch()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    await MainActor.run {
                        // All retries + split fallback exhausted — give up on THIS
                        // unit (mark failed so playback skips it and continues with
                        // the next), and tell the user some content can't be read.
                        unit.failed = true
                        self.synthFailureTick &+= 1   // flash the control red
                        self.logger.error("TTS synth failed #\(seq): \(error.localizedDescription)")
                        VoiceLog.log("TTS synth FAILED #\(seq) after all retries + split: \(error.localizedDescription)")
                        MinisToast.show(AppLocalized("Voice synthesis failed — some content may not be read aloud."),
                                        systemImage: "exclamationmark.triangle.fill")
                        self.pumpPlayback()
                        self.pumpPrefetch()
                    }
                }
            }
        }
        refreshSynthesizingState()
    }

    // MARK: - Synthesis with retry / split fallback

    /// Fail over across Model-Group TTS candidates: try each model's
    /// `synthWithRetry` (same-text retries + split) in order; return the first
    /// success. Throws only when EVERY candidate has been exhausted — that's the
    /// only case the caller surfaces a failure toast to the user.
    nonisolated private static func synthWithFailover(
        text: String, candidates: [Candidate], seq: Int
    ) async throws -> (Data, Candidate) {
        var lastError: Error?
        for (i, c) in candidates.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            do {
                let data = try await synthWithRetry(text: text, model: c.modelId, voice: c.voiceId, resolvedModel: c.resolvedModel, provider: c.provider, seq: seq)
                if i > 0 { VoiceLog.log("TTS #\(seq): succeeded on fail-over model \(i + 1)/\(candidates.count) (\(c.label))") }
                return (data, c)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if i + 1 < candidates.count {
                    VoiceLog.log("TTS #\(seq): model \(i + 1)/\(candidates.count) (\(c.label)) failed — failing over to next")
                }
            }
        }
        throw lastError ?? VoiceProviderError.parseError("All TTS candidates failed")
    }

    /// Synthesize `text`, retrying the SAME text `synthRetriesSameText` times with
    /// backoff; if it still fails, SPLIT the text into smaller sentence chunks and
    /// synthesize+concatenate those (a too-long / partially-rejected batch often
    /// succeeds in smaller pieces). Throws only if even the split fallback fails.
    ///
    /// [T-ios-tts-voice-never-sent] `voice` is passed through to every
    /// `VoiceOutputRequest` built here. Both construction sites must set it —
    /// the chunked fallback below is a real playback path, not a diagnostic
    /// one, so omitting it there would keep the default-voice bug alive for any
    /// reply long enough to be split.
    nonisolated private static func synthWithRetry(
        text: String, model: String?, voice: String?, resolvedModel: LLMModel? = nil,
        provider: any VoiceOutputCapable, seq: Int
    ) async throws -> Data {
        var lastError: Error?
        // Phase 1: retry the same text.
        for attempt in 0...synthRetriesSameText {
            if Task.isCancelled { throw CancellationError() }
            do {
                return try await provider.synthesize(VoiceOutputRequest(input: text, model: model, voice: voice, resolvedModel: resolvedModel))
            } catch {
                lastError = error
                VoiceLog.log("TTS synth retry #\(seq) attempt \(attempt + 1)/\(synthRetriesSameText + 1) failed: \(error.localizedDescription)")
                let backoff = synthRetryBackoff * Double(attempt + 1)
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1e9))
            }
        }
        // Phase 2: split into smaller chunks and synthesize each, then concatenate.
        let chunks = splitForRetry(text)
        guard chunks.count > 1 else { throw lastError ?? VoiceProviderError.parseError("synth failed") }
        VoiceLog.log("TTS synth #\(seq): retrying as \(chunks.count) smaller chunks")
        var pieces: [Data] = []
        for (i, chunk) in chunks.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            var ok = false
            for attempt in 0...synthRetriesSameText {
                do {
                    let d = try await provider.synthesize(VoiceOutputRequest(input: chunk, model: model, voice: voice, resolvedModel: resolvedModel))
                    pieces.append(d); ok = true; break
                } catch {
                    lastError = error
                    VoiceLog.log("TTS synth #\(seq) chunk \(i + 1)/\(chunks.count) attempt \(attempt + 1) failed: \(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: UInt64(synthRetryBackoff * 1e9))
                }
            }
            guard ok else { throw lastError ?? VoiceProviderError.parseError("chunk synth failed") }
        }
        return concatWav(pieces)
    }

    /// Split text into ≤`synthSplitChunkChars` chunks on sentence/pause boundaries.
    nonisolated private static func splitForRetry(_ text: String) -> [String] {
        let enders: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "，", ",", "、", "\n"]
        var out: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if cur.count >= synthSplitChunkChars && enders.contains(ch) {
                out.append(cur); cur = ""
            }
        }
        if !cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(cur) }
        return out.isEmpty ? [text] : out
    }

    /// Concatenate multiple WAV blobs into one (uses the first header, sums data).
    /// Assumes identical format (same model → same 24 kHz/16-bit mono).
    nonisolated private static func concatWav(_ wavs: [Data]) -> Data {
        guard let first = wavs.first else { return Data() }
        guard wavs.count > 1 else { return first }
        var pcm = Data()
        for w in wavs where w.count > 44 { pcm.append(w.subdata(in: 44..<w.count)) }
        var out = first.subdata(in: 0..<44)   // reuse header, then fix sizes
        let dataSize = UInt32(pcm.count).littleEndian
        let riffSize = UInt32(36 + pcm.count).littleEndian
        out.replaceSubrange(4..<8, with: withUnsafeBytes(of: riffSize) { Data($0) })
        out.replaceSubrange(40..<44, with: withUnsafeBytes(of: dataSize) { Data($0) })
        out.append(pcm)
        return out
    }

    /// Play the front unit if it's ready and nothing is currently playing.
    private func pumpPlayback() {
        // Honor an external-audio pause: while paused (e.g. another app is
        // recording) we must NOT start the next queued unit, even though there
        // is no live `player` — otherwise a unit whose synthesis completes
        // mid-recording would start playing under the recorder. `resume()`
        // re-enters here when the pause lifts.
        guard !isPaused else {
            if !loggedPauseHold, let front = queue.first, front.audio != nil {
                loggedPauseHold = true
                VoiceLog.log("TTS hold #\(front.seq): playback paused (queue=\(queue.count) paused=\(pauseStateLabel))")
            }
            if !queue.isEmpty && AudioSessionPlatform.externalPauseKind == "hint" {
                scheduleHoldRecheck()
            }
            return
        }
        guard player == nil else {                     // already playing
            // [T-tts-auto-read-silent] A player that exists but is not playing
            // and not paused will never call back: log it once per unit.
            if let p = player, !p.isPlaying, loggedStallSeq != playingSeq {
                loggedStallSeq = playingSeq
                VoiceLog.log("TTS stall #\(playingSeq): player exists but is not playing (queue=\(queue.count))")
            }
            return
        }
        guard let front = queue.first else {           // queue drained
            if isPlaying { isPlaying = false }
            return
        }
        // Skip a failed front unit.
        if front.failed {
            queue.removeFirst()
            pumpPlayback()
            return
        }
        guard let audio = front.audio else { return }  // front not generated yet

        queue.removeFirst()
        playingSeq = front.seq
        playingSessionId = front.ownerSessionId
        do {
            try activatePlaybackSession()
            // [T-readaloud-boost] Above 100% the unit's samples are amplified
            // (soft-limited); the player's own volume carries the rest.
            let volume = VoiceOutputPreferences.readAloudVolume
            let boosted = ReadAloudBoost.amplified(audio, gain: ReadAloudVolume.boostGain(volume))
            let p = try AVAudioPlayer(data: boosted ?? audio)
            p.delegate = self
            // Real-time variable speed: rate is applied at PLAYBACK (not synthesis),
            // so changing speed takes effect on the CURRENTLY-playing audio.
            p.enableRate = true
            p.rate = VoiceOutputPreferences.speedMultiplier
            // [T-readaloud-volume] The read-aloud volume; setVolume() changes it
            // on the playing unit in real time.
            p.volume = ReadAloudVolume.playerVolume(volume)
            p.prepareToPlay()
            // A false return means no audio and no finish callback: holding
            // this player would stop the whole queue with nothing logged.
            guard p.play() else { throw VoiceProviderError.parseError("AVAudioPlayer.play() returned false") }
            player = p
            isPlaying = true
            VoiceLog.log(String(format: "TTS ▶︎ play #%d owner=%@ dur=%.2fs rate=%.2f volume=%.2f boost=%@ queueAhead=%d bufferedAfter=%.2fs",
                front.seq, String(front.ownerSessionId.prefix(8)), p.duration, p.rate, volume,
                boosted != nil ? "applied" : (volume > 1 ? "FAILED" : "none"), queue.count, bufferedAudioSeconds))
        } catch {
            logger.error("TTS play failed #\(front.seq): \(error.localizedDescription)")
            VoiceLog.log("TTS play FAILED #\(front.seq) owner=\(String(front.ownerSessionId.prefix(8))) bytes=\(audio.count): \(error.localizedDescription) — skipping")
            playingSeq = -1
            playingSessionId = nil
            pumpPlayback()                              // try next
        }
        pumpPrefetch()
    }

    private func activatePlaybackSession() throws {
        // Session is owned by AudioSessionCoordinator — declare the reply-TTS intent
        // (idempotent; AIChatViewModel.speak* already did). It applies the
        // `.playback/.spokenAudio/.duckOthers` profile.
        AudioSessionPlatform.begin(.replyTTS)
    }
}

extension VoiceOutputPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            // Only react if THIS player is still the current one — stopAll() or a
            // newly-started unit may have already replaced it.
            guard self.player === finished else { return }
            let finishedSeq = self.playingSeq
            self.player = nil
            self.playingSeq = -1
            self.playingSessionId = nil
            // Detect an UNDER-RUN: audio finished but the next unit isn't ready yet
            // (still generating) → a gap. Logged so the dynamic window can be tuned.
            let nextReady = self.queue.first?.audio != nil
            let generating = self.queue.contains { $0.task != nil && $0.audio == nil && !$0.failed }
            if !self.queue.isEmpty && !nextReady && generating {
                VoiceLog.log("TTS ⚠︎ UNDER-RUN after #\(finishedSeq): next unit not ready (queue=\(self.queue.count), still synthesizing)")
            } else {
                VoiceLog.log("TTS ■ finished #\(finishedSeq) (queue=\(self.queue.count) buffered=\(String(format: "%.2f", self.bufferedAudioSeconds))s)")
            }
            self.pumpPlayback()
            // Nothing left and nothing generating → release the session (guarded
            // so it never deactivates a recording session).
            if self.queue.isEmpty && self.player == nil && !generating {
                self.releaseSessionIfSafe()
            }
        }
    }

    /// [T-tts-auto-read-silent] Undecodable audio ends the unit without a
    /// finish callback; without this the queue stopped behind it, silently.
    nonisolated func audioPlayerDecodeErrorDidOccur(_ failed: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard self.player === failed else { return }
            VoiceLog.log("TTS decode error #\(self.playingSeq): \(error?.localizedDescription ?? "unknown") — skipping")
            self.player = nil
            self.playingSeq = -1
            self.playingSessionId = nil
            self.pumpPlayback()
            if self.queue.isEmpty && self.player == nil {
                self.releaseSessionIfSafe()
            }
        }
    }
}
