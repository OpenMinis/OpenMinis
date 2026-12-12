package com.openminis.app.ui.floating

/**
 * [FEAT-261111-08] Which floating items exist and which chat owns each (port
 * of iOS FloatingWindowRegistry).
 *
 * An item belongs to a chat. It is shown only while that chat is on screen,
 * hidden (not destroyed) when the user goes to another chat or back to the
 * list, and destroyed with the chat. Each chat keeps at most [MAX_PER_SESSION]
 * items; one more replaces the one the user has not touched for the longest
 * time. An item registered for a chat that is not on screen (an agent in a
 * background chat ran `minis-open --float`) waits unseen, and the chat list
 * marks that chat until it is opened.
 *
 * Pure Kotlin, generic over the id so the unit test can use plain integers.
 */
class FloatingRegistry<ID> {
    data class Entry<ID>(val id: ID, val lastUsed: Long, val seen: Boolean)

    private val bySession = LinkedHashMap<String, MutableList<Entry<ID>>>()
    private var clock = 0L

    val isEmpty: Boolean get() = bySession.isEmpty()
    val allIds: List<ID> get() = bySession.values.flatMap { list -> list.map { it.id } }
    val sessionKeys: Set<String> get() = bySession.keys.toSet()

    fun entries(key: String): List<Entry<ID>> = bySession[key]?.toList() ?: emptyList()

    fun sessionKeyOf(id: ID): String? = bySession.entries.firstOrNull { e -> e.value.any { it.id == id } }?.key

    /** Chats holding an item that has not been on screen yet. */
    val unseenSessionKeys: Set<String>
        get() = bySession.filterValues { list -> list.any { !it.seen } }.keys.toSet()

    /** Items to show while [activeKey]'s chat is on screen, oldest first. Nothing while no chat is. */
    fun visibleIds(activeKey: String?): List<ID> {
        if (activeKey == null) return emptyList()
        return entries(activeKey).sortedBy { it.lastUsed }.map { it.id }
    }

    /** Adds [id] to [key]'s items. Returns the item it replaced when the chat was at the cap. */
    fun add(id: ID, key: String, seen: Boolean): ID? {
        clock++
        val list = bySession.getOrPut(key) { mutableListOf() }
        list.removeAll { it.id == id }
        var evicted: ID? = null
        if (list.size >= MAX_PER_SESSION) {
            val oldest = list.minByOrNull { it.lastUsed }
            if (oldest != null) {
                evicted = oldest.id
                list.remove(oldest)
            }
        }
        list += Entry(id, clock, seen)
        return evicted
    }

    /** The user did something with [id] (dragged it, opened it). */
    fun touch(id: ID) {
        val key = sessionKeyOf(id) ?: return
        val list = bySession[key] ?: return
        val i = list.indexOfFirst { it.id == id }
        if (i < 0) return
        clock++
        list[i] = list[i].copy(lastUsed = clock)
    }

    /**
     * [PAR-261120-02] [id] was asked for again and kept: it is the chat's
     * newest, and when the chat is not on screen ([seen] false) it is new to
     * the user again.
     */
    fun requestedAgain(id: ID, seen: Boolean) {
        val key = sessionKeyOf(id) ?: return
        val list = bySession[key] ?: return
        val i = list.indexOfFirst { it.id == id }
        if (i < 0) return
        clock++
        list[i] = list[i].copy(lastUsed = clock, seen = list[i].seen && seen)
    }

    /** Removes one item. Returns the chat it belonged to. */
    fun remove(id: ID): String? {
        val key = sessionKeyOf(id) ?: return null
        val list = bySession[key] ?: return null
        list.removeAll { it.id == id }
        if (list.isEmpty()) bySession.remove(key)
        return key
    }

    /** Removes every item of a chat (deleted or cleared). Returns them. */
    fun removeSession(key: String): List<ID> = bySession.remove(key)?.map { it.id } ?: emptyList()

    /**
     * A draft got its real session id on the first send: its items move with
     * it. Should the real id already hold items, the lists merge and the least
     * recently used beyond the cap are returned.
     */
    fun migrate(from: String, to: String): List<ID> {
        if (from == to) return emptyList()
        val moving = bySession.remove(from) ?: return emptyList()
        val merged = ((bySession[to] ?: mutableListOf()) + moving).sortedBy { it.lastUsed }.toMutableList()
        val evicted = mutableListOf<ID>()
        while (merged.size > MAX_PER_SESSION) evicted += merged.removeAt(0).id
        bySession[to] = merged
        return evicted
    }

    /** The chat came on screen: its items count as seen. */
    fun markSeen(key: String) {
        val list = bySession[key] ?: return
        for (i in list.indices) list[i] = list[i].copy(seen = true)
    }

    companion object {
        const val MAX_PER_SESSION = 3
    }
}

/** Items leaving the screen are suspended, items coming back resume. Order kept. */
object FloatingVisibilityDiff {
    fun <ID> diff(old: List<ID>, new: List<ID>): Pair<List<ID>, List<ID>> {
        val oldSet = old.toSet()
        val newSet = new.toSet()
        return old.filter { it !in newSet } to new.filter { it !in oldSet }
    }
}

/**
 * [PAR-261120-02] What a floating request is a request FOR: a file by its
 * normalized path, a page by its URL. Two requests with the same key in one
 * chat are one item. Pure.
 */
object FloatingReuse {
    fun fileKey(path: String): String = "file:" + java.io.File(path).normalize().path

    /** Null for a blank URL: it never matches anything. */
    fun urlKey(url: String): String? = url.trim().takeIf { it.isNotEmpty() }?.let { "url:$it" }

    /** The first of [candidates] (id to its key) that holds [key]. A null key never matches. */
    fun <ID> find(key: String?, candidates: List<Pair<ID, String?>>): ID? {
        if (key == null) return null
        return candidates.firstOrNull { it.second == key }?.first
    }
}
