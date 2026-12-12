package com.openminis.app.ui.floating

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * [FEAT-261111-08] Geometry of the chat's floating icons (port of iOS
 * FloatingWindowLayout, its final G9-G12 rules).
 *
 * A floating item is either its own preview on screen (nothing drawn here) or
 * a round icon on one side of the chat page. This file places the icon: which
 * side, how high, and what it keeps clear of.
 *
 * Pure Kotlin, in dp, in the coordinates of the chat page's floating layer
 * (its top-left is 0,0). The layer is the chat page itself, so in a list-detail
 * layout it is only the detail column and the icons never cover the session
 * list. The layer already sits below the top bar and above the keyboard (the
 * chat page pads itself for the IME), so a keyboard rising shrinks [bounds]
 * and every icon is placed again by the same rule.
 *
 * An icon is stored as a side plus a fraction of the usable height, never as an
 * absolute position, so a resize keeps a height the user dragged to.
 */
data class FRect(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top
    val centerX: Float get() = (left + right) / 2f
    val centerY: Float get() = (top + bottom) / 2f
    val isEmpty: Boolean get() = width <= 0f || height <= 0f

    fun inflate(by: Float) = FRect(left - by, top - by, right + by, bottom + by)

    /** Open-interval overlap: touching edges do not count. */
    fun intersects(o: FRect): Boolean =
        left < o.right && o.left < right && top < o.bottom && o.top < bottom

    companion object {
        fun ofSize(x: Float, y: Float, w: Float, h: Float) = FRect(x, y, x + w, y + h)
    }
}

enum class FloatingEdge { LEADING, TRAILING }

/**
 * What the icons keep clear of besides the layer's own edges.
 *
 * [bottomObstruction]: how far the composer (input bar, plus the tool status
 * bar when it is up) reaches up from the layer's bottom; it spans the whole
 * width. [obstacles]: controls the icons must never cover, judged by their real
 * X and Y (a button on the right never pushes an icon on the left). [folds]: a
 * horizontal hinge of a half-open foldable.
 */
data class FloatingAvoidance(
    val bottomObstruction: Float = 0f,
    val obstacles: List<FRect> = emptyList(),
    val folds: List<FRect> = emptyList(),
)

/** Where one icon wants to be. */
data class FloatingIconPlacement(val edge: FloatingEdge, val yFraction: Float)

object FloatingLayout {
    /** Gap kept to the layer's left, right and top edges. */
    const val MARGIN = 8f
    /** Diameter of the icon. */
    const val ICON_SIZE = 52f
    /** Gap an icon keeps from what is below it, an obstacle, a fold and another icon. */
    const val GAP = 6f
    /**
     * Where an icon the user has not placed asks to sit: the lowest spot of its
     * side, just above the composer. Moved up only when something is there.
     */
    const val DEFAULT_Y_FRACTION = 1f
    /** Below this usable height the composer is ignored, so an icon always has room. */
    const val MIN_USABLE_HEIGHT = 90f

    /** The rectangle icons may occupy. */
    fun usableRect(width: Float, height: Float, avoid: FloatingAvoidance): FRect {
        fun rect(bottom: Float): FRect {
            val w = width - 2 * MARGIN
            val h = height - MARGIN - bottom - GAP
            return FRect.ofSize(MARGIN, MARGIN, max(0f, w), max(0f, h))
        }
        val full = rect(max(0f, avoid.bottomObstruction))
        if (full.height >= MIN_USABLE_HEIGHT) return full
        return rect(0f)
    }

    /**
     * The side an icon docks to: the left one (the right has the scroll
     * buttons, the read-aloud capsule and the message actions) unless the user
     * dragged it right ([preferred]). A side with no free spot gives way.
     */
    fun minimizedEdge(preferred: FloatingEdge?, width: Float, height: Float, avoid: FloatingAvoidance): FloatingEdge {
        val first = preferred ?: FloatingEdge.LEADING
        val other = if (first == FloatingEdge.LEADING) FloatingEdge.TRAILING else FloatingEdge.LEADING
        if (freeY(first, width, height, avoid, null) != null) return first
        return if (freeY(other, width, height, avoid, null) != null) other else first
    }

    /**
     * The icon on [edge], its top at [yFraction] of the usable travel, then
     * moved up or down (whichever is nearer) off every obstacle and fold in
     * its column. With no free spot at all it keeps the asked place.
     */
    fun iconFrame(edge: FloatingEdge, yFraction: Float, width: Float, height: Float, avoid: FloatingAvoidance): FRect {
        val usable = usableRect(width, height, avoid)
        val f = yFraction.coerceIn(0f, 1f)
        val travel = max(0f, usable.height - ICON_SIZE)
        val want = usable.top + travel * f
        val y = freeY(edge, width, height, avoid, want) ?: want
        return FRect.ofSize(iconX(edge, usable), y, ICON_SIZE, ICON_SIZE)
    }

    private fun iconX(edge: FloatingEdge, usable: FRect): Float =
        if (edge == FloatingEdge.LEADING) usable.left else usable.right - ICON_SIZE

    /** The side an icon dropped with its centre at [centerX] snaps to. */
    fun dragEdge(centerX: Float, width: Float, height: Float, avoid: FloatingAvoidance): FloatingEdge =
        if (centerX < usableRect(width, height, avoid).centerX) FloatingEdge.LEADING else FloatingEdge.TRAILING

    /**
     * Every icon on screen at once (up to three per chat), none on another:
     * placed one after the other, each keeping clear of those already placed
     * as of any other obstacle. Same order in as out.
     */
    fun iconFrames(icons: List<FloatingIconPlacement>, width: Float, height: Float, avoid: FloatingAvoidance): List<FRect> {
        val taken = mutableListOf<FRect>()
        return icons.map { p ->
            val a = avoid.copy(obstacles = avoid.obstacles + taken)
            iconFrame(p.edge, p.yFraction, width, height, a).also { taken += it }
        }
    }

    /**
     * The free top y nearest [wantY] (null: the top one first) for an icon on
     * [edge], or null when the whole side is blocked. Obstacles count only
     * when they overlap the icon's own column (real X), inflated by [GAP].
     */
    fun freeY(edge: FloatingEdge, width: Float, height: Float, avoid: FloatingAvoidance, wantY: Float?): Float? {
        val usable = usableRect(width, height, avoid)
        val lo = usable.top
        val hi = usable.top + max(0f, usable.height - ICON_SIZE)
        val x = iconX(edge, usable)
        val blocks = (avoid.obstacles + avoid.folds)
            .filter { !it.isEmpty }
            .map { it.inflate(GAP) }
            .filter { it.left < x + ICON_SIZE && it.right > x }
        fun free(y: Float): Boolean {
            val r = FRect.ofSize(x, y, ICON_SIZE, ICON_SIZE)
            return blocks.none { it.intersects(r) }
        }
        val want = min(max(wantY ?: lo, lo), hi)
        val candidates = mutableListOf(want, lo, hi)
        for (b in blocks) { candidates += b.top - ICON_SIZE; candidates += b.bottom }
        return candidates
            .filter { it >= lo - 0.01f && it <= hi + 0.01f && free(it) }
            .minByOrNull { abs(it - want) }
    }

    /** Where along its side an icon dropped with its centre at [centerY] rests. */
    fun yFraction(centerY: Float, width: Float, height: Float, avoid: FloatingAvoidance): Float {
        val usable = usableRect(width, height, avoid)
        val travel = usable.height - ICON_SIZE
        if (travel <= 0f) return 0f
        return ((centerY - ICON_SIZE / 2 - usable.top) / travel).coerceIn(0f, 1f)
    }

    /**
     * The hinges an icon has to avoid: horizontal ones only. A vertical hinge
     * runs top to bottom between the halves, so it never meets an icon docked
     * to a side of the chat column (a list-detail layout puts the hinge
     * between the list and the chat, outside the layer).
     */
    fun foldsToAvoid(hinges: List<Pair<FRect, Boolean>>): List<FRect> =
        hinges.filter { (rect, vertical) -> !vertical && !rect.isEmpty }.map { it.first }
}

/**
 * [FEAT-261111-08] Pulling a preview down far enough floats it instead of
 * closing it (port of iOS FloatingPullRules). A short pull springs back, a
 * pull past the preview's own dismiss distance closes it, a long one floats.
 */
object FloatingPullRules {
    const val MIN_FLOAT_PULL = 200f
    const val FLOAT_FRACTION = 0.28f

    fun floatThreshold(containerHeight: Float): Float = max(MIN_FLOAT_PULL, containerHeight * FLOAT_FRACTION)

    enum class Outcome { STAY, DISMISS, FLOAT }

    fun outcome(pulled: Float, dismissThreshold: Float, containerHeight: Float, floatAllowed: Boolean): Outcome {
        if (floatAllowed && pulled >= floatThreshold(containerHeight)) return Outcome.FLOAT
        return if (pulled >= dismissThreshold) Outcome.DISMISS else Outcome.STAY
    }
}
