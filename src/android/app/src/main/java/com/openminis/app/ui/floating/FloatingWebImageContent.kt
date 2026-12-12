package com.openminis.app.ui.floating

import android.graphics.Bitmap
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.core.view.drawToBitmap
import coil.compose.AsyncImage
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.components.ImageGalleryItem
import com.openminis.app.ui.preview.WebViewHolder
import kotlin.math.min

/**
 * [FEAT-261111-08] A web page (http/https link preview, or a sandbox HTML
 * file) floating as its icon. It keeps the very [holder] the preview showed,
 * so reopening shows the same WebView: no reload, scroll position, history,
 * form and JS state kept. [fullscreen] is the form it was collapsed from (the
 * link / HTML sheet, or the fullscreen web preview); reopening restores it.
 *
 * The WebView is never moved into the long-press preview (a View has one
 * parent): the preview shows a bitmap drawn from it at the last collapse,
 * while it was still on screen at its real size. A page floated before it was
 * ever shown (`minis-open --float`) has no picture until its first collapse.
 */
class FloatingWebContent(
    val holder: WebViewHolder,
    val isHtml: Boolean,
    val fallbackTitle: String,
    fullscreen: Boolean = false,
) : FloatingContent() {
    override val kind = FloatingKind.WEB

    /** Collapsed from the fullscreen form: reopen fullscreen. */
    var fullscreen by mutableStateOf(fullscreen)

    private var snapshot by mutableStateOf<Bitmap?>(null)
    private var aspect = 0.62f

    override val title: String
        get() = holder.pageTitle.ifBlank {
            fallbackTitle.ifBlank { runCatching { Uri.parse(holder.currentUrl).host }.getOrNull() ?: holder.currentUrl }
        }

    override val aspectRatio: Float get() = aspect
    override val previewSnapshot: Bitmap? get() = snapshot

    override fun isSameItem(other: FloatingContent) = other is FloatingWebContent && other.holder === holder

    override fun takeState(other: FloatingContent) {
        if (other is FloatingWebContent) fullscreen = other.fullscreen
    }

    /** The link / HTML sheet, or the fullscreen web preview, on this same holder. */
    @Composable
    override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {
        if (fullscreen) {
            com.openminis.app.ui.preview.WebPreviewFullscreenScreen(
                holder = holder,
                fallbackTitle = fallbackTitle,
                onCollapseToSheet = {
                    holder.detach()
                    fullscreen = false
                },
                onDismiss = onClose,
                onFloat = onCollapse,
            )
        } else {
            com.openminis.app.ui.preview.WebPreviewBottomSheet(
                holder = holder,
                fallbackTitle = fallbackTitle,
                onExpandFullscreen = { fullscreen = true },
                onDismiss = onClose,
                onFloat = onCollapse,
            )
        }
    }

    /** Not started yet: its first opening loads the current file anyway. */
    override fun sourceRequestedAgain() {
        if (holder.isStarted) runCatching { holder.reload() }
    }

    override fun captureBeforeCollapse() {
        val wv = holder.webView
        if (!wv.isAttachedToWindow || wv.width <= 0 || wv.height <= 0) return
        runCatching {
            val full = wv.drawToBitmap()
            // About screen width is plenty for a preview a third of the screen tall.
            val scale = min(1f, 720f / full.width)
            snapshot = if (scale < 1f) {
                Bitmap.createScaledBitmap(full, (full.width * scale).toInt(), (full.height * scale).toInt(), true)
                    .also { if (it !== full) full.recycle() }
            } else {
                full
            }
            aspect = wv.width.toFloat() / wv.height
        }.onFailure { AppLogger.warning("Floating", "web snapshot failed: ${it.message}") }
    }

    /** Leaving the screen with its chat: the page stops its timers and media like a backgrounded tab. */
    override fun suspend() {
        runCatching { holder.webView.onPause() }
    }

    override fun resume() {
        runCatching { holder.webView.onResume() }
    }

    override fun close() {
        holder.destroy()
        snapshot = null
    }
}

/**
 * [FEAT-261111-08] Images floating as their icon: the gallery's items and the
 * page that was on screen. Reopening shows the gallery at that page. (Zoom is
 * not kept: the gallery is a new view.)
 */
class FloatingImageContent(
    val items: List<ImageGalleryItem>,
    index: Int,
) : FloatingContent() {
    override val kind = FloatingKind.IMAGE
    var index by mutableStateOf(index.coerceIn(0, (items.size - 1).coerceAtLeast(0)))

    override val title: String
        get() {
            val item = items.getOrNull(index) ?: return ""
            return item.caption?.takeIf { it.isNotBlank() }
                ?: (item.model as? java.io.File)?.name
                ?: item.model.toString().substringBefore('?').substringAfterLast('/')
        }

    override val aspectRatio: Float get() = 1f

    override fun isSameItem(other: FloatingContent) =
        other is FloatingImageContent && other.items.map { it.model } == items.map { it.model }

    override fun takeState(other: FloatingContent) {
        if (other is FloatingImageContent) index = other.index
    }

    /** The gallery at the page it was collapsed on. */
    @Composable
    override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {
        com.openminis.app.ui.components.ImageGalleryViewer(
            items = items,
            startIndex = index,
            onDismiss = onClose,
            onPageChange = { index = it },
            onFloat = { page ->
                index = page
                onCollapse()
            },
        )
    }

    /** The image itself, scaled to fit. */
    @Composable
    override fun PreviewBody(modifier: Modifier) {
        val item = items.getOrNull(index) ?: return FloatingDefaultPreview(this, modifier)
        AsyncImage(
            model = item.model,
            contentDescription = title,
            contentScale = ContentScale.Fit,
            modifier = modifier.background(Color.Black),
        )
    }
}
