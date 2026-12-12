package com.openminis.app.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlin.math.max

/**
 * [UI-261101-03] The size of a numeric badge: a true circle for one character,
 * an equally tall capsule for more.
 *
 * Height cannot be left to the text. A plain Text inherits the theme's 24sp
 * body line height, which made the Unread header's badge 24dp tall on a 16dp
 * minimum, and Material's Badge sets 16sp, which outgrows its 16dp minimum as
 * soon as the system text size goes up, while its width does not keep pace.
 */
internal object CountBadgeMetrics {
    val MIN_HEIGHT = 16.dp
    val SIDE_PADDING = 5.dp

    /** Line height over font size: 16sp on the badge's 11sp text. */
    const val LINE_HEIGHT_RATIO = 16f / 11f

    fun label(count: Int): String = if (count > 99) "99+" else "$count"

    fun size(labelLength: Int, textWidth: Int, textHeight: Int, minHeight: Int, sidePadding: Int): IntSize {
        val height = max(minHeight, textHeight)
        if (labelLength <= 1) {
            val side = max(height, textWidth)
            return IntSize(side, side)
        }
        return IntSize(max(height, textWidth + 2 * sidePadding), height)
    }
}

/** A count on a coloured circle or capsule, Material's badge colours by default. */
@Composable
internal fun CountBadge(
    count: Int,
    modifier: Modifier = Modifier,
    containerColor: Color = MaterialTheme.colorScheme.error,
    contentColor: Color = MaterialTheme.colorScheme.onError,
) {
    val label = CountBadgeMetrics.label(count)
    val fontSize = MaterialTheme.typography.labelSmall.fontSize
    Layout(
        content = {
            Text(
                text = label,
                color = contentColor,
                maxLines = 1,
                softWrap = false,
                style = LocalTextStyle.current.copy(
                    fontSize = fontSize,
                    fontWeight = FontWeight.Bold,
                    lineHeight = fontSize * CountBadgeMetrics.LINE_HEIGHT_RATIO,
                    lineHeightStyle = LineHeightStyle(
                        alignment = LineHeightStyle.Alignment.Center,
                        trim = LineHeightStyle.Trim.None,
                    ),
                    platformStyle = PlatformTextStyle(includeFontPadding = false),
                ),
            )
        },
        modifier = modifier.background(containerColor, CircleShape),
    ) { measurables, _ ->
        val text = measurables.single().measure(Constraints())
        val size = CountBadgeMetrics.size(
            labelLength = label.length,
            textWidth = text.width,
            textHeight = text.height,
            minHeight = CountBadgeMetrics.MIN_HEIGHT.roundToPx(),
            sidePadding = CountBadgeMetrics.SIDE_PADDING.roundToPx(),
        )
        layout(size.width, size.height) {
            text.place((size.width - text.width) / 2, (size.height - text.height) / 2)
        }
    }
}
