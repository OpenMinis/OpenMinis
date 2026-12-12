package com.openminis.app.ui.chat

import android.os.Build
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.layer.CompositingStrategy
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.openminis.app.ui.theme.ChatColors
import kotlinx.coroutines.flow.collectLatest

/**
 * [UI-261101-07] Messages scroll behind the chat's top bar and fade out under
 * it, as on iOS 26, instead of being cut off at the bar's bottom edge.
 *
 * The bar used to be 92% opaque with nothing behind it: the Scaffold body was
 * padded below the bar, so the transparency only ever showed the background
 * colour. Only the message list moves: [extendBeyondParent] grows it upward and
 * the list reserves the same height as top content padding. The body keeps its
 * padding, so every overlay anchored to it (scheduled pill, scroll buttons,
 * loading dots) stays exactly where it was.
 *
 * On API 31+ the content behind the bar is blurred as well, heavily at the top
 * and lightly toward the bar's edge, like the iOS 26 bar: the title stays
 * readable over anything without hiding that content scrolls there. Compose has
 * no backdrop blur, so [chatBackdropSource] records the list and
 * [ChatTopBarScrim] draws that recording through a few blurred, masked layers.
 * Below API 31 there is no RenderEffect and the bar falls back to a denser
 * gradient on its own.
 */
private val SCRIM_FADE_BELOW_BAR = 0.dp

/**
 * [UI-261101-14] How far the list runs behind the composer, as measured: down to
 * the card's bottom corners, so its glass has the conversation behind it and
 * nothing shows below the card. Replaces UI-261101-08's fixed 22dp, which only
 * reached the top corners; the composer's height changes, so this cannot be fixed.
 *
 * State, read in measure: the list's own constraints do not change when the
 * composer grows (the box shrinks and this grows by the same amount), so the
 * list has to be told by the read. That lands one frame after the composer's,
 * which is invisible behind the card.
 */
@Stable
internal class ChatComposerInset {
    var px by mutableIntStateOf(0)
        private set
    var dp by mutableStateOf(0.dp)
        private set

    fun update(px: Int, dp: Dp) {
        this.px = px
        this.dp = dp
    }
}

private val COMPOSER_TOP_PADDING = 2.dp
private val COMPOSER_CORNER = 20.dp

/** On the composer, inside its top padding. Reports the distance described on [ChatComposerInset]. */
internal fun Modifier.measureChatComposerInset(inset: ChatComposerInset): Modifier = layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    val reach = (placeable.height + COMPOSER_TOP_PADDING.roundToPx() - COMPOSER_CORNER.roundToPx()).coerceAtLeast(0)
    inset.update(reach, reach.toDp())
    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
}

/** The list's bottom padding above the composer: the space kept clear of the floating tool bar. */
internal fun chatListBottomPadding(bottomReserve: Dp): Dp =
    if (bottomReserve == 0.dp) 12.dp else bottomReserve

/**
 * The message list's content padding. A class so the bottom is read in measure:
 * see [ChatComposerInset]. In a helper, not inline in ChatScreen: that lambda is
 * at 300+ registers, and one more local there made D8 drop an argument of a later
 * call, which only shows as a VerifyError when a chat opens.
 */
private data class ChatListPadding(
    val top: Dp,
    val bottomReserve: Dp,
    val inset: ChatComposerInset,
) : PaddingValues {
    override fun calculateLeftPadding(layoutDirection: LayoutDirection) = 0.dp
    override fun calculateRightPadding(layoutDirection: LayoutDirection) = 0.dp
    override fun calculateTopPadding() = top
    override fun calculateBottomPadding() = chatListBottomPadding(bottomReserve) + inset.dp
}

internal fun chatListPadding(top: Dp, bottomReserve: Dp, inset: ChatComposerInset): PaddingValues =
    ChatListPadding(top, bottomReserve, inset)
internal const val SCRIM_MAX_ALPHA = 0.97f

/** [UI-261103-01] With the glass off the bar is solid: nothing shows through it. */
internal const val SCRIM_OFF_ALPHA = 1f

/** With the blur behind it the tint only has to keep the title readable. */
internal const val SCRIM_MAX_ALPHA_OVER_BLUR = 0.82f

/** [FIX-261114-29] Strong: Standard's old value. Subtle has its own in glassParams. */
internal const val SCRIM_MAX_ALPHA_STRONG = 0.76f

/**
 * The tint where it stops, on the hairline: a glass edge, not a fade to nothing.
 * [UI-261108-11] Was 0.2 at every level: black body text passing under the
 * bar's last few dp read as a dark smudge. The curve is flat at its end, so the
 * end value is also the floor of the bar's lowest strip. [FIX-261114-29] 0.3
 * became 0.42, with the levels' order kept. Standard's value;
 * strong and subtle have their own below.
 */
internal const val SCRIM_END_ALPHA = 0.42f

/** Strong: the thinnest tint and the most bend, so the most shows through at the edge. */
internal const val SCRIM_END_ALPHA_STRONG = 0.44f

/** Subtle: a heavier blur reaches the hairline, so less tint is needed there. */
internal const val SCRIM_END_ALPHA_SUBTLE = 0.4f

private val SCRIM_HAIRLINE = 0.5.dp

/** The separator colour at half strength: an edge to the glass, not a divider. */
internal const val CHAT_BAR_HAIRLINE_STRENGTH = 0.5f

/** Title rows 2 and 3, as a share of the primary text colour: dark enough over the see-through bar. */
internal const val CHAT_BAR_GROUP_TEXT_ALPHA = 0.78f
internal const val CHAT_BAR_MODEL_TEXT_ALPHA = 0.62f
private const val SCRIM_CURVE_STEPS = 16

/**
 * Grow past the parent's top and bottom edges, leaving the parent's layout
 * unchanged. The list goes behind the top bar this way, and behind the composer
 * by [bottomPx], read here so a change is picked up in measure.
 */
internal fun Modifier.extendBeyondParent(top: Dp, bottomPx: () -> Int = { 0 }): Modifier = layout { measurable, constraints ->
    val above = top.roundToPx()
    val below = bottomPx()
    val extra = above + below
    if (extra <= 0 || !constraints.hasBoundedHeight) {
        val placeable = measurable.measure(constraints)
        return@layout layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    }
    // [UI-261115-24] A caller that fixes the height (fillMaxSize before this)
    // sets a minimum too, and that has to grow with the maximum: a child with
    // little content would otherwise stay at the parent's height, this node
    // would report less than its minimum, and the parent would centre it -
    // pushing a short settings page down by half the bar.
    val minHeight = if (constraints.minHeight > 0) constraints.minHeight + extra else 0
    val placeable = measurable.measure(constraints.copy(minHeight = minHeight, maxHeight = constraints.maxHeight + extra))
    layout(placeable.width, (placeable.height - extra).coerceAtLeast(0)) { placeable.place(0, -above) }
}

/**
 * Colour stops of the scrim over [barHeight] + [fade]: solid behind the status
 * bar and the title, then an S curve ending at [SCRIM_END_ALPHA] on the hairline
 * at the bar's edge.
 *
 * A curve, not a few straight segments: where a straight fade changes slope the
 * eye can see a line that is not there (Mach bands). The curve starts at 70% of
 * the bar. Below that the title's third row sits on a partly open background.
 */
internal fun chatTopBarScrimStops(
    barHeight: Float,
    fade: Float,
    color: Color,
    maxAlpha: Float = SCRIM_MAX_ALPHA,
    endAlpha: Float = SCRIM_END_ALPHA,
): Array<Pair<Float, Color>> {
    val total = barHeight + fade
    if (total <= 0f) return arrayOf(0f to color.copy(alpha = 0f))
    val start = barHeight * 0.7f
    val curve = Array(SCRIM_CURVE_STEPS + 1) { i ->
        val t = i.toFloat() / SCRIM_CURVE_STEPS
        val eased = t * t * t * (t * (t * 6f - 15f) + 10f)
        ((start + (total - start) * t) / total) to color.copy(alpha = endAlpha + (maxAlpha - endAlpha) * (1f - eased))
    }
    return arrayOf(0f to color.copy(alpha = maxAlpha)) + curve
}

/**
 * One blur strength. Full strength down to [solidTo] and gone at [clearAt], both
 * as fractions of the bar's height. The layers stack, so the top of the bar ends
 * up with the heaviest blur and the edge below it with the lightest.
 */
internal data class ChatBackdropBand(val radius: Dp, val solidTo: Float, val clearAt: Float)

/**
 * [FIX-261114-29] The band that reaches the hairline was 3dp: under the bar's
 * lower third the lines of the text behind stayed whole, only softened, and
 * with the thin tint there they scrolled by as dark bars. See [GLASS_BUTTON].
 */
internal val CHAT_BACKDROP_BANDS = listOf(
    // Down to the hairline, which is where the glass ends.
    ChatBackdropBand(12.dp, solidTo = Float.POSITIVE_INFINITY, clearAt = Float.POSITIVE_INFINITY),
    ChatBackdropBand(18.dp, solidTo = 0.55f, clearAt = 1f),
    ChatBackdropBand(24.dp, solidTo = 0.25f, clearAt = 0.8f),
)

/** The recording of the message list, or null with the glass off or where nothing can blur it. */
internal class ChatBackdrop(val source: GraphicsLayer) {
    /** Where [source] sits in the window, for surfaces that sample part of it. */
    var origin by mutableStateOf(Offset.Zero)
}

@Composable
internal fun rememberChatBackdrop(): ChatBackdrop? {
    // [UI-261102-08] Null is what makes Off free: nothing records the list, and
    // every surface given this draws its plain look. It covers below API 31 too.
    if (!LocalGlassPolicy.current.glassy) return null
    val source = rememberGraphicsLayer()
    return remember(source) { ChatBackdrop(source) }
}

/**
 * Records what this node draws, for [ChatTopBarScrim] to blur. A recording holds
 * display lists, not pixels, so it adds no raster cost of its own.
 */
internal fun Modifier.chatBackdropSource(backdrop: ChatBackdrop?): Modifier {
    if (backdrop == null) return this
    return onGloballyPositioned { backdrop.origin = it.positionInWindow() }.drawWithContent {
        GlassDevice.noteRecording()
        backdrop.source.record { this@drawWithContent.drawContent() }
        drawLayer(backdrop.source)
    }
}

/**
 * [FIX-261103-03] The bar's body and its hairline, given how far the fade-in
 * has got ([shown], 0..1). With the glass off the body is opaque at once and
 * stays so: it starts at 0 when a chat opens, before the list has laid out and
 * can say there is content behind, and fading a solid bar in showed the reply
 * under it for that moment. Over the oldest message an opaque bar is only the
 * background colour, so only the hairline has to come and go. With glass the
 * body fades as before: there it would wash out the first line.
 */
internal fun chatTopBarScrimAlphas(glassy: Boolean, shown: Float): Pair<Float, Float> =
    if (glassy) shown to shown else 1f to shown

/**
 * [FIX-261103-04] Whether content is behind the bar, or null while the list has
 * no rows yet. A chat opens with an empty list until its messages load, and
 * that read "nothing behind" - the bar went clear, then faded back in over the
 * reply once it arrived, which showed the text sharp under the title for the
 * first frames. Unknown keeps the bar as it is.
 */
internal fun chatTopBarContentBehind(itemCount: Int, canScroll: Boolean): Boolean? =
    if (itemCount <= 0) null else canScroll

/** Keyed by [count]: the number of layers changes with the glass level, while the screen stays up. */
@Composable
private fun rememberBandLayers(count: Int): List<GraphicsLayer> =
    key(count) { List(count) { rememberGraphicsLayer() } }

/**
 * The bar's backdrop. Goes after the message list and before the floating
 * controls in the same Box, so it never touches those controls. It takes no
 * input.
 *
 * [hasContentBehind]: at the oldest message nothing is behind the bar, and
 * drawing it would only wash out that message's first line.
 */
@Composable
internal fun BoxScope.ChatTopBarScrim(
    barHeight: Dp,
    color: Color,
    hairlineColor: Color,
    backdrop: ChatBackdrop?,
    hasContentBehind: () -> Boolean?,
) {
    if (barHeight <= 0.dp) return
    val level = LocalGlassPolicy.current.level
    val glassy = LocalGlassPolicy.current.glassy
    val dark = ChatColors.isDark
    val params = remember(level, dark) { glassParams(level, dark) }
    val tint = remember(barHeight, color, params) {
        Brush.verticalGradient(
            *chatTopBarScrimStops(
                barHeight.value,
                SCRIM_FADE_BELOW_BAR.value,
                color,
                params.scrimMaxAlpha,
                params.scrimEndAlpha,
            ),
        )
    }
    // [FIX-261103-04] Starts covered, and the first answer after the list has
    // rows is taken at once: only a change after that fades. The list emptying
    // again (another chat loading into the same screen) starts over.
    val shown = remember { Animatable(1f) }
    LaunchedEffect(shown) {
        var settled = false
        snapshotFlow { hasContentBehind() }.collectLatest { behind ->
            when {
                behind == null -> settled = false
                !settled -> {
                    settled = true
                    shown.snapTo(if (behind) 1f else 0f)
                }
                else -> shown.animateTo(if (behind) 1f else 0f)
            }
        }
    }
    val alpha by shown.asState()
    val saturation = params.look.saturation
    val bands = params.bands
    // One pair per band: the blur, and the mask applied after it so the mask's
    // edge stays where it was put. None at all without a backdrop.
    val bandCount = if (backdrop != null) bands.size else 0
    val blurred = rememberBandLayers(bandCount)
    val masked = rememberBandLayers(bandCount)
    Spacer(
        Modifier
            .align(Alignment.TopCenter)
            .offset(y = -barHeight)
            .fillMaxWidth()
            .height(barHeight + SCRIM_FADE_BELOW_BAR)
            .graphicsLayer { this.alpha = chatTopBarScrimAlphas(glassy, alpha).first }
            .drawWithCache {
                val barPx = barHeight.toPx()
                val total = size.height
                val masks = bands.map { band ->
                    val solid = (band.solidTo * barPx / total).coerceIn(0f, 1f)
                    val clear = (band.clearAt * barPx / total).coerceIn(solid, 1f)
                    Brush.verticalGradient(0f to Color.Black, solid to Color.Black, clear to Color.Transparent)
                }
                // [UI-261102-02] Saturated like the rest of the glass, on every
                // band: each one covers the last. Never a lens, the title sits here.
                val effects = if (backdrop != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    // [UI-261103-07] Washed toward the bar's colour, so what
                    // shows through is lighter, not only softer.
                    bands.map { glassWashedBlurEffect(it.radius.toPx(), saturation, params.barBackdropKeep, color) }
                } else {
                    emptyList()
                }
                onDrawBehind {
                    val (body, edge) = chatTopBarScrimAlphas(glassy, alpha)
                    if (body <= 0f) return@onDrawBehind
                    if (backdrop != null) {
                        masks.indices.forEach { i ->
                            blurred[i].renderEffect = effects[i]
                            // Opaque: a blur over a see-through list would leave
                            // the sharp text showing underneath it.
                            blurred[i].record {
                                drawRect(color)
                                drawLayer(backdrop.source)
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
                    val hairline = SCRIM_HAIRLINE.toPx()
                    drawRect(
                        hairlineColor.copy(alpha = hairlineColor.alpha * if (body > 0f) edge / body else 0f),
                        topLeft = Offset(0f, size.height - hairline),
                        size = Size(size.width, hairline),
                    )
                }
            },
    )
}

/**
 * [FIX-261104-08] Draws the content only once [ready] is true. It keeps its
 * size, so nothing around it moves when it appears; until then it is drawn
 * fully transparent.
 */
internal fun Modifier.shownWhen(ready: kotlinx.coroutines.flow.StateFlow<Boolean>): Modifier = composed {
    val shown by ready.collectAsState()
    graphicsLayer { alpha = if (shown) 1f else 0f }
}
