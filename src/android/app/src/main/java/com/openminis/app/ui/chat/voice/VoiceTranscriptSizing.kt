package com.openminis.app.ui.chat.voice

import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * [PAR-261101-08] How much room the voice panel's transcript gets, and in which
 * text style. Final form of iOS FIX-261025-25 and FIX-261027-04.
 */
internal object VoiceTranscriptSizing {
    /** How far past its top the transcript is pulled before release collapses the panel. */
    val COLLAPSE_PULL = 60.dp

    /** The composer's row under the panel. */
    private val COMPOSER_ROW = 56.dp
    private val STATUS_ROW = 48.dp
    /** Three lines of the transcript, the least an edit may show. */
    private val MIN_EDIT_BAND = 72.dp
    private val MIN_DISPLAY_BAND = 44.dp
    private val APP_BAR = 64.dp
    private val TOOL_PREVIEW_ROW = 74.dp

    /**
     * The smaller of 60% of the screen and the composer's 85% share of what is
     * visible above the keyboard. 60% alone ignored the keyboard, so an editor
     * ran up under the app bar.
     */
    fun maxPanel(screenHeight: Dp, imeHeight: Dp): Dp {
        val visible = (screenHeight - imeHeight).coerceAtLeast(0.dp)
        return minOf(screenHeight * 0.6f, visible * 0.85f - COMPOSER_ROW).coerceAtLeast(0.dp)
    }

    /**
     * [PAR-261101-15] Whether the floating tool preview gives its row to an
     * editing panel: true when the app bar, the preview, [panel] and the
     * composer's row do not all fit above the keyboard. Editing only: the mic
     * and chip are gone then and every line left is the text being corrected.
     * Hiding the preview does not change [panel], so this cannot oscillate.
     */
    fun toolPreviewYields(editing: Boolean, panel: Dp, visible: Dp): Boolean =
        editing && visible - panel - COMPOSER_ROW - APP_BAR < TOOL_PREVIEW_ROW

    /**
     * The transcript band. Displaying, it shares the panel with the mic and
     * the model chip. Editing, they are gone, and at least three lines show
     * even when that passes [maxPanel]: the keyboard is what the user came
     * for, and an editor half a line tall is useless.
     */
    fun bandMax(maxPanel: Dp, expandedBase: Dp, editing: Boolean): Dp =
        if (editing) (maxPanel - STATUS_ROW).coerceAtLeast(MIN_EDIT_BAND)
        else (maxPanel - expandedBase).coerceAtLeast(MIN_DISPLAY_BAND)

    /**
     * The text style to use, largest first ([heights] is the transcript's
     * height in each). A step is taken only on overflow, and steps only go
     * down while one transcript lasts, so the size never pumps as words arrive.
     * Cleared, it starts over; when the band grew (keyboard down, rotation) it
     * takes the largest that fits, measured before anything is shown in it.
     */
    fun nextStep(current: Int, cleared: Boolean, heights: List<Int>, band: Int, bandGrew: Boolean): Int {
        if (cleared) return 0
        val fitting = heights.indexOfFirst { it <= band }.let { if (it < 0) heights.lastIndex else it }
        return if (bandGrew) fitting else maxOf(current, fitting)
    }
}

/**
 * [PAR-261101-14] What a drag on the transcript does once the text has nothing
 * left to scroll (iOS d5c3a5f1f). Any movement of the text starts the count
 * again, so a pull is only ever measured from the end the text reached.
 */
internal class TranscriptPull(private val collapsePx: Float) {
    enum class Release { None, Collapse, Send }

    /** Positive past the top (finger moving down), negative past the end. */
    private var pull = 0f

    /** Returns how far past the end the transcript is being pulled, in px. */
    fun onScroll(consumedY: Float, availableY: Float): Float {
        if (consumedY != 0f) pull = 0f
        pull += availableY
        return (-pull).coerceAtLeast(0f)
    }

    fun release(): Release {
        val result = when {
            pull >= collapsePx -> Release.Collapse
            pull < 0f -> Release.Send
            else -> Release.None
        }
        pull = 0f
        return result
    }
}

/**
 * [PAR-261114-01] A vertical drag on the voice panel itself (not on a
 * transcript that scrolls - that one is [TranscriptPull]): down collapses the
 * expanded panel, up expands the compact one, on release, as iOS
 * InlineVoiceInputView's panel drag. The other two directions are not the
 * panel's: up on the expanded panel is the composer's swipe-to-send, down on
 * the compact one does nothing.
 */
internal object VoicePanelDrag {
    /** iOS acts on a release more than 18pt from where the drag began. */
    val THRESHOLD = 18.dp

    /**
     * Whether the panel takes a drag that has just passed the touch slop, with
     * [dy] its vertical travel so far (positive is down). A drag it takes is
     * consumed, so it never doubles as a swipe-to-send.
     */
    fun claims(expanded: Boolean, dy: Float): Boolean = if (expanded) dy > 0f else dy < 0f

    /** The new expanded state after a claimed drag ended [totalDy] from its start, or null to stay. */
    fun release(expanded: Boolean, totalDy: Float, thresholdPx: Float): Boolean? = when {
        expanded && totalDy > thresholdPx -> false
        !expanded && totalDy < -thresholdPx -> true
        else -> null
    }
}
