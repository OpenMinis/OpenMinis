package com.openminis.app.speech

import android.content.Context
import android.media.AudioManager
import android.media.MediaPlayer
import android.widget.Toast
import com.openminis.app.MinisApp
import com.openminis.app.R
import com.openminis.app.logging.AppLogger
import com.openminis.app.provider.voice.VoiceOutputRequest
import com.openminis.app.provider.voice.VoiceProviderException
import com.openminis.app.provider.voice.VoiceProviderFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.coroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.isActive

/**
 * One unit with its audio resolved. [audio] is the synthesized provider
 * audio, one file per piece; null means the on-device engine speaks it.
 */
private class Prepared(
    override val text: String,
    val audio: List<File>?,
    val modelLabel: String?,
    /** A provider was configured for this unit and could not make its audio. */
    val providerFailed: Boolean,
) : ReadAloudPipeline.Entry

/** What a run of [ReadAloudPlayer] may do with the units prepared behind its own. */
private typealias UnitRun = ReadAloudPipeline<Prepared>.Run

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
 * Each unit asks [com.openminis.app.data.repository.ProviderRepository
 * .resolveVoiceOutputEntry] where to go:
 *  - System choice, no credentials, unsupported vendor, or ANY synthesis
 *    failure → [TextToSpeechManager] (the on-device engine).
 *  - Provider choice → `synthesize()` then play the returned bytes.
 *
 * Fallback is per-unit and silent by design: a mid-reply network blip
 * degrades to the device voice rather than dropping the paragraph.
 *
 * ## Units
 * [T-android-tts-paragraph-pipeline] What is spoken one at a time is a whole
 * line — a paragraph, a run of list items — not a sentence
 * ([SpeechParagraphSplitter]); the units used to be sentences, and every one
 * of them was a separate request made only after the previous one had
 * finished playing.
 *
 * ## Ordering and prefetch
 * Units go through [ReadAloudPipeline]: one coroutine synthesizes unit N+1
 * while another plays N, so the audio of the next paragraph is on disk before
 * the current one ends and playback runs on without a wait. Results cannot
 * interleave because the producer works one unit at a time. The on-device
 * engine has nothing to pre-synthesize, so for it the next unit is handed to
 * the engine's own queue (QUEUE_ADD) while the current one is being spoken.
 * Mirrors Operit's `QueuedTtsPlayback` and iOS's pipelined `VoiceOutputPlayer`.
 *
 * Text is cleaned via [VoiceTextSanitizer] before either path, so Markdown,
 * URLs, code and tool calls are never pronounced.
 *
 * Not thread-safe beyond the pipeline; call from the main thread.
 */
class ReadAloudPlayer(context: Context) {

    private val appContext = context.applicationContext
    private val system = TextToSpeechManager().also { it.init(appContext) }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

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
     * Completes the in-flight [playAudioFile] suspension when [stop] tears the
     * MediaPlayer down. Releasing the player means its completion/error
     * callbacks will never fire, so without this the consumer coroutine would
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

    /**
     * [T-android-tts-capsule] True when THIS player owns the capsule.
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
     * [T-readaloud-focus] Shared MAY_DUCK focus holder for both engines, held
     * across a whole run of units (see [ReadAloudAudioFocus]).
     */
    private val focus = ReadAloudAudioFocus.shared(appContext)

    /** Another app took focus (call, music started): stop, as a user stop would. */
    private val onFocusLost: () -> Unit = {
        AppLogger.info(TAG, "audio focus lost — stopping read-aloud")
        stop()
    }

    /**
     * The text stage: what of the reply has arrived, what has been cut into
     * units, and what is still owed. The cut happens BEFORE the routing
     * decision: each unit is independently a provider or system utterance.
     */
    private val feed = ReadAloudFeed()

    /** How many explicit "read this" requests this player has served; each is a bubble of its own. */
    private var manualReads = 0

    /**
     * [T-android-tts-stop-on-capture] True while the microphone is open. No new
     * unit may start; what is queued and what is prepared stays put and plays
     * once the capture is over (see [suspendForCapture]).
     */
    private val capturePaused = MutableStateFlow(false)

    /** Provider audio held PAUSED by [suspendForCapture], to be continued by [resumeAfterCapture]. */
    private var pausedPlayback = false

    /** A unit of this run ran out its completion budget; see [awaitSystemUnit]. */
    private var systemTimedOut = false

    /** This player's synthesized audio files, `readaloud_tts_<player>_<n>.audio`. */
    private val audioPrefix = "$AUDIO_FAMILY${System.identityHashCode(this)}_"
    private val audioSeq = AtomicInteger(0)

    private val linkPhrases by lazy {
        VoiceTextSanitizer.LinkPhrases(
            linkToHost = appContext.getString(R.string.voice_link_to_host),
            bareLink = appContext.getString(R.string.voice_bare_link),
        )
    }

    /** Prepare and play units in order, one prepared ahead of the one playing (see the class notes). */
    private val pipeline = ReadAloudPipeline<Prepared>(
        parent = scope,
        prepare = ::prepareUnit,
        play = { unit, run ->
            try {
                playUnit(unit, run)
            } finally {
                deleteAudio(unit.audio)
            }
        },
        onUnitEnd = { moreQueued ->
            // [T-readaloud-focus] Every unit ends here, done or failed, so
            // focus can never outlive it by more than the window. The next
            // unit starting inside it keeps focus held without a re-request.
            // A unit still queued means one is only waiting on synthesis
            // (cloud TTS measured 3-4 s per request): hold longer for it.
            focus.releaseSoon(
                this,
                if (moreQueued) ReadAloudAudioFocus.SYNTH_WAIT_MS else ReadAloudAudioFocus.GRACE_MS,
            )
        },
        onIdle = ::publishState,
        onError = { what, e -> AppLogger.error(TAG, "$what: $e") },
    )

    init {
        // [T-android-tts-capsule] Register as the active player so the global
        // capsule's mute/close/stop actions reach this instance, and mirror the
        // live speaking flag into the global state the capsule renders from.
        VoiceOutputState.init(appContext)
        VoiceOutputState.registerPlayer(this)
        // Audio left on disk by an earlier run of this player, or by a process
        // that died mid-reply.
        scope.launch(Dispatchers.IO) { sweepAudio() }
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
        scope.launch {
            combine(pipeline.pending, pipeline.preparing, pipeline.playing, capturePaused) { _, _, _, _ -> Unit }
                .collect { publishState() }
        }
    }

    /**
     * Mirror the pipeline into the speaking / synthesizing flags the capsule
     * renders from.
     *
     * Synthesizing means "a unit is generating and NOTHING is playing" (iOS
     * `VoiceOutputPlayer.refreshSynthesizingState`): once a unit plays, a
     * prefetch in flight behind it is the normal state, not a spinner.
     */
    private fun publishState() {
        val speaking = pipeline.pending.value > 0 && !capturePaused.value
        _isSpeaking.value = speaking
        if (ownsCapsule()) {
            VoiceOutputState.isSpeaking.value = speaking
            VoiceOutputState.isSynthesizing.value =
                speaking && pipeline.preparing.value && !pipeline.playing.value
        }
    }

    /** The bubble whose text was last fed, or null before the first one. */
    val bubbleId: String? get() = feed.bubbleId

    /**
     * Feed [text]: the WHOLE text of bubble [bubble] so far, not just what is
     * new. Units are enqueued as their lines complete, so the first one starts
     * speaking as soon as it exists instead of waiting for the whole reply.
     *
     * What this does about a bubble that is re-streamed, or a new bubble opened
     * mid-reply, is in [ReadAloudFeed].
     */
    fun appendText(bubble: String, text: String) = feedToSpeech(bubble, text, live = true)

    /**
     * [text] is the WHOLE final text of bubble [bubble]: the run is over, or
     * it has sealed this bubble and gone on to another. What arrived since
     * the last feed goes in, then the line still open goes out with it.
     */
    fun appendFinalText(bubble: String, text: String) {
        feedToSpeech(bubble, text, live = false)
        flush()
    }

    private fun feedToSpeech(bubble: String, text: String, live: Boolean) {
        when (val step = feed.onText(bubble, text, live, eager = pipeline.pending.value == 0)) {
            is ReadAloudFeed.Step.Feed -> {
                // The reply was taken back and streamed again: the speech made
                // from the old text goes before the new units are queued.
                if (step.restart) stop()
                for (unit in step.units) enqueue(unit)
            }
            ReadAloudFeed.Step.None -> Unit
        }
    }

    /** The run paused on a tool or ended: speak the line still open. */
    fun flush() {
        when (val step = feed.flush()) {
            is ReadAloudFeed.Step.Feed -> for (unit in step.units) enqueue(unit)
            ReadAloudFeed.Step.None -> Unit
        }
    }

    /**
     * Speak [text] after stopping anything in flight, one unit at a time.
     *
     * [T-android-readaloud-split] It used to be ONE utterance. "Read from
     * Start" passes a whole reply, and the system engine refuses input longer
     * than `TextToSpeech.getMaxSpeechInputLength()` (~4000 chars): speak()
     * returns ERROR and nothing plays, so a long reply was silent even with
     * read-replies on. iOS `readReplyFromStart` splits first and queues each
     * piece; this does the same through the streaming path's own splitter and
     * [flush], so a menu read and live reply TTS cut text the same way (and
     * provider TTS gets request-sized pieces too).
     */
    fun speak(text: String) {
        stop()
        // A bubble of its own every time: the same text asked for twice is read twice.
        val bubble = "manual:${manualReads++}"
        appendText(bubble, text)
        flush()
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
        // Sanitize here, not at playback: a unit that is pure Markdown (e.g. a
        // fenced code block) sanitizes to empty and must not occupy the queue.
        val clean = VoiceTextSanitizer.sanitize(raw, linkPhrases)
        if (clean.isBlank()) return
        pipeline.submit(clean)
    }

    /**
     * [T-android-tts-stop-on-capture] Silence playback for a dictation turn,
     * KEEPING what has not been spoken yet so [resumeAfterCapture] can pick it
     * back up.
     *
     * Distinct from [stop], which drops the queue: this is a pause, not a
     * cancel. Nothing is drained — the pipeline holds its queued and prepared
     * units where they are, and the consumer simply does not start the next
     * one. Only the unit in progress needs dealing with, and only where there
     * is no way to hold it: the on-device engine cannot pause, so its unit is
     * abandoned (there is no seek-within-utterance, and re-speaking a whole
     * paragraph to recover two words is worse than losing them). Provider
     * audio CAN pause, so it is held at its position and continued instead.
     */
    fun suspendForCapture() {
        if (capturePaused.value) return
        capturePaused.value = true
        pipeline.setPaused(true)
        val mp = player
        val held = mp != null && runCatching { mp.isPlaying }.getOrDefault(false) &&
            runCatching { mp.pause() }.isSuccess
        if (held) {
            pausedPlayback = true
        } else {
            playbackFinisher?.invoke()
            releasePlayer()
        }
        // Units the engine was handed ahead of time but never began are given
        // back by speakViaSystem; they play first after the capture.
        system.stop()
        focus.releaseNow(this)
        AppLogger.info(TAG, "suspended for mic capture — ${pipeline.pending.value} unit(s) kept")
        publishState()
    }

    /** Let playback continue after a [suspendForCapture]. */
    fun resumeAfterCapture() {
        if (!capturePaused.value) return
        capturePaused.value = false
        pipeline.setPaused(false)
        if (pausedPlayback) {
            pausedPlayback = false
            // Focus was given up for the microphone: take it back before the
            // audio continues, as a fresh unit would.
            focus.acquire(this, onFocusLost)
            player?.let { mp -> runCatching { if (!mp.isPlaying) mp.start() } }
        }
        AppLogger.info(TAG, "resumed after mic capture — ${pipeline.pending.value} unit(s) pending")
        publishState()
    }

    /** Stop playback and drop everything pending. */
    fun stop() {
        // A real stop supersedes a capture pause: nothing held is still wanted.
        capturePaused.value = false
        pausedPlayback = false
        pipeline.setPaused(false)
        // The half-line not yet cut into a unit is not lost with the queue: if
        // the same bubble is fed again (unmute), the feed rebuilds it.
        feed.wipe()
        // Drops the queue and cancels the synthesis or playback in flight.
        pipeline.stop()
        // Unblock the in-flight playback BEFORE releasing, so its suspension
        // completes instead of waiting on callbacks that a released
        // MediaPlayer will never deliver.
        playbackFinisher?.invoke()
        releasePlayer()
        system.stop()
        // [T-readaloud-focus] Stop / mute / disable / dispose: no grace.
        focus.releaseNow(this)
        scope.launch(Dispatchers.IO) { sweepAudio() }
        publishState()
    }

    /** Release both engines. Call from the owner's DisposableEffect. */
    fun shutdown() {
        stop()
        pipeline.dispose()
        scope.cancel()
        system.shutdown()
        systemBoost.release()
        // The scope is gone, so the sweep stop() queued is not going to run.
        sweepAudio()
        // Deregister by identity: removing a mid-stack player leaves the rest
        // intact, and dropping the top hands the capsule back to the player
        // beneath (typically the reply channel) instead of orphaning it.
        VoiceOutputState.unregisterPlayer(this)
    }

    // -- internals --

    /**
     * Resolve one unit: provider audio on disk, or nothing — meaning the
     * on-device engine speaks it. Never throws: any provider failure falls
     * back to the system engine for THIS unit, silently.
     */
    private suspend fun prepareUnit(text: String): Prepared {
        val entry = runCatching {
            (appContext as? MinisApp)?.providerRepository?.resolveVoiceOutputEntry()
        }.getOrNull()
        if (entry != null) {
            val (instance, modelEntry) = entry
            val audio = synthesizeProvider(instance, modelEntry, text)
            if (audio != null) {
                val model = modelEntry.model
                return Prepared(text, audio, model.displayName.ifBlank { model.id }, providerFailed = false)
            }
        }
        return Prepared(text, null, null, providerFailed = entry != null)
    }

    /** @return the unit's audio files, or null when the provider could not make them. */
    private suspend fun synthesizeProvider(
        instance: com.openminis.app.data.model.ProviderInstance,
        modelEntry: com.openminis.app.data.model.ModelEntry,
        text: String,
    ): List<File>? {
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
        val model = modelEntry.model
        // The entry id doubles as the voice id — template voices carry the
        // voice id as the model id (same convention QuickTestSheet relies on,
        // iOS 0a52bdbf).
        fun request(piece: String) = VoiceOutputRequest(
            input = piece,
            model = model.id,
            voice = model.id,
            resolvedModel = model,
        )
        val failed: (String, Throwable) -> Unit = { why, e ->
            AppLogger.error(
                TAG,
                "provider TTS failed ($why; model=${model.id} vendor=${instance.providerType}), " +
                    "falling back to system engine: $e",
            )
        }
        try {
            val data = withContext(Dispatchers.IO) { voice.synthesize(request(text)) }
            if (data.isEmpty()) {
                AppLogger.error(TAG, "provider TTS returned empty audio (model=${model.id})")
                return null
            }
            return listOf(writeAudio(data))
        } catch (e: CancellationException) {
            throw e
        } catch (e: VoiceProviderException.Http) {
            if (!isLengthRejection(e.code) || text.length < SPLIT_MIN_CHARS) return null.also { failed("HTTP ${e.code}", e) }
            return splitIntoSentences(voice, ::request, text, e)
        } catch (e: Exception) {
            return null.also { _ -> failed(e.javaClass.simpleName, e) }
        }
    }

    /**
     * The provider refused the unit outright. A 4xx on a long unit is most
     * often a per-request length limit — several vendors cap one request at a
     * few hundred bytes — and the same words in sentence-sized pieces pass
     * (iOS `VoiceOutputPlayer.synthWithRetry` has the same split phase). The
     * pieces are played back to back as one unit.
     *
     * A first piece that fails too ends the attempt: the requests all have the
     * same shape, so the rest would only add their own wait to a unit that is
     * already late.
     */
    private suspend fun splitIntoSentences(
        voice: com.openminis.app.provider.voice.VoiceProvider,
        request: (String) -> VoiceOutputRequest,
        text: String,
        cause: Exception,
    ): List<File>? {
        val pieces = sentencePieces(text)
        if (pieces.size < 2) return null.also { AppLogger.error(TAG, "provider TTS rejected a ${text.length}-char unit: $cause") }
        AppLogger.warning(TAG, "provider TTS rejected a ${text.length}-char unit; retrying as ${pieces.size} sentences")
        val files = ArrayList<File>(pieces.size)
        try {
            for (piece in pieces) {
                val data = withContext(Dispatchers.IO) { voice.synthesize(request(piece)) }
                if (data.isEmpty()) throw VoiceProviderException.NoAudioData()
                files += writeAudio(data)
            }
            return files
        } catch (e: CancellationException) {
            files.forEach { it.delete() }
            throw e
        } catch (e: Exception) {
            AppLogger.error(TAG, "provider TTS failed on a sentence piece, falling back to system engine: $e")
            files.forEach { it.delete() }
            return null
        }
    }

    private fun sentencePieces(text: String): List<String> {
        val buffer = StringBuilder(text)
        val pieces = SpeechSentenceSplitter.extractCompleteSentences(buffer, streaming = false).toMutableList()
        buffer.toString().trim().takeIf { it.isNotEmpty() }?.let(pieces::add)
        return pieces
    }

    private suspend fun writeAudio(data: ByteArray): File {
        val file = withContext(Dispatchers.IO) {
            File(appContext.cacheDir, "$audioPrefix${audioSeq.incrementAndGet()}.audio").apply { writeBytes(data) }
        }
        // The run was stopped while the request was in flight. The request
        // itself cannot be interrupted, so its result must not outlive it.
        if (!coroutineContext.isActive) {
            file.delete()
            throw CancellationException("read-aloud stopped during synthesis")
        }
        return file
    }

    private fun deleteAudio(files: List<File>?) {
        if (files.isNullOrEmpty()) return
        scope.launch(Dispatchers.IO) { files.forEach { it.delete() } }
    }

    /** Delete this player's audio files, plus any a dead process left behind. */
    private fun sweepAudio() {
        runCatching {
            val cutoff = System.currentTimeMillis() - STALE_AUDIO_MS
            appContext.cacheDir.listFiles { f -> f.name.startsWith(AUDIO_FAMILY) }?.forEach { f ->
                if (f.name.startsWith(audioPrefix) || f.lastModified() < cutoff) f.delete()
            }
        }.onFailure { AppLogger.warning(TAG, "could not sweep read-aloud audio: $it") }
    }

    /** Speak one unit: the cloud audio prepared for it, or the on-device engine. */
    private suspend fun playUnit(unit: Prepared, run: UnitRun) {
        if (unit.audio != null) {
            // [T-android-tts-capsule] Surface the model this audio came from on
            // the capsule's chip.
            if (ownsCapsule()) VoiceOutputState.activeModelLabel.value = unit.modelLabel
            for (file in unit.audio) playAudioFile(file)
            return
        }
        if (ownsCapsule()) VoiceOutputState.activeModelLabel.value = null // system engine
        if (!speakViaSystem(unit, run)) {
            // [T-android-tts-silent-blackhole] Terminal state: the provider path
            // did not produce audio AND the device speech engine is unusable.
            // iOS can't reach this (AVSpeechSynthesizer always exists), which is
            // why read-aloud "just works" there while Android could go silent
            // with no feedback at all — the reported OPPO symptom. Tell the user
            // once instead of swallowing it.
            notifySpeechUnavailable(providerConfigured = unit.providerFailed)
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
        // The consumer runs on Dispatchers.Main.immediate, so Toast is safe here.
        Toast.makeText(
            appContext,
            appContext.getString(R.string.read_aloud_unavailable),
            Toast.LENGTH_LONG,
        ).show()
    }

    /** A unit handed to the on-device engine, and when the engine reports it over. */
    private class SystemUnit(val unit: Prepared) {
        /** Completes when the engine reports the unit over. */
        val finished = CompletableDeferred<Unit>()

        /** The engine began speaking it (as opposed to holding it queued). */
        var started = false

        /** The engine's report was "spoken to the end"; false when it errored or was dropped. */
        var spokenToTheEnd = false

        /** Dropped before a word of it was spoken — by a stop, so it is still owed. */
        val neverBegan: Boolean
            get() = !started && finished.isCompleted && !spokenToTheEnd
    }

    /**
     * Speak [first] through the on-device engine and wait for it to finish, so
     * the pipeline stays ordered. The units already prepared behind it go to
     * the engine's own queue first (QUEUE_ADD, at most [SYSTEM_LOOKAHEAD] of
     * them): while one is being spoken the engine already holds the next, and
     * moves on to it without waiting to be asked.
     *
     * @return false when the engine is unusable — the caller surfaces that
     *   instead of pretending the unit was spoken.
     */
    private suspend fun speakViaSystem(
        first: Prepared,
        run: UnitRun,
    ): Boolean {
        // [T-android-tts-silent-blackhole] Engine binding is async; speaking
        // before it settled used to drop the text on the floor. Wait (bounded)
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
        if (ownsCapsule()) {
            VoiceOutputState.activeModelLabel.value = VoiceOutputState.systemVoiceLabel.value
        }
        // [T-readaloud-focus] The system engine now ducks other apps too.
        focus.acquire(this, onFocusLost)
        systemTimedOut = false
        val handed = ArrayList<SystemUnit>(SYSTEM_LOOKAHEAD + 1)
        var next: Prepared? = first
        while (next != null) {
            // The microphone opened: nothing more may be handed over. A unit
            // already taken from the pipeline goes back, or it would be counted
            // as spoken.
            if (capturePaused.value) {
                run.requeue(next)
                break
            }
            val su = handToEngine(next)
            // [T-android-tts-rom-compat] speak() may have been REJECTED by the
            // engine (missing language data on AOSP/OEM engines). With nothing
            // before it in flight that is a failure to report, not a unit to
            // pretend was spoken.
            if (su == null) {
                if (handed.isEmpty()) return false
                // Something earlier is still speaking: this one goes again on its own.
                run.requeue(next)
                break
            }
            handed += su
            next = takeSystemUnit(handed, run)
        }
        // By index: waiting on one unit can hand the engine another.
        var index = 0
        while (index < handed.size) {
            awaitSystemUnit(handed[index], handed, run)
            index++
        }
        // [T-android-tts-stop-on-capture] The capture pause stopped the engine
        // (see suspendForCapture). A unit it never began is still owed: play it
        // first once playback may continue, instead of counting it as done.
        if (capturePaused.value) {
            for (su in handed) if (su.neverBegan) run.requeue(su.unit)
        }
        return !systemTimedOut
    }

    /** Give [unit] to the on-device engine; null when the engine would not take it. */
    private fun handToEngine(unit: Prepared): SystemUnit? {
        val su = SystemUnit(unit)
        val accepted = system.speakQueued(
            unit.text,
            onStart = { su.started = true },
            onDone = { spokenToTheEnd ->
                su.spokenToTheEnd = spokenToTheEnd
                su.finished.complete(Unit)
            },
        )
        return if (accepted) su else null
    }

    /**
     * The next unit already prepared for the on-device engine, if the engine
     * has room to hold it ahead. Cloud audio is left in line: it must not be
     * played under a system utterance.
     */
    private fun takeSystemUnit(handed: ArrayList<SystemUnit>, run: UnitRun): Prepared? {
        if (handed.count { !it.finished.isCompleted } > SYSTEM_LOOKAHEAD) return null
        return run.takeNext { it.audio == null }
    }

    /**
     * Wait for [su] to be over, handing the engine a unit prepared behind it
     * whenever there is room. Latches [progressListenerBroken] and
     * [systemTimedOut] when the engine never reports completion.
     */
    private suspend fun awaitSystemUnit(
        su: SystemUnit,
        handed: ArrayList<SystemUnit>,
        run: UnitRun,
    ) {
        // [T-android-tts-broken-listener] Once this engine has proved its
        // progress listener never fires, stop paying the budget on EVERY
        // unit. Estimate the duration instead and let it run to completion —
        // crucially without stop(), which is what used to cut words in half.
        if (progressListenerBroken) {
            delay(estimatedSpeechMs(su.unit.text))
            return
        }
        // [T-android-tts-rom-compat] BOUNDED. Some OEM engines accept the
        // utterance but never deliver UtteranceProgressListener callbacks
        // (fragmented listener support), which left the wait unbounded and
        // wedged the whole read-aloud queue. Budget scales with length —
        // generous enough for 0.5× zh speech — and on expiry we log and move
        // on rather than freeze for the rest of the process.
        val budgetMs = (su.unit.text.length * 600L + 10_000L).coerceAtMost(180_000L)
        val deadline = System.currentTimeMillis() + budgetMs
        while (!su.finished.isCompleted) {
            // The microphone opened: the engine was stopped for it; offering
            // it more now would speak under the recorder.
            if (!capturePaused.value) {
                val prepared = takeSystemUnit(handed, run)
                if (prepared != null) {
                    val queued = handToEngine(prepared)
                    if (queued == null) run.requeue(prepared) else handed += queued
                }
            }
            // Event-driven; the timeout is only how often the engine is offered more.
            val reported = withTimeoutOrNull(SYSTEM_FEED_MS) { su.finished.await() }
            if (reported != null) return
            if (System.currentTimeMillis() > deadline) {
                AppLogger.error(
                    TAG,
                    "system TTS completion never reported (len=${su.unit.text.length}, " +
                        "waited ${budgetMs}ms) — engine's progress listener is broken; moving on",
                )
                // Do NOT system.stop() here. The engine is very likely still
                // speaking correctly — only its CALLBACKS are broken — so
                // stopping truncates the unit mid-word. Order is preserved
                // without it: every unit went in through QUEUE_ADD.
                progressListenerBroken = true
                systemTimedOut = true
                return
            }
        }
    }

    /**
     * Rough utterance duration for the broken-listener path. Deliberately on
     * the short side of real speech: overlapping slightly is far less bad than
     * the multi-second dead air the full budget produced.
     */
    private fun estimatedSpeechMs(text: String): Long =
        (text.length * 90L + 400L).coerceIn(600L, 30_000L)

    /**
     * Play [file] to completion. Same approach as QuickTestSheet: MediaPlayer
     * needs a file/descriptor, not a byte array.
     */
    private suspend fun playAudioFile(file: File) {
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
                // [T-readaloud-focus] Focus is the shared run-long holder,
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

    companion object {
        private const val TAG = "ReadAloud"

        /**
         * Units the on-device engine may hold queued ahead of the one it is
         * speaking. One is enough for an unbroken handover; more only means
         * audio the engine must be told to drop when the user stops.
         */
        private const val SYSTEM_LOOKAHEAD = 1

        /** How often the on-device engine is offered a unit prepared in the meantime. */
        private const val SYSTEM_FEED_MS = 250L

        /** Below this a provider rejection is not about length; splitting would not help. */
        private const val SPLIT_MIN_CHARS = 80

        private const val AUDIO_FAMILY = "readaloud_tts_"

        /** Audio untouched for this long belongs to no live player. */
        private const val STALE_AUDIO_MS = 10 * 60_000L

        /**
         * A 4xx that may mean "too long" (or otherwise unaccepted as one
         * request). Auth, routing, throttling and timeouts are excluded:
         * retrying the same words in pieces cannot fix those, and would only
         * add their own wait to a unit that is already late.
         */
        private fun isLengthRejection(code: Int): Boolean =
            code in 400..499 && code != 401 && code != 403 && code != 404 && code != 408 && code != 429
    }
}
