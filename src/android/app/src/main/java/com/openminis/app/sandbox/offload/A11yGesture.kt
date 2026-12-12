package com.openminis.app.sandbox.offload

/**
 * [FEAT-261119-02] The timing plan of an `android-a11y-cli gesture`, as a
 * list of segments one finger goes through without lifting (OpenMinis#582).
 *
 * One accessibility stroke moves along its path at constant speed: the
 * duration is spread over the path's LENGTH, so repeated points get no time
 * and "stay still, then move" cannot be said with one stroke. A long press
 * that picks something up needs exactly that - any movement cancels it.
 *
 * So a gesture is a chain of segments. Each one is sent as its own stroke
 * that continues the previous one (the finger stays down in between), and a
 * segment whose points are all the same place is a hold of that length.
 *
 * Pure: no Android types, so every rule here is tested on the JVM.
 */
internal object A11yGesture {

    /** One stroke: [points] walked at constant speed in [durationMs]. All points equal = a hold. */
    data class Segment(val points: List<Pair<Float, Float>>, val durationMs: Long) {
        val isHold: Boolean get() = points.all { it == points.first() }
    }

    class Invalid(message: String) : Exception(message)

    /** The platform's limit for one stroke (GestureDescription.getMaxGestureDuration). */
    const val MAX_SEGMENT_MS = 60_000L

    /** All segments of one command together; the caller waits this long. */
    const val MAX_TOTAL_MS = 120_000L

    const val DEFAULT_DRAG_HOLD_MS = 1_500L
    const val DEFAULT_DRAG_MOVE_MS = 600L

    /** Press at the start for [holdMs], move in [moveMs], optionally rest at the end before lifting. */
    fun drag(
        x1: Float, y1: Float, x2: Float, y2: Float,
        holdMs: Long = DEFAULT_DRAG_HOLD_MS,
        moveMs: Long = DEFAULT_DRAG_MOVE_MS,
        endHoldMs: Long = 0L,
    ): List<Segment> {
        if (holdMs < 0 || endHoldMs < 0) throw Invalid("--hold-ms and --end-hold-ms must be >= 0")
        val start = x1 to y1
        val end = x2 to y2
        val out = mutableListOf<Segment>()
        if (holdMs > 0) out += Segment(listOf(start), holdMs)
        out += Segment(listOf(start, end), moveMs)
        if (endHoldMs > 0) out += Segment(listOf(end), endHoldMs)
        return checked(out)
    }

    /**
     * `x,y:x,y:...` - one stroke over the whole path in [durationMs]
     * (default 100 ms per point), after an optional hold on the first point.
     *
     * `x,y:x,y@ms:...` - timed: `@ms` is the time taken to reach that point
     * from the one before, each leg its own segment. Repeating a point holds
     * there. Every point after the first needs a time, and --duration does
     * not apply.
     */
    fun path(spec: String, durationMs: Long?, holdMs: Long = 0L): List<Segment> {
        if (holdMs < 0) throw Invalid("--hold-ms must be >= 0")
        val parsed = spec.split(":").filter { it.isNotBlank() }.map(::point)
        if (parsed.size < 2) throw Invalid("need >= 2 points")
        val out = mutableListOf<Segment>()
        val first = parsed.first()
        if (first.second != null) throw Invalid("the first point takes no @ms: it is where the finger goes down")
        if (holdMs > 0) out += Segment(listOf(first.first), holdMs)
        val timed = parsed.any { it.second != null }
        if (!timed) {
            out += Segment(parsed.map { it.first }, durationMs ?: (parsed.size * 100L))
            return checked(out)
        }
        if (durationMs != null) throw Invalid("--duration does not apply to a path with @ms times")
        for (i in 1 until parsed.size) {
            val ms = parsed[i].second
                ?: throw Invalid("point ${i + 1} has no @ms: in a timed path every point after the first needs one")
            out += Segment(listOf(parsed[i - 1].first, parsed[i].first), ms)
        }
        return checked(out)
    }

    private fun point(token: String): Pair<Pair<Float, Float>, Long?> {
        val at = token.split("@")
        val xy = at[0].split(",")
        val x = xy.getOrNull(0)?.trim()?.toFloatOrNull()
        val y = xy.getOrNull(1)?.trim()?.toFloatOrNull()
        if (at.size > 2 || xy.size != 2 || x == null || y == null) throw Invalid("bad point: $token")
        val ms = if (at.size == 2) {
            at[1].trim().toLongOrNull() ?: throw Invalid("bad time in point: $token")
        } else null
        return (x to y) to ms
    }

    private fun checked(segments: List<Segment>): List<Segment> {
        for (s in segments) {
            if (s.durationMs <= 0) throw Invalid("every duration must be > 0 ms")
            if (s.durationMs > MAX_SEGMENT_MS) throw Invalid("one segment lasts at most $MAX_SEGMENT_MS ms")
            // The platform refuses a path that leaves the screen on the top or left.
            if (s.points.any { it.first < 0 || it.second < 0 }) throw Invalid("coordinates must be >= 0")
        }
        if (totalMs(segments) > MAX_TOTAL_MS) throw Invalid("the whole gesture lasts at most $MAX_TOTAL_MS ms")
        return segments
    }

    fun totalMs(segments: List<Segment>): Long = segments.sumOf { it.durationMs }
}
