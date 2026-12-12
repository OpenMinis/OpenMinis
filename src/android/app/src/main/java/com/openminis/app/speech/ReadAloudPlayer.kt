package com.openminis.app.speech

import android.content.Context
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.os.SystemClock
import android.widget.Toast
import com.openminis.app.MinisApp
import com.openminis.app.R
import com.openminis.app.logging.AppLogger
import com.openminis.app.provider.voice.VoiceOutputRequest
import com.openminis.app.provider.voice.VoiceProviderFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume

/**
 * [T-android-provider-tts-readaloud] Read-aloud playback that routes through
 * the resolved Voice OUTPUT selection, falling back to the on-device engine.
 *
 * ## Why this exists
 * Read-aloud previously constructed a bare [TextToSpeechManager], so it always
 * used the on-device Android engine. The whole provider TTS stack —
 * `VoiceProvider.synthesize()` plus ~723 lines of vendor adapters (MiniMax,
 * Doubao, ElevenLabs, Azure, Gemini, Xunfei, …) — was reachable only from the
 * settings Quick Test sheet, so no provider voice was usable in chat.
 *
 * ## Routing
 * Each utterance asks [com.openminis.app.data.repository.ProviderRepository
 * .resolveVoiceOutputChoice] (added in the P0-1 commit) where to go:
 *  - System choice, no credentials, unsupported vendor, or ANY synthesis
 *    failure → [TextToSpeechManager] (the on-device engine).
 *  - Provider choice → `synthesize()` then play the returned bytes.
 *
 * Fallback is per-utterance and silent by design: a mid-reply network blip
 * degrades to the device voice rather than dropping the sentence.
 *
 * ## Ordering
 * Utterances go through a queue consumed by a single worker coroutine, so
 * sentence N+1 is played only after N finishes, in order. This is the Android
 * stand-in for iOS's `VoiceOutputPlayer` queue.
 *
 * [FIX-261104-09] Provider voices run as the iOS VoiceOutputPlayer does:
 *  - Pipeline: up to [TtsDynamicWindow.MAX_PREFETCH] units synthesize ahead
 *    of playback, and play strictly in enqueue order (a unit waits for the
 *    one before it). Before, a unit's request only went out after the
 *    previous one finished playing, so every boundary was a network round
 *    trip of silence (1-2 s on Azure, measured on a Pixel 6).
 *  - Dynamic window: streamed text ([appendText]) is batched by
 *    [TtsDynamicWindow] instead of one request per sentence: the first batch
 *    goes at once when idle, later ones wait for the recommended size, which
 *    grows with the buffered audio. [flush] sends the rest.
 *  - Failures: the same text is retried twice with growing backoff, then in
 *    60-character pieces; only then does the unit fall back to the system
 *    engine, as before.
 * The system engine path stays sentence by sentence.
 *
 * Text is sanitized via [VoiceTextSanitizer] before either path, so Markdown,
 * URLs and emoji are never pronounced.
 *
 * Not thread-safe beyond the channel; call from the main thread.
 */
class ReadAloudPlayer(context: Context) {

    private val appContext = context.applicationContext
    private val system = TextToSpeechManager().also { it.init(appContext) }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    /**
     * [FIX-261104-09] One queued text unit. [provider] is the voice resolved
     * when it was queued (null: the system engine). [audio] fills in when its
     * synthesis finishes; [failed] means every retry failed and it falls back
     * to the system engine.
     */
    private class SpeechUnit(
        val seq: Int,
        val text: String,
        val provider: Pair<com.openminis.app.data.model.ProviderInstance, com.openminis.app.data.model.ModelEntry>?,
    ) {
        var audio: List<File>? = null
        var audioSec = 0.0
        var failed = false
        var job: Job? = null
        val synthesizing: Boolean get() = job?.isActive == true && audio == null && !failed
    }

    /** Units in play order. Main-thread confined, like the rest of the queue state. */
    private val units = ArrayDeque<SpeechUnit>()
    private var nextSeq = 0

    /** Tells the worker a unit was queued or became playable. */
    private val wake = Channel<Unit>(Channel.CONFLATED)

    /** Streamed text waiting for the dynamic window, joined by [TtsDynamicWindow.appendSentence]. */
    private val windowPool = StringBuilder()
    private val estimator = TtsDynamicWindow.Estimator()

    /** True while a unit is playing (either engine). */
    private var playing = false

    /** True while provider audio plays; with [player] it gives the buffered seconds. */
    private var providerPlaying = false

    /** When the last provider unit finished, for the gap log. 0 = none yet in this run. */
    private var lastProviderEndAt = 0L

    private val audioDir by lazy { File(appContext.cacheDir, "readaloud").apply { mkdirs() } }
    private var worker: Job? = null

    /** Currently playing provider audio, if any — held so [stop] can cancel it. */
    private var player: MediaPlayer? = null

    /** [T-readaloud-volume-boost] Volume above 100 % on [player]'s session. */
    private var playerBoost: ReadAloudBoost? = null

    /**
     * [T-readaloud-volume-boost] The system engine plays on an audio session
     * of our own (KEY_PARAM_SESSION_ID), so the boost above 100 % can sit on
     * it. 0 when no session could be allocated: then no boost, as before.
     */
    private val systemSessionId: Int = runCatching {
        appContext.getSystemService(AudioManager::class.java).generateAudioSessionId()
    }.getOrDefault(0).coerceAtLeast(0)
    private val systemBoost = ReadAloudBoost(systemSessionId)

    /**
     * Completes the in-flight [playBytes] suspension when [stop] tears the
     * MediaPlayer down. Releasing the player means its completion/error
     * callbacks will never fire, so without this the worker coroutine would
     * wait forever and the queue would wedge.
     */
    private var playbackFinisher: (() -> Unit)? = null

    /**
     * [T-android-tts-broken-listener] Latched once the system engine misses a
     * completion callback. Some OEM engines speak fine but never deliver
     * UtteranceProgressListener events; without this every sentence waited out
     * its whole (>=10 s) budget and was then cut off mid-word.
     */
    @Volatile
    private var progressListenerBroken = false

    /** Utterances enqueued but not yet finished; drives [isSpeaking]. */
    private val pending = AtomicInteger(0)

    /**
     * [T-android-tts-player-registry] True when THIS player owns the capsule.
     *
     * Two players can be alive at once (the reply channel, and the selection
     * Read-Aloud player). Both used to write the shared
     * isSpeaking/isSynthesizing/activeModelLabel mirrors unconditionally, so a
     * background player's state flickered the capsule of the foreground one.
     * Only the registry's top may drive the UI.
     */
    private fun ownsCapsule(): Boolean = VoiceOutputState.isActivePlayer(this)

    private val _isSpeaking = MutableStateFlow(false)
    val isSpeaking: StateFlow<Boolean> = _isSpeaking.asStateFlow()

    /**
     * [FIX-261210-04] Speaking counts as work for the agent service's wake
     * lock: the next sentence is fetched while this one plays, and behind the
     * lock screen that needs the CPU. Without it the lock would go two
     * minutes after the reply ended and a long read-aloud could stall.
     */
    private fun setSpeaking(speaking: Boolean) {
        _isSpeaking.value = speaking
        com.openminis.app.service.SessionActivityTracker.setWakeWork(this, speaking)
    }

    /**
     * [T-readaloud-focus] Shared MAY_DUCK focus holder for both engines, held
     * across a whole run of sentences (see [ReadAloudAudioFocus]).
     */
    private val focus = ReadAloudAudioFocus.shared(appContext)

    /** Another app took focus (call, music started): stop, as a user stop would. */
    private val onFocusLost: () -> Unit = {
        AppLogger.info(TAG, "audio focus lost — stopping read-aloud")
        stop()
    }

    /**
     * Rolling buffer for streaming input. Mirrors [TextToSpeechManager]'s own
     * buffer, but lives here so the sentence split happens BEFORE the routing
     * decision (each sentence is independently a provider or system utterance).
     */
    private val sentenceBuffer = StringBuilder()

    /**
     * [T-android-tts-stop-on-capture] Utterances parked by [suspendForCapture]
     * while the microphone is open, replayed by [resumeAfterCapture].
     *
     * Guarded by the same main-thread confinement the rest of this class
     * relies on (see the queue-state note on [stop]) — both entry points are
     * driven from the recognizer's state flow, which is collected on main.
     */
    private val heldForCapture = mutableListOf<String>()

    /** True between [suspendForCapture] and [resumeAfterCapture]/[stop]. */
    @Volatile
    private var capturePaused = false

    private val linkPhrases by lazy {
        VoiceTextSanitizer.LinkPhrases(
            linkToHost = appContext.getString(R.string.voice_link_to_host),
            bareLink = appContext.getString(R.string.voice_bare_link),
        )
    }

    init {
        // [T-android-tts-capsule] Register as the active player so the global
        // capsule's mute/close/stop actions reach this instance, and mirror the
        // live speaking flag into the global state the capsule renders from.
        VoiceOutputState.init(appContext)
        VoiceOutputState.registerPlayer(this)
        worker = scope.launch {
            while (true) {
                pumpPrefetch()
                val front = units.firstOrNull()
                // In order: the front unit plays when its audio is there (or it
                // is a system unit, or it failed and falls back); nothing behind
                // it may jump ahead.
                if (front == null || (front.provider != null && front.audio == null && !front.failed)) {
                    refreshSynthesizing()
                    if (wake.receiveCatching().isClosed) break
                    continue
                }
                units.removeFirst()
                try {
                    runCatching { playUnit(front) }
                        .onFailure {
                            if (it is CancellationException) throw it
                            AppLogger.error(TAG, "utterance failed: $it")
                        }
                } finally {
                    front.audio?.forEach { f -> runCatching { f.delete() } }
                    // [T-readaloud-focus] Every utterance ends here — done,
                    // failed, or cancelled — so focus can never outlive it by
                    // more than the window. The next sentence starting inside
                    // it keeps focus held without a re-request. `pending` still
                    // counts this utterance, so > 1 means another is queued and
                    // only waiting on synthesis: hold longer for it.
                    val moreQueued = pending.get() > 1
                    focus.releaseSoon(
                        this@ReadAloudPlayer,
                        if (moreQueued) ReadAloudAudioFocus.SYNTH_WAIT_MS else ReadAloudAudioFocus.GRACE_MS,
                    )
                }
                // Queue drained → speech is over. Counter rather than
                // Channel.isEmpty, which is experimental API.
                if (pending.decrementAndGet() <= 0) {
                    lastProviderEndAt = 0L
                    setSpeaking(false)
                    if (ownsCapsule()) {
                        VoiceOutputState.isSpeaking.value = false
                        // [FIX-261104-09] Done: the chip goes back to the
                        // selected voice (capsuleModelLabel).
                        VoiceOutputState.activeModelLabel.value = null
                    }
                }
                // Out of audio with text still held back: idle now, so the
                // window sends it at once instead of waiting for more text.
                if (units.isEmpty() && windowPool.isNotEmpty()) feedWindow(force = false)
            }
        }
        // [T-readaloud-volume] Follow the read-aloud volume slider live on the
        // provider path: MediaPlayer.setVolume applies to audio already
        // playing, so the sentence being read changes as the thumb moves. The
        // system engine cannot do this (KEY_PARAM_VOLUME is per utterance);
        // speakViaSystem picks the value up from the next sentence.
        // [T-readaloud-volume-boost] The part above 100 % is an effect on the
        // audio session, so it follows the thumb live on both paths.
        scope.launch {
            VoiceOutputState.volume.collect { v ->
                val gain = ReadAloudBoost.linearGain(v)
                player?.runCatching { setVolume(gain, gain) }
                playerBoost?.apply(v)
                systemBoost.apply(v)
            }
        }
    }

    /**
     * Feed a chunk of streaming assistant output. Complete sentences are
     * enqueued as they appear so the first one starts speaking the moment its
     * terminator arrives, instead of waiting for the whole reply.
     */
    fun appendText(chunk: String) {
        if (chunk.isEmpty()) return
        sentenceBuffer.append(chunk)
        if (resolveProvider() == null) {
            // System engine: sentence by sentence, no window (iOS too).
            for (sentence in extractCompleteSentences(sentenceBuffer)) enqueue(sentence)
            return
        }
        extractIntoWindow(streaming = true)
        feedWindow(force = false)
    }

    /**
     * Emit everything still held: the window's text and the buffered tail (a
     * fragment with no terminator). Call at stream end and before a tool
     * announcement.
     */
    fun flush() {
        if (sentenceBuffer.isEmpty() && windowPool.isEmpty()) return
        if (windowPool.isNotEmpty() || resolveProvider() != null) {
            extractIntoWindow(streaming = false)
            feedWindow(force = true)
            return
        }
        flushSentences()
    }

    /** Sentence-by-sentence flush of [sentenceBuffer], straight into the queue. */
    private fun flushSentences() {
        if (sentenceBuffer.isEmpty()) return
        // [T-android-tts-scope-align] Terminal extraction first (streaming =
        // false): a held-back unclosed code fence is dropped here rather than
        // spoken raw, and a trailing decimal look-ahead commits. Only the
        // genuine no-terminator remainder goes out as the tail unit.
        for (s in SpeechSentenceSplitter.extractCompleteSentences(sentenceBuffer, streaming = false)) {
            enqueue(s)
        }
        val tail = sentenceBuffer.toString().trim()
        sentenceBuffer.setLength(0)
        if (tail.isNotEmpty()) enqueue(tail)
    }

    /**
     * [FIX-261104-09] Move complete sentences from [sentenceBuffer] into the
     * window, keeping paragraph breaks (the preferred cut). [streaming] =
     * false also takes the unterminated tail.
     */
    private fun extractIntoWindow(streaming: Boolean) {
        val before = sentenceBuffer.toString()
        val sentences = SpeechSentenceSplitter.extractCompleteSentences(sentenceBuffer, streaming)
        val consumed = before.substring(0, before.length - sentenceBuffer.length)
        var cursor = 0
        for (sentence in sentences) {
            val at = consumed.indexOf(sentence, cursor)
            var j = if (at >= 0) at + sentence.length else cursor
            var paragraph = false
            while (j < consumed.length && consumed[j].isWhitespace()) {
                if (consumed[j] == '\n') paragraph = true
                j++
            }
            cursor = j
            TtsDynamicWindow.appendSentence(windowPool, sentence, paragraph)
        }
        if (!streaming) {
            val tail = sentenceBuffer.toString().trim()
            sentenceBuffer.setLength(0)
            TtsDynamicWindow.appendSentence(windowPool, tail, false)
        }
    }

    /**
     * [FIX-261104-09] Send what the dynamic window allows (iOS feedDynamicTTS):
     * at once when idle, else once the held text reaches the recommended size;
     * [force] sends all of it, in batches of at most 220 characters.
     */
    private fun feedWindow(force: Boolean) {
        while (windowPool.isNotEmpty()) {
            val idle = !hasPendingAudio()
            val minChars = estimator.recommendedMinChars(bufferedAudioSeconds())
            val batch = TtsDynamicWindow.take(windowPool.toString(), minChars, idle, force)
            if (batch == null) {
                if (windowPool.isBlank()) windowPool.setLength(0)
                return
            }
            val (head, tail) = batch
            windowPool.setLength(0)
            windowPool.append(tail)
            AppLogger.info(
                TAG,
                "[TTSWindow] send len=${head.length} leftover=${tail.length} minChars=$minChars " +
                    "idle=$idle force=$force buffered=${"%.1f".format(bufferedAudioSeconds())}s",
            )
            enqueue(head)
            if (!force) return
        }
    }

    /**
     * Speak [text] after stopping anything in flight, one sentence per queued
     * utterance.
     *
     * [T-android-readaloud-split] It used to be ONE utterance. "Read from
     * Start" passes a whole reply, and the system engine refuses input longer
     * than `TextToSpeech.getMaxSpeechInputLength()` (~4000 chars): speak()
     * returns ERROR and nothing plays, so a long reply was silent even with
     * read-replies on. iOS `readReplyFromStart` splits into sentences first
     * and queues each; this does the same through the streaming path's own
     * splitter and [flush], so a menu read and live reply TTS cut text the
     * same way (and provider TTS gets request-sized pieces too).
     */
    fun speak(text: String) {
        stop()
        sentenceBuffer.append(text)
        // One unit per sentence, as iOS enqueueSegmented: the whole text is
        // here, so the pipeline alone keeps it gapless.
        flushSentences()
    }

    /**
     * Speak [text] AFTER whatever is already queued, without interrupting it.
     *
     * [speak] stops playback first, which is right for a user-initiated "read
     * this" but wrong for an announcement that has to slot into a running
     * narration — a tool announcement must follow the sentence that preceded
     * the tool call and precede whatever the model says next. Mirrors iOS
     * `speakQueued` (AIChatViewModel+SSEStream), which exists for the same
     * reason.
     *
     * Goes through [enqueue], so it inherits the mute / mic-capture / sanitize
     * gating rather than re-deriving it.
     */
    fun speakQueued(text: String) {
        if (text.isBlank()) return
        enqueue(text)
    }

    private fun enqueue(raw: String) {
        // [T-android-tts-capsule] Temporary mute suppresses NEW utterances too
        // (not only current playback) — matching iOS, where `canPlay =
        // isEnabled && !isMuted` gates production. Dropping here rather than at
        // playback keeps a long mute from piling up a backlog that would all
        // blurt out on un-mute.
        if (!VoiceOutputState.canPlay) return
        // [T-android-tts-scope-align] Mic-capture suppression, from iOS
        // canSpeakNow (feedDynamicTTS logs "DROP — read-replies off
        // (capturing)"): while the VAD/recognizer is actively capturing,
        // reply TTS must not play — the speaker feeds straight back into the
        // dictation mic (echo), and capture/playback also fight over the
        // audio route. iOS drops the text outright; mirrored here.
        val recState = SpeechRecognitionManager.state.value
        if (recState == RecognitionState.RECORDING || recState == RecognitionState.STARTING) {
            AppLogger.info(TAG, "enqueue dropped — mic capturing (state=$recState)")
            return
        }
        // Sanitize here, not at playback: a chunk that is pure Markdown (e.g. a
        // fenced code block) sanitizes to empty and must not occupy the queue.
        val clean = VoiceTextSanitizer.sanitize(raw, linkPhrases)
        if (clean.isBlank()) return
        pending.incrementAndGet()
        setSpeaking(true)
        if (ownsCapsule()) VoiceOutputState.isSpeaking.value = true
        val unit = SpeechUnit(nextSeq++, clean, resolveProvider())
        units.addLast(unit)
        AppLogger.info(
            TAG,
            "[TTSQueue] enqueue #${unit.seq} chars=${clean.length} provider=${unit.provider != null} " +
                "queue=${units.size} est[sec/ch=${"%.3f".format(estimator.secPerChar)} " +
                "synth/ch=${"%.3f".format(estimator.synthSecPerChar)} lat=${"%.2f".format(estimator.synthLatency)}]",
        )
        pumpPrefetch()
        wake.trySend(Unit)
    }

    /**
     * [T-android-tts-stop-on-capture] Silence playback for a dictation turn,
     * KEEPING what has not been spoken yet so [resumeAfterCapture] can pick it
     * back up.
     *
     * Distinct from [stop], which drops the queue: this is a pause, not a
     * cancel. The utterance that is mid-playback is abandoned (there is no
     * seek-within-utterance on either engine, and re-speaking a whole paragraph
     * to recover two words is worse than losing them), but everything still
     * queued behind it is preserved and re-queued on resume.
     */
    fun suspendForCapture() {
        if (capturePaused) return
        capturePaused = true
        // Drain into the holding list rather than onto the floor.
        val held = mutableListOf<String>()
        units.forEach { held.add(it.text) }
        clearUnits()
        if (windowPool.isNotBlank()) held.add(windowPool.toString().trim())
        windowPool.setLength(0)
        // The un-terminated tail counts as pending speech too.
        val tail = sentenceBuffer.toString().trim()
        sentenceBuffer.setLength(0)
        if (tail.isNotEmpty()) held.add(tail)
        heldForCapture.addAll(held)

        playbackFinisher?.invoke()
        releasePlayer()
        system.stop()
        focus.releaseNow(this)
        pending.set(0)
        setSpeaking(false)
        if (ownsCapsule()) {
            VoiceOutputState.isSpeaking.value = false
            VoiceOutputState.isSynthesizing.value = false
        }
        AppLogger.info(TAG, "suspended for mic capture — held ${heldForCapture.size} utterance(s)")
    }

    /** Re-queue whatever [suspendForCapture] held back. */
    fun resumeAfterCapture() {
        if (!capturePaused) return
        capturePaused = false
        if (heldForCapture.isEmpty()) return
        val toSpeak = heldForCapture.toList()
        heldForCapture.clear()
        // Back through enqueue so the mute / still-capturing / sanitize gates
        // all re-apply — the user may have muted or started talking again
        // while we were paused.
        toSpeak.forEach { enqueue(it) }
        AppLogger.info(TAG, "resumed after mic capture — re-queued ${toSpeak.size} utterance(s)")
    }

    /** Stop playback and drop everything pending. */
    fun stop() {
        // A real stop supersedes a capture pause: nothing held is still wanted.
        capturePaused = false
        heldForCapture.clear()
        sentenceBuffer.setLength(0)
        windowPool.setLength(0)
        clearUnits()
        lastProviderEndAt = 0L
        // Unblock the worker BEFORE releasing, so the in-flight utterance's
        // suspension completes instead of waiting on callbacks that a released
        // MediaPlayer will never deliver.
        playbackFinisher?.invoke()
        releasePlayer()
        system.stop()
        // [T-readaloud-focus] Stop / mute / disable / dispose: no grace.
        focus.releaseNow(this)
        pending.set(0)
        setSpeaking(false)
        if (ownsCapsule()) {
            VoiceOutputState.isSpeaking.value = false
            if (ownsCapsule()) VoiceOutputState.isSynthesizing.value = false
        }
    }

    /** Release both engines. Call from the owner's DisposableEffect. */
    fun shutdown() {
        stop()
        worker?.cancel()
        wake.close()
        scope.cancel()
        system.shutdown()
        systemBoost.release()
        // Deregister by identity: removing a mid-stack player leaves the rest
        // intact, and dropping the top hands the capsule back to the player
        // beneath (typically the reply channel) instead of orphaning it.
        VoiceOutputState.unregisterPlayer(this)
    }

    // -- internals --

    /** The provider voice read-aloud would use now, or null for the system engine. */
    private fun resolveProvider() = runCatching {
        (appContext as? MinisApp)?.takeIf { it.subsystemsReady() }
            ?.providerRepository?.resolveVoiceOutputEntry()
    }.getOrNull()

    /** Play one unit: its provider audio, or the system engine (system unit, or a failed one). */
    private suspend fun playUnit(unit: SpeechUnit) {
        val provider = unit.provider
        val audio = unit.audio
        if (provider != null && audio != null) {
            // [T-android-tts-capsule] The model that actually produced this audio.
            if (ownsCapsule()) {
                VoiceOutputState.activeModelLabel.value =
                    provider.second.model.displayName.ifBlank { provider.second.model.id }
            }
            val now = SystemClock.elapsedRealtime()
            val gap = if (lastProviderEndAt > 0L) "${now - lastProviderEndAt}ms" else "-"
            AppLogger.info(
                TAG,
                "[TTSGap] play #${unit.seq} chars=${unit.text.length} dur=${"%.2f".format(unit.audioSec)}s " +
                    "gapSincePrevious=$gap ahead=${units.size} buffered=${"%.1f".format(bufferedAudioSeconds())}s",
            )
            playing = true
            providerPlaying = true
            refreshSynthesizing()
            try {
                for (file in audio) playFile(file)
            } finally {
                playing = false
                providerPlaying = false
                lastProviderEndAt = SystemClock.elapsedRealtime()
            }
            return
        }
        if (provider != null) {
            AppLogger.error(
                TAG,
                "provider TTS failed for #${unit.seq} (model=${provider.second.model.id} " +
                    "vendor=${provider.first.providerType}), falling back to system engine",
            )
        }
        // The system engine is what speaks this unit (a fallback included).
        if (ownsCapsule()) {
            VoiceOutputState.activeModelLabel.value = VoiceOutputState.systemVoiceLabel.value
                ?: appContext.getString(R.string.tts_capsule_system_engine)
        }
        playing = true
        refreshSynthesizing()
        val spoke = try { speakViaSystem(unit.text) } finally { playing = false }
        if (!spoke) {
            // [T-android-tts-silent-blackhole] Terminal state: the provider path
            // did not produce audio AND the device speech engine is unusable.
            // iOS can't reach this (AVSpeechSynthesizer always exists), which is
            // why read-aloud "just works" there while Android could go silent
            // with no feedback at all — the reported OPPO symptom. Tell the user
            // once instead of swallowing it.
            notifySpeechUnavailable(providerConfigured = provider != null)
        }
    }

    /** One-shot user-visible signal that read-aloud cannot produce sound. */
    private var unavailableNotified = false

    private fun notifySpeechUnavailable(providerConfigured: Boolean) {
        AppLogger.error(
            TAG,
            "read-aloud produced NO audio: providerConfigured=$providerConfigured " +
                "systemEngine=${if (system.initFailed) "init-failed" else "unavailable"}",
        )
        if (unavailableNotified) return
        unavailableNotified = true
        // The worker runs on Dispatchers.Main.immediate, so Toast is safe here.
        Toast.makeText(
            appContext,
            appContext.getString(R.string.read_aloud_unavailable),
            Toast.LENGTH_LONG,
        ).show()
    }

    /**
     * [FIX-261104-09] Start synthesis for the earliest provider units without
     * one, keeping at most [TtsDynamicWindow.MAX_PREFETCH] in flight.
     */
    private fun pumpPrefetch() {
        var slots = TtsDynamicWindow.MAX_PREFETCH - units.count { it.synthesizing }
        for (unit in units) {
            if (slots <= 0) break
            val provider = unit.provider ?: continue
            if (unit.job != null || unit.audio != null || unit.failed) continue
            slots--
            unit.job = scope.launch { synthesizeUnit(unit, provider.first, provider.second) }
        }
        refreshSynthesizing()
    }

    private suspend fun synthesizeUnit(
        unit: SpeechUnit,
        instance: com.openminis.app.data.model.ProviderInstance,
        modelEntry: com.openminis.app.data.model.ModelEntry,
    ) {
        val t0 = SystemClock.elapsedRealtime()
        val pieces = try {
            synthWithRetry(instance, modelEntry, unit.text, unit.seq)
        } catch (c: CancellationException) {
            throw c
        } catch (e: Exception) {
            AppLogger.error(TAG, "TTS synth FAILED #${unit.seq} after retries and split: $e")
            null
        }
        if (pieces.isNullOrEmpty()) {
            unit.failed = true
        } else {
            val synthSec = (SystemClock.elapsedRealtime() - t0) / 1000.0
            val files = withContext(Dispatchers.IO) {
                pieces.mapIndexed { i, bytes ->
                    File(audioDir, "u${unit.seq}_$i.audio").apply { writeBytes(bytes) }
                }
            }
            val measured = withContext(Dispatchers.IO) { files.sumOf { audioSeconds(it) } }
            unit.audioSec = if (measured > 0.0) measured else unit.text.length * estimator.secPerChar
            unit.audio = files
            if (measured > 0.0) estimator.record(unit.text.length, synthSec, measured)
            AppLogger.info(
                TAG,
                "[TTSQueue] synth done #${unit.seq} chars=${unit.text.length} in ${"%.2f".format(synthSec)}s " +
                    "audio=${"%.2f".format(unit.audioSec)}s pieces=${files.size}",
            )
        }
        wake.trySend(Unit)
        pumpPrefetch()
    }

    /**
     * iOS synthWithRetry: the same text up to [TtsDynamicWindow.RETRIES_SAME_TEXT]
     * more times with growing backoff, then in 60-character pieces (each with
     * the same retries). Null when a gate (no key, no adapter) fails: retrying
     * cannot help, so the unit falls back at once. Throws when all failed.
     */
    private suspend fun synthWithRetry(
        instance: com.openminis.app.data.model.ProviderInstance,
        modelEntry: com.openminis.app.data.model.ModelEntry,
        text: String,
        seq: Int,
    ): List<ByteArray>? {
        var last: Throwable? = null
        for (attempt in 0..TtsDynamicWindow.RETRIES_SAME_TEXT) {
            try {
                val data = synthesizeAudio(instance, modelEntry, text) ?: return null
                if (data.isNotEmpty()) return listOf(data)
                last = IllegalStateException("empty audio")
            } catch (c: CancellationException) {
                throw c
            } catch (e: com.openminis.app.provider.voice.VoiceProviderException.ContentRejected) {
                // [FEAT-261114-09] Content review refuses the same text again,
                // whole or in pieces: no retry, the unit falls back at once.
                throw e
            } catch (e: Exception) {
                last = e
            }
            AppLogger.error(TAG, "TTS synth #$seq attempt ${attempt + 1}/${TtsDynamicWindow.RETRIES_SAME_TEXT + 1} failed: $last")
            delay(TtsDynamicWindow.RETRY_BACKOFF_MS * (attempt + 1))
        }
        val chunks = TtsDynamicWindow.splitForRetry(text)
        if (chunks.size <= 1) throw last ?: IllegalStateException("synth failed")
        AppLogger.info(TAG, "TTS synth #$seq: retrying as ${chunks.size} smaller chunks")
        return chunks.mapIndexed { i, chunk ->
            var piece: ByteArray? = null
            for (attempt in 0..TtsDynamicWindow.RETRIES_SAME_TEXT) {
                try {
                    val data = synthesizeAudio(instance, modelEntry, chunk) ?: return null
                    if (data.isNotEmpty()) { piece = data; break }
                    last = IllegalStateException("empty audio")
                } catch (c: CancellationException) {
                    throw c
                } catch (e: Exception) {
                    last = e
                }
                AppLogger.error(TAG, "TTS synth #$seq chunk ${i + 1}/${chunks.size} attempt ${attempt + 1} failed: $last")
                delay(TtsDynamicWindow.RETRY_BACKOFF_MS)
            }
            piece ?: throw last ?: IllegalStateException("chunk synth failed")
        }
    }

    /** Cancel every unit's synthesis and drop the queue and its audio files. */
    private fun clearUnits() {
        units.forEach { u ->
            u.job?.cancel()
            u.audio?.forEach { f -> runCatching { f.delete() } }
        }
        units.clear()
        wake.trySend(Unit)
    }

    /** Ready or playing provider audio exists (iOS hasPendingAudio): the window is not idle. */
    private fun hasPendingAudio(): Boolean =
        providerPlaying || units.any { it.audio != null && !it.failed }

    /** Seconds of synthesized audio not yet heard: the rest of the playing unit plus the ready ones. */
    private fun bufferedAudioSeconds(): Double {
        var total = 0.0
        player?.runCatching { total += maxOf(0, duration - currentPosition) / 1000.0 }
        for (u in units) if (u.audio != null && !u.failed) total += u.audioSec
        return total
    }

    /** iOS refreshSynthesizingState: generating with nothing playing reads as loading. */
    private fun refreshSynthesizing() {
        if (!ownsCapsule()) return
        val next = !playing && units.any { it.synthesizing }
        if (VoiceOutputState.isSynthesizing.value != next) VoiceOutputState.isSynthesizing.value = next
    }

    private fun audioSeconds(file: File): Double = runCatching {
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(file.absolutePath)
            (r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L) / 1000.0
        } finally {
            r.release()
        }
    }.getOrDefault(0.0)

    /**
     * [FIX-261104-09] One provider synthesis, used by the sentence being spoken
     * and by the prefetch. Null when a gate fails (logged), which the caller
     * treats like any provider failure: fall back to the system engine.
     */
    private suspend fun synthesizeAudio(
        instance: com.openminis.app.data.model.ProviderInstance,
        modelEntry: com.openminis.app.data.model.ModelEntry,
        text: String,
    ): ByteArray? {
        // [T-android-safemode-lateinit-crash-147] `?.` guards a null
        // Application but NOT an unassigned lateinit — the getter throws.
        // Read-aloud can be driven from a notification action with no
        // Activity, so gate on subsystemsReady() before touching a repository.
        // Each bail-out logs its reason: these gates used to return false
        // silently, which made "no sound" undiagnosable from a user device
        // (the daily log files showed nothing at all).
        val repo = (appContext as? MinisApp)
            ?.takeIf { it.subsystemsReady() }
            ?.providerRepository
            ?: return null.also { AppLogger.error(TAG, "provider TTS skipped: repository unavailable") }
        val apiKey = repo.loadApiKey(instance.id)
            ?: return null.also { AppLogger.error(TAG, "provider TTS skipped: no API key for ${instance.id}") }
        val voice = VoiceProviderFactory.make(instance, apiKey)
            ?: return null.also { AppLogger.error(TAG, "provider TTS skipped: no voice adapter for ${instance.providerType}/${instance.customBaseURL}") }
        if (!voice.supportsVoiceOutput) {
            AppLogger.error(TAG, "provider TTS skipped: ${voice.javaClass.simpleName} does not support output")
            return null
        }

        return withContext(Dispatchers.IO) {
            voice.synthesize(
                // The entry id doubles as the voice id — template voices carry
                // the voice id as the model id (same convention QuickTestSheet
                // relies on, iOS 0a52bdbf).
                VoiceOutputRequest(
                    input = text,
                    model = modelEntry.model.id,
                    voice = modelEntry.model.id,
                    resolvedModel = modelEntry.model,
                ),
            )
        }
    }

    /**
     * Play one synthesized [file] to completion. MediaPlayer needs a
     * file/descriptor, not a byte array, so each unit's audio is written to
     * the cache when its synthesis finishes.
     */
    private suspend fun playFile(file: File) {
        suspendCancellableCoroutine { cont ->
            val mp = MediaPlayer()
            player = mp
            var resumed = false
            fun finish() {
                if (resumed) return
                resumed = true
                playbackFinisher = null
                releasePlayer()
                if (cont.isActive) cont.resume(Unit)
            }
            // Let stop()/shutdown() complete this suspension after releasing
            // the player, since the callbacks below can no longer fire.
            playbackFinisher = ::finish
            runCatching {
                // [T-android-tts-silent-blackhole] Explicit attributes + audio
                // focus. iOS routes playback through AudioSessionCoordinator;
                // Android had neither, and some OEM ROMs (ColorOS among them)
                // will silently mute focus-less media playback. Focus denial is
                // logged but non-fatal — muting is the exception, not the rule.
                // [T-readaloud-focus] Focus is now the shared run-long holder,
                // acquired just before start() below.
                mp.setAudioAttributes(ReadAloudAudioFocus.ATTRIBUTES)
                mp.setDataSource(file.absolutePath)
                mp.setOnCompletionListener { finish() }
                mp.setOnErrorListener { _, what, extra ->
                    AppLogger.error(TAG, "MediaPlayer error what=$what extra=$extra")
                    finish()
                    true
                }
                mp.prepare()
                // [T-readaloud-volume] Same read-aloud volume as the system
                // path; the collector in init keeps it in step while playing.
                // [T-readaloud-volume-boost] Up to 100 % on the player, the
                // rest as a LoudnessEnhancer on its session.
                val volume = VoiceOutputState.volume.value
                val gain = ReadAloudBoost.linearGain(volume)
                mp.setVolume(gain, gain)
                playerBoost = ReadAloudBoost(mp.audioSessionId).also { it.apply(volume) }
                logVolume("provider", volume)
                // [T-android-tts-rom-compat] start() FIRST, speed second, each
                // in its own guard. The previous order relied on
                // setPlaybackParams-on-prepared implicitly starting playback —
                // documented AOSP behaviour, but some OEM MediaPlayer builds
                // throw IllegalStateException there, and the failure landed in
                // the OUTER runCatching which skipped the utterance entirely.
                // Now a ROM that rejects the speed change still plays at 1×;
                // only the speed is lost, never the audio.
                focus.acquire(this@ReadAloudPlayer, onFocusLost)
                mp.start()
                val speed = VoiceOutputState.speed.value
                if (speed != 1.0f) {
                    runCatching {
                        mp.playbackParams = mp.playbackParams.setSpeed(speed)
                    }.onFailure {
                        AppLogger.error(TAG, "playback speed $speed rejected by this ROM's MediaPlayer, playing at 1×: $it")
                    }
                }
            }.onFailure {
                AppLogger.error(TAG, "MediaPlayer setup failed: $it")
                finish()
            }
            cont.invokeOnCancellation { releasePlayer() }
        }
    }

    /**
     * Speak via the on-device engine and wait for it to finish, so the queue
     * stays ordered. [TextToSpeechManager.isSpeaking] flips false on the last
     * utterance's onDone.
     *
     * @return false when the engine is unusable (init failed / never bound) —
     *   the caller surfaces that instead of pretending the sentence was spoken.
     */
    private suspend fun speakViaSystem(text: String): Boolean {
        // [T-android-tts-silent-blackhole] Engine binding is async; speaking
        // before it settles used to drop the text on the floor. Wait (bounded)
        // for a verdict first.
        if (!system.awaitReady()) return false
        // [T-android-tts-capsule] Apply the capsule's speed each utterance —
        // the property setter forwards to tts.setSpeechRate, so mid-reply
        // speed changes take effect from the next sentence.
        system.speechRate = VoiceOutputState.speed.value
        // [T-android-system-voice-catalog] Apply the picked system voice (null
        // = engine default / auto language), and surface its label on the
        // capsule chip — matching iOS, whose chip shows "Tingting (Chinese)"
        // rather than a generic "System TTS" once a voice is chosen.
        system.preferredVoiceName = VoiceOutputState.systemVoiceName.value
        // [T-readaloud-volume] Per-utterance gain via KEY_PARAM_VOLUME
        // (buildSpeechParams), capped at 1.0 by the engine.
        // [T-readaloud-volume-boost] Above 100 % the utterance plays on our own
        // session, which carries the LoudnessEnhancer for the rest.
        val volume = VoiceOutputState.volume.value
        system.speechVolume = ReadAloudBoost.linearGain(volume)
        system.audioSessionId = systemSessionId
        systemBoost.apply(volume)
        logVolume("system", volume)
        // [T-readaloud-focus] The system engine now ducks other apps too.
        focus.acquire(this, onFocusLost)
        system.speak(text)
        // [T-android-tts-rom-compat] speak() may have been REJECTED by the
        // engine (missing language data on AOSP/OEM engines) — the manager
        // clears isSpeaking in that case, so the loop below exits immediately
        // and we report failure instead of pretending the text was spoken.
        if (!system.isSpeaking.value) return false
        // Poll rather than plumb a callback through: utterances are short and
        // this keeps TextToSpeechManager's public surface unchanged.
        //
        // [T-android-tts-rom-compat] BOUNDED. Some OEM engines accept the
        // utterance but never deliver UtteranceProgressListener callbacks
        // (fragmented listener support), which left this loop spinning forever
        // and wedged the whole read-aloud queue. Budget scales with length —
        // generous enough for 0.5× zh speech — and on expiry we log and move
        // on rather than freeze the worker for the rest of the process.
        // [T-android-tts-broken-listener] Once this engine has proved its
        // progress listener never fires, stop paying the budget on EVERY
        // sentence. Estimate the duration instead and let the utterance run to
        // completion — crucially without stop(), which is what used to cut
        // words in half.
        if (progressListenerBroken) {
            kotlinx.coroutines.delay(estimatedSpeechMs(text))
            return true
        }
        val budgetMs = (text.length * 600L + 10_000L).coerceAtMost(180_000L)
        val deadline = System.currentTimeMillis() + budgetMs
        var timedOut = false
        while (system.isSpeaking.value) {
            if (System.currentTimeMillis() > deadline) {
                AppLogger.error(
                    TAG,
                    "system TTS completion never reported (len=${text.length}, " +
                        "waited ${budgetMs}ms) — engine's progress listener is broken; moving on",
                )
                timedOut = true
                break
            }
            kotlinx.coroutines.delay(POLL_MS)
        }
        if (timedOut) {
            // Do NOT system.stop() here. The engine is very likely still
            // speaking correctly — only its CALLBACKS are broken — so stopping
            // truncates the sentence mid-word. The next utterance uses
            // QUEUE_FLUSH anyway, so ordering is preserved without it.
            //
            // Report failure so the "read-aloud unavailable" path runs ONCE,
            // and latch the flag so subsequent sentences take the estimated
            // -duration path above instead of burning >=10 s of dead air each.
            progressListenerBroken = true
            return false
        }
        return true
    }

    /**
     * Rough utterance duration for the broken-listener path. Deliberately on
     * the short side of real speech: overlapping slightly is far less bad than
     * the multi-second dead air the full budget produced.
     */
    private fun estimatedSpeechMs(text: String): Long =
        (text.length * 90L + 400L).coerceIn(600L, 30_000L)

    /** Last (path, volume) logged — one line per change, not per sentence. */
    private var lastVolumeLog: Pair<String, Float>? = null

    private fun logVolume(path: String, volume: Float) {
        if (lastVolumeLog == path to volume) return
        lastVolumeLog = path to volume
        AppLogger.info(TAG, "read-aloud volume=$volume path=$path")
    }

    private fun releasePlayer() {
        playerBoost?.release()
        playerBoost = null
        player?.runCatching {
            if (isPlaying) stop()
            release()
        }
        player = null
    }

    /**
     * [T-android-tts-intranumber-guard] Delegates to the shared
     * [SpeechSentenceSplitter] so this path and [TextToSpeechManager] apply the
     * same terminator set AND the same intra-number guards ("3.14" is never cut
     * into "3." + "14").
     */
    private fun extractCompleteSentences(buffer: StringBuilder): List<String> =
        SpeechSentenceSplitter.extractCompleteSentences(buffer)

    companion object {
        private const val TAG = "ReadAloud"
        private const val POLL_MS = 80L
    }
}
