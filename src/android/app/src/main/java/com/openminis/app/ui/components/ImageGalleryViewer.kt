package com.openminis.app.ui.components

import androidx.compose.material.icons.outlined.PictureInPictureAlt
import android.view.WindowManager
import android.widget.Toast
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import com.openminis.app.R
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import coil.compose.AsyncImage
import kotlinx.coroutines.launch

/**
 * One image in an [ImageGalleryViewer]. [model] is anything Coil's
 * `AsyncImage` accepts (Uri, File, String URL, etc.); [caption] is the
 * filename/alt-text shown in the bottom capsule, hidden when blank.
 * [notice] is a sentence shown under the caption, wrapped (never cut): what
 * the viewer needs to know about this image, e.g. that it is not the original
 * ([FIX-261121-11]). It is not part of the name copied, shared or saved.
 */
data class ImageGalleryItem(
    val model: Any,
    val caption: String? = null,
    val notice: String? = null,
)

/**
 * Fullscreen swipeable gallery — mirrors the iOS MessageImageGallery
 * (src/ios/Views/Chat/Media/MessageImageGallery.swift): HorizontalPager
 * over pinch-zoom/pan pages, immersive dialog chrome (system bars hidden,
 * tap toggles), bottom caption capsule, and Copy / Share / Save actions
 * bound to the currently visible page.
 *
 * Edge cases:
 *  - `items.size == 1` renders correctly (HorizontalPager with one page,
 *    no horizontal-swipe artefacts).
 *  - `startIndex` is coerced into bounds.
 *  - When a page is zoomed (`scale > 1f`), pan-pointer input consumes
 *    horizontal gestures, so the pager does not flip mid-zoom — matches
 *    iOS UIScrollView-blocks-TabView-swipe behavior.
 *  - At 1x a one-finger drag is left to the pager ([FIX-261026-02], #487:
 *    `detectTransformGestures` consumed every drag past touch slop, so the
 *    pager never saw one and the gallery could not be swiped at all).
 *  - More than one item shows an "n/N" counter at the top.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ImageGalleryViewer(
    items: List<ImageGalleryItem>,
    startIndex: Int = 0,
    onDismiss: () -> Unit,
    /** [FEAT-261111-08] The page on screen changed (a floating item remembers it). */
    onPageChange: ((Int) -> Unit)? = null,
    /** [FEAT-261111-08] Non-null shows the Floating Window button; gets the page on screen. */
    onFloat: ((Int) -> Unit)? = null,
    /**
     * [FEAT-261112-07] The chat "Add to Chat Input" adds to, when the caller
     * knows it; null means the chat on screen.
     */
    addToChatSessionId: String? = null,
) {
    if (items.isEmpty()) {
        // Defensive: don't render an empty pager — just dismiss.
        DisposableEffect(Unit) {
            onDismiss()
            onDispose { }
        }
        return
    }

    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()

    // Hide system bars on entry, restore on exit. Same pattern as the
    // single-image FullscreenImageViewer — see its comment block (T169)
    // for why we don't touch decorFitsSystemWindows on the activity
    // window.
    //
    // [T-android-preview-statusbar-leak] This captures the previous
    // isAppearanceLight* values, which is safe HERE only because the effect is
    // keyed on `Unit` and this viewer is never composed alongside another
    // writer of those flags — it takes over the whole screen. The web preview
    // pair (sheet ↔ fullscreen) could not make that assumption, overlapped, and
    // leaked a stale value; both now restore from the theme instead. If this
    // viewer ever gains a sibling that also writes these flags, do the same
    // here rather than keeping the capture.
    DisposableEffect(Unit) {
        val window = (view.context as? android.app.Activity)?.window
        val controller = window?.let { WindowInsetsControllerCompat(it, view) }
        val prevLightStatus = controller?.isAppearanceLightStatusBars
        val prevLightNav = controller?.isAppearanceLightNavigationBars
        @Suppress("DEPRECATION")
        val prevStatusBarColor = window?.statusBarColor
        @Suppress("DEPRECATION")
        val prevNavBarColor = window?.navigationBarColor

        controller?.isAppearanceLightStatusBars = false
        controller?.isAppearanceLightNavigationBars = false
        @Suppress("DEPRECATION")
        window?.statusBarColor = android.graphics.Color.TRANSPARENT
        @Suppress("DEPRECATION")
        window?.navigationBarColor = android.graphics.Color.TRANSPARENT
        controller?.hide(WindowInsetsCompat.Type.systemBars())
        controller?.systemBarsBehavior =
            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE

        onDispose {
            controller?.show(WindowInsetsCompat.Type.systemBars())
            prevLightStatus?.let { controller.isAppearanceLightStatusBars = it }
            prevLightNav?.let { controller.isAppearanceLightNavigationBars = it }
            @Suppress("DEPRECATION")
            prevStatusBarColor?.let { window.statusBarColor = it }
            @Suppress("DEPRECATION")
            prevNavBarColor?.let { window.navigationBarColor = it }
        }
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        // Apply immersive flags to the dialog's own window too.
        val dialogContainer = LocalView.current.parent as? android.view.ViewGroup
        DisposableEffect(dialogContainer) {
            val win = dialogContainer?.let { findDialogWindowForGallery(it) }
            win?.let { w ->
                w.addFlags(WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS)
                WindowCompat.setDecorFitsSystemWindows(w, false)
                @Suppress("DEPRECATION")
                w.statusBarColor = android.graphics.Color.TRANSPARENT
                @Suppress("DEPRECATION")
                w.navigationBarColor = android.graphics.Color.TRANSPARENT
                val ctrl = WindowInsetsControllerCompat(w, w.decorView)
                ctrl.isAppearanceLightStatusBars = false
                ctrl.isAppearanceLightNavigationBars = false
                ctrl.hide(WindowInsetsCompat.Type.systemBars())
                ctrl.systemBarsBehavior =
                    WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
            onDispose { }
        }

        val pagerState = rememberPagerState(
            initialPage = startIndex.coerceIn(0, items.size - 1),
            pageCount = { items.size },
        )
        var showChrome by remember { mutableStateOf(true) }
        val pageCallback by androidx.compose.runtime.rememberUpdatedState(onPageChange)
        LaunchedEffect(pagerState) {
            androidx.compose.runtime.snapshotFlow { pagerState.currentPage }.collect { pageCallback?.invoke(it) }
        }

        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black),
        ) {
            // Pager is the bottom-most surface so per-page pointer input
            // (pinch / pan / double-tap) wins over the dialog's outer
            // click-to-dismiss when applicable.
            HorizontalPager(
                state = pagerState,
                modifier = Modifier.fillMaxSize(),
                // Default behaviour: drag with at least 1 finger pages
                // unless the page composable consumes the gesture first
                // (we do that when zoomed, see below).
            ) { page ->
                GalleryPage(
                    item = items[page],
                    onTapChrome = { showChrome = !showChrome },
                )
            }

            // ── Page counter "n/N" (#487; iOS hides its page dots) ───
            if (items.size > 1) {
                AnimatedVisibility(
                    visible = showChrome,
                    enter = fadeIn(),
                    exit = fadeOut(),
                    modifier = Modifier.align(Alignment.TopCenter),
                ) {
                    Box(
                        modifier = Modifier
                            .statusBarsPadding()
                            .padding(top = 18.dp)
                            .background(
                                color = Color.Black.copy(alpha = 0.55f),
                                shape = RoundedCornerShape(14.dp),
                            )
                            .padding(horizontal = 12.dp, vertical = 4.dp),
                    ) {
                        Text(
                            text = "${pagerState.currentPage + 1}/${items.size}",
                            color = Color.White,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                        )
                    }
                }
            }

            // ── [FEAT-261111-08] Floating Window button ─────────────
            if (onFloat != null) {
                AnimatedVisibility(
                    visible = showChrome,
                    enter = fadeIn(),
                    exit = fadeOut(),
                    modifier = Modifier.align(Alignment.TopStart),
                ) {
                    IconButton(
                        onClick = { onFloat(pagerState.currentPage) },
                        modifier = Modifier
                            .statusBarsPadding()
                            .padding(8.dp),
                    ) {
                        Icon(
                            androidx.compose.material.icons.Icons.Outlined.PictureInPictureAlt,
                            contentDescription = stringResource(R.string.floating_window),
                            tint = Color.White,
                            modifier = Modifier.size(26.dp),
                        )
                    }
                }
            }

            // ── Close button ────────────────────────────────────────
            AnimatedVisibility(
                visible = showChrome,
                enter = fadeIn(),
                exit = fadeOut(),
                modifier = Modifier.align(Alignment.TopEnd),
            ) {
                IconButton(
                    onClick = onDismiss,
                    modifier = Modifier
                        .statusBarsPadding()
                        .padding(8.dp),
                ) {
                    Icon(
                        Icons.Default.Close,
                        contentDescription = "Close",
                        tint = Color.White,
                        modifier = Modifier.size(28.dp),
                    )
                }
            }

            // ── Bottom caption + actions ────────────────────────────
            val currentItem = items.getOrNull(pagerState.currentPage) ?: items[0]
            AnimatedVisibility(
                visible = showChrome,
                enter = fadeIn(),
                exit = fadeOut(),
                modifier = Modifier.align(Alignment.BottomCenter),
            ) {
                Box(
                    modifier = Modifier
                        .navigationBarsPadding()
                        .padding(bottom = 24.dp),
                ) {
                    androidx.compose.foundation.layout.Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        // Caption capsule — matches iOS GalleryPage caption
                        // (MessageImageGallery.swift L110-123). Hidden when
                        // the item has no caption (e.g. raw markdown image
                        // without alt text).
                        if (!currentItem.caption.isNullOrBlank() || !currentItem.notice.isNullOrBlank()) {
                            androidx.compose.foundation.layout.Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                modifier = Modifier
                                    .padding(start = 24.dp, end = 24.dp, bottom = 12.dp)
                                    .background(
                                        color = Color.Black.copy(alpha = 0.55f),
                                        shape = RoundedCornerShape(14.dp),
                                    )
                                    .padding(horizontal = 12.dp, vertical = 6.dp),
                            ) {
                                if (!currentItem.caption.isNullOrBlank()) {
                                    Text(
                                        text = currentItem.caption,
                                        color = Color.White,
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.Medium,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                // [FIX-261121-11] Wrapped, so the whole sentence is read.
                                if (!currentItem.notice.isNullOrBlank()) {
                                    Text(
                                        text = currentItem.notice,
                                        color = Color.White,
                                        fontSize = 12.sp,
                                        textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                                    )
                                }
                            }
                        }

                        val pillShape = RoundedCornerShape(32.dp)
                        Row(
                            modifier = Modifier
                                .background(color = Color(0xFF3A3A3C), shape = pillShape)
                                .border(
                                    width = 1.dp,
                                    color = Color.White.copy(alpha = 0.15f),
                                    shape = pillShape,
                                )
                                .padding(horizontal = 20.dp, vertical = 12.dp),
                            horizontalArrangement = Arrangement.spacedBy(28.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            ImageActionButton(
                                icon = Icons.Outlined.ContentCopy,
                                label = stringResource(R.string.image_action_copy),
                                onClick = { copyBitmapToClipboard(context, scope, currentItem.model) },
                            )
                            var sharing by remember { mutableStateOf(false) }
                            ImageActionButton(
                                icon = Icons.Outlined.Share,
                                label = stringResource(R.string.image_action_share),
                                onClick = onClick@{
                                    if (sharing) return@onClick
                                    sharing = true
                                    scope.launch {
                                        try {
                                            shareImage(context, currentItem.model)
                                        } finally {
                                            sharing = false
                                        }
                                    }
                                },
                            )
                            // [FEAT-261112-07] The image on screen goes back into
                            // the composer (only for an image that is a file).
                            com.openminis.app.ui.chat.AddToChatInput.action(
                                context, currentItem.model, addToChatSessionId, currentItem.caption, close = onDismiss,
                            )?.let { addToChat ->
                                ImageActionButton(
                                    icon = com.openminis.app.ui.components.MenuSymbols.AttachFileAdd,
                                    label = stringResource(R.string.add_to_chat_input_short),
                                    onClick = addToChat,
                                )
                            }
                            val savedToAlbumMsg = stringResource(R.string.image_saved_to_album_toast)
                            val saveFailedMsg = stringResource(R.string.image_save_failed_toast)
                            ImageActionButton(
                                icon = Icons.Outlined.Download,
                                label = stringResource(R.string.image_action_save),
                                onClick = {
                                    scope.launch {
                                        // [T-image-save-original] The original file, not a decode.
                                        val saved = saveImageToGallery(context, currentItem.model)
                                        val msg = if (saved) savedToAlbumMsg else saveFailedMsg
                                        Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                    }
                                },
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * One page inside [ImageGalleryViewer]. Owns its own zoom/pan state so the
 * pager remembers per-page transform independently — flipping to the next
 * page resets the previous page's zoom when its composition leaves.
 */
@Composable
private fun GalleryPage(
    item: ImageGalleryItem,
    onTapChrome: () -> Unit,
) {
    var scale by remember { mutableFloatStateOf(1f) }
    var offsetX by remember { mutableFloatStateOf(0f) }
    var offsetY by remember { mutableFloatStateOf(0f) }

    Box(modifier = Modifier.fillMaxSize()) {
        AsyncImage(
            model = item.model,
            contentDescription = null,
            contentScale = ContentScale.Fit,
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer(
                    scaleX = scale,
                    scaleY = scale,
                    translationX = offsetX,
                    translationY = offsetY,
                )
                // Pinch always zooms; a one-finger drag pans only when
                // zoomed, which keeps the parent pager from changing pages
                // while the user pans inside a magnified image (iOS: the
                // UIScrollView blocks the TabView swipe). At 1x the drag is
                // left unconsumed so the pager pages.
                .pointerInput(Unit) {
                    detectZoomOrZoomedPan(isZoomed = { scale > 1f }) { pan, zoom ->
                        scale = (scale * zoom).coerceIn(1f, 8f)
                        if (scale > 1f) {
                            offsetX += pan.x
                            offsetY += pan.y
                        } else {
                            offsetX = 0f
                            offsetY = 0f
                        }
                    }
                }
                .pointerInput(Unit) {
                    detectTapGestures(
                        onDoubleTap = {
                            if (scale > 1f) {
                                scale = 1f; offsetX = 0f; offsetY = 0f
                            } else {
                                scale = 2.5f
                            }
                        },
                        onTap = { onTapChrome() },
                    )
                },
        )
    }
}

/**
 * [FIX-261026-02] A transform detector that shares drags with a pager.
 * Unlike `detectTransformGestures`, which consumes every move past touch
 * slop, it only handles - and consumes - a gesture that is a pinch (two or
 * more fingers) or a drag on a zoomed page. A one-finger drag at 1x that
 * passes touch slop is the pager's for the rest of the gesture, so a second
 * finger landing mid-swipe does not start a zoom under a moving page.
 */
private suspend fun PointerInputScope.detectZoomOrZoomedPan(
    isZoomed: () -> Boolean,
    onGesture: (pan: Offset, zoom: Float) -> Unit,
) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false)
        var swipe = Offset.Zero
        var pagerOwns = false
        do {
            val event = awaitPointerEvent()
            val fingers = event.changes.count { it.pressed }
            if (!pagerOwns) {
                if (fingers >= 2 || isZoomed()) {
                    val zoom = event.calculateZoom()
                    val pan = event.calculatePan()
                    if (zoom != 1f || pan != Offset.Zero) {
                        onGesture(pan, zoom)
                        event.changes.forEach { if (it.positionChanged()) it.consume() }
                    }
                } else {
                    swipe += event.calculatePan()
                    if (swipe.getDistance() > viewConfiguration.touchSlop) pagerOwns = true
                }
            }
        } while (event.changes.any { it.pressed })
    }
}

/**
 * Same shape as the FullscreenImageViewer.findDialogWindow walker —
 * duplicated here (private in the other file) to avoid making it a
 * public utility before we know which other components need it.
 */
private fun findDialogWindowForGallery(root: android.view.ViewGroup): android.view.Window? {
    var p: android.view.ViewParent? = root.parent
    while (p != null) {
        if (p is android.view.View) {
            val ctx = p.context
            if (ctx is android.app.Activity) return ctx.window
        }
        p = (p as? android.view.View)?.parent
    }
    return null
}
