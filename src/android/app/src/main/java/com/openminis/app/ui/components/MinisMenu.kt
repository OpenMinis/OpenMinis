package com.openminis.app.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.MenuItemColors
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import com.openminis.app.ui.theme.ChatColors

/**
 * App-wide popup menu with a unified look: softer rounded corners, a lifted
 * shadow, and a clean tonal surface that matches the Teal theme.
 *
 * Drop-in replacement for [androidx.compose.material3.DropdownMenu] — pass
 * [DropdownMenuItem] children as before.
 */
@Composable
fun MinisMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    offset: DpOffset = DpOffset(0.dp, 0.dp),
    scrollState: ScrollState = rememberScrollState(),
    properties: PopupProperties = PopupProperties(focusable = true),
    /**
     * [UI-261103-04] Cap the menu at this share of the window's height (see
     * [MinisMenuPosition.maxHeight]) and scroll the rest. Null: as tall as the
     * window allows, for menus that should show every row at once.
     */
    heightFraction: Float? = null,
    // [T-android-menu-launcher-shadow] 20dp (was 14) — moved toward the Pixel
    // Launcher shortcut popup's plumper corner language the user asked us to
    // mirror (the launcher itself sits near 28dp, but that reads bloated on a
    // dense 8-item list menu).
    shape: Shape = RoundedCornerShape(20.dp),
    // [T-android-popup-dark-bg] In dark mode bare `surface` is nearly the same
    // as the chat/list background, so these popups (session-row long-press menu,
    // top-bar tools menu, message-bubble menu) read as near-invisible light
    // cards. Use the distinctly-elevated `surfaceContainerHigh` (a lighter grey
    // in dark, a subtle shade in light) so the menu pops out — same fix already
    // validated on the text-selection toolbar (T-android-text-toolbar-dark-
    // visibility). The dark-mode `border` below adds the extra edge definition.
    containerColor: Color = if (ChatColors.isDark) MaterialTheme.colorScheme.surfaceContainerHigh else Color.White,
    tonalElevation: Dp = 3.dp,
    // [T-android-menu-shadow-clip] Surface's own shadow, capped at
    // [MinisMenuPosition.MAX_POPUP_SHADOW_ELEVATION] (8dp).
    //
    // Why not the launcher-style 24dp halo any more (2d6b3e360): a Compose
    // Popup is its own system window, and AndroidPopup reserves room around
    // its content for a shadow of at most `maxSupportedElevation = 8.dp`
    // (larger values hit a pre-S surface-insets matrix bug that breaks
    // accessibility). A 24dp shadow ran far past that reserve and was cut
    // off in a straight line at the window rectangle — the "shadow looks
    // odd / runs past the right edge" user report (Telegram, Android).
    // Material3's DropdownMenu stays inside the reserve the same way
    // (Surface shadowElevation ≈ 3dp).
    // [UI-261103-04] 3dp, as Material's own: the 6dp halo read as heavy beside
    // the thin-line menu glyphs, an iOS menu barely has one, and the light
    // mode hairline and dark mode border below already bound the card.
    //
    // A launcher-size halo would need transparent padding around the
    // content at least as wide as the shadow's spread, with that padding
    // subtracted again in the position provider — deliberately not done.
    shadowElevation: Dp = 3.dp,
    // Light mode also gets a hairline: the popup's edge needs a subtle line
    // of its own to stay crisply bounded on light surfaces.
    border: BorderStroke? = if (ChatColors.isDark) {
        BorderStroke(0.5.dp, MaterialTheme.colorScheme.outlineVariant)
    } else {
        BorderStroke(0.5.dp, Color.Black.copy(alpha = 0.05f))
    },
    minWidth: Dp = 180.dp,
    // T238: when true, anchor the menu's RIGHT edge to the anchor box's
    // right edge instead of Material3 DropdownMenu's default left-anchor
    // behaviour. Used by the user-message bubble menu so the popup tracks
    // the right-aligned chat bubble — mirrors iOS Messages.app context
    // menu. Vertical placement still goes below the anchor with auto-flip
    // above when there's no room.
    alignEnd: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    // [T-android-minis-menu-ios26-anim] BOTH branches (default left-anchored and
    // alignEnd right-anchored) now render through ONE custom Popup +
    // AnimatedVisibility so every MinisMenu gets the same iOS 26-style
    // 200ms scale-from-anchor + fade enter animation. Material3's DropdownMenu
    // (the old default branch) had a fixed, non-tunable ~120ms scale; converting
    // it to this Popup lets us control duration/origin uniformly. Popup unmounts
    // immediately on expanded=false, so this is an enter-only animation — the
    // dismiss is instant, matching the prior alignEnd behaviour.
    //
    // [UI-261102-02] A glass menu stays until its exit has played.
    val glass = LocalMinisMenuGlass.current
    val shown = remember { MutableTransitionState(false) }
    shown.targetState = expanded
    if (!expanded && (!glass || (shown.isIdle && !shown.currentState))) return
    val view = LocalView.current
    val windowBackdrop = LocalWindowBackdrop.current?.takeIf { glass && it.view === view }
    val snapshot = rememberWindowSnapshot(windowBackdrop)
    val density = LocalDensity.current
    val offsetXPx = with(density) { offset.x.roundToPx() }
    val offsetYPx = with(density) { offset.y.roundToPx() }
    val marginXPx = with(density) { MinisMenuPosition.HORIZONTAL_MARGIN.roundToPx() }
    val marginYPx = with(density) { MinisMenuPosition.VERTICAL_MARGIN.roundToPx() }
    Popup(
        onDismissRequest = onDismissRequest,
        properties = properties,
        popupPositionProvider = remember(offsetXPx, offsetYPx, alignEnd, marginXPx, marginYPx) {
            object : PopupPositionProvider {
                override fun calculatePosition(
                    anchorBounds: IntRect,
                    windowSize: IntSize,
                    layoutDirection: LayoutDirection,
                    popupContentSize: IntSize,
                ): IntOffset = MinisMenuPosition.compute(
                    anchorBounds, windowSize, popupContentSize,
                    alignEnd, offsetXPx, offsetYPx, marginXPx, marginYPx,
                )
            }
        },
    ) {
        // [T-android-menu-screen-margin] The popup's constraints are the
        // window; cap the menu at the window height minus both vertical
        // margins so a long menu still fits inside the margins and scrolls
        // (its Column is verticalScroll) instead of being pushed off-screen.
        BoxWithConstraints {
            val maxMenuHeight = MinisMenuPosition.maxHeight(maxHeight, heightFraction)
            // iOS 26-style enter: scale up from the anchor corner + fade, 200ms.
            // Seeded false then flipped true on first composition so the enter
            // animation runs as the Popup mounts. transformOrigin is the anchor
            // corner: top-right for alignEnd (right-anchored), top-left otherwise.
            val visibleState = if (glass) shown else remember { MutableTransitionState(false).apply { targetState = true } }
            val origin = if (alignEnd) {
                androidx.compose.ui.graphics.TransformOrigin(1f, 0f)
            } else {
                androidx.compose.ui.graphics.TransformOrigin(0f, 0f)
            }
            AnimatedVisibility(
                visibleState = visibleState,
                enter = scaleIn(
                    animationSpec = tween(200),
                    initialScale = if (glass) MinisMenuPosition.GLASS_ENTER_SCALE else 0.85f,
                    transformOrigin = origin,
                ) + fadeIn(animationSpec = tween(200)),
                exit = scaleOut(animationSpec = tween(120)) + fadeOut(animationSpec = tween(120)),
            ) {
                Surface(
                    // [T-android-minis-menu-width] Size to the CONTENT's intrinsic
                    // width (the widest menu item), then clamp to [minWidth, 280dp].
                    // This restores Material3 DropdownMenu's "hug the content" sizing
                    // that the unified-Popup rewrite lost: without IntrinsicSize.Max,
                    // DropdownMenuItem's internal fillMaxWidth expanded the Column to
                    // the 280dp cap, making short menus (the top-bar tools menu) look
                    // far too wide (T252's "blows out" symptom). 280dp stays as the
                    // upper bound so a very long localised item can't span the screen.
                    modifier = modifier
                        .width(IntrinsicSize.Max)
                        .widthIn(min = minWidth, max = 280.dp)
                        .heightIn(max = maxMenuHeight),
                    shape = shape,
                    color = containerColor,
                    tonalElevation = tonalElevation,
                    // Never past the Popup window's 8dp shadow reserve (see the
                    // shadowElevation parameter): anything larger is clipped.
                    shadowElevation = shadowElevation.coerceAtMost(MinisMenuPosition.MAX_POPUP_SHADOW_ELEVATION),
                    border = border,
                ) {
                    // Mirrors DropdownMenu's content layout: a vertically-scrollable
                    // Column inside the surface (scrollState preserved from the old
                    // DropdownMenu branch so long menus still scroll).
                    if (glass) {
                        GlassPressStyle {
                            Column(
                                modifier = Modifier
                                    .glassPanelBackdrop(snapshot, windowBackdrop, containerColor)
                                    .glassPanelLight(shape)
                                    .verticalScroll(scrollState),
                                content = content,
                            )
                        }
                    } else {
                        Column(
                            modifier = Modifier.verticalScroll(scrollState),
                            content = content,
                        )
                    }
                }
            }
        }
    }
}

/**
 * [T-android-menu-screen-margin] Where a [MinisMenu] goes — a pure function so
 * the edge cases are unit-tested (MinisMenuPositionTest).
 *
 * Semantics kept from the original provider: default = popup's left edge on
 * the anchor's left edge, [alignEnd] = popup's right edge on the anchor's
 * right edge; [offsetX]/[offsetY] shift it (callers rely on this: finger-
 * anchored session menus, the 6dp gap under message bubbles); below the
 * anchor, flipped above when it does not fit below and does fit above.
 *
 * What changed: the bounds are the window inset by a margin, not the window
 * itself. The old clamp to [0, window - popup] pushed an overflowing menu flush
 * against the screen edge (measured 2px on a Pixel 4a). Material3's
 * DropdownMenuPositionProvider keeps an 8dp horizontal margin the same way.
 * When the popup is larger than the space between the margins it is centred,
 * so the clamp range is never inverted (min > max would throw).
 */
internal object MinisMenuPosition {
    /** Same as Material3's MenuHorizontalMargin. */
    val HORIZONTAL_MARGIN: Dp = 8.dp

    /**
     * Smaller than Material3's 48dp MenuVerticalMargin on purpose: some of our
     * menus are tall (session long-press, top-bar tools), and 48dp top and
     * bottom would force them to scroll much sooner. The popup window already
     * excludes the status and navigation bars, so 8dp is only breathing room.
     */
    val VERTICAL_MARGIN: Dp = 8.dp

    /** [UI-261103-04] A capped menu is never shorter than this, if the window has the room. */
    val MIN_CAPPED_HEIGHT: Dp = 320.dp

    /**
     * The menu's height limit in a window [window] tall: inside both vertical
     * margins, and with a [fraction], also no more than that share of the
     * window, but not under [MIN_CAPPED_HEIGHT].
     */
    fun maxHeight(window: Dp, fraction: Float?): Dp {
        val fit = (window - VERTICAL_MARGIN * 2).coerceAtLeast(0.dp)
        if (fraction == null) return fit
        return minOf(fit, maxOf(window * fraction, MIN_CAPPED_HEIGHT))
    }

    /** Less of a pop than the plain menu's: glass settles into place. */
    const val GLASS_ENTER_SCALE = 0.92f

    /** AndroidPopup's `maxSupportedElevation`: the shadow room a Popup window reserves. */
    val MAX_POPUP_SHADOW_ELEVATION: Dp = 8.dp

    fun compute(
        anchorBounds: IntRect,
        windowSize: IntSize,
        popupSize: IntSize,
        alignEnd: Boolean,
        offsetX: Int,
        offsetY: Int,
        marginX: Int,
        marginY: Int,
    ): IntOffset {
        val rawX = if (alignEnd) anchorBounds.right - popupSize.width + offsetX else anchorBounds.left + offsetX
        val x = clampOrCenter(rawX, popupSize.width, windowSize.width, marginX)
        // Below the anchor; flip above when it does not fit below and does fit
        // above (within the margins). Neither fits: stay below and let the
        // clamp slide it up.
        val belowY = anchorBounds.bottom + offsetY
        val aboveY = anchorBounds.top - popupSize.height - offsetY
        val fitsBelow = belowY + popupSize.height <= windowSize.height - marginY
        val y = if (fitsBelow || aboveY < marginY) belowY else aboveY
        return IntOffset(x, clampOrCenter(y, popupSize.height, windowSize.height, marginY))
    }

    /**
     * [UI-261108-05] A menu opened at a POINT (a right-click), as iOS places
     * its pointer context menu: a corner of the menu on the point, growing
     * right and down; left instead when it does not fit to the right
     * ([rtl]: left first), up instead when it does not fit below. When
     * neither side fits, the side with more room wins and the clamp keeps it
     * inside the margins.
     */
    fun computeAtPoint(
        point: IntOffset,
        windowSize: IntSize,
        popupSize: IntSize,
        marginX: Int,
        marginY: Int,
        rtl: Boolean = false,
    ): IntOffset = computeBeside(
        x = point.x,
        top = point.y,
        bottom = point.y,
        bounds = IntRect(0, 0, windowSize.width, windowSize.height),
        popupSize = popupSize,
        marginX = marginX,
        marginY = marginY,
        rtl = rtl,
    )

    /**
     * [UI-261108-05] The general form of [computeAtPoint]: a menu beside a
     * vertical span [top]..[bottom] (a text selection; a point when the two
     * are equal), its left (or, flipped, right) edge on [x], kept inside
     * [bounds] less the margins. Below the span first, as iOS opens a context
     * menu under its source, above when it does not fit below.
     */
    fun computeBeside(
        x: Int,
        top: Int,
        bottom: Int,
        bounds: IntRect,
        popupSize: IntSize,
        marginX: Int,
        marginY: Int,
        rtl: Boolean = false,
    ): IntOffset {
        val right = x
        val left = x - popupSize.width
        val fitsRight = right + popupSize.width <= bounds.right - marginX
        val fitsLeft = left >= bounds.left + marginX
        val px = when {
            rtl && fitsLeft -> left
            !rtl && fitsRight -> right
            fitsRight -> right
            fitsLeft -> left
            x - bounds.left >= bounds.right - x -> left
            else -> right
        }
        val below = bottom
        val above = top - popupSize.height
        val fitsBelow = below + popupSize.height <= bounds.bottom - marginY
        val fitsAbove = above >= bounds.top + marginY
        val py = when {
            fitsBelow -> below
            fitsAbove -> above
            top - bounds.top >= bounds.bottom - bottom -> above
            else -> below
        }
        return IntOffset(
            bounds.left + clampOrCenter(px - bounds.left, popupSize.width, bounds.width, marginX),
            bounds.top + clampOrCenter(py - bounds.top, popupSize.height, bounds.height, marginY),
        )
    }

    /** [value] clamped into [margin, window - margin - size]; centred when [size] does not fit. */
    internal fun clampOrCenter(value: Int, size: Int, window: Int, margin: Int): Int {
        val max = window - margin - size
        return if (max < margin) (window - size) / 2 else value.coerceIn(margin, max)
    }
}

/**
 * Subtle inset divider for grouping items inside a [MinisMenu]. T289:
 * `outlineVariant×0.35 + 0.5dp` was effectively invisible on the light
 * surface — the divider lines between sections looked like nothing was
 * there. Bumped to `Color.Black/White × 0.12 + 1.dp` so the rule is
 * legible without feeling heavy. Theme-aware so dark mode uses
 * white instead of black for contrast against the dark surface.
 */
@Composable
fun MinisMenuDivider(modifier: Modifier = Modifier) {
    val tint = if (ChatColors.isDark) Color.White else Color.Black
    // [UI-261102-02] A hairline on glass: the rim already gives the panel its weight.
    val glass = LocalMinisMenuGlass.current
    HorizontalDivider(
        modifier = modifier.padding(horizontal = 14.dp, vertical = 4.dp),
        thickness = if (glass) 0.5.dp else 1.dp,
        color = tint.copy(alpha = if (!glass) 0.12f else if (ChatColors.isDark) 0.18f else 0.14f),
    )
}

/**
 * Consistent row padding + colors for menu items. Use this to tighten the
 * default Material3 48dp row to 44dp and give the leading icon breathing room
 * that matches the iOS context-menu look.
 */
object MinisMenuDefaults {
    val ItemPadding: PaddingValues = PaddingValues(horizontal = 14.dp, vertical = 0.dp)

    @Composable
    fun itemColors(
        textColor: Color = MaterialTheme.colorScheme.onSurface,
        leadingIconColor: Color = MaterialTheme.colorScheme.primary,
        trailingIconColor: Color = MaterialTheme.colorScheme.onSurfaceVariant,
    ): MenuItemColors = MenuDefaults.itemColors(
        textColor = textColor,
        leadingIconColor = leadingIconColor,
        trailingIconColor = trailingIconColor,
    )

    @Composable
    fun destructiveItemColors(): MenuItemColors = MenuDefaults.itemColors(
        textColor = MaterialTheme.colorScheme.error,
        leadingIconColor = MaterialTheme.colorScheme.error,
        trailingIconColor = MaterialTheme.colorScheme.error,
    )
}
