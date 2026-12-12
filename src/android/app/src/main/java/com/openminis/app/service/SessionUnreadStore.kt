package com.openminis.app.service

import android.content.Context
import android.content.SharedPreferences
import com.openminis.app.ui.sessions.HomeSection
import com.openminis.app.ui.sessions.RecentRetention
import com.openminis.app.ui.sessions.UnreadRetention
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * [UI-261023-07] Chats with a new reply the user has not seen: a red dot on
 * the row's avatar and, while their group is closed, on the group tile.
 *
 * Mirrors iOS `SessionBadgeState.unread` (SessionBadgeStore.swift): a turn
 * that ends with a reply while the user is not looking at that chat marks it
 * unread; opening the chat clears it.
 *
 * [PAR-261028-08] It also drives the home list's Unread section (iOS
 * FEAT-261024-04 / FEAT-261025-01), so it now keeps times and survives a
 * relaunch, as iOS's does since then:
 *  - [Snapshot.unread]: id -> when it FIRST became unread (a chat already
 *    unread keeps its time - the section's order);
 *  - [Snapshot.readAt]: id -> when it was read, for chats whose mirror row
 *    stays in the section, dimmed. Set only when an unread chat is read, so
 *    opening it again does not extend its stay. Cleared by [UnreadRetention]'s
 *    one rule ([PAR-261101-02]): 30 minutes after it was read, by the timer
 *    below, or at a return from the background / cold start for one whose
 *    time passed while the app was away.
 *
 * [FEAT-261107-09] In Recent mode ([HomeSection.RECENT]) it keeps, instead of
 * readAt, a LOCAL activity time per chat ([Snapshot.activeAt]: max of every
 * unread / read / Mark All / rename / run start / run end time, see
 * [RecentRetention]) and the chats running now ([Snapshot.running], from
 * [SessionActivityTracker.processingSessions], not saved: nothing runs across
 * a process start). session.updatedAt is not used: sync merges and backup
 * restores move it too. An activity time leaves 12 hours after the last
 * activity unless the chat is unread or running ([FEAT-261127-RECENT12H],
 * an hour before; [HomeSection.RECENT_KEEP_SECONDS]).
 *
 * Never synced. Kept apart from [SessionBadgeStore]: that store's queue head
 * is the row's bottom corner badge, a different thing.
 */
object SessionUnreadStore {
    data class Snapshot(
        val unread: Map<String, Long> = emptyMap(),
        val readAt: Map<String, Long> = emptyMap(),
        /** [FEAT-261107-09] Recent mode: id -> last local activity (ms). */
        val activeAt: Map<String, Long> = emptyMap(),
        /** [FEAT-261107-09] Recent mode: chats running now. In memory only. */
        val running: Set<String> = emptySet(),
        /**
         * [FIX-261124-06] Recent mode: chats only waiting for their own
         * scheduled task's next fire. Kept in Recent (never expire) but not
         * treated as running: no run start / end activity, no running style.
         * In memory only.
         */
        val scheduledWaiting: Set<String> = emptySet(),
    )

    private val _state = MutableStateFlow(Snapshot())
    val state: StateFlow<Snapshot> = _state.asStateFlow()

    private val _ids = MutableStateFlow<Set<String>>(emptySet())

    /** Session ids carrying the unread dot. */
    val ids: StateFlow<Set<String>> = _ids.asStateFlow()

    /** Wall clock (ms); replaceable in tests. */
    @Volatile internal var clock: () -> Long = { System.currentTimeMillis() }

    /**
     * [FEAT-261107-09] Recent rules (activeAt + running) or Unread rules
     * (readAt). [HomeSection.RECENT] in the app; tests run both.
     */
    @Volatile internal var recentMode: Boolean = HomeSection.RECENT
        set(value) {
            field = value
            retentionMs = defaultRetentionMs()
        }

    private fun defaultRetentionMs(): Long =
        ((if (recentMode) HomeSection.RECENT_KEEP_SECONDS else UnreadRetention.DEFAULT_SECONDS) * 1000).toLong()

    /** How long a read row stays (Recent mode: how long after the last activity). */
    @Volatile internal var retentionMs: Long = defaultRetentionMs()

    private var prefs: SharedPreferences? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var wentBackground = false

    /**
     * [PAR-261028-09] False while the home list has no Unread section to keep
     * read rows in (switched off, or too few pinned chats and groups): a read
     * then records no readAt, so a section appearing later does not bring
     * back chats read while it was away. Search does not count - the section
     * is only hidden there.
     */
    private var retainingReadRows = true

    /** [PAR-261101-02] The one pending wake-up for the earliest read row's time. */
    private var expiryJob: Job? = null

    /**
     * Chat screens in the foreground, each reporting the id it shows. A
     * supplier rather than a fixed id: a draft chat gets its real id with the
     * first message, and the turn that ends is reported under the real one.
     */
    private val viewers = LinkedHashMap<Any, () -> String>()

    /**
     * [PAR-261028-08] Load the saved state and apply the cold-start sweep.
     * Called once from Application.onCreate; until then the store works in
     * memory (and in unit tests it stays that way).
     */
    fun install(context: Context) {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        synchronized(this) {
            prefs = p
            val loaded = Snapshot(read(p, KEY_UNREAD), read(p, KEY_READ_AT), read(p, KEY_ACTIVE_AT))
            publish(swept(loaded))
            armExpiry()
        }
        // [FEAT-261107-09] Runs start and end where the list's spinner reads them.
        // [FIX-261124-06] The spinner reads spinningSessions now: a chat only
        // waiting for its scheduled task is not running; it is kept in Recent
        // through setScheduledWaiting instead.
        if (recentMode) scope.launch {
            SessionActivityTracker.spinningSessions.collect { setRunning(it) }
        }
        if (recentMode) scope.launch {
            SessionActivityTracker.awaitingScheduleSessions.collect { setScheduledWaiting(it) }
        }
    }

    /** The app went to the background (ProcessLifecycleOwner onStop). */
    fun onBackground() = synchronized(this) { wentBackground = true }

    /** The app came to the front; only a return from the background sweeps read rows. */
    fun onForeground() = synchronized(this) {
        if (!wentBackground) return
        wentBackground = false
        publish(swept(_state.value))
        // A delay can land late after the device slept.
        armExpiry()
    }

    /** [PAR-261028-09] The home list reports whether its Unread section can show; off drops every kept read row. */
    fun setRetainingReadRows(retaining: Boolean) = synchronized(this) {
        if (retainingReadRows == retaining) return
        retainingReadRows = retaining
        val s = _state.value
        if (!retaining && (s.readAt.isNotEmpty() || s.activeAt.isNotEmpty())) {
            publish(s.copy(readAt = emptyMap(), activeAt = emptyMap()))
        }
    }

    /** Recent mode records activity only while the section can show; Unread mode never. */
    private val recording: Boolean get() = recentMode && retainingReadRows

    /** Caller holds the lock. [ids] get activity at [now] (max-merged). */
    private fun bumped(activeAt: Map<String, Long>, ids: Collection<String>, now: Long): Map<String, Long> {
        if (!recording || ids.isEmpty()) return activeAt
        return activeAt + ids.associateWith { maxOf(activeAt[it] ?: now, now) }
    }

    /**
     * [FEAT-261107-09] Any other local change of a chat - a rename, a new
     * chat: it shows in the Recent section, read, for the next hour. Never
     * call it for a sync merge, an import or a backup restore.
     */
    fun markActive(sessionId: String) {
        if (sessionId.isEmpty() || !recentMode) return
        synchronized(this) {
            val s = _state.value
            publish(s.copy(activeAt = bumped(s.activeAt, listOf(sessionId), clock())))
        }
    }

    /**
     * [FEAT-261107-09] The chats running now. A chat that starts or stops
     * running gets activity at that moment (runStart / runEnd).
     */
    fun setRunning(ids: Set<String>) = synchronized(this) {
        val s = _state.value
        if (ids == s.running) return
        val changed = (ids - s.running) + (s.running - ids)
        publish(s.copy(running = ids.toSet(), activeAt = bumped(s.activeAt, changed, clock())))
    }

    /**
     * [FIX-261124-06] The chats only waiting for their own scheduled task.
     * They stay in Recent for the whole wait (kept from expiry). A waiting
     * chat Recent does not list yet (no activity time, e.g. after a restart
     * swept it) gets one now; one already listed keeps its place - waiting is
     * not activity, so nothing is reordered.
     */
    fun setScheduledWaiting(ids: Set<String>) = synchronized(this) {
        val s = _state.value
        if (ids == s.scheduledWaiting) return
        val missing = ids.filter { it !in s.activeAt }
        publish(s.copy(scheduledWaiting = ids.toSet(), activeAt = bumped(s.activeAt, missing, clock())))
    }

    /**
     * [PAR-261028-09] debug.unread: a short retention (e.g. 20 s) to try the
     * expiry without waiting for it; null restores the default.
     * In memory only, so a relaunch is back to the default.
     */
    fun debugSetRetentionSeconds(seconds: Double?) = synchronized(this) {
        retentionMs = seconds?.let { (it * 1000).toLong() } ?: defaultRetentionMs()
        armExpiry()
    }

    /** [PAR-261028-09] debug.unread: run the foreground check as a return from the background would. */
    fun debugReturnToForeground() {
        onBackground()
        onForeground()
    }

    val debugRetentionMs: Long get() = retentionMs

    /** True while a resumed chat screen shows [sessionId]. */
    fun isViewing(sessionId: String): Boolean = synchronized(this) {
        viewers.values.any { it() == sessionId }
    }

    /** A chat screen came to the foreground: it is being read, so it is not unread. */
    fun startViewing(token: Any, sessionId: () -> String) {
        synchronized(this) { viewers[token] = sessionId }
        markRead(sessionId())
    }

    fun stopViewing(token: Any) {
        synchronized(this) { viewers.remove(token) }
    }

    /**
     * A turn of [sessionId] ended with a reply (or Mark as Unread). Marks it
     * unread unless the user is looking at it - they saw the reply arrive.
     */
    fun markUnread(sessionId: String) {
        if (sessionId.isEmpty() || isViewing(sessionId)) return
        synchronized(this) {
            val s = _state.value
            val now = clock()
            // Recent mode: a new reply to a chat already unread keeps its
            // first unread time but still moves its activity.
            publish(s.copy(
                unread = if (sessionId in s.unread) s.unread else s.unread + (sessionId to now),
                readAt = s.readAt - sessionId,
                activeAt = bumped(s.activeAt, listOf(sessionId), now),
            ))
        }
    }

    fun markRead(sessionId: String) {
        if (sessionId.isEmpty()) return
        synchronized(this) {
            val s = _state.value
            if (sessionId !in s.unread) return
            val now = clock()
            publish(s.copy(
                unread = s.unread - sessionId,
                readAt = if (keepingReadAt) s.readAt + (sessionId to now) else s.readAt,
                activeAt = bumped(s.activeAt, listOf(sessionId), now),
            ))
        }
    }

    /** Mark All as Read. Returns what it cleared, for [restoreUnread] (Undo). */
    fun markAllRead(): Map<String, Long> = synchronized(this) {
        val s = _state.value
        if (s.unread.isEmpty()) return emptyMap()
        val now = clock()
        publish(s.copy(
            unread = emptyMap(),
            readAt = if (keepingReadAt) s.readAt + s.unread.keys.associateWith { now } else s.readAt,
            activeAt = bumped(s.activeAt, s.unread.keys, now),
        ))
        s.unread
    }

    /** Undo of Mark All as Read: back to unread with the old times, except chats open now or unread again. */
    fun restoreUnread(cleared: Map<String, Long>) = synchronized(this) {
        val s = _state.value
        val back = cleared.filterKeys { it !in s.unread && viewers.values.none { v -> v() == it } }
        if (back.isEmpty()) return
        // activeAt is untouched: it keeps the Mark All time.
        publish(s.copy(unread = s.unread + back, readAt = s.readAt - back.keys))
    }

    /** A deleted chat leaves every map. */
    fun forget(sessionIds: Collection<String>) = synchronized(this) {
        val s = _state.value
        val gone = sessionIds.toSet()
        if (gone.none { it in s.unread || it in s.readAt || it in s.activeAt }) return
        publish(s.copy(unread = s.unread - gone, readAt = s.readAt - gone, activeAt = s.activeAt - gone))
    }

    /** Unread mode keeps a read time for the kept read rows; Recent mode keeps activeAt instead. */
    private val keepingReadAt: Boolean get() = retainingReadRows && !recentMode

    /** [s] without the read rows (Unread mode) and activity times (Recent mode) whose time is up. */
    private fun swept(s: Snapshot): Snapshot {
        val (read, active) = expiredIds(s)
        return s.copy(readAt = s.readAt - read, activeAt = s.activeAt - active)
    }

    private fun expiredIds(s: Snapshot): Pair<Set<String>, Set<String>> {
        val now = clock() / 1000.0
        val retention = retentionMs / 1000.0
        val read = UnreadRetention.expired(
            readAt = s.readAt.mapValues { it.value / 1000.0 },
            unread = s.unread.keys,
            now = now,
            retention = retention,
        )
        val active = RecentRetention.expired(
            activeAt = s.activeAt.mapValues { it.value / 1000.0 },
            keep = s.unread.keys + s.running + s.scheduledWaiting,
            now = now,
            window = retention,
        )
        return read to active
    }

    /**
     * [PAR-261101-02] One wake-up for the earliest read row that is not unread
     * again. Caller holds the lock. Any change to the maps comes through
     * [publish], which re-arms, so a chat turned unread cancels its own expiry.
     */
    private fun armExpiry() {
        expiryJob?.cancel()
        expiryJob = null
        val s = _state.value
        val read = UnreadRetention.nextExpiry(
            readAt = s.readAt.mapValues { it.value.toDouble() },
            unread = s.unread.keys,
            retention = retentionMs.toDouble(),
        )
        val active = RecentRetention.nextExpiry(
            activeAt = s.activeAt.mapValues { it.value.toDouble() },
            keep = s.unread.keys + s.running + s.scheduledWaiting,
            window = retentionMs.toDouble(),
        )
        val at = listOfNotNull(read, active).minOrNull() ?: return
        val wait = (at.toLong() - clock()).coerceAtLeast(0L)
        expiryJob = scope.launch {
            delay(wait)
            expireRead()
        }
    }

    /** The timer fired: it looks at the unread set again before dropping anything. */
    internal fun expireRead() = synchronized(this) {
        val s = _state.value
        val next = swept(s)
        if (next != s) publish(next) else armExpiry()
    }

    /** Caller holds the lock. */
    private fun publish(next: Snapshot) {
        if (next == _state.value) return
        val prev = _state.value
        val readChanged = next.readAt != prev.readAt || next.unread.keys != prev.unread.keys ||
            next.activeAt != prev.activeAt || next.running != prev.running ||
            next.scheduledWaiting != prev.scheduledWaiting
        _state.value = next
        if (readChanged) armExpiry()
        if (_ids.value != next.unread.keys) _ids.value = next.unread.keys.toSet()
        // running / scheduledWaiting are not saved: re-derived after a restart (coldStart).
        if (next.unread == prev.unread && next.readAt == prev.readAt && next.activeAt == prev.activeAt) return
        prefs?.edit()
            ?.putString(KEY_UNREAD, JSONObject(next.unread as Map<*, *>).toString())
            ?.putString(KEY_READ_AT, JSONObject(next.readAt as Map<*, *>).toString())
            ?.putString(KEY_ACTIVE_AT, JSONObject(next.activeAt as Map<*, *>).toString())
            ?.apply()
    }

    private fun read(p: SharedPreferences, key: String): Map<String, Long> = runCatching {
        val o = JSONObject(p.getString(key, null) ?: return emptyMap())
        o.keys().asSequence().associateWith { o.getLong(it) }
    }.getOrDefault(emptyMap())

    private const val PREFS = "session_unread"
    private const val KEY_UNREAD = "unread.v1"
    private const val KEY_READ_AT = "readAt.v1"
    private const val KEY_ACTIVE_AT = "activeAt.v2"
}
