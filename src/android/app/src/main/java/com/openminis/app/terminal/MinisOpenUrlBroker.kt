package com.openminis.app.terminal

import android.net.Uri
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Process-wide broker for URLs captured from shell stdout via the OSC
 * `MinisOpenURL` marker (emitted by `/usr/local/bin/minis-open`). The active
 * chat screen collects [pendingUrl] and routes the captured URL into its
 * existing link-tap handler, which in turn dispatches:
 *
 *   * `http(s)://` / `about:`  → `UrlPreviewSheet` via `LocalInAppBrowserLauncher`
 *   * `minis://<deep-link>`    → `DeepLinkHandler`
 *   * `minis://<host>/<path>`  → in-app file preview by extension
 *
 * Whichever observer handles the URL calls [consume] so sibling observers
 * skip it. This mirrors iOS `MinisOpenURLBroker`.
 *
 * [FEAT-261111-08] Each URL carries the chat that ran the command
 * ([Pending.ownerSessionId]; null for the interactive terminal and debug
 * RPC). Only a URL for the chat on screen, or one without an owner, is
 * published to [pendingUrl]. A URL from a chat that is not on screen is kept
 * for that chat ([takeDeferred]) instead of popping up over whichever chat
 * the user is reading - it used to: [pendingUrl] was one global slot and the
 * chat on screen took everything. `minis-open --float` sets [Pending.float].
 *
 * The broker also tracks which top-most host ([toolSheetVisible] /
 * [terminalVisible]) is currently presented so the chat screen can defer web
 * previews when a nested sheet or the fullscreen terminal should take
 * priority.
 */
object MinisOpenUrlBroker {
    /**
     * A URL to present now, with the chat that asked for it. [seq] keeps two
     * equal requests in a row distinct (a StateFlow drops an equal value).
     */
    data class Pending(val uri: Uri, val ownerSessionId: String? = null, val float: Boolean = false, val seq: Long = 0)

    /**
     * [FEAT-261111-08] URLs waiting to be presented, oldest first. One command
     * can open several (`minis-open --float a.md b.pdf`); a StateFlow alone
     * kept only the last of a burst. [pending] is the head; [consume] moves on.
     */
    private val queue = ArrayDeque<Pending>()
    private var seq = 0L

    private val _pending = MutableStateFlow<Pending?>(null)
    val pending: StateFlow<Pending?> = _pending.asStateFlow()

    private val _pendingUrl = MutableStateFlow<Uri?>(null)
    val pendingUrl: StateFlow<Uri?> = _pendingUrl.asStateFlow()

    private val _toolSheetVisible = MutableStateFlow(false)
    val toolSheetVisible: StateFlow<Boolean> = _toolSheetVisible.asStateFlow()

    private val _terminalVisible = MutableStateFlow(false)
    val terminalVisible: StateFlow<Boolean> = _terminalVisible.asStateFlow()

    /** The chat on screen, as a persisted id. Replaced in unit tests. */
    @Volatile
    var activeSessionId: () -> String? = {
        runCatching { com.openminis.app.ui.chat.ChatViewModelStore.activeSessionId }.getOrNull()
    }

    /** Maps a (maybe draft) session id to its persisted id. Replaced in unit tests. */
    @Volatile
    var resolveKey: (String) -> String = { id ->
        runCatching { com.openminis.app.ui.chat.ChatViewModelStore.resolvePersistedId(id) }.getOrDefault(id)
    }

    /** Clock for deferred requests. Replaced in unit tests. */
    @Volatile
    var now: () -> Long = { System.currentTimeMillis() }

    /**
     * Takes floating requests of background chats as they arrive (the floating
     * store registers them unseen, with a badge on the chat list). When it
     * returns false or is unset, the request waits like a plain one.
     */
    @Volatile
    var deferredFloatHandler: ((MinisOpenRouting.Request) -> Boolean)? = null

    private val deferred = HashMap<String, List<MinisOpenRouting.Request>>()

    fun offer(uri: Uri) = publish(Pending(uri))

    fun offer(uriString: String) = offer(uriString, ownerSessionId = null, float = false)

    /**
     * [ownerSessionId]: the chat whose command emitted the URL; null for the
     * interactive terminal (no chat), which keeps the old behaviour.
     */
    fun offer(uriString: String, ownerSessionId: String?, float: Boolean) {
        val parsed = runCatching { Uri.parse(uriString) }.getOrNull() ?: return
        if (!isSupportedScheme(parsed.scheme)) return
        val owner = ownerSessionId?.takeIf { it.isNotEmpty() }?.let(resolveKey)
        when (MinisOpenRouting.route(owner, activeSessionId()?.let(resolveKey))) {
            MinisOpenRouting.Route.PRESENT -> publish(Pending(parsed, owner, float))
            MinisOpenRouting.Route.DEFER_TO_OWNER -> {
                owner ?: return
                val request = MinisOpenRouting.Request(uriString, owner, float, now())
                if (float && deferredFloatHandler?.invoke(request) == true) return
                synchronized(deferred) {
                    deferred[owner] = MinisOpenRouting.enqueue(request, deferred[owner].orEmpty())
                }
                com.openminis.app.logging.AppLogger.info(
                    "MinisOpen",
                    "deferred for session=${owner.take(8)} float=$float",
                )
            }
        }
    }

    private fun publish(p: Pending) = synchronized(queue) {
        queue.addLast(p.copy(seq = ++seq))
        if (queue.size > MAX_QUEUED) queue.removeFirst()
        showHead()
    }

    /** The head was handled: the next waiting URL (if any) is published. */
    fun consume() = synchronized(queue) {
        queue.removeFirstOrNull()
        showHead()
    }

    /**
     * The head belongs to a chat that is no longer on screen (the user switched
     * before it was handled): keep it for that chat instead of blocking the queue.
     */
    fun deferHead() = synchronized(queue) {
        val head = queue.removeFirstOrNull()
        val owner = head?.ownerSessionId
        if (head != null && owner != null) {
            val request = MinisOpenRouting.Request(head.uri.toString(), owner, head.float, now())
            if (!(head.float && deferredFloatHandler?.invoke(request) == true)) {
                synchronized(deferred) { deferred[owner] = MinisOpenRouting.enqueue(request, deferred[owner].orEmpty()) }
            }
        }
        showHead()
    }

    private fun showHead() {
        val head = queue.firstOrNull()
        _pending.value = head
        _pendingUrl.value = head?.uri
    }

    private const val MAX_QUEUED = 16

    /** The requests waiting for [sessionId], removed from the queue; expired plain ones dropped. */
    fun takeDeferred(sessionId: String): List<MinisOpenRouting.Request> {
        val key = resolveKey(sessionId)
        val list = synchronized(deferred) { deferred.remove(key) ?: deferred.remove(sessionId) } ?: return emptyList()
        return MinisOpenRouting.live(list, now())
    }

    /** The chat was deleted: its waiting URLs go too. */
    fun forgetSession(sessionId: String) {
        synchronized(deferred) {
            deferred.remove(sessionId)
            deferred.remove(resolveKey(sessionId))
        }
    }

    fun setToolSheetVisible(visible: Boolean) { _toolSheetVisible.value = visible }
    fun setTerminalVisible(visible: Boolean) { _terminalVisible.value = visible }

    /**
     * Schemes `minis-open` may emit and that the host knows how to route.
     *   * `http` / `https` / `about` → in-app WebView preview
     *   * `minis`                    → deep link or in-app file preview
     */
    fun isSupportedScheme(scheme: String?): Boolean {
        val s = scheme?.lowercase() ?: return false
        return s == "http" || s == "https" || s == "about" || s == "minis"
    }

    /**
     * True for schemes that render as a WebView preview. Callers use this to
     * suppress presentation while a top-most host (tool sheet, fullscreen
     * terminal) is visible and wants to handle it itself.
     */
    fun isWebScheme(scheme: String?): Boolean {
        val s = scheme?.lowercase() ?: return false
        return s == "http" || s == "https" || s == "about"
    }
}

/**
 * [FEAT-261111-08] Where a minis-open URL goes, by the chat that emitted it
 * (port of iOS MinisOpenRouting). Pure Kotlin.
 */
object MinisOpenRouting {
    /** A URL waiting for its chat to come on screen. */
    data class Request(val url: String, val ownerSessionId: String, val float: Boolean, val createdAtMs: Long)

    enum class Route {
        /** Publish it: the chat on screen (or the terminal) takes it. */
        PRESENT,
        /** Keep it for the chat that emitted it. */
        DEFER_TO_OWNER,
    }

    /** A plain (not floating) URL older than this is not opened any more when its chat comes on screen. */
    const val DEFERRED_LIFETIME_MS = 5 * 60 * 1000L

    /** Floating requests kept per chat: a chat shows at most 3 items. */
    const val MAX_DEFERRED_FLOATS = 3

    /** No owner (the terminal) or the owner on screen: present. Otherwise it waits for its chat. */
    fun route(owner: String?, active: String?): Route =
        if (owner == null || owner == active) Route.PRESENT else Route.DEFER_TO_OWNER

    /**
     * The queue of one chat after [request]: a plain URL replaces the plain one
     * before it (only the latest is worth opening later); floating requests are
     * kept up to [MAX_DEFERRED_FLOATS], newest last.
     */
    fun enqueue(request: Request, list: List<Request>): List<Request> {
        val out = list.toMutableList()
        if (request.float) {
            while (out.count { it.float } >= MAX_DEFERRED_FLOATS) {
                out.removeAt(out.indexOfFirst { it.float })
            }
        } else {
            out.removeAll { !it.float }
        }
        out += request
        return out
    }

    /** What is still worth opening at [nowMs]. */
    fun live(list: List<Request>, nowMs: Long): List<Request> =
        list.filter { it.float || nowMs - it.createdAtMs <= DEFERRED_LIFETIME_MS }
}
