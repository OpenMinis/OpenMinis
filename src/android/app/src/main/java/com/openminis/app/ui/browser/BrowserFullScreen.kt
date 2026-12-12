package com.openminis.app.ui.browser

import android.app.Activity
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.FullscreenExit
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.openminis.app.R
import com.openminis.app.browser.BrowserUseManager
import kotlinx.coroutines.launch

/** Pull on the handle past this, or fling down, to leave full screen (iOS: 120 pt). */
private val EXIT_PULL = 120.dp
/** Downward fling speed that leaves full screen whatever the distance. */
private const val EXIT_FLING_DP_PER_S = 1000f

/**
 * [FIX-261104-05 Android] The browser's Full Screen: the selected tab's page
 * covers the whole screen. iOS counterpart: the fullScreenCover with
 * BrowserPageStage in BrowserSheetView.swift (a635ea974).
 *
 * The same WebView as the sheet is shown here (the sheet draws a plain
 * background meanwhile), so tabs, page and scroll position stay and nothing
 * reloads. System bars are hidden (a swipe shows them for a moment), and the
 * page keeps clear of a display cutout so nothing sits under the camera.
 *
 * Ways out: the back key; the button at the bottom right; the handle at the
 * top centre - tap it, or pull it down past [EXIT_PULL] or with a fling (the
 * page follows the finger, a short pull springs back). Only the handle
 * listens, so every other drag stays the page's. The handle sits below the
 * cutout, where touches reach the app.
 *
 * [overlay] draws over the page (the agent's state); [controls] go beside the
 * exit button (takeover / Hand Back).
 */
@Composable
internal fun BrowserFullScreen(
    manager: BrowserUseManager,
    onExit: () -> Unit,
    overlay: @Composable BoxScope.() -> Unit = {},
    controls: @Composable RowScope.() -> Unit = {},
) {
    val view = LocalView.current
    DisposableEffect(view) {
        val window = (view.context as? Activity)?.window
        if (window == null) {
            onDispose { }
        } else {
            val controller = WindowInsetsControllerCompat(window, view)
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
            onDispose { controller.show(WindowInsetsCompat.Type.systemBars()) }
        }
    }

    Dialog(
        onDismissRequest = onExit,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        val dialogView = LocalView.current
        DisposableEffect(dialogView) {
            findDialogWindow(dialogView)?.let { w ->
                WindowCompat.setDecorFitsSystemWindows(w, false)
                w.addFlags(android.view.WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS)
                @Suppress("DEPRECATION")
                w.statusBarColor = android.graphics.Color.TRANSPARENT
                @Suppress("DEPRECATION")
                w.navigationBarColor = android.graphics.Color.TRANSPARENT
                // Paint into the cutout band too (black), instead of the
                // system leaving it as an inset strip of another colour.
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
                    w.attributes = w.attributes.apply {
                        layoutInDisplayCutoutMode =
                            android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                    }
                }
                val ctrl = WindowInsetsControllerCompat(w, w.decorView)
                ctrl.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                ctrl.hide(WindowInsetsCompat.Type.systemBars())
            }
            onDispose { }
        }

        BackHandler(enabled = true) { onExit() }

        val density = LocalDensity.current
        val exitPullPx = with(density) { EXIT_PULL.toPx() }
        val exitFlingPx = with(density) { EXIT_FLING_DP_PER_S.dp.toPx() }
        val pull = remember { Animatable(0f) }
        val scope = rememberCoroutineScope()

        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black),
        ) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer { translationY = pull.value }
                    .windowInsetsPadding(WindowInsets.displayCutout),
            ) {
                BrowserWebView(
                    webView = manager.webView,
                    modifier = Modifier.fillMaxSize(),
                    manager = manager,
                )
                overlay()
            }

            // Top-centre handle: tap or pull down to leave.
            val exitLabel = stringResource(R.string.webapp_action_exit_fullscreen)
            Box(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .windowInsetsPadding(WindowInsets.displayCutout)
                    .graphicsLayer { translationY = pull.value }
                    .size(width = 96.dp, height = 28.dp)
                    .semantics { contentDescription = exitLabel }
                    .clickable(onClick = onExit)
                    .pointerInput(Unit) {
                        val tracker = VelocityTracker()
                        detectVerticalDragGestures(
                            onDragStart = { tracker.resetTracking() },
                            onVerticalDrag = { change, dragAmount ->
                                change.consume()
                                tracker.addPosition(change.uptimeMillis, change.position)
                                scope.launch { pull.snapTo((pull.value + dragAmount).coerceAtLeast(0f)) }
                            },
                            onDragEnd = {
                                val vy = tracker.calculateVelocity().y
                                if (pull.value > exitPullPx || vy > exitFlingPx) {
                                    onExit()
                                } else {
                                    scope.launch { pull.animateTo(0f) }
                                }
                            },
                            onDragCancel = { scope.launch { pull.animateTo(0f) } },
                        )
                    },
                contentAlignment = Alignment.Center,
            ) {
                Box(
                    modifier = Modifier
                        .width(40.dp)
                        .height(5.dp)
                        .background(Color.White.copy(alpha = 0.75f), RoundedCornerShape(3.dp)),
                )
            }

            // Bottom-right: the agent controls, then the exit button.
            Row(
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .windowInsetsPadding(WindowInsets.navigationBars)
                    .windowInsetsPadding(WindowInsets.displayCutout)
                    .padding(12.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                controls()
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .background(Color.Black.copy(alpha = 0.55f), CircleShape)
                        .clickable(onClick = onExit),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        Icons.Default.FullscreenExit,
                        contentDescription = exitLabel,
                        tint = Color.White,
                        modifier = Modifier.size(24.dp),
                    )
                }
            }
        }
    }
}

private fun findDialogWindow(view: android.view.View): android.view.Window? {
    var p: android.view.ViewParent? = view.parent
    while (p != null) {
        if (p is androidx.compose.ui.window.DialogWindowProvider) return p.window
        p = p.parent
    }
    return null
}
