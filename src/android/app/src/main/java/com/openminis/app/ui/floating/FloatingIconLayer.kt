package com.openminis.app.ui.floating

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Article
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.PictureAsPdf
import androidx.compose.material.icons.outlined.PictureInPictureAlt
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfo
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import com.openminis.app.R
import com.openminis.app.ui.chat.ChatBackdrop
import com.openminis.app.ui.chat.GLASS_FLOATING_ICON
import com.openminis.app.ui.chat.chatGlass
import kotlin.math.roundToInt

/**
 * [FEAT-261111-08] The chat page's floating icons, drawn in the page's own
 * Compose layer (no system overlay window, no SYSTEM_ALERT_WINDOW).
 *
 * Mounted as the last child of the chat pane's root box, so its bounds are the
 * chat page's own: below the top bar, above the keyboard (the pane pads for
 * the IME), and only the detail column in a list-detail layout. Every input
 * change - keyboard, rotation, fold, a dragged split divider, a control
 * appearing - re-places all icons from the same rule.
 *
 * Previews (ModalBottomSheet / Dialog) are separate windows above the page, so
 * they cover the icons by themselves; the store also draws none while one of
 * this chat's previews is open.
 */
@Composable
internal fun BoxScope.FloatingIconLayer(backdrop: ChatBackdrop?) {
    val store = FloatingStore
    if (!store.enabled || store.activeKey == null) return
    val icons = store.iconsOnScreen
    val density = LocalDensity.current
    var layer by remember { mutableStateOf<Rect?>(null) }
    var preview by remember { mutableStateOf<FloatingItem?>(null) }
    val obstacles = LocalFloatingObstacles.current
    val hinges = currentWindowAdaptiveInfo().windowPosture.hingeList

    Box(
        Modifier
            .matchParentSize()
            .onGloballyPositioned { layer = it.boundsInWindow() },
    ) {
        val bounds = layer ?: return@Box
        if (icons.isEmpty()) return@Box
        val scale = density.density
        fun toLayer(r: Rect) = FRect(
            (r.left - bounds.left) / scale, (r.top - bounds.top) / scale,
            (r.right - bounds.left) / scale, (r.bottom - bounds.top) / scale,
        )
        val width = bounds.width / scale
        val height = bounds.height / scale
        val entries = obstacles?.entries?.values?.toList().orEmpty()
        val composerTop = entries.filter { it.kind == FloatingObstacleRegistry.Kind.BOTTOM }
            .minOfOrNull { toLayer(it.rect).top }
        val avoid = FloatingAvoidance(
            bottomObstruction = composerTop?.let { (height - it).coerceAtLeast(0f) } ?: 0f,
            obstacles = entries.filter { it.kind == FloatingObstacleRegistry.Kind.CONTROL }.map { toLayer(it.rect) },
            folds = FloatingLayout.foldsToAvoid(hinges.map { toLayer(it.bounds) to it.isVertical }),
        )
        val ordered = store.placementOrder(icons)
        val frames = FloatingLayout.iconFrames(
            ordered.map { FloatingIconPlacement(it.edge, it.yFraction) }, width, height, avoid,
        )
        ordered.forEachIndexed { i, item ->
            FloatingIcon(
                item = item,
                frame = frames[i],
                backdrop = backdrop,
                onDrop = { center ->
                    val edge = FloatingLayout.dragEdge(center.x, width, height, avoid)
                    // The others stay where they are: the dropped one dodges them.
                    val others = avoid.copy(obstacles = avoid.obstacles + frames.filterIndexed { j, _ -> j != i })
                    val y = FloatingLayout.freeY(edge, width, height, others, center.y - FloatingLayout.ICON_SIZE / 2)
                    val fraction = FloatingLayout.yFraction(
                        (y ?: (center.y - FloatingLayout.ICON_SIZE / 2)) + FloatingLayout.ICON_SIZE / 2,
                        width, height, avoid,
                    )
                    store.iconMoved(item, edge, fraction)
                },
                onLongPress = { preview = item },
            )
        }
    }

    preview?.let { item ->
        FloatingLongPressPreview(
            item = item,
            onOpen = {
                preview = null
                store.expand(item)
            },
            onClose = {
                preview = null
                store.close(item.id)
            },
            onDismiss = { preview = null },
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FloatingIcon(
    item: FloatingItem,
    frame: FRect,
    backdrop: ChatBackdrop?,
    onDrop: (Offset) -> Unit,
    onLongPress: () -> Unit,
) {
    val density = LocalDensity.current
    var drag by remember(item.id) { mutableStateOf(Offset.Zero) }
    var dragging by remember(item.id) { mutableStateOf(false) }
    val label = stringResource(R.string.floating_icon_label, item.content.title)
    val openLabel = stringResource(R.string.floating_open)
    val closeLabel = stringResource(R.string.floating_close)
    val previewLabel = stringResource(R.string.floating_preview_action)
    val x = with(density) { frame.left.dp.toPx() } + drag.x
    val y = with(density) { frame.top.dp.toPx() } + drag.y
    // 52dp icon, touch target 52dp (above the 48dp minimum).
    Box(
        modifier = Modifier
            .offset { IntOffset(x.roundToInt(), y.roundToInt()) }
            .size(FloatingLayout.ICON_SIZE.dp)
            .zIndex(if (dragging) 1f else 0f)
            .semantics {
                customActions = listOf(
                    CustomAccessibilityAction(openLabel) { FloatingStore.expand(item); true },
                    CustomAccessibilityAction(closeLabel) { FloatingStore.close(item.id); true },
                )
            }
            .combinedClickable(
                onClickLabel = openLabel,
                onLongClickLabel = previewLabel,
                onClick = { FloatingStore.expand(item) },
                onLongClick = onLongPress,
            )
            .pointerInput(item.id) {
                detectDragGestures(
                    onDragStart = { dragging = true },
                    onDragEnd = {
                        val cx = frame.left + FloatingLayout.ICON_SIZE / 2 + drag.x / density.density
                        val cy = frame.top + FloatingLayout.ICON_SIZE / 2 + drag.y / density.density
                        dragging = false
                        drag = Offset.Zero
                        onDrop(Offset(cx, cy))
                    },
                    onDragCancel = {
                        dragging = false
                        drag = Offset.Zero
                    },
                ) { change, amount ->
                    change.consume()
                    drag += amount
                }
            }
            .chatGlass(backdrop, CircleShape, GLASS_FLOATING_ICON),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            imageVector = item.content.symbol.vector(),
            contentDescription = label,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(24.dp),
        )
    }
}

/** The Material icon of a type symbol. */
fun FloatingSymbol.vector(): ImageVector = when (this) {
    FloatingSymbol.GLOBE -> Icons.Outlined.Language
    FloatingSymbol.IMAGE -> Icons.Outlined.Image
    FloatingSymbol.PLAY -> Icons.Filled.PlayArrow
    FloatingSymbol.WAVEFORM -> Icons.Outlined.GraphicEq
    FloatingSymbol.TEXT -> Icons.Outlined.Description
    FloatingSymbol.CODE -> Icons.Outlined.Code
    FloatingSymbol.MARKDOWN -> Icons.AutoMirrored.Outlined.Article
    FloatingSymbol.PDF -> Icons.Outlined.PictureAsPdf
    FloatingSymbol.DOCUMENT -> Icons.Outlined.InsertDriveFile
}

/**
 * [FEAT-261111-08] The chat list's mark on a chat holding a floating item that
 * has not been on screen yet (an agent in that chat ran `minis-open --float`).
 */
@Composable
fun FloatingPendingBadge(sessionId: String) {
    val unseen by FloatingStore.unseenKeys.collectAsState()
    if (unseen.isEmpty() || FloatingStore.key(sessionId) !in unseen) return
    Icon(
        Icons.Outlined.PictureInPictureAlt,
        contentDescription = stringResource(R.string.floating_pending_badge),
        tint = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(end = 4.dp).size(14.dp),
    )
}
