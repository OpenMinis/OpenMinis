package com.openminis.app.ui.floating

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import com.openminis.app.logging.AppLogger
import com.openminis.app.terminal.MinisOpenUrlBroker

/**
 * [FEAT-261111-08] Entry points that turn a URL or file into a floating item.
 */
object FloatingEntry {
    /** Whether a preview offers "Floating Window" now (switch on, a local chat on screen). Compose state. */
    val canFloat: Boolean get() = FloatingStore.canFloatInActiveChat

    /** A web page's preview floats (same holder, so no reload). False: keep the preview. */
    fun floatWeb(holder: com.openminis.app.ui.preview.WebViewHolder, isHtml: Boolean, fullscreen: Boolean, title: String): Boolean =
        FloatingStore.openInActiveChat(FloatingWebContent(holder, isHtml, title, fullscreen))

    /** The link sheet's Float action, or null when floating is not possible now. */
    val webFloater: ((com.openminis.app.ui.preview.WebViewHolder) -> Boolean)?
        get() = if (canFloat) { holder -> floatWeb(holder, isHtml = false, fullscreen = false, title = "") } else null

    /** The gallery floats at [index]. */
    fun floatImages(items: List<com.openminis.app.ui.components.ImageGalleryItem>, index: Int): Boolean =
        items.isNotEmpty() && FloatingStore.openInActiveChat(FloatingImageContent(items, index))

    /**
     * The file preview's Float action when it was opened from the chat on
     * screen ([sessionId]), or null. [close] dismisses the file preview.
     */
    fun documentFloater(
        sessionId: String?,
        close: () -> Unit,
    ): ((com.openminis.app.ui.sandbox.FileItem, DocScrollBridge) -> Unit)? {
        if (sessionId == null || !canFloat || FloatingStore.key(sessionId) != FloatingStore.activeKey) return null
        return { item, bridge ->
            val content = FloatingDocumentContent(item, sessionId).apply { takePosition(bridge) }
            if (FloatingStore.openInActiveChat(content)) close()
        }
    }

    /**
     * Floats [url] (http(s), a sandbox file by `minis://` or path) for
     * [sessionId] as its icon. False when it cannot float (switch off, a type
     * that does not float, an unresolvable path): the caller then opens the
     * ordinary preview.
     */
    fun floatUrl(context: Context, url: String, sessionId: String): Boolean {
        if (!FloatingStore.enabled) return false
        // [PAR-261120-02] The chat already floats this file or page: keep that item.
        val sourceKey = FloatingContentFactory.sourceKeyFor(context, url, sessionId)
        if (FloatingStore.reuse(sourceKey, sessionId) != null) return true
        val content = FloatingContentFactory.contentFor(context, url, sessionId) ?: return false
        return FloatingStore.open(content, sessionId, sourceKey) != null
    }
}

/**
 * [FEAT-261111-08] The chat page's side of the minis-open broker.
 *
 * - A URL published for this chat (or for no chat: the terminal, debug RPC)
 *   goes to the link handler as before; `--float` opens it as an icon instead,
 *   falling back to the ordinary preview when it cannot float.
 * - Coming on screen, the chat takes the URLs its agent opened while it was
 *   not: floating ones as icons, the latest plain one (if under 5 minutes
 *   old) as its preview.
 *
 * While the fullscreen terminal is up it owns the broker (mirrors iOS
 * ISHTerminalView), so nothing opens on the covered chat.
 */
@Composable
fun MinisOpenChatConsumer(sessionId: String, onUrl: (String) -> Unit) {
    val context = LocalContext.current
    val handler by rememberUpdatedState(onUrl)
    val pending by MinisOpenUrlBroker.pending.collectAsState()
    val terminalVisible by MinisOpenUrlBroker.terminalVisible.collectAsState()
    LaunchedEffect(pending, terminalVisible) {
        val p = pending ?: return@LaunchedEffect
        if (terminalVisible) return@LaunchedEffect
        // Another chat's URL never opens here (the broker only publishes the
        // chat on screen's own, but a page on its way out may still be composed).
        if (p.ownerSessionId != null && p.ownerSessionId != FloatingStore.key(sessionId)) {
            // Not ours: back to its chat's queue, so it does not block ours.
            if (FloatingStore.activeKey == FloatingStore.key(sessionId)) MinisOpenUrlBroker.deferHead()
            return@LaunchedEffect
        }
        MinisOpenUrlBroker.consume()
        val url = p.uri.toString()
        if (p.float && FloatingEntry.floatUrl(context, url, sessionId)) return@LaunchedEffect
        handler(url)
    }
    LaunchedEffect(sessionId) {
        val waiting = MinisOpenUrlBroker.takeDeferred(sessionId)
        if (waiting.isEmpty()) return@LaunchedEffect
        AppLogger.info("MinisOpen", "session=${sessionId.take(8)} takes ${waiting.size} waiting URL(s)")
        for (r in waiting) {
            if (r.float && FloatingEntry.floatUrl(context, r.url, sessionId)) continue
            handler(r.url)
        }
    }
}
