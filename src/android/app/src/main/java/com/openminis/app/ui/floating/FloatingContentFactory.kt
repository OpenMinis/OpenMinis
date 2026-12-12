package com.openminis.app.ui.floating

import android.content.Context
import com.openminis.app.offload.MediaPlayerManager
import com.openminis.app.ui.chat.ChatLinkAction
import com.openminis.app.ui.chat.ChatLinkResolver
import com.openminis.app.ui.components.ImageGalleryItem
import com.openminis.app.ui.preview.WebViewHolder
import com.openminis.app.ui.sandbox.FileItem

/**
 * [FEAT-261111-08] Builds the floating content for a URL or sandbox file:
 * the same routing as a chat link tap (ChatLinkResolver, resolved against the
 * chat that owns it), but into a floating item instead of a preview. Null:
 * this does not float (a deep link, a folder, an external app link, a file
 * type with no floating preview); the caller opens it the ordinary way.
 *
 * A web page floated this way is not loaded until its preview first opens
 * (the WebView loads when a sheet starts it).
 */
object FloatingContentFactory {
    fun contentFor(context: Context, url: String, sessionId: String): FloatingContent? {
        val app = context.applicationContext
        return when (val action = ChatLinkResolver.resolve(url, sessionId, context)) {
            is ChatLinkAction.Web -> {
                val lower = action.url.trim().lowercase()
                if (!lower.startsWith("http://") && !lower.startsWith("https://")) return null
                FloatingWebContent(WebViewHolder(app, action.url.trim()), isHtml = false, fallbackTitle = "")
            }
            is ChatLinkAction.SandboxFile -> contentFor(app, action.item, sessionId)
            else -> null
        }
    }

    /**
     * [PAR-261120-02] The [FloatingReuse] key of what [contentFor] would
     * build for [url], without building it (no WebView, no player). Null when
     * it would not float.
     */
    fun sourceKeyFor(context: Context, url: String, sessionId: String): String? =
        when (val action = ChatLinkResolver.resolve(url, sessionId, context)) {
            is ChatLinkAction.Web -> {
                val lower = action.url.trim().lowercase()
                if (lower.startsWith("http://") || lower.startsWith("https://")) FloatingReuse.urlKey(action.url) else null
            }
            is ChatLinkAction.SandboxFile -> {
                val item = action.item
                val floats = item.isImageFile || item.isVideoFile || item.isAudioFile || item.isHtmlFile ||
                    FloatingDocumentContent.floats(item)
                if (floats) FloatingReuse.fileKey(item.file.absolutePath) else null
            }
            else -> null
        }

    fun contentFor(context: Context, item: FileItem, sessionId: String): FloatingContent? = when {
        item.isImageFile -> FloatingImageContent(listOf(ImageGalleryItem(model = item.file, caption = item.name)), 0)
        item.isVideoFile || item.isAudioFile -> mediaContent(item, sessionId)
        item.isHtmlFile -> FloatingWebContent(
            WebViewHolder(context.applicationContext, "file://${item.file.absolutePath}"),
            isHtml = true,
            fallbackTitle = item.name,
        )
        FloatingDocumentContent.floats(item) -> FloatingDocumentContent(item, sessionId)
        else -> null
    }

    /** A prepared, paused player owned by the chat; it starts when its icon is first on screen. */
    private fun mediaContent(item: FileItem, sessionId: String): FloatingContent? {
        val mediaId = "open-" + java.util.UUID.randomUUID().toString().take(8)
        if (MediaPlayerManager.openHostFile(mediaId, item.file, sessionId, autoStart = false) != null) return null
        return if (item.isVideoFile) {
            FloatingVideoContent(mediaId).apply { startsOnFirstShow = true }
        } else {
            FloatingAudioContent(mediaId).apply { startsOnFirstShow = true }
        }
    }
}
