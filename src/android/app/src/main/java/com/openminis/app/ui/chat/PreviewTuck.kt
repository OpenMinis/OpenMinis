package com.openminis.app.ui.chat

import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.layout.AlignmentLine
import androidx.compose.ui.layout.HorizontalAlignmentLine
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.layout.VerticalAlignmentLine
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

// BEGIN TailNotchRule
/**
 * [FIX-261116-11] The corner of the list's last row that the tool preview
 * thumbnail stands over, once the list has come down beside it. All px, in
 * the row's own box.
 */
internal data class TailNotch(
    /** From the row's side the thumbnail is on to where a line must end to be clear ([TailNotchRule.BUFFER] included). */
    val width: Float,
    /** From the row's bottom up to where a line must stay above to be clear (the buffer included). */
    val band: Float,
    /** How far the list comes down beside the thumbnail. */
    val rise: Float,
    val onRight: Boolean,
)

/**
 * [FIX-261116-11] How far the list's last row may come down beside the tool
 * preview thumbnail - the rule of iOS FIX-261116-08 / -10 (`TailNotchRule`),
 * worked out while the row is measured.
 *
 * It was a look taken every 250 ms after layout: a chat opened with its last
 * row standing above the thumbnail and came down up to a quarter of a second
 * later. Here the corner is an INPUT of the row's measurement: it is derived
 * from what the list already has (the row's width, the bar's fixed metrics,
 * which side the thumbnail is on) and the row is measured once, at its final
 * height. Nothing waits for the thumbnail to report where it is.
 *
 * Dependencies run one way: bar metrics, layout direction and row width ->
 * notch -> the tail row's height -> nothing. The bar's frame does not depend
 * on the list, and the list's bottom padding no longer depends on the row.
 *
 * Unlike iOS a line cannot be re-broken short of the thumbnail (Compose text
 * has no exclusion area), so a line that reaches it is always the case iOS
 * calls blocked: the list comes down only as far as it can without covering
 * that line.
 */
internal object TailNotchRule {
    /** FloatingToolStatusBar: the thumbnail's width, its inset in the bar, the bar's side padding (dp). */
    const val THUMBNAIL_WIDTH = 100f
    const val THUMBNAIL_INSET = 10f
    const val BAR_PADDING = 12f
    /** ChatScreen: the message list's side padding (dp). A row is that much narrower than the bar's column on each side. */
    const val LIST_PADDING = 16f
    /**
     * The one clearance kept between a line and the thumbnail, on every side
     * (dp). A line counts as meeting the thumbnail when its box, grown by
     * this, meets the thumbnail's rectangle - and only then.
     */
    const val BUFFER = 6f
    /** A drop smaller than this is not worth a move (dp). */
    const val MINIMUM_DROP = 12f
    /** Two lengths closer than this are the same (px). */
    const val TOLERANCE = 0.5f
    /** The most lines looked at from the end of a text. */
    const val LINE_LIMIT = 12

    /**
     * The notch of a list row [rowWidth] px wide. [rise]: the
     * thumbnail's height above the bar; [listGap]: what the list keeps above
     * the bar (both px). null: no thumbnail, or a row too narrow to tell.
     */
    fun notch(rowWidth: Float, rise: Float, listGap: Float, density: Float, onRight: Boolean): TailNotch? {
        // The thumbnail's inner edge, from the row's side it is on.
        val reach = (BAR_PADDING + THUMBNAIL_INSET + THUMBNAIL_WIDTH - LIST_PADDING) * density
        if (rise <= TOLERANCE || rowWidth <= reach) return null
        val width = reach + BUFFER * density
        // With the list down by `rise` the thumbnail's top stands
        // `rise - listGap` above the row's bottom.
        val band = rise - listGap + BUFFER * density
        if (band <= TOLERANCE) return null
        return TailNotch(width = width, band = band, rise = rise, onRight = onRight)
    }

    fun same(a: TailNotch?, b: TailNotch?): Boolean = when {
        a == null || b == null -> a == null && b == null
        else -> a.onRight == b.onRight && kotlin.math.abs(a.width - b.width) < TOLERANCE &&
            kotlin.math.abs(a.band - b.band) < TOLERANCE && kotlin.math.abs(a.rise - b.rise) < TOLERANCE
    }

    /** One line (or one box) of the row. */
    data class Line(
        /** Its bottom, from the row's top. */
        val maxY: Float,
        /** How far it reaches towards the thumbnail's side, from the row's other side. */
        val reach: Float,
    )

    /** Whether a line meets the thumbnail once the list is all the way down. */
    fun meets(line: Line, height: Float, rowWidth: Float, notch: TailNotch): Boolean =
        line.maxY > height - notch.band + TOLERANCE && line.reach > rowWidth - notch.width + TOLERANCE

    /**
     * How far the list comes down beside the thumbnail for a row [height] px
     * tall. All the way ([TailNotch.rise]) when no line meets the thumbnail;
     * otherwise as far as it can before the lowest line reaching the
     * thumbnail would be within the buffer of its top, or 0 when that is not
     * worth a move. O(lines), comparisons only.
     */
    fun drop(lines: List<Line>, height: Float, rowWidth: Float, notch: TailNotch, density: Float): Float {
        if (lines.none { meets(it, height, rowWidth, notch) }) return notch.rise
        val lowest = lines.filter { it.reach > rowWidth - notch.width + TOLERANCE }.maxOf { it.maxY }
        // Down by `d` the band is `notch.band - (notch.rise - d)` tall.
        val drop = minOf(notch.rise, (height - lowest) + notch.rise - notch.band)
        return if (drop >= MINIMUM_DROP * density) drop else 0f
    }
}
// END TailNotchRule

/**
 * [PAR-261101-20] Whether the list's last line may run down beside the tool
 * preview. Final form of iOS 3ce2dcfa2, c2680407e, 1ce26541b, 8517cdf13 and
 * 2cea79ee2. With the thumbnail on the trailing side the text no longer needs
 * the row above it, so a line that ends short of it keeps the usual gap above
 * the status bar instead of leaving an empty line.
 *
 * Distances are dp of room between the tail's ink and the thumbnail.
 */
internal object PreviewTuckRule {
    /**
     * iOS enters at 16 (UI-261027-03). Lower here for the owner's "use the
     * space": 13.9dp on a Pixel 6 stayed out with the line plainly clear of
     * the thumbnail, and [STATIC_EXIT] is what keeps text off its edge.
     */
    private const val STATIC_ENTER = 12f
    private const val STATIC_EXIT = 8f
    private const val STREAMING_ENTER = 48f
    private const val STREAMING_EXIT = 12f
    /** Streaming text grows into the thumbnail: leave before it arrives. */
    private const val LOOK_AHEAD = 24f
    /** After leaving, so text growing through the edge does not alternate. */
    const val RETUCK_WAIT_MS = 1_500L
    /** A tail between rows has no measure for a moment; that is not a change. */
    const val UNMEASURED_GRACE_MS = 300L

    fun next(
        tucked: Boolean,
        room: Float?,
        streaming: Boolean,
        sinceUntuckMs: Long,
        unmeasuredMs: Long,
        tailOffScreen: Boolean = false,
    ): Boolean {
        // [UI-261101-10] A row scrolled away says nothing about the line. As
        // on iOS it keeps what is applied: dropping it here also moved the
        // list under the reader, and streaming then held the way back at
        // STREAMING_ENTER, 40 s on a Pixel 6 with 41dp of room.
        if (room == null) return tucked && (tailOffScreen || unmeasuredMs < UNMEASURED_GRACE_MS)
        if (tucked) return room >= if (streaming) STREAMING_EXIT + LOOK_AHEAD else STATIC_EXIT
        if (streaming && sinceUntuckMs < RETUCK_WAIT_MS) return false
        return room >= if (streaming) STREAMING_ENTER else STATIC_ENTER
    }

    /**
     * The rightmost ink of the lines that would sit beside the thumbnail,
     * given as (bottom, right) from the top line down. [besidePx] is how far
     * above the tucked tail's bottom the thumbnail reaches: the tuck moves the
     * text down by the bar's rise less the usual gap above the bar, so a line
     * above that clears it and may run as wide as it likes, as on iOS, which
     * looks at the last line only (UI-261101-10).
     */
    fun tailRight(lines: List<Pair<Float, Float>>, besidePx: Float): Float? {
        val bottom = lines.lastOrNull()?.first ?: return null
        return lines.filter { it.first > bottom - besidePx }.maxOf { it.second }
    }

    /**
     * What ends a line short of its advance: a full-width stop or closing
     * bracket is drawn in the near half of its box. The line's ink is what
     * has to clear the thumbnail, as on iOS since UI-261027-03; Compose gives
     * no glyph bounds, so half the box stands for the blank.
     */
    fun blankAfter(last: Char, advance: Float): Float =
        if (last in FULL_WIDTH_CLOSERS) advance / 2 else 0f

    private const val FULL_WIDTH_CLOSERS = "\u3002\uFF0C\u3001\uFF1B\uFF1A\uFF01\uFF1F\uFF0E\uFF09\u3011\u300B\u300D\u300F\u3009\uFF3D\uFF5D"

    /** Below the tail's last line the row holds only its padding; more is a code block or a table. */
    const val MAX_TAIL_SLACK = 14f

    /**
     * The row that ends the list as drawn. A reply's usage row closes it but
     * has no height until tapped, and a text row under it was never measured,
     * so a finished reply never tucked. iOS likewise walks back over empty rows.
     */
    fun tailItem(items: List<FlatChatItem>, usageShown: (String) -> Boolean): FlatChatItem? =
        items.lastOrNull { it !is FlatChatItem.AssistantUsage || usageShown(it.messageId) }

    /** The widest a tool capsule may be: short of the thumbnail, never unusable. */
    fun capsuleCap(thumbnailLeft: Dp): Dp = (thumbnailLeft - 40.dp).coerceAtLeast(96.dp)

    /** [PAR-261115-01] Touching edges are not an overlap (px). */
    const val COVER_SLACK = 1f

    /**
     * [PAR-261115-01] Whether the thumbnail covers a tool capsule, so it ends
     * short of it ([capsuleCap]). iOS FIX-261115-16 (6ad2288d0,
     * `ToolCapsuleCoverRule`): before, every capsule in the chat was cut
     * whenever the thumbnail sat on the trailing side - older capsules up
     * the list, and the latest one once a thinking block, the typing line
     * or text had come in under it.
     *
     * A capsule is cut only when both hold:
     *  - it is in the latest tool row of the reply under way (no tool row
     *    after it), and
     *  - it meets the thumbnail vertically - where it is now, or, for the
     *    row that ends the list, where it will be once the list has come
     *    down beside the thumbnail ([pendingDrop], the tuck's drop not yet
     *    applied): without that the last capsule would stay wide, never
     *    leave the tuck room, and never meet the thumbnail.
     * The latest capsule with rows under it keeps giving way while part of
     * it is still beside the thumbnail and gets its full width once pushed
     * clear (releasing it earlier would put its title under the thumbnail).
     * All values in root px.
     */
    fun capsuleCovered(
        capsuleTop: Float,
        capsuleBottom: Float,
        thumbnailTop: Float,
        thumbnailBottom: Float,
        inLatestToolRow: Boolean,
        rowEndsList: Boolean,
        pendingDrop: Float,
    ): Boolean {
        if (!inLatestToolRow || capsuleBottom <= capsuleTop || thumbnailBottom <= thumbnailTop) return false
        fun meets(dy: Float) = capsuleBottom + dy > thumbnailTop + COVER_SLACK && capsuleTop + dy < thumbnailBottom - COVER_SLACK
        if (meets(0f)) return true
        return rowEndsList && pendingDrop > 0.5f && meets(pendingDrop)
    }

    /**
     * [PAR-261115-01] The latest tool row of the list's last message, as an
     * index from the end, given each row from the end as (its message, is it
     * a tool row). Only the last message's rows are looked at: a row of
     * another message, or of none, ends the search. null: no tool row.
     */
    fun latestToolRow(fromEnd: List<Pair<String?, Boolean>>): Int? {
        val message = fromEnd.firstOrNull()?.first ?: return null
        for ((i, row) in fromEnd.withIndex()) {
            if (row.first != message) return null
            if (row.second) return i
        }
        return null
    }

    /** The key of the list's latest tool row ([latestToolRow]); null: none. */
    fun latestToolRowKey(items: List<FlatChatItem>): String? {
        val fromEnd = items.asReversed().asSequence().take(COVER_SCAN_LIMIT)
            .map { it.tuckMessageId() to (it is FlatChatItem.AssistantToolUse || it is FlatChatItem.AssistantToolGroup) }
            .toList()
        return latestToolRow(fromEnd)?.let { items[items.size - 1 - it].key }
    }

    /** The most rows looked back over for it (a reply's rows after its last tool). */
    private const val COVER_SCAN_LIMIT = 64
}

/** [PAR-261115-01] The message a row belongs to; null for none. */
internal fun FlatChatItem.tuckMessageId(): String? = when (this) {
    is FlatChatItem.UserBubble -> message.id
    is FlatChatItem.AssistantHeader -> messageId
    is FlatChatItem.ScheduledTaskCardItem -> message.id
    is FlatChatItem.AgentCallbackCard -> message.id
    is FlatChatItem.AssistantText -> messageId
    is FlatChatItem.AssistantMarkdownBlock -> messageId
    is FlatChatItem.AssistantThinking -> messageId
    is FlatChatItem.AssistantToolUse -> messageId
    is FlatChatItem.AssistantToolGroup -> messageId
    is FlatChatItem.AssistantInfo -> messageId
    is FlatChatItem.AssistantTyping -> messageId
    is FlatChatItem.AssistantError -> messageId
    is FlatChatItem.AssistantUsage -> messageId
    is FlatChatItem.AssistantLegacyContent -> messageId
    else -> null
}

/**
 * [FIX-261116-11] Where a text or a box of the list's last row stands inside
 * that row, told to the row while it is measured: alignment lines travel up
 * with the measurement, so the row knows it in the same pass, before
 * anything is placed. One set per node, so the row can tell them apart.
 */
internal class TailProbe {
    val left = VerticalAlignmentLine(::minOf)
    val right = VerticalAlignmentLine(::maxOf)
    val top = HorizontalAlignmentLine(::minOf)
    val bottom = HorizontalAlignmentLine(::maxOf)
}

/**
 * [onMeasured] enrolls the node with the tuck: here, not in an effect, since
 * a list row's effects run after the row has been measured for the first
 * time, and that first measurement is the one that must be final.
 */
internal fun Modifier.tailProbe(probe: TailProbe, onMeasured: () -> Unit): Modifier = layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    onMeasured()
    layout(
        placeable.width,
        placeable.height,
        mapOf(probe.left to 0, probe.top to 0, probe.right to placeable.width, probe.bottom to placeable.height),
    ) { placeable.place(0, 0) }
}

/** One per chat. Everything here runs on the main thread. */
internal class PreviewTuckState {
    class TextNode(
        val coords: () -> LayoutCoordinates?,
        val layout: () -> TextLayoutResult?,
        val probe: TailProbe = TailProbe(),
    )

    val texts = ArrayList<TextNode>()
    /** [FIX-261116-11] The tail row's capsules and typing line ([previewTuckTail]). */
    val boxes = ArrayList<TailProbe>()
    var boxRight: Float? = null

    // [FIX-261116-11] What the tail row's measurement reads ([spaceFor]).
    // `active` and `streaming` are written while ChatScreen composes, so a
    // change reaches the row in the same frame as the list's padding.
    var active by mutableStateOf(false)
    var streaming by mutableStateOf(false)
    /** The thumbnail's height above the bar, and what the list keeps above the bar (px). */
    var risePx = 0f
    var gapPx = 0f
    var density = 1f
    /** Bumped when a tail text is laid out again without its row being measured. */
    private val layoutVersion = mutableIntStateOf(0)
    private var inRowMeasure = false
    /** The room the tail row keeps under its content now (px). */
    var appliedSpacePx = 0f
        private set
    private var loggedSpace = -1
    /** What the last judgement went by, for the log line (written out only when the room changes). */
    private var judgedBy = "-"
    private var judgedLines: List<TailNotchRule.Line>? = null

    /** A tail text has a new layout. */
    fun textLaidOut() {
        if (!inRowMeasure) layoutVersion.intValue++
    }

    /** Measures the tail row's content; texts laid out inside need no second look. */
    inline fun <T> measuringRow(block: () -> T): T {
        inRowMeasure = true
        try {
            return block()
        } finally {
            inRowMeasure = false
        }
    }

    /**
     * [FIX-261116-11] The room the list's last row keeps under its content,
     * decided while it is measured: none when the row may stand beside the
     * thumbnail, the thumbnail's rise when it must stay above it. [row] is
     * the row's content, just measured.
     *
     * A finished reply is judged by [TailNotchRule] from this one
     * measurement. While a reply streams the 250 ms look ([tick]) decides,
     * as before: text growing token by token must not move the list on each
     * one.
     */
    fun spaceFor(row: Placeable, rtl: Boolean): Int {
        if (!active) return applied(0f)
        if (streaming) return applied(if (tucked) 0f else risePx)
        layoutVersion.intValue
        val width = row.width.toFloat()
        val height = row.height.toFloat()
        val notch = TailNotchRule.notch(width, risePx, gapPx, density, onRight = !rtl)
        judgedBy = "no-notch"
        judgedLines = null
        val lines = if (notch == null) null else tailLines(row, width, height, notch.onRight)
        val drop = if (notch == null || lines == null) 0f else TailNotchRule.drop(lines, height, width, notch, density)
        // Not observed: this measurement must not be redone for its own answer.
        androidx.compose.runtime.snapshots.Snapshot.withoutReadObservation {
            if (tucked != (drop > 0f)) tucked = drop > 0f
        }
        return applied(risePx - drop)
    }

    private fun applied(space: Float): Int {
        appliedSpacePx = space
        val px = Math.round(space)
        if (px != loggedSpace) {
            loggedSpace = px
            com.openminis.app.logging.AppLogger.debug("PreviewTuck") {
                "[PreviewTuck] row space=$px rise=${risePx.toInt()} active=$active streaming=$streaming by=$judgedBy " +
                    judgedLines?.take(2)?.joinToString { "(${it.maxY.toInt()},${it.reach.toInt()})" }.orEmpty()
            }
        }
        return px
    }

    /**
     * The row's boxes, or else the last lines of its lowest text, as
     * [TailNotchRule.Line]. null: nothing to judge by, or something stands
     * under the text (a code block, a table) - the row stays above.
     */
    private fun tailLines(row: Placeable, width: Float, height: Float, onRight: Boolean): List<TailNotchRule.Line>? {
        val boxLines = boxes.mapNotNull { box ->
            val bottom = row[box.bottom]
            if (bottom == AlignmentLine.Unspecified) return@mapNotNull null
            TailNotchRule.Line(
                maxY = bottom.toFloat(),
                reach = if (onRight) row[box.right].toFloat() else width - row[box.left],
            )
        }
        if (boxLines.isNotEmpty()) {
            judgedBy = "boxes"
            judgedLines = boxLines
            return boxLines
        }
        var lowest: TextNode? = null
        var lowestBottom = AlignmentLine.Unspecified
        for (node in texts) {
            val bottom = row[node.probe.bottom]
            if (bottom != AlignmentLine.Unspecified && (lowest == null || bottom > lowestBottom)) {
                lowest = node
                lowestBottom = bottom
            }
        }
        val node = lowest
        if (node == null) {
            judgedBy = "no-text"
            return null
        }
        val result = node.layout()
        if (result == null) {
            judgedBy = "no-layout"
            return null
        }
        val top = row[node.probe.top].toFloat()
        val left = row[node.probe.left].toFloat()
        val last = result.lineCount - 1
        if (last < 0 || height - (top + result.getLineBottom(last)) > PreviewTuckRule.MAX_TAIL_SLACK * density) {
            judgedBy = "under-text"
            return null
        }
        val lines = (last downTo maxOf(0, last - TailNotchRule.LINE_LIMIT + 1)).map { i ->
            val ink = lineInkBox(result, i)
            TailNotchRule.Line(
                maxY = top + ink.bottom,
                reach = if (onRight) left + inkRight(result, i, ink.right) else width - (left + ink.left),
            )
        }
        judgedBy = "text"
        judgedLines = lines
        return lines
    }
    /** The tail row's bottom in root px. */
    var rowBottom: Float? = null
    /** The thumbnail's left edge in root px, while it sits on the trailing side. */
    var thumbnailLeft by mutableStateOf<Float?>(null)
    /** [PAR-261115-01] The thumbnail's top and bottom in root px (with [thumbnailLeft]). */
    var thumbnailTop by mutableStateOf<Float?>(null)
    var thumbnailBottom by mutableStateOf<Float?>(null)
    /**
     * [PAR-261115-01] How far the list comes down when the tail tucks (the
     * bottom reserve's change), in px: a capsule ending the list is judged
     * where it will be ([PreviewTuckRule.capsuleCovered]'s pendingDrop).
     */
    var dropPx by mutableStateOf(0f)
    var tucked by mutableStateOf(false)
        private set

    private var lastUntuckMs = 0L
    private var unmeasuredSinceMs: Long? = null
    private var loggedRoom: Int? = null

    /** The rightmost ink of what would sit beside the thumbnail: [PreviewTuckRule.tailRight]. */
    private fun tailRight(besidePx: Float, slackPx: Float): Float? {
        boxRight?.let { return it }
        val node = texts.asSequence()
            .mapNotNull { n -> n.coords()?.takeIf { it.isAttached }?.let { c -> n.layout()?.let { c to it } } }
            .maxByOrNull { (c, r) -> c.localToRoot(Offset(0f, r.size.height.toFloat())).y }
            ?: return null
        val (coords, result) = node
        val lines = lineInkBoxes(result).mapIndexed { i, box -> box.bottom to inkRight(result, i, box.right) }
        val right = PreviewTuckRule.tailRight(lines, besidePx) ?: return null
        // [FIX-261116-11] The row's bottom without the room it keeps for the thumbnail.
        val row = rowBottom?.let { it - appliedSpacePx }
        if (row != null && row - coords.localToRoot(Offset(0f, lines.last().first)).y > slackPx) return null
        return coords.localToRoot(Offset(right, 0f)).x
    }

    private fun inkRight(result: TextLayoutResult, line: Int, right: Float): Float {
        val text = result.layoutInput.text.text
        var last = minOf(result.getLineEnd(line, visibleEnd = true), text.length) - 1
        while (last >= 0 && text[last].isWhitespace()) last--
        if (last < result.getLineStart(line)) return right
        return right - PreviewTuckRule.blankAfter(text[last], result.getBoundingBox(last).width)
    }

    fun tick(nowMs: Long, streaming: Boolean, besidePx: Float, density: Float) {
        val left = thumbnailLeft
        val tail = if (left == null) null else tailRight(besidePx, PreviewTuckRule.MAX_TAIL_SLACK * density)
        val room = if (left == null || tail == null) null else (left - tail) / density
        if (room == null) {
            if (unmeasuredSinceMs == null) unmeasuredSinceMs = nowMs
        } else {
            unmeasuredSinceMs = null
        }
        // [UI-261101-10] Only text grows while a reply streams. A capsule is cut
        // 40dp short of the thumbnail, so the streaming 48dp kept a running
        // tool out for as long as it ran; iOS has this as `grows: isText`.
        val growing = streaming && boxRight == null
        val next = PreviewTuckRule.next(
            tucked,
            room,
            growing,
            sinceUntuckMs = nowMs - lastUntuckMs,
            unmeasuredMs = nowMs - (unmeasuredSinceMs ?: nowMs),
            tailOffScreen = rowBottom == null,
        )
        if (tucked && !next) lastUntuckMs = nowMs
        val roomDp = room?.toInt()
        if (next != tucked || roomDp != loggedRoom) {
            loggedRoom = roomDp
            com.openminis.app.logging.AppLogger.debug("PreviewTuck") {
                "[PreviewTuck] tucked=$next room=$room streaming=$streaming"
            }
        }
        tucked = next
    }

    fun reset() {
        tucked = false
        thumbnailLeft = null
        thumbnailTop = null
        thumbnailBottom = null
        unmeasuredSinceMs = null
    }
}

internal val LocalPreviewTuck = compositionLocalOf<PreviewTuckState?> { null }

/** True for the list's newest row, the only one that can sit beside the thumbnail. */
internal val LocalPreviewTuckTail = compositionLocalOf { false }

/** [PAR-261115-01] True for the last message's latest tool row ([PreviewTuckRule.latestToolRowKey]). */
internal val LocalPreviewTuckLatestTool = compositionLocalOf { false }

/** On the list's newest row: where it ends, to tell a last line from text with a block below it. */
@Composable
internal fun Modifier.previewTuckRow(): Modifier {
    val tuck = LocalPreviewTuck.current
    if (tuck == null || !LocalPreviewTuckTail.current) return this
    DisposableEffect(tuck) { onDispose { tuck.rowBottom = null } }
    return onGloballyPositioned { tuck.rowBottom = it.boundsInRoot().bottom }
}

/**
 * [FIX-261116-11] On the list's newest row, inside the reading anchor's row
 * hold: the room under its content that keeps it above the thumbnail
 * ([PreviewTuckState.spaceFor]). Decided in the row's own measurement, so the
 * row is laid out once, at its final height.
 */
@Composable
internal fun Modifier.previewTuckSpace(): Modifier {
    val tuck = LocalPreviewTuck.current
    if (tuck == null || !LocalPreviewTuckTail.current) return this
    return layout { measurable, constraints ->
        val placeable = tuck.measuringRow { measurable.measure(constraints) }
        val space = tuck.spaceFor(placeable, layoutDirection == androidx.compose.ui.unit.LayoutDirection.Rtl)
        layout(placeable.width, placeable.height + space) { placeable.place(0, 0) }
    }
}

/**
 * [FIX-261116-11] Feeds the tuck from what ChatScreen already knows, and
 * takes the 250 ms look only while a reply streams. A finished reply needs
 * no look at all: its row decides while it is measured.
 */
@Composable
internal fun PreviewTuckDriver(
    tuck: PreviewTuckState,
    active: Boolean,
    streamingFlow: kotlinx.coroutines.flow.StateFlow<Boolean>,
) {
    val streaming by streamingFlow.collectAsState()
    val density = LocalDensity.current
    val risePx = with(density) {
        (FloatingToolBarMetrics.visibleTop(true) - FloatingToolBarMetrics.visibleTop(false)).toPx()
    }
    val gapPx = with(density) { FloatingToolBarMetrics.ROW_GAP.toPx() }
    tuck.risePx = risePx
    tuck.gapPx = gapPx
    tuck.density = density.density
    // In composition, not in an effect: the row is measured later in this
    // same frame and must see what the list's padding was just set for.
    tuck.active = active
    tuck.streaming = streaming
    // [PAR-261115-01] How far the list comes down when the tail tucks: the
    // capsule ending the list is judged where it will be.
    SideEffect { tuck.dropPx = risePx }
    LaunchedEffect(active, streaming, tuck) {
        if (!active) {
            tuck.reset()
            return@LaunchedEffect
        }
        if (!streaming) return@LaunchedEffect
        while (true) {
            tuck.tick(System.currentTimeMillis(), true, risePx - gapPx, density.density)
            kotlinx.coroutines.delay(250)
        }
    }
}

/** A tail with no text to measure, a capsule or the typing line: its own right edge counts. */
@Composable
internal fun Modifier.previewTuckTail(): Modifier {
    val tuck = LocalPreviewTuck.current
    if (tuck == null || !LocalPreviewTuckTail.current) return this
    val probe = remember { TailProbe() }
    DisposableEffect(tuck) {
        onDispose {
            tuck.boxes -= probe
            tuck.boxRight = null
        }
    }
    return tailProbe(probe) { if (probe !in tuck.boxes) tuck.boxes += probe }
        .onGloballyPositioned { tuck.boxRight = it.boundsInRoot().right }
}

/**
 * A tool capsule ends short of a trailing thumbnail that covers it; it is
 * cut, not wrapped. [PAR-261115-01] Only a capsule the thumbnail really
 * covers ([PreviewTuckRule.capsuleCovered]): one in the last message's latest
 * tool row that meets the thumbnail vertically. Judged from the capsule's
 * own position, so a new row, a thinking block or the typing line coming in
 * under it, scrolling, the thumbnail moving or closing, and the tuck all
 * judge it again; nothing is latched.
 */
@Composable
internal fun Modifier.toolCapsuleCap(): Modifier {
    val tuck = LocalPreviewTuck.current ?: return this
    // Only the latest tool row can be covered: older capsules keep their width.
    if (!LocalPreviewTuckLatestTool.current) return this
    val endsList by rememberUpdatedState(LocalPreviewTuckTail.current)
    val bounds = remember { mutableStateOf<androidx.compose.ui.geometry.Rect?>(null) }
    val covered by remember(tuck) {
        derivedStateOf {
            val left = tuck.thumbnailLeft
            val top = tuck.thumbnailTop
            val bottom = tuck.thumbnailBottom
            val box = bounds.value
            when {
                left == null || top == null || bottom == null -> false
                // Not laid out yet: a capsule that ends the list is the new
                // last row, beside the thumbnail once the list comes down.
                box == null -> endsList
                else -> PreviewTuckRule.capsuleCovered(
                    capsuleTop = box.top,
                    capsuleBottom = box.bottom,
                    thumbnailTop = top,
                    thumbnailBottom = bottom,
                    inLatestToolRow = true,
                    rowEndsList = endsList,
                    pendingDrop = if (tuck.tucked) 0f else tuck.dropPx,
                )
            }
        }
    }
    val left = tuck.thumbnailLeft
    val positioned = onGloballyPositioned { bounds.value = it.boundsInRoot() }
    if (!covered || left == null) return positioned
    return positioned.widthIn(max = PreviewTuckRule.capsuleCap(with(LocalDensity.current) { left.toDp() }))
}
