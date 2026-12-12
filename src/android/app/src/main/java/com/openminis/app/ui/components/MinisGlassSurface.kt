package com.openminis.app.ui.components

import android.os.Build
import android.view.View
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LocalRippleConfiguration
import androidx.compose.material3.RippleConfiguration
import androidx.compose.material.ripple.RippleAlpha
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.addOutline
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import com.openminis.app.ui.chat.GlassDevice
import com.openminis.app.ui.chat.GlassLook
import com.openminis.app.ui.chat.LocalGlassPolicy
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.chat.glassBlurEffect
import com.openminis.app.ui.chat.glassParams
import com.openminis.app.ui.chat.glassCornerRadius
import com.openminis.app.ui.chat.glassPadding
import com.openminis.app.ui.chat.glassRimShader
import com.openminis.app.ui.chat.glassRimStroke
import com.openminis.app.ui.theme.ChatColors

/**
 * [UI-261102-02] Whether a [MinisMenu] here is glass. On for chats and the home
 * list, which is where the rest of the glass is; secondary screens keep the
 * plain menu until they get a pass of their own.
 */
internal val LocalMinisMenuGlass = staticCompositionLocalOf { false }

private val MENU_RIM_EDGE = 0.75.dp

private val MENU_BLUR = 12.dp
private const val MENU_SATURATION = 1.3f
private const val MENU_FADE_MS = 120

/** Much denser than a control's glass: a menu's own text has to stay readable over anything. */
internal fun glassMenuTintAlpha(dark: Boolean): Float = if (dark) 0.66f else 0.70f

/**
 * [UI-261102-02] Everything the glass screens draw, for a menu to show behind it.
 * A Popup is a window of its own and cannot draw the main window's layers live, so
 * a menu takes one picture as it opens. Its [view] tells a menu in that window
 * from one in a sheet, which inherits this local but has other content behind it.
 */
@Stable
internal class WindowBackdrop(val layer: GraphicsLayer, val view: View) {
    var origin by mutableStateOf(Offset.Zero)
}

internal val LocalWindowBackdrop = staticCompositionLocalOf<WindowBackdrop?> { null }

/**
 * Where the glass menus live. With the glass off, or below API 31, nothing is
 * recorded and the menus here are ordinary ones. The Box stays either way, so
 * changing the setting does not rebuild the screens inside it.
 */
@Composable
internal fun GlassMenuScope(content: @Composable () -> Unit) {
    val glassy = LocalGlassPolicy.current.glassy
    val backdrop = if (glassy) {
        val layer = rememberGraphicsLayer()
        val view = LocalView.current
        remember(layer, view) { WindowBackdrop(layer, view) }
    } else {
        null
    }
    CompositionLocalProvider(LocalMinisMenuGlass provides glassy, LocalWindowBackdrop provides backdrop) {
        Box(
            if (backdrop == null) {
                Modifier.fillMaxSize()
            } else {
                Modifier
                    .fillMaxSize()
                    .onGloballyPositioned { backdrop.origin = it.positionOnScreen() }
                    .drawWithContent {
                        GlassDevice.noteRecording()
                        backdrop.layer.record { this@drawWithContent.drawContent() }
                        drawLayer(backdrop.layer)
                    }
            },
        ) { content() }
    }
}

/**
 * The picture for a menu opening here, or null while it is being taken, when it
 * could not be, or when this menu is not over the window that was recorded. A
 * failure only costs the see-through: the opaque menu is already on screen.
 */
@Composable
internal fun rememberWindowSnapshot(backdrop: WindowBackdrop?): ImageBitmap? {
    var snapshot by remember { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(backdrop) {
        if (backdrop == null) return@LaunchedEffect
        snapshot = try {
            backdrop.layer.toImageBitmap()
        } catch (e: IllegalArgumentException) {
            AppLogger.warning("ChatGlass", "No backdrop for this menu: ${e.message}")
            null
        } catch (e: IllegalStateException) {
            AppLogger.warning("ChatGlass", "No backdrop for this menu: ${e.message}")
            null
        }
    }
    return snapshot
}

/** Where a panel at [panel] finds its own part of a picture taken at [source], in a layer padded by [padding]. */
internal fun glassPanelShift(source: Offset, panel: Offset, padding: Float): Offset =
    source - panel + Offset(padding, padding)

/**
 * The picture, blurred and tinted, under a menu. It fades in over the opaque
 * surface, so a menu opens at once and the picture catches up a frame later.
 */
@Composable
internal fun Modifier.glassPanelBackdrop(snapshot: ImageBitmap?, source: WindowBackdrop?, tint: Color): Modifier {
    if (source == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return this
    val params = glassParams(LocalGlassPolicy.current.level, ChatColors.isDark)
    val look = params.look
    val tintAlpha = params.menuTintAlpha
    val layer = rememberGraphicsLayer()
    val origin = remember { mutableStateOf(Offset.Zero) }
    val shown by animateFloatAsState(if (snapshot != null) 1f else 0f, tween(MENU_FADE_MS), label = "glassPanelBackdrop")
    return onGloballyPositioned { origin.value = it.positionOnScreen() }
        .drawWithCache {
            val blurPx = MENU_BLUR.toPx()
            val padding = glassPadding(blurPx)
            val recorded = IntSize(size.width.toInt() + padding * 2, size.height.toInt() + padding * 2)
            val effect = glassBlurEffect(blurPx, MENU_SATURATION.coerceAtMost(look.saturation))
            layer.topLeft = IntOffset(-padding, -padding)
            onDrawBehind {
                val picture = snapshot ?: return@onDrawBehind
                layer.renderEffect = effect
                layer.alpha = shown
                layer.record(size = recorded) {
                    drawImage(picture, topLeft = glassPanelShift(source.origin, origin.value, padding.toFloat()))
                }
                drawLayer(layer)
                drawRect(tint.copy(alpha = tint.alpha * (1f - (1f - tintAlpha) * shown)))
            }
        }
}

/** Slash and mention panels and the selection toolbars: smaller than a menu, not sharper than one. */
internal val GLASS_PANEL_SHAPE = RoundedCornerShape(16.dp)

/** The selection toolbars, which also appear outside the glass screens. */
@Composable
internal fun glassToolbarShape(): Shape = if (LocalMinisMenuGlass.current) GLASS_PANEL_SHAPE else RoundedCornerShape(10.dp)

/**
 * The slash and mention panels' surface. With the glass off this is exactly what
 * they were before it: a 10dp card and no clip.
 */
@Composable
internal fun Modifier.chatPanelSurface(elevation: Dp): Modifier {
    val shape = glassToolbarShape()
    val raised = shadow(elevation = elevation, shape = shape)
    return (if (LocalMinisMenuGlass.current) raised.clip(shape) else raised)
        .background(ChatColors.inputBg, shape)
        .glassPanelLight(shape)
        .border(0.5.dp, ChatColors.toolBorder, shape)
}

/**
 * For the menus that were Material's before the glass: one of ours on glass,
 * Material's own with it off, so Off is the old look and not a third one.
 */
@Composable
internal fun GlassOrMaterialMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    if (LocalMinisMenuGlass.current) {
        MinisMenu(expanded = expanded, onDismissRequest = onDismissRequest, content = content)
    } else {
        DropdownMenu(expanded = expanded, onDismissRequest = onDismissRequest, content = content)
    }
}

/** A press on glass: a veil over what shows through, not Material's tinted wash. */
internal fun glassPressAlpha(dark: Boolean): Float = if (dark) 0.12f else 0.08f

/** Ripples inside a glass menu or toolbar. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GlassPressStyle(content: @Composable () -> Unit) {
    val dark = ChatColors.isDark
    val configuration = remember(dark) {
        val alpha = glassPressAlpha(dark)
        RippleConfiguration(
            color = if (dark) Color.White else Color.Black,
            rippleAlpha = RippleAlpha(alpha, alpha, alpha, alpha),
        )
    }
    CompositionLocalProvider(LocalRippleConfiguration provides configuration, content = content)
}

/**
 * The light on a floating panel, above whatever fills it: the same edge
 * highlight as the chat's glass, so an opaque menu reads as the same material.
 * In a Compose Popup, a separate window, the chat's backdrop cannot be drawn.
 */
@Composable
internal fun Modifier.glassPanelLight(shape: Shape): Modifier {
    if (!LocalMinisMenuGlass.current) return this
    val look: GlassLook = glassParams(LocalGlassPolicy.current.level, ChatColors.isDark).look
    return drawWithCache {
        val clip = Path().apply { addOutline(shape.createOutline(size, layoutDirection, this@drawWithCache)) }
        val rim = glassRimShader(look, glassCornerRadius(shape, size, this), size, this)
        val stroke = glassRimStroke(look, size)
        val edge = Stroke(MENU_RIM_EDGE.toPx())
        onDrawWithContent {
            drawContent()
            clipPath(clip) { rim?.draw(this) }
            if (rim == null) drawPath(clip, stroke, style = edge)
        }
    }
}
