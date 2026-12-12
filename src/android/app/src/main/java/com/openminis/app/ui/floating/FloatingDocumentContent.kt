package com.openminis.app.ui.floating

import android.graphics.Bitmap
import android.view.View
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.view.drawToBitmap
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.sandbox.FileItem
import kotlinx.coroutines.flow.first
import java.lang.ref.WeakReference
import kotlin.math.min

/**
 * [FEAT-261111-08] Where a document preview is scrolled to, handed between the
 * preview and its floating item: the preview restores [initialIndex] /
 * [initialOffset] once its content is laid out, and keeps [index] / [offset]
 * current while the user scrolls.
 *
 * A plain scroll (text, JSON) uses only the offset in px; a lazy list
 * (Markdown, PDF) uses the item index (a PDF page) and the offset within it.
 */
class DocScrollBridge(val initialIndex: Int = 0, val initialOffset: Int = 0) {
    @Volatile var index = initialIndex
    @Volatile var offset = initialOffset
}

val LocalDocScroll = staticCompositionLocalOf<DocScrollBridge?> { null }

/** A vertical ScrollState that restores and reports through [LocalDocScroll]. */
@Composable
fun rememberDocScrollState(): ScrollState {
    val state = rememberScrollState()
    val bridge = LocalDocScroll.current ?: return state
    LaunchedEffect(state, bridge) {
        if (bridge.initialOffset > 0) {
            snapshotFlow { state.maxValue }.first { it > 0 && it != Int.MAX_VALUE }
            state.scrollTo(bridge.initialOffset.coerceAtMost(state.maxValue))
        }
        snapshotFlow { state.value }.collect { bridge.index = 0; bridge.offset = it }
    }
    return state
}

/** A LazyListState that restores and reports through [LocalDocScroll]. */
@Composable
fun rememberDocLazyListState(): LazyListState {
    val state = rememberLazyListState()
    val bridge = LocalDocScroll.current ?: return state
    LaunchedEffect(state, bridge) {
        if (bridge.initialIndex > 0 || bridge.initialOffset > 0) {
            // The document's blocks / pages arrive after the first frame.
            snapshotFlow { state.layoutInfo.totalItemsCount }.first { it > bridge.initialIndex }
            state.scrollToItem(bridge.initialIndex, bridge.initialOffset)
        }
        snapshotFlow { state.firstVisibleItemIndex to state.firstVisibleItemScrollOffset }
            .collect { (i, o) -> bridge.index = i; bridge.offset = o }
    }
    return state
}

/**
 * [FEAT-261111-08] A text, code, Markdown or PDF preview floating as its icon.
 * Reopening shows the same FilePreviewScreen (a fullscreen dialog over the
 * chat, as the chat opens it) scrolled back to where it was: a Markdown block
 * or a PDF page is a lazy-list item, text is a scroll offset. Unlike iOS
 * (QuickLook draws a PDF in another process), Android draws the PDF itself
 * with PdfRenderer, so its page comes back too.
 */
class FloatingDocumentContent(val item: FileItem, val sessionId: String?) : FloatingContent() {
    override val kind = FloatingKind.DOCUMENT
    override val title: String get() = item.name

    private var index = 0
    private var offset = 0
    private var live: DocScrollBridge? = null
    private var previewView: WeakReference<View>? = null
    private var snapshot by mutableStateOf<Bitmap?>(null)
    private var aspect = 0.62f

    override val aspectRatio: Float get() = aspect
    override val previewSnapshot: Bitmap? get() = snapshot

    override val symbol: FloatingSymbol
        get() = when {
            item.isMarkdownFile -> FloatingSymbol.MARKDOWN
            item.isPdfFile -> FloatingSymbol.PDF
            item.isJsonFile || item.file.extension.lowercase() in CODE_EXTENSIONS -> FloatingSymbol.CODE
            item.isTextFile -> FloatingSymbol.TEXT
            else -> FloatingSymbol.DOCUMENT
        }

    override fun isSameItem(other: FloatingContent) =
        other is FloatingDocumentContent && other.item.file.absolutePath == item.file.absolutePath

    /** A preview floated again: its position (the chat's own preview had its own bridge). */
    fun takePosition(bridge: DocScrollBridge) {
        index = bridge.index
        offset = bridge.offset
    }

    override fun takeState(other: FloatingContent) {
        if (other is FloatingDocumentContent) {
            index = other.index
            offset = other.offset
        }
    }

    @Composable
    override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {
        Dialog(
            onDismissRequest = onClose,
            properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
        ) {
            val view = LocalView.current
            DisposableEffect(view) {
                previewView = WeakReference(view)
                onDispose { }
            }
            val bridge = androidx.compose.runtime.remember { DocScrollBridge(index, offset).also { live = it } }
            com.openminis.app.ui.sandbox.FilePreviewScreen(
                item = item,
                onBack = onClose,
                sessionId = sessionId,
                docScroll = bridge,
                onFloat = { _, _ -> onCollapse() },
            )
        }
    }

    /** Remember the position and picture the page while it is still on screen. */
    override fun captureBeforeCollapse() {
        live?.let { index = it.index; offset = it.offset }
        val v = previewView?.get() ?: return
        if (!v.isAttachedToWindow || v.width <= 0 || v.height <= 0) return
        runCatching {
            val full = v.drawToBitmap()
            val scale = min(1f, 720f / full.width)
            snapshot = if (scale < 1f) {
                Bitmap.createScaledBitmap(full, (full.width * scale).toInt(), (full.height * scale).toInt(), true)
                    .also { if (it !== full) full.recycle() }
            } else {
                full
            }
            aspect = v.width.toFloat() / v.height
        }.onFailure { AppLogger.warning("Floating", "document snapshot failed: ${it.message}") }
    }

    override fun close() {
        snapshot = null
    }

    companion object {
        val CODE_EXTENSIONS = setOf(
            "kt", "kts", "java", "swift", "py", "js", "mjs", "ts", "tsx", "jsx", "c", "h", "cc", "cpp", "hpp",
            "rs", "go", "rb", "php", "sh", "bash", "zsh", "lua", "sql", "css", "scss", "xml", "yaml", "yml",
            "toml", "gradle", "m", "mm", "cs", "dart", "scala", "r", "pl",
        )

        /** Types that float as a document: text and code, Markdown, JSON, CSV, PDF. */
        fun floats(item: FileItem): Boolean =
            !item.isDirectory && (item.isMarkdownFile || item.isPdfFile || item.isJsonFile || item.isCsvFile || item.isTextFile) &&
                !item.isHtmlFile && !item.isImageFile
    }
}
