package com.openminis.app.ui.sessions

import android.os.Build
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.layer.CompositingStrategy
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.openminis.app.ui.chat.ChatBackdrop
import com.openminis.app.ui.chat.LocalGlassPolicy
import com.openminis.app.ui.chat.extendBeyondParent
import com.openminis.app.ui.chat.glassParams
import com.openminis.app.ui.chat.glassWashedBlurEffect
import com.openminis.app.ui.theme.ChatColors

/**
 * [UI-261111-01] The home list's bottom edge: the list runs on behind the
 * gesture bar and dissolves there, as on iOS (the List scrolls under the home
 * indicator and the system's bottom scroll-edge effect softens it), instead of
 * being cut off by a straight line at the top of the navigation bar.
 *
 * The cut came from the Scaffold body being padded by the navigation-bar inset
 * (Scaffold's default contentWindowInsets): the LazyColumn ended there and the
 * bar showed only the background colour below it. The body keeps that padding,
 * so the floating buttons and the selection bar stay where they were; only the
 * list grows down by the inset (extendBeyondParent) and pads its content by the
 * same amount, so its last row still scrolls fully clear of the buttons.
 */
internal val HOME_BOTTOM_FADE = 32.dp

/**
 * The list behind the top bar and the navigation bar. Its own helper so the px
 * conversion happens in measure, not as one more local in SessionListScreen's
 * Scaffold body (see the ChatScreen D8 register note on chatListPadding).
 */
internal fun Modifier.extendBehindBars(top: Dp, navigationBar: Dp): Modifier = composed {
    val density = LocalDensity.current
    extendBeyondParent(top) { with(density) { navigationBar.coerceAtLeast(0.dp).roundToPx() } }
}

/** Space below the last row: [fabReserve] above the navigation bar, as before the list ran behind it. */
internal fun homeListBottomPadding(fabReserve: Dp, navigationBar: Dp): Dp =
    fabReserve + navigationBar.coerceAtLeast(0.dp)

/** Tint at the top of the navigation bar and at the screen's bottom edge, with and without blur behind. */
internal const val HOME_BOTTOM_TINT_OVER_BLUR = 0.55f
internal const val HOME_BOTTOM_EDGE_TINT_OVER_BLUR = 0.72f
internal const val HOME_BOTTOM_TINT_PLAIN = 0.86f
internal const val HOME_BOTTOM_EDGE_TINT_PLAIN = 0.94f

private const val CURVE_STEPS = 12

/**
 * Colour stops over [fade] + [navigationBar]: clear at the top, an S curve up
 * to [barAlpha] where the navigation bar starts, then a straight rise to
 * [edgeAlpha] at the screen's edge. A curve, not a straight ramp, so the eye
 * does not find a line where the slope changes.
 */
internal fun homeBottomGlassStops(
    fade: Float,
    navigationBar: Float,
    color: Color,
    barAlpha: Float,
    edgeAlpha: Float,
): Array<Pair<Float, Color>> {
    val total = fade + navigationBar.coerceAtLeast(0f)
    if (total <= 0f) return arrayOf(0f to color.copy(alpha = 0f))
    val barStart = fade / total
    val curve = Array(CURVE_STEPS + 1) { i ->
        val t = i.toFloat() / CURVE_STEPS
        val eased = t * t * t * (t * (t * 6f - 15f) + 10f)
        (barStart * t) to color.copy(alpha = barAlpha * eased)
    }
    if (barStart >= 1f) return curve
    return curve + arrayOf(1f to color.copy(alpha = edgeAlpha))
}

/** One blur strength: none above [startAt] of the fade, full from [solidAt] down. */
internal data class HomeBottomBlurBand(val radius: Dp, val startAt: Float, val solidAt: Float)

internal val HOME_BOTTOM_BLUR_BANDS = listOf(
    HomeBottomBlurBand(4.dp, startAt = 0f, solidAt = 0.5f),
    HomeBottomBlurBand(14.dp, startAt = 0.4f, solidAt = 1f),
)

/**
 * Goes after the list and before the floating buttons in the same Box, whose
 * bottom is the top of the navigation bar: it draws from [HOME_BOTTOM_FADE]
 * above that edge down to the screen's bottom, so it never covers the buttons.
 * It takes no input.
 *
 * With the glass on (API 31+, not reduced) the list recorded in [backdrop] is
 * blurred under the tint, more toward the edge. Without it ([backdrop] null:
 * glass off, an older API, or reduced transparency) only a denser tint fades
 * the rows out.
 */
@Composable
internal fun BoxScope.HomeBottomGlass(
    navigationBar: Dp,
    color: Color,
    backdrop: ChatBackdrop?,
) {
    val nav = navigationBar.coerceAtLeast(0.dp)
    val blurs = backdrop != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    val level = LocalGlassPolicy.current.level
    val dark = ChatColors.isDark
    val params = remember(level, dark) { glassParams(level, dark) }
    val tint = remember(nav, color, blurs) {
        Brush.verticalGradient(
            *homeBottomGlassStops(
                HOME_BOTTOM_FADE.value,
                nav.value,
                color,
                if (blurs) HOME_BOTTOM_TINT_OVER_BLUR else HOME_BOTTOM_TINT_PLAIN,
                if (blurs) HOME_BOTTOM_EDGE_TINT_OVER_BLUR else HOME_BOTTOM_EDGE_TINT_PLAIN,
            ),
        )
    }
    val bandCount = if (blurs) HOME_BOTTOM_BLUR_BANDS.size else 0
    val blurred = List(bandCount) { rememberGraphicsLayer() }
    val masked = List(bandCount) { rememberGraphicsLayer() }
    val origin = remember { mutableStateOf(Offset.Zero) }
    Spacer(
        Modifier
            .align(Alignment.BottomCenter)
            .offset(y = nav)
            .fillMaxWidth()
            .height(HOME_BOTTOM_FADE + nav)
            .onGloballyPositioned { origin.value = it.positionInWindow() }
            .drawWithCache {
                val fadeFraction = (HOME_BOTTOM_FADE.toPx() / size.height).coerceIn(0f, 1f)
                val masks = HOME_BOTTOM_BLUR_BANDS.map { band ->
                    val start = (band.startAt * fadeFraction).coerceIn(0f, 1f)
                    val solid = (band.solidAt * fadeFraction).coerceIn(start, 1f)
                    Brush.verticalGradient(0f to Color.Transparent, start to Color.Transparent, solid to Color.Black, 1f to Color.Black)
                }
                val effects = if (blurs && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    HOME_BOTTOM_BLUR_BANDS.map {
                        glassWashedBlurEffect(it.radius.toPx(), params.look.saturation, params.barBackdropKeep, color)
                    }
                } else {
                    emptyList()
                }
                onDrawBehind {
                    if (backdrop != null && effects.isNotEmpty()) {
                        val shift = backdrop.origin - origin.value
                        masks.indices.forEach { i ->
                            blurred[i].renderEffect = effects[i]
                            // Opaque under the list, or the sharp rows would
                            // show through the blur.
                            blurred[i].record {
                                drawRect(color)
                                translate(shift.x, shift.y) { drawLayer(backdrop.source) }
                            }
                            masked[i].compositingStrategy = CompositingStrategy.Offscreen
                            masked[i].record {
                                drawLayer(blurred[i])
                                drawRect(masks[i], blendMode = BlendMode.DstIn)
                            }
                            drawLayer(masked[i])
                        }
                    }
                    drawRect(tint)
                }
            },
    )
}
