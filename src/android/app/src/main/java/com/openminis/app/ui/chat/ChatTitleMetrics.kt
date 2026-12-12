package com.openminis.app.ui.chat

import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * [UI-261103-06] The chat title's three rows, sized to the font they are set in.
 *
 * The rows had fixed line heights of about 1.18 times their size (16/19,
 * 12/14, 11/13 sp) and the bar was those three plus 14dp. That fits Roboto. A
 * HyperOS phone with a larger system font (Telegram report, 2026-11-02) sets
 * them in MiSans, whose letters need more height than that: the rows ran into
 * each other and the third sat on the bar's edge. Each row now takes the
 * larger of its designed height and what the system's font needs for it, and
 * the bar is the sum, so it grows with the text instead of crowding it. On
 * Roboto the designed heights are the larger, so nothing changes there.
 */
internal data class ChatTitleRows(
    val title: TextUnit,
    val group: TextUnit,
    val model: TextUnit,
    /** The top bar's height for these rows. */
    val barHeight: Dp,
)

internal val CHAT_TITLE_SIZE = 16.sp
internal val CHAT_GROUP_SIZE = 12.sp
internal val CHAT_MODEL_SIZE = 11.sp
private val CHAT_TITLE_LINE = 19.sp
private val CHAT_GROUP_LINE = 14.sp
private val CHAT_MODEL_LINE = 13.sp

/** What the bar holds besides the three rows: the title column's padding and the bar's own room. */
internal val CHAT_TITLE_BAR_EXTRA = 14.dp

/**
 * An ascender and a descender in the system's primary font (MiSans on HyperOS,
 * which covers CJK itself). No CJK glyph: on Roboto that would measure the CJK
 * fallback's generous line spacing and grow every bar for nothing.
 */
private const val CHAT_TITLE_PROBE = "Ag"

/** One row's line height in px: the designed one, or what the font needs if that is more. */
internal fun chatTitleLinePx(designedPx: Float, neededPx: Float): Float = maxOf(designedPx, neededPx)

internal fun chatTitleBarHeight(rowPx: List<Float>, density: Density): Dp =
    with(density) { CHAT_TITLE_BAR_EXTRA + rowPx.sum().toDp() }

@Composable
internal fun rememberChatTitleRows(): ChatTitleRows {
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer(cacheSize = 0)
    return remember(density, measurer) {
        val noPad = PlatformTextStyle(includeFontPadding = false)
        fun needed(size: TextUnit, weight: FontWeight?): Float =
            measurer.measure(
                CHAT_TITLE_PROBE,
                TextStyle(fontSize = size, fontWeight = weight, platformStyle = noPad),
                maxLines = 1,
            ).size.height.toFloat()
        val rows = with(density) {
            listOf(
                chatTitleLinePx(CHAT_TITLE_LINE.toPx(), needed(CHAT_TITLE_SIZE, FontWeight.SemiBold)),
                chatTitleLinePx(CHAT_GROUP_LINE.toPx(), needed(CHAT_GROUP_SIZE, FontWeight.Medium)),
                chatTitleLinePx(CHAT_MODEL_LINE.toPx(), needed(CHAT_MODEL_SIZE, null)),
            )
        }
        with(density) {
            ChatTitleRows(
                title = rows[0].toSp(),
                group = rows[1].toSp(),
                model = rows[2].toSp(),
                barHeight = chatTitleBarHeight(rows, density),
            )
        }
    }
}
