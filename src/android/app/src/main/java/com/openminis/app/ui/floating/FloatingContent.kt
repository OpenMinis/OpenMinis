package com.openminis.app.ui.floating

import android.graphics.Bitmap
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier

/** [FEAT-261111-08] What a floating item holds. */
enum class FloatingKind { WEB, IMAGE, VIDEO, AUDIO, DOCUMENT }

/**
 * [FEAT-261111-08] The content of one floating item, owned by [FloatingStore]
 * from `open` until the item is closed.
 *
 * There is no floating window: an item is either its content's own preview
 * (the link / HTML sheet on the same WebView, the gallery, the player on the
 * same MediaPlayer, the document preview) or a round icon. The preview is drawn
 * by [FloatingPreviewHost] in the chat page, from the content's own state.
 *
 * Lifecycle: [resume] each time the item comes on screen (the first time too),
 * [suspend] each time it leaves (another chat, the list; collapsing to the
 * icon is NOT leaving), [close] once when it is destroyed.
 *
 * Main thread only.
 */
abstract class FloatingContent {
    abstract val kind: FloatingKind
    /** The icon's content description and the long-press menu's title. */
    abstract val title: String
    /** Width / height of the long-press preview. */
    open val aspectRatio: Float get() = 0.75f

    /** The icon's symbol (type icon, never a thumbnail). */
    open val symbol: FloatingSymbol get() = FloatingSymbol.forKind(kind)

    /**
     * Whether [other] (built by a preview's own Float action) is the same
     * thing this item holds: the same WebView holder, player, file or images.
     * Floating a preview reopened from an icon then goes back to that icon.
     */
    open fun isSameItem(other: FloatingContent): Boolean = other === this

    /** [other] is the same item floated again from its preview: take over what changed there. */
    open fun takeState(other: FloatingContent) {}

    /**
     * The preview showing this item is going away (floated or closed) while it
     * is still on screen: note what a new preview cannot get back by itself
     * (scroll position) and picture it for the long-press preview.
     */
    open fun captureBeforeCollapse() {}

    /** The picture taken at the last collapse, for the long-press preview only. */
    open val previewSnapshot: Bitmap? get() = null

    /**
     * The long-press preview: the content at its own layout, scaled down as a
     * whole (a page's snapshot, the image, the live video, the audio bar).
     * Defaults to [previewSnapshot], or the symbol and title.
     */
    /**
     * The content's own preview, as a chat presents it (the link / HTML sheet
     * on this same WebView, the gallery, the player on this same player...),
     * drawn by [FloatingPreviewHost] while the item is open. [onCollapse]: its
     * Float action (the button, a pull that floats) - back to the icon.
     * [onClose] ([PAR-261120-02]): its close button, a swipe away, Back - the
     * item is closed, as a preview's close button says. It used to go back to
     * the icon too, which read as "close does not close".
     */
    @Composable
    abstract fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit)

    /**
     * [PAR-261120-02] The same file or page was asked to float again
     * (`minis-open --float` twice) and this item was kept for it: show what
     * is there now. A page reloads (the file may have been written again); a
     * player keeps playing.
     */
    open fun sourceRequestedAgain() {}

    @Composable
    open fun PreviewBody(modifier: Modifier) {
        FloatingDefaultPreview(this, modifier)
    }

    open fun resume() {}
    open fun suspend() {}
    open fun close() {}
}

/** The type symbol drawn on an icon. */
enum class FloatingSymbol {
    GLOBE, IMAGE, PLAY, WAVEFORM, TEXT, CODE, MARKDOWN, PDF, DOCUMENT;

    companion object {
        fun forKind(kind: FloatingKind): FloatingSymbol = when (kind) {
            FloatingKind.WEB -> GLOBE
            FloatingKind.IMAGE -> IMAGE
            FloatingKind.VIDEO -> PLAY
            FloatingKind.AUDIO -> WAVEFORM
            FloatingKind.DOCUMENT -> DOCUMENT
        }
    }
}
