package com.openminis.app.ui.chat

import android.os.Build
import androidx.annotation.RequiresApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.CornerBasedShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalMinimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.ShaderBrush
import androidx.compose.ui.graphics.addOutline
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import com.openminis.app.ui.theme.ChatColors
import kotlin.math.ceil

/** For a coloured control: white glyphs on it have to stay readable over anything. */
internal const val GLASS_STRONG_TINT_ALPHA = 0.78f
private val GLASS_EDGE = 0.75.dp

/**
 * [UI-261106-01] The highlight band: the library's 0.5dp highlight plus its
 * 0.25dp blur, as one soft band.
 */
private val GLASS_RIM_WIDTH = 0.75.dp

/**
 * [UI-261114-10] The light theme's hairline. Stroked on the outline and clipped
 * to it, so half of this is what shows.
 */
private val GLASS_OUTLINE_STROKE = 1.dp

/** The hairline's colour for a surface, or null when it has none. */
internal fun glassOutlineColor(style: GlassStyle, dark: Boolean, border: Color): Color? =
    if (style.lightOutline && !dark) border else null

/** [UI-261106-01] The library's default Shadow: 24dp radius, dropped by a sixth of it. */
private val GLASS_SHADOW_RADIUS = 24.dp
private val GLASS_SHADOW_OFFSET = 4.dp

/** Up and to the left, in screen coordinates. */
private const val GLASS_LIGHT_AXIS = -0.70710677f

/**
 * [UI-261102-02] How thick a piece of glass is. Message text is what lies behind
 * it, so the blur stays well above the 2dp of a wallpaper demo: any less and the
 * text under the composer fights the text in it.
 */
internal data class GlassStyle(
    val blur: Dp,
    val refractionHeight: Dp,
    val refractionAmount: Dp,
    // Colour the backdrop's hue too, for a control whose tint is its identity.
    val hueTint: Boolean = false,
    // Which row of a level's numbers (GlassParams) this surface takes.
    val surface: GlassSurface = GlassSurface.CONTROL,
    // A faint dark hairline on the edge in the light theme. See GLASS_COMPOSER.
    val lightOutline: Boolean = false,
)

/** [UI-261102-08] The kinds of glass surface a level sets numbers for. */
internal enum class GlassSurface { CONTROL, COMPOSER, BAR, FLOATING }

/**
 * [FIX-261114-29] The blurs are sized against the body text's line pitch
 * (about 24dp), not against a wallpaper. A blur whose sigma is well under the
 * pitch removes the letters but keeps the rhythm of the lines: black text on a
 * white page then scrolls under the glass as alternating dark bars. The old
 * 4 / 10 / 6dp left 30-90% of that rhythm; these leave under 10% on the wide
 * surfaces. (Android's sigma is about 0.58 x radius.)
 */
internal val GLASS_BUTTON = GlassStyle(blur = 12.dp, refractionHeight = 12.dp, refractionAmount = 24.dp)
internal val GLASS_TINTED_BUTTON = GLASS_BUTTON.copy(hueTint = true)
/**
 * [UI-261119-01] The round buttons that float on a near-white page: the home
 * page's new chat and search, and the chat's two scroll buttons. The white rim
 * does not show there and the soft shadow alone left their edge vague, so in
 * the light theme they take the composer's faint hairline (see
 * [GLASS_COMPOSER]). Dark glass is unchanged.
 */
internal val GLASS_OUTLINED_BUTTON = GLASS_BUTTON.copy(lightOutline = true)
internal val GLASS_OUTLINED_TINTED_BUTTON = GLASS_TINTED_BUTTON.copy(lightOutline = true)
/**
 * [UI-261114-10] The composer is white glass on a near-white page: its white rim
 * cannot show there and the soft shadow alone left its edge vague, so in the
 * light theme it gets a faint hairline too. Dark glass keeps the rim only.
 */
internal val GLASS_COMPOSER = GlassStyle(
    blur = 20.dp,
    refractionHeight = 12.dp,
    refractionAmount = 16.dp,
    surface = GlassSurface.COMPOSER,
    lightOutline = true,
)
internal val GLASS_BAR = GlassStyle(blur = 18.dp, refractionHeight = 6.dp, refractionAmount = 8.dp, surface = GlassSurface.BAR)

/**
 * [UI-261113-09] A floating window's icon. It sits on the message text itself,
 * anywhere on the page, and stays there: at the controls' thin tint an avatar
 * or a line of text under it bled through and the icon looked dirty. A dense
 * frost instead: the composer's blur and more than its tint (see
 * [GlassParams.tintAlpha]).
 */
internal val GLASS_FLOATING_ICON = GLASS_BUTTON.copy(surface = GlassSurface.FLOATING)

/**
 * How the glass catches light in one theme.
 *
 * [UI-261106-01] Modelled on Kyant0/AndroidLiquidGlass's defaults: a thin white
 * highlight on the edge and a soft shadow OUTSIDE it, which is what lifts the
 * glass off a plain page. It used to be a 10dp black shade inside the edge plus
 * a grey outline, and on a white page that read as a recessed, heavy inner
 * shadow, not glass. White disappears on white, so in light mode the shadow
 * carries the edge; on dark glass a strong rim reads as a hard white frame
 * (FIX-261101-07), so dark keeps its rim fainter.
 */
internal data class GlassLook(
    val saturation: Float,
    val tintAlpha: Float,
    val rimLight: Float,
    /** Alpha of the black drop shadow under the glass. */
    val shadowAlpha: Float,
)

internal val GLASS_LIGHT = GlassLook(saturation = 1.4f, tintAlpha = 0.64f, rimLight = 0.5f, shadowAlpha = 0.1f)
internal val GLASS_DARK = GlassLook(saturation = 1.25f, tintAlpha = 0.62f, rimLight = 0.28f, shadowAlpha = 0.2f)

/** A lens that fits its shape, in pixels. */
internal data class GlassLens(val cornerRadius: Float, val height: Float, val amount: Float)

/**
 * The corner radius of [shape] at [size], or null when it is not a rounded
 * rectangle with one radius, which the shaders cannot trace.
 */
internal fun glassCornerRadius(shape: Shape, size: Size, density: Density): Float? {
    val rounded = shape as? CornerBasedShape ?: return null
    val corners = listOf(rounded.topStart, rounded.topEnd, rounded.bottomEnd, rounded.bottomStart)
        .map { it.toPx(size, density) }
    if (corners.any { it != corners[0] }) return null
    return corners[0].coerceAtMost(size.minDimension / 2f)
}

/**
 * Null when there is nothing to bend. The height stays short of the middle of the
 * shape: at the exact centre of a circle the edge's direction is undefined. The
 * bend shrinks with it, or a small control would sample from past its far side.
 */
internal fun glassLens(style: GlassStyle, cornerRadius: Float?, size: Size, density: Density): GlassLens? {
    if (cornerRadius == null || size.minDimension <= 0f) return null
    val height = with(density) { style.refractionHeight.toPx() }
    val amount = with(density) { style.refractionAmount.toPx() }
    if (height <= 0f || amount <= 0f) return null
    val fitted = height.coerceAtMost(size.minDimension / 2f * 0.9f)
    return GlassLens(cornerRadius, fitted, amount * (fitted / height))
}

/** Room around the glass for the blur to read what lies just outside it. */
internal fun glassPadding(blurPx: Float): Int = ceil(blurPx).toInt()

/**
 * [UI-261101-09] The surface of the controls floating over the messages, like
 * iOS 26 Liquid Glass. [UI-261106-01] A soft drop shadow lifts it, as in
 * AndroidLiquidGlass; the rim alone did not show on a white page.
 *
 * [UI-261102-02] Blur and tint alone read as frosted plastic. What makes it glass:
 * - the edge bends what is behind it, on API 33+ ([GLASS_REFRACTION_SHADER]);
 * - a small blur and a lighter tint leave something to see being bent;
 * - more saturation, so the colours behind come through instead of greying out;
 * - a thin highlight lit at two opposite corners, not an even outline.
 * On a plain page nothing moves behind the glass, so at rest the rim carries it.
 *
 * Draws the recording taken by [chatBackdropSource], so the content moves with
 * the list on its own. Opaque under the tint, for the same reason as the top
 * bar: the sharp list would otherwise show through the blur. Below API 33 there
 * is no lens and the rim is a gradient stroke. With no [backdrop] (glass off, or
 * below API 31) it is the plain input colour with a thin border.
 */
@Composable
internal fun Modifier.chatGlass(
    backdrop: ChatBackdrop?,
    shape: Shape,
    style: GlassStyle = GLASS_BUTTON,
    // The page's own colour, behind the recorded content.
    floor: Color = ChatColors.background,
    // The glass's colour; with no backdrop this is the solid fill. See minisFabColor's use.
    tintColor: Color = ChatColors.inputBg,
    tintAlpha: Float? = null,
): Modifier {
    val policy = LocalGlassPolicy.current
    if (backdrop == null || !policy.glassy) {
        return background(tintColor, shape).border(0.5.dp, ChatColors.toolBorder, shape)
    }
    val dark = ChatColors.isDark
    val params = remember(policy.level, dark) { glassParams(policy.level, dark) }
    val look = params.look
    // The caller's alpha is a control's own, for its glyphs: every level keeps it.
    val tint = tintColor.copy(alpha = tintAlpha ?: params.tintAlpha(style.surface))
    val surface = params.style(style)
    val outlineColor = glassOutlineColor(style, dark, ChatColors.toolBorder)
    val shadow = remember(look.shadowAlpha) {
        Shadow(
            radius = GLASS_SHADOW_RADIUS,
            color = Color.Black,
            offset = DpOffset(0.dp, GLASS_SHADOW_OFFSET),
            alpha = look.shadowAlpha,
        )
    }
    val blurred = rememberGraphicsLayer()
    // Remembered, or each recomposition (a keystroke in the composer) would throw
    // the draw cache away and build the render effect again.
    val glass = remember(backdrop, shape, surface, floor, tintColor, tint, look, blurred, outlineColor) {
        val origin = mutableStateOf(Offset.Zero)
        Modifier
            .onGloballyPositioned { origin.value = it.positionInWindow() }
            .drawWithCache {
                val outline = shape.createOutline(size, layoutDirection, this)
                val clip = Path().apply { addOutline(outline) }
                val edge = Stroke(GLASS_EDGE.toPx())
                val outlineStroke = Stroke(GLASS_OUTLINE_STROKE.toPx())
                val blurPx = surface.blur.toPx()
                val padding = glassPadding(blurPx)
                val radius = glassCornerRadius(shape, size, this)
                val effect = glassRenderEffect(
                    blurPx,
                    look.saturation,
                    glassLens(surface, radius, size, this),
                    size,
                    padding.toFloat(),
                )
                blurred.topLeft = IntOffset(-padding, -padding)
                val recorded = IntSize(size.width.toInt() + padding * 2, size.height.toInt() + padding * 2)
                val rimStroke = glassRimStroke(look, size)
                val rim = glassRimShader(look, radius, size, this)
                onDrawBehind {
                    val shift = backdrop.origin - origin.value + Offset(padding.toFloat(), padding.toFloat())
                    blurred.renderEffect = effect
                    blurred.record(size = recorded) {
                        drawRect(floor)
                        translate(shift.x, shift.y) { drawLayer(backdrop.source) }
                    }
                    clipPath(clip) {
                        drawLayer(blurred)
                        if (surface.hueTint) drawRect(tintColor, blendMode = BlendMode.Hue)
                        drawRect(tint)
                        rim?.draw(this)
                        if (outlineColor != null) drawPath(clip, outlineColor, style = outlineStroke)
                    }
                    if (rim == null) drawPath(clip, rimStroke, style = edge)
                }
            }
    }
    return dropShadow(shape, shadow).then(glass)
}

/** The rim where no shader runs: bright at two opposite corners, faint between them. */
internal fun glassRimStroke(look: GlassLook, size: Size): Brush = Brush.linearGradient(
    0f to Color.White.copy(alpha = look.rimLight),
    0.5f to Color.White.copy(alpha = 0.04f),
    1f to Color.White.copy(alpha = look.rimLight),
    start = Offset.Zero,
    end = Offset(size.width, size.height),
)

/** Draws the edge highlight. */
internal fun interface GlassRim {
    fun draw(scope: DrawScope)
}

internal fun glassRimShader(look: GlassLook, radius: Float?, size: Size, density: Density): GlassRim? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || radius == null) return null
    return glassRimApi33(look, radius, size, density)
}

@RequiresApi(Build.VERSION_CODES.TIRAMISU)
private fun glassRimApi33(look: GlassLook, radius: Float, size: Size, density: Density): GlassRim? {
    val shader = ChatGlassShaders.rim ?: return null
    val rimWidth = with(density) { GLASS_RIM_WIDTH.toPx() }
    val brush = ShaderBrush(shader)
    return GlassRim { scope ->
        shader.setFloatUniform("size", size.width, size.height)
        shader.setFloatUniform("cornerRadius", radius)
        shader.setFloatUniform("lightDirection", GLASS_LIGHT_AXIS, GLASS_LIGHT_AXIS)
        shader.setFloatUniform("rimWidth", rimWidth)
        shader.setFloatUniform("rimLight", look.rimLight)
        scope.drawRect(brush)
    }
}

/** A scroll button over the messages. Out of ChatScreen to keep that lambda small. */
@Composable
internal fun ChatGlassCircleButton(
    backdrop: ChatBackdrop?,
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    // Without this IconButton grows to 48dp, and the glass with it. Touches still
    // reach 48dp: Compose extends a small pointer target by itself.
    CompositionLocalProvider(LocalMinimumInteractiveComponentSize provides 0.dp) {
        IconButton(onClick = onClick, modifier = modifier.size(36.dp).chatGlass(backdrop, CircleShape, GLASS_OUTLINED_BUTTON)) {
            Icon(icon, contentDescription, tint = ChatColors.primaryText, modifier = Modifier.size(20.dp))
        }
    }
}
