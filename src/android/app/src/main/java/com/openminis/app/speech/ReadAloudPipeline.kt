package com.openminis.app.speech

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * [T-android-tts-paragraph-pipeline] The ordering and prefetch heart of
 * [ReadAloudPlayer], free of everything Android: text units go in, each is
 * [prepare]d, each is [play]ed, strictly in the order they arrived.
 *
 * ## Why
 * Read-aloud used to synthesize a unit only once the previous one had
 * finished playing. On a cloud voice that put a full request between every
 * two sentences — 3–4 s of silence, measured on a Pixel 4a. Operit's
 * `QueuedTtsPlayback` splits the work the same way this does: one coroutine
 * prepares the NEXT request while another plays the current one, joined by a
 * channel of depth 1.
 *
 * ## Shape
 * ```
 * queue ──▶ producer: prepare(text) ──▶ ready [1] ──▶ consumer: play(unit)
 * ```
 * The producer works one unit at a time, in order, so results can never
 * arrive interleaved. While the consumer plays unit N, N+1 is prepared and
 * waits in [ready]; N+2 is then synthesized and held by the blocked producer.
 * That is the whole look-ahead — two units, no more — so a reply stopped at
 * its second paragraph has not paid for the synthesis of its tenth.
 *
 * Android's own engine has nothing to pre-synthesize here, so for it
 * [play] may take the units already waiting behind its own ([Run.takeNext])
 * and queue them ahead itself; [Run.requeue] hands back one the engine never
 * got to.
 *
 * ## Mic capture
 * [setPaused] stops the consumer from STARTING a unit; what is queued and
 * what is prepared stays exactly where it is. Read-aloud used to drain its
 * queue into a holding list at that point and re-queue it afterwards; now
 * there is nothing to drain, so there is nothing a second pause can lose or a
 * second resume can repeat.
 *
 * Main-thread confined, like the player.
 */
internal class ReadAloudPipeline<T : ReadAloudPipeline.Entry>(
    parent: CoroutineScope,
    private val prepare: suspend (String) -> T,
    private val play: suspend (T, Run) -> Unit,
    private val onUnitEnd: (moreQueued: Boolean) -> Unit,
    private val onIdle: () -> Unit,
    private val onError: (String, Throwable) -> Unit = { _, _ -> },
) {

    /** What the pipeline carries: a unit of text and whatever [prepare] resolved for it. */
    interface Entry {
        val text: String
    }

    /** What one [play] may do with the units prepared behind its own. */
    inner class Run internal constructor(private val ready: Channel<T>) {

        /** This run's units, its own first: each is accounted for when it returns. */
        internal val taken = ArrayList<T>(2)

        /**
         * The next prepared unit — one the producer has already finished —
         * when it satisfies [wanted], else null. Never waits: the caller is
         * mid-playback. A unit that does not satisfy it stays first in line.
         */
        fun takeNext(wanted: (T) -> Boolean = { true }): T? {
            peeked?.let { held ->
                if (!wanted(held)) return null
                peeked = null
                taken += held
                return held
            }
            val received = ready.tryReceive()
            if (received.isFailure) return null
            val unit = received.getOrThrow()
            if (!wanted(unit)) {
                peeked = unit
                return null
            }
            taken += unit
            return unit
        }

        /**
         * [unit] was taken but never actually spoken (the engine was stopped
         * before it began): play it first once this run returns, instead of
         * counting it as done. It stays counted as owed the whole time — it
         * was never finished.
         */
        fun requeue(unit: T) {
            if (taken.remove(unit)) redo.addLast(unit)
        }
    }

    private val scope = CoroutineScope(parent.coroutineContext + Job(parent.coroutineContext[Job]))

    private val queue = Channel<String>(Channel.UNLIMITED)
    private val redo = ArrayDeque<T>()

    /** A unit taken by [Run.takeNext] and declined: still first in line. */
    private var peeked: T? = null
    private var run: Job? = null
    private var disposed = false

    private val _pending = MutableStateFlow(0)
    private val _preparing = MutableStateFlow(false)
    private val _playing = MutableStateFlow(false)
    private val _paused = MutableStateFlow(false)

    /** Units accepted and not finished yet — queued, being prepared, or playing. */
    val pending: StateFlow<Int> = _pending.asStateFlow()

    /** The producer is inside [prepare]. */
    val preparing: StateFlow<Boolean> = _preparing.asStateFlow()

    /** The consumer is inside [play]. */
    val playing: StateFlow<Boolean> = _playing.asStateFlow()

    /** True while no new unit may start; queued and prepared units are kept. */
    val paused: StateFlow<Boolean> = _paused.asStateFlow()

    /** Hand [text] over. Order of [submit] is the order of [play]. */
    fun submit(text: String) {
        if (disposed || text.isEmpty()) return
        _pending.value += 1
        queue.trySend(text)
        if (run?.isActive != true) run = scope.launch { pump() }
    }

    /** Drop everything and cancel the unit being prepared or played. */
    fun stop() {
        run?.cancel()
        run = null
        while (queue.tryReceive().isSuccess) { /* dropped */ }
        _pending.value = 0
        _preparing.value = false
        _playing.value = false
        peeked = null
        redo.clear()
    }

    /** True while no new unit may start; queued and prepared units are kept. */
    fun setPaused(paused: Boolean) {
        _paused.value = paused
    }

    /** Stop for good: nothing submitted afterwards is accepted. */
    fun dispose() {
        disposed = true
        stop()
        queue.close()
        scope.cancel()
    }

    /**
     * The producer and the consumer of one run. A failure outside [prepare]
     * and [play] (in a callback, say) must not take the app down with it: the
     * run ends, is logged, and the next submitted unit starts a fresh one.
     */
    private suspend fun pump() {
        try {
            coroutineScope {
                // Depth 1 is the look-ahead: one unit ready, one more in the producer's hands.
                val ready = Channel<T>(capacity = 1)
                launch {
                    for (text in queue) {
                        val unit = try {
                            _preparing.value = true
                            prepare(text)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Throwable) {
                            onError("unit could not be prepared", e)
                            null
                        } finally {
                            _preparing.value = false
                        }
                        if (unit == null) finishedOne() else ready.send(unit)
                    }
                }
                launch {
                    while (true) {
                        if (_paused.value) _paused.first { !it }
                        val unit = next() ?: ready.receiveCatching().getOrNull() ?: break
                        val handle = Run(ready)
                        handle.taken += unit
                        _playing.value = true
                        try {
                            play(unit, handle)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Throwable) {
                            onError("unit could not be played", e)
                        } finally {
                            _playing.value = false
                        }
                        for (played in handle.taken) finishedOne()
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            onError("read-aloud pipeline stopped", e)
        }
    }

    /**
     * Next in line. Re-queued units come before a declined one: they were
     * taken from the channel earlier, and order is the whole point.
     */
    private fun next(): T? {
        if (redo.isNotEmpty()) return redo.removeFirst()
        peeked?.let {
            peeked = null
            return it
        }
        return null
    }

    private fun finishedOne() {
        val moreQueued = _pending.value > 1
        if (_pending.value > 0) _pending.value -= 1
        onUnitEnd(moreQueued)
        if (_pending.value == 0) onIdle()
    }
}
