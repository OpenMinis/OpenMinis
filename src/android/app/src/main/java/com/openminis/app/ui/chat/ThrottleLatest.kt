package com.openminis.app.ui.chat

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.flow

/**
 * [PERF-261210-03] At most one value per [periodMs], always the latest, and
 * NOTHING running while the upstream is quiet.
 *
 * It replaces `sample(periodMs)` on the chat screen's two streaming
 * collectors. `sample` is driven by a fixed-period ticker that keeps firing
 * whether or not a value arrived: with a chat merely open - nothing
 * streaming, and with Minis in the background too, since a LaunchedEffect
 * outlives a stopped activity - the 80 ms and 120 ms tickers woke the main
 * thread about 21 times a second for nothing. Measured on a Pixel 4a (debug
 * build): 10 % of a core with an idle chat on screen and 12 % with it in the
 * background, against 2 % on the home list.
 *
 * Here a value is passed on as soon as it arrives, then the collector rests
 * for what is left of the period (the downstream's own time counts towards
 * it) while newer values conflate to the latest. So the rate cap is the same,
 * the first value of a burst is not held back for up to a period, and the
 * last value of a burst is always delivered.
 */
internal fun <T> Flow<T>.throttleLatest(periodMs: Long, clock: () -> Long = System::nanoTime): Flow<T> = flow {
    conflate().collect { value ->
        val startNs = clock()
        emit(value)
        val restMs = periodMs - (clock() - startNs) / 1_000_000
        if (restMs > 0) delay(restMs)
    }
}
