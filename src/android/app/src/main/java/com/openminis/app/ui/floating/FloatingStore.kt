package com.openminis.app.ui.floating

import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** [FEAT-261111-08] Two states only: the content's own preview is on screen, or the round icon. */
enum class FloatingMode { PRESENTED, MINIMIZED }

/** [FEAT-261111-08] One floating item: its content plus where its icon sits. */
class FloatingItem internal constructor(
    val id: Long,
    /** Opening order: icons are placed in this order, so opening one never reshuffles the others. */
    val serial: Long,
    val content: FloatingContent,
    /** [PAR-261120-02] The file or page it was asked for ([FloatingReuse]); null when floated from a preview. */
    val sourceKey: String? = null,
) {
    var mode by mutableStateOf(FloatingMode.MINIMIZED)
        internal set
    var edge by mutableStateOf(FloatingEdge.LEADING)
        internal set
    var yFraction by mutableStateOf(FloatingLayout.DEFAULT_Y_FRACTION)
        internal set
    /** The user dragged the icon to its height: it stays there. Until then it asks for the lowest spot. */
    var userPlaced by mutableStateOf(false)
        internal set
    /** The side the user dragged the icon to; null until then (docks left). */
    internal var preferredEdge: FloatingEdge? = null
}

/**
 * [FEAT-261111-08] Process-wide store of the chat floating items (iOS
 * FloatingWindowStore). Process-level, not composable `remember`, so a
 * rotation or a fold that rebuilds the Activity keeps every icon. Nothing is
 * restored after the process dies (not in scope).
 *
 * Every item belongs to a chat (see [FloatingRegistry]). The chat page reports
 * which chat is on screen; [FloatingIconLayer] draws that chat's icons and
 * [FloatingPreviewHost] its open preview. Keys are persisted session ids: a
 * draft id is resolved through [keyResolver] (ChatViewModelStore's alias map)
 * so a promoted draft and its real id are one chat.
 *
 * Main thread only; [post] hops there from the agent's threads.
 */
object FloatingStore {
    private const val TAG = "Floating"
    const val PREFS = "floating_windows"
    const val KEY_ENABLED = "enabled"

    /** Maps a (maybe draft) session id to its persisted id. Replaced in unit tests. */
    @Volatile
    var keyResolver: (String) -> String = { id ->
        runCatching { com.openminis.app.ui.chat.ChatViewModelStore.resolvePersistedId(id) }.getOrDefault(id)
    }

    /** Runs a block on the main thread. Replaced in unit tests. */
    @Volatile
    var post: (() -> Unit) -> Unit = { block ->
        if (Looper.myLooper() == Looper.getMainLooper()) block() else Handler(Looper.getMainLooper()).post(block)
    }

    private var prefs: SharedPreferences? = null

    /** Master switch (Settings > Chat > Floating Windows), default on. */
    var enabled by mutableStateOf(true)
        private set

    /** The chat on screen (persisted key), null on the list and in a remote chat. */
    var activeKey by mutableStateOf<String?>(null)
        private set

    /** Items of the chat on screen, oldest first. */
    val visibleItems = mutableStateListOf<FloatingItem>()

    private val _unseenKeys = MutableStateFlow<Set<String>>(emptySet())
    /** Chats holding an item not seen yet (session list badge). */
    val unseenKeys: StateFlow<Set<String>> = _unseenKeys.asStateFlow()

    private val registry = FloatingRegistry<Long>()
    private val items = HashMap<Long, FloatingItem>()
    private var shownIds: List<Long> = emptyList()
    private var nextId = 0L

    /** App start: the switch, and the handler for floats of chats that are not on screen. */
    fun install(context: Context) {
        val p = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs = p
        enabled = p.getBoolean(KEY_ENABLED, true)
        // A player ended from outside (android-player stop): its window goes too.
        com.openminis.app.offload.MediaPlayerManager.onStopped = { mediaId ->
            post { closeWhere { it is FloatingVideoContent && it.mediaId == mediaId || it is FloatingAudioContent && it.mediaId == mediaId } }
        }
        // `minis-open --float` from a chat that is not on screen: registered
        // unseen for that chat (badge in the list) instead of waiting as a URL.
        com.openminis.app.terminal.MinisOpenUrlBroker.deferredFloatHandler = { request ->
            val app = context.applicationContext
            if (!enabled) {
                false
            } else {
                post {
                    val sourceKey = FloatingContentFactory.sourceKeyFor(app, request.url, request.ownerSessionId)
                    if (reuse(sourceKey, request.ownerSessionId) == null) {
                        FloatingContentFactory.contentFor(app, request.url, request.ownerSessionId)
                            ?.let { open(it, request.ownerSessionId, sourceKey) }
                    }
                }
                true
            }
        }
    }

    /** Closes the items whose content matches (their player already ended). */
    fun closeWhere(matches: (FloatingContent) -> Boolean) {
        val ids = items.values.filter { matches(it.content) }.map { it.id }
        ids.forEach { id ->
            if (registry.remove(id) != null) {
                val item = items.remove(id) ?: return@forEach
                if (id in shownIds) shownIds = shownIds - id
                // Not close(): the player is already gone.
                AppLogger.info(TAG, "closed $id with its player")
                item.mode = FloatingMode.MINIMIZED
            }
        }
        if (ids.isNotEmpty()) refresh()
    }

    fun updateEnabled(on: Boolean) {
        prefs?.edit()?.putBoolean(KEY_ENABLED, on)?.apply()
        if (enabled == on) return
        enabled = on
        AppLogger.info(TAG, "master switch ${if (on) "on" else "off"}")
        if (!on) closeAll("switched off")
    }

    fun key(sessionId: String): String = keyResolver(sessionId)

    // ── Queries ────────────────────────────────────────────────────────

    /** Whether a preview may offer "Float" now: the switch is on and a local chat is on screen. */
    val canFloatInActiveChat: Boolean get() = enabled && activeKey != null

    fun item(id: Long): FloatingItem? = items[id]

    fun count(sessionId: String): Int = registry.entries(key(sessionId)).size

    /** The icons drawn now: none while an item's own preview is open (they would cover it). */
    val iconsOnScreen: List<FloatingItem>
        get() {
            if (visibleItems.any { it.mode == FloatingMode.PRESENTED }) return emptyList()
            return visibleItems.filter { it.mode == FloatingMode.MINIMIZED }
        }

    /** The item whose preview is open (at most one at a time). */
    val presentedItem: FloatingItem? get() = visibleItems.lastOrNull { it.mode == FloatingMode.PRESENTED }

    /** Icons in placement order: user-placed first (they keep their spot), then by opening order. */
    fun placementOrder(icons: List<FloatingItem>): List<FloatingItem> =
        icons.sortedWith(compareBy<FloatingItem>({ if (it.userPlaced) 0 else 1 }, { it.serial }))

    // ── Open / close ───────────────────────────────────────────────────

    /**
     * Registers [content] for [sessionId] as its icon. Shown at once when that
     * chat is on screen, otherwise kept unseen until it is. Returns null (and
     * closes the content) when floating is off.
     */
    fun open(content: FloatingContent, sessionId: String, sourceKey: String? = null): Long? {
        if (!enabled) {
            content.close()
            return null
        }
        // The same item floated again from the preview its icon opened: back to that icon.
        presentedSameAs(content)?.let { existing ->
            returnToIcon(existing, content)
            return existing.id
        }
        val k = key(sessionId)
        val item = FloatingItem(++nextId, nextId, content, sourceKey)
        items[item.id] = item
        val active = k == activeKey
        registry.add(item.id, k, seen = active)?.let { evicted ->
            AppLogger.info(TAG, "${k.take(8)} at the cap, replacing the least recently used item")
            discard(evicted)
        }
        AppLogger.info(TAG, "open kind=${content.kind} session=${k.take(8)} shownNow=$active")
        refresh()
        return item.id
    }

    /**
     * [PAR-261120-02] [sessionId]'s item that already holds [sourceKey], kept
     * in place of a second one: same id and spot, the chat's newest, unseen
     * again when its chat is not on screen, and told to show what is there
     * now. Null: the chat has no such item (or the key is null).
     *
     * Every `minis-open --float` used to build a new item, so one file asked
     * for four times filled the chat's three places and pushed other items
     * out. Asked before any content is built.
     */
    fun reuse(sourceKey: String?, sessionId: String): Long? {
        if (!enabled) return null
        val k = key(sessionId)
        val id = FloatingReuse.find(sourceKey, registry.entries(k).map { it.id to items[it.id]?.sourceKey }) ?: return null
        val item = items[id] ?: return null
        registry.requestedAgain(id, seen = k == activeKey)
        runCatching { item.content.sourceRequestedAgain() }
        AppLogger.info(TAG, "reuse $id kind=${item.content.kind} session=${k.take(8)}")
        refresh()
        return id
    }

    /**
     * Floats [content] for the chat on screen. A preview opened from an icon
     * goes back to that icon. False when floating is off or no local chat is
     * on screen: the caller keeps its ordinary preview.
     */
    fun openInActiveChat(content: FloatingContent): Boolean {
        val k = activeKey
        if (!enabled || k == null) return false
        content.captureBeforeCollapse()
        if (returnToIcon(sameAs = content)) return true
        return open(content, k) != null
    }

    /** Close and destroy one item (the icon's long-press "Close"). */
    fun close(id: Long) {
        if (registry.remove(id) == null) return
        AppLogger.info(TAG, "close $id")
        discard(id)
        refresh()
    }

    /** The chat was deleted or cleared: its items go with it. */
    fun destroySession(sessionId: String, reason: String) {
        val ids = registry.removeSession(key(sessionId)).ifEmpty { registry.removeSession(sessionId) }
        if (ids.isEmpty()) return
        AppLogger.info(TAG, "$reason session=${sessionId.take(8)} destroys ${ids.size} item(s)")
        ids.forEach(::discard)
        refresh()
    }

    fun closeAll(reason: String) {
        val ids = registry.allIds
        if (ids.isEmpty()) return
        AppLogger.info(TAG, "close all ($reason) count=${ids.size}")
        ids.forEach { registry.remove(it) }
        ids.forEach(::discard)
        refresh()
    }

    fun touch(id: Long) {
        registry.touch(id)
        refresh()
    }

    // ── The chat on screen ─────────────────────────────────────────────

    /** [sessionId] null: a remote chat (never floats). */
    fun chatAppeared(sessionId: String?) {
        val k = sessionId?.let(::key)
        activeKey = k
        if (k != null) registry.markSeen(k)
        refresh()
    }

    /**
     * Compare-and-clear: a newer chat page may already have claimed the slot.
     * [changingConfiguration]: the page is only being rebuilt (rotation, fold),
     * it comes straight back with the same chat and its open preview.
     */
    fun chatDisappeared(sessionId: String?, changingConfiguration: Boolean = false) {
        if (changingConfiguration) return
        val k = sessionId?.let(::key)
        if (activeKey != k) return
        // An open preview leaves with its chat page: back to the icon, kept.
        visibleItems.filter { it.mode == FloatingMode.PRESENTED }.forEach { returnToIcon(it, null) }
        activeKey = null
        refresh()
    }

    /** A draft got its real id on the first send (its page may be on screen or not). */
    fun chatKeyChanged(from: String, to: String) {
        if (from == to) return
        registry.migrate(from, to).forEach(::discard)
        if (activeKey == from) activeKey = to
        if (activeKey == to) registry.markSeen(to)
        refresh()
    }

    // ── Icon / preview ─────────────────────────────────────────────────

    /** Tap on the icon, or "Open" in its long-press menu: its original preview. */
    fun expand(item: FloatingItem) {
        if (item.mode != FloatingMode.MINIMIZED || items[item.id] == null) return
        AppLogger.info(TAG, "open original kind=${item.content.kind} ${item.id}")
        item.mode = FloatingMode.PRESENTED
        registry.touch(item.id)
    }

    /** The user dropped an icon on [edge] at [yFraction]. */
    fun iconMoved(item: FloatingItem, edge: FloatingEdge, yFraction: Float) {
        item.edge = edge
        item.preferredEdge = edge
        item.yFraction = yFraction
        item.userPlaced = true
        registry.touch(item.id)
    }

    /**
     * [PAR-261120-02] The open preview went away without floating (close
     * button, swipe, Back): the item is closed. Ignored when the item is not
     * the open preview any more - a sheet that reports its dismissal after
     * its Float action already sent it back to the icon.
     */
    fun previewDismissed(item: FloatingItem) {
        if (item.mode != FloatingMode.PRESENTED || items[item.id] !== item) return
        close(item.id)
    }

    /** Floats back the open preview holding the same item; false when none. */
    fun returnToIcon(sameAs: FloatingContent): Boolean {
        val existing = presentedSameAs(sameAs) ?: return false
        returnToIcon(existing, sameAs)
        return true
    }

    /** Floats back the open preview whose content matches. */
    fun returnToIcon(matches: (FloatingContent) -> Boolean): Boolean {
        val existing = visibleItems.firstOrNull { it.mode == FloatingMode.PRESENTED && matches(it.content) } ?: return false
        returnToIcon(existing, null)
        return true
    }

    /** Back to the icon; the content pictures itself first, while its preview is still on screen. */
    fun returnToIcon(item: FloatingItem, from: FloatingContent?) {
        if (item.mode != FloatingMode.PRESENTED) return
        if (from != null && from !== item.content) item.content.takeState(from)
        runCatching { item.content.captureBeforeCollapse() }
        if (!item.userPlaced) item.yFraction = FloatingLayout.DEFAULT_Y_FRACTION
        item.mode = FloatingMode.MINIMIZED
        registry.touch(item.id)
        AppLogger.info(TAG, "back to icon ${item.id}")
    }

    private fun presentedSameAs(content: FloatingContent): FloatingItem? =
        items.values.firstOrNull { it.mode == FloatingMode.PRESENTED && it.content !== content && it.content.isSameItem(content) }

    /** The registered item holding the same thing as [content], shown or not. */
    fun itemSameAs(content: FloatingContent): FloatingItem? =
        items.values.firstOrNull { it.content === content || it.content.isSameItem(content) }

    // ── Private ────────────────────────────────────────────────────────

    private fun discard(id: Long) {
        val item = items.remove(id) ?: return
        if (id in shownIds) {
            runCatching { item.content.suspend() }
            shownIds = shownIds - id
        }
        runCatching { item.content.close() }
    }

    private fun refresh() {
        val ids = registry.visibleIds(activeKey).filter { items.containsKey(it) }
        val (hidden, shown) = FloatingVisibilityDiff.diff(shownIds, ids)
        shownIds = ids
        hidden.forEach { id -> items[id]?.let { runCatching { it.content.suspend() } } }
        shown.forEach { id -> items[id]?.let { runCatching { it.content.resume() } } }
        val next = ids.mapNotNull { items[it] }
        if (visibleItems.toList() != next) {
            visibleItems.clear()
            visibleItems.addAll(next)
        }
        val unseen = registry.unseenSessionKeys
        if (unseen != _unseenKeys.value) _unseenKeys.value = unseen
    }

    /** Unit tests: forget everything. */
    internal fun resetForTest() {
        registry.allIds.forEach { registry.remove(it) }
        items.clear()
        shownIds = emptyList()
        visibleItems.clear()
        activeKey = null
        enabled = true
        _unseenKeys.value = emptySet()
    }
}
