package com.openminis.app.ui.chat

import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.sp
import kotlin.math.ceil

/**
 * [FIX-261118-04] The sizes behind the tool bar's "current/total" counter.
 *
 * The counter keeps its font size up to the width of [CAP_SAMPLE] (three
 * digits each side, which is every chat until thousands of older messages
 * have been loaded). A longer one is never wrapped or cut: its font shrinks
 * to fit that width - "1070/1070" at 7/9 of the size, "10000/10000" at 7/11
 * - down to [MIN_SCALE]; past that it grows wider again rather than become
 * unreadable.
 *
 * The slot is as wide as the widest counter this conversation can show
 * ("total/total"), so paging from 9 to 1070 does not move the rest of the bar.
 */
internal object ToolPagerCounterRules {
    const val BASE_SP = 11f
    const val MIN_SCALE = 0.6f
    const val CAP_SAMPLE = "000/000"

    /** The widest text the counter shows while the conversation has [total] calls. */
    fun widest(total: Int): String = "$total/$total"

    /** What the font size is multiplied by so [naturalWidth] fits [capWidth]. */
    fun scale(naturalWidth: Float, capWidth: Float): Float {
        if (naturalWidth <= 0f || capWidth <= 0f || naturalWidth <= capWidth) return 1f
        return (capWidth / naturalWidth).coerceAtLeast(MIN_SCALE)
    }

    /** The slot's width for the widest text at the scaled size. */
    fun slotWidth(naturalWidth: Float, capWidth: Float): Float =
        naturalWidth * scale(naturalWidth, capWidth)
}

/**
 * [FIX-261118-04] "current/total" of the floating tool bar's pager: one line,
 * monospace digits, in a slot whose width depends on [total] only.
 */
@Composable
internal fun ToolPagerCounter(current: Int, total: Int, modifier: Modifier = Modifier) {
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val style = TextStyle(
        fontSize = ToolPagerCounterRules.BASE_SP.sp,
        fontWeight = FontWeight.Medium,
        fontFamily = FontFamily.Monospace,
    )
    val widest = ToolPagerCounterRules.widest(total)
    // Measured at the user's font scale (the measurer reads the density), so
    // the cap grows with it instead of shrinking a larger setting back.
    val (scale, slotPx) = remember(widest, density.density, density.fontScale) {
        fun widthOf(text: String) =
            measurer.measure(text, style, softWrap = false, maxLines = 1).size.width.toFloat()
        val natural = widthOf(widest)
        val cap = widthOf(ToolPagerCounterRules.CAP_SAMPLE)
        ToolPagerCounterRules.scale(natural, cap) to ToolPagerCounterRules.slotWidth(natural, cap)
    }
    Text(
        "$current/$total",
        style = style,
        fontSize = (ToolPagerCounterRules.BASE_SP * scale).sp,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        maxLines = 1,
        softWrap = false,
        overflow = TextOverflow.Clip,
        textAlign = TextAlign.Center,
        // One pixel over: the scaled glyphs round on their own.
        modifier = modifier.width(with(density) { (ceil(slotPx) + 1f).toDp() }),
    )
}
