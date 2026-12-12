package com.openminis.app.ui.sessions

/**
 * [FEAT-261107-09] The one switch for the section at the top of the home list.
 * It is TEMPORARILY a "Recent" section (spec v2, the `recent` block of
 * src/shared/session-list/unread-partition-cases.json): unread chats, running
 * chats, and chats with local activity in the last 12 hours on Android
 * ([FEAT-261127-RECENT12H]; the spec says an hour). Setting [RECENT] to
 * false brings back the Unread section (spec v1) unchanged - both code paths
 * and both test suites stay.
 */
internal object HomeSection {
    /** true: Recent rules ([UnreadPartition.partitionRecent], [RecentRetention]); false: Unread (v1). */
    const val RECENT = true

    /**
     * The shared spec's window (`recent.windowSeconds`). [FEAT-261127-RECENT12H]
     * On Android it is now the window whose rows are never capped: every
     * member active within it is shown, however many.
     */
    const val RECENT_WINDOW_SECONDS: Double = 60 * 60.0

    /**
     * [FEAT-261127-RECENT12H] How long a read, idle chat stays a Recent member
     * after its last local activity (the store keeps its activeAt this long).
     */
    const val RECENT_KEEP_SECONDS: Double = 12 * 60 * 60.0

    /** [FEAT-261127-RECENT12H] Rows shown when they are not all within [RECENT_WINDOW_SECONDS]. */
    const val RECENT_CAP = 10

    /** Whether local activity (opening an unread chat, runs, renames) is recorded as activeAt. */
    const val COUNT_ACTIVITY = RECENT
}

/**
 * [PAR-261028-08] Which chats the Unread section at the top of the home list
 * mirrors. Port of iOS `UnreadPartition` (src/ios/Shared/UnreadPartition.swift,
 * FEAT-261024-04 / FEAT-261024-06 / FEAT-261025-01); the shared cases in
 * src/shared/session-list/unread-partition-cases.json run against both.
 *
 * A MIRROR, not a move: an unread chat stays where it is (Pinned, its group,
 * its date bucket) with its red dot, and also gets a row in the section. Both
 * rows read one unread state, so reading the chat from either clears both
 * dots. The mirror row then stays in the section, read (dimmed, no dot), below
 * the unread rows, until [UnreadRetention] lets it go.
 *
 * Two rows for one chat need two LazyColumn keys: the mirror row's is
 * [rowId], "unread:<sessionId>".
 */
internal object UnreadPartition {
    data class Session(
        val id: String,
        val updatedAt: Double,
        val isPinned: Boolean = false,
        val folderId: String? = null,
        val isChild: Boolean = false,
    )

    data class Folder(val id: String, val name: String)

    /** Where the chat lives in the list, shown as the mirror row's label. A group outranks a pin. */
    sealed interface Source {
        object None : Source
        object Pinned : Source
        data class InFolder(val id: String, val name: String) : Source
    }

    /**
     * @param isRead grey: neither unread nor running.
     * @param isRunning [FEAT-261107-09] Recent mode: the chat is running now
     *   (normal colour; an unread one keeps its dot).
     */
    data class Row(val id: String, val source: Source, val isRead: Boolean = false, val isRunning: Boolean = false) {
        val rowId: String get() = rowId(id)
    }

    data class Section(
        /** Mirror rows on screen, in order. Empty while the section is folded. */
        val rows: List<Row>,
        /** Unread rows behind "Show N More". Read rows are never hidden. */
        val hiddenCount: Int,
        /** The header's count: every unread chat the section mirrors. */
        val totalUnread: Int,
        /** Read rows kept in the section (at most [MAX_READ]). */
        val readCount: Int,
        val collapsed: Boolean,
        /** Every unread chat the section mirrors, newest first, hidden and folded ones included. */
        val unreadIds: List<String> = emptyList(),
    )

    data class Output(
        /**
         * null: no section (nothing unread or kept, switched off, too few
         * pinned chats and groups, or a search / select mode showing).
         */
        val section: Section?,
        /** Every chat the section mirrors, hidden and folded ones included. */
        val mirroredIds: Set<String>,
    )

    const val ROW_PREFIX = "unread:"

    /** Read rows kept at once. They do not count against the section size (unread rows only). */
    const val MAX_READ = 10

    /**
     * The section shows only when the pinned chats plus the groups (each
     * group counts once, open or folded) are MORE than this: with a short
     * list the unread rows are already in sight, and a second copy is noise.
     */
    const val ACTIVATION_THRESHOLD = 4

    /** [activationThreshold] value that turns the gate off (cases written before it). */
    const val NO_THRESHOLD = -1

    /**
     * Pinned chats plus groups, as the list shows them: a pinned chat filed
     * in a group is drawn in the group, so it counts with the group, not twice.
     */
    fun anchorCount(sessions: List<Session>, folders: List<Folder>): Int {
        val folderIds = folders.mapTo(HashSet()) { it.id }
        return folderIds.size + sessions.count { it.isPinned && !it.isChild && (it.folderId == null || it.folderId !in folderIds) }
    }

    fun isActive(anchorCount: Int, threshold: Int = ACTIVATION_THRESHOLD): Boolean = anchorCount > threshold

    fun rowId(sessionId: String): String = ROW_PREFIX + sessionId

    /**
     * @param unread id -> when it first became unread.
     * @param readAt id -> when it was read, for chats still kept in the
     *   section. An id also in [unread] is unread.
     * @param anchorCount pinned chats + groups on the list; null counts them
     *   from [sessions] and [folders] (which then must be the whole list).
     */
    fun partition(
        sessions: List<Session>,
        folders: List<Folder>,
        unread: Map<String, Double>,
        readAt: Map<String, Double> = emptyMap(),
        searchActive: Boolean,
        enabled: Boolean,
        maxVisible: Int,
        collapsed: Boolean,
        showAll: Boolean,
        anchorCount: Int? = null,
        activationThreshold: Int = ACTIVATION_THRESHOLD,
    ): Output {
        val off = Output(null, emptySet())
        if (!enabled || searchActive || (unread.isEmpty() && readAt.isEmpty())) return off
        if (!isActive(anchorCount ?: anchorCount(sessions, folders), activationThreshold)) return off
        val source = sourceOf(folders)
        val seen = HashSet<String>()
        val candidates = sessions
            .filter { !it.isChild && it.id in unread && seen.add(it.id) }
            .sortedWith(newestFirst(unread))
        // Read rows after every unread row, most recently read first, so a
        // read chat never holds the top.
        val read = sessions
            .filter { !it.isChild && it.id !in unread && it.id in readAt && seen.add(it.id) }
            .sortedWith(newestFirst(readAt))
            .take(MAX_READ)
        if (candidates.isEmpty() && read.isEmpty()) return off

        val limit = if (showAll) candidates.size else maxOf(1, maxVisible)
        val rows = candidates.take(limit).map { Row(it.id, source(it)) } +
            read.map { Row(it.id, source(it), isRead = true) }
        val section = Section(
            rows = if (collapsed) emptyList() else rows,
            hiddenCount = if (collapsed) 0 else maxOf(0, candidates.size - limit),
            totalUnread = candidates.size,
            readCount = read.size,
            collapsed = collapsed,
            unreadIds = candidates.map { it.id },
        )
        return Output(section, (candidates.map { it.id } + read.map { it.id }).toSet())
    }

    /**
     * [FEAT-261107-09] The Recent section (spec v2). A chat is a member when
     * it is unread, running, or has a local activity time in [activeAt] (the
     * store drops that an hour after the last activity). Never reads
     * [Session.updatedAt] except as a tiebreak.
     *
     * Order: unread rows by unreadAt, newest first; then every other member
     * by activeAt, newest first - a running row is not lifted. One cap over
     * the combined list ([maxVisible], or all with [showAll]); there is no
     * separate read cap. [Section.readCount] counts the members that are not
     * unread (grey and running).
     *
     * [FEAT-261127-RECENT12H] With [now] (seconds, the clock the times are
     * in) the Android rule replaces [maxVisible]: see [recentVisible]. A
     * member that is neither unread, running nor in [keep] (a chat waiting
     * for its scheduled task, the chat held open beside the list) and was
     * last active [HomeSection.RECENT_KEEP_SECONDS] or more before [now] is
     * dropped - the store drops it then too. Without [now] (the shared spec
     * cases) the spec's cap applies unchanged.
     */
    fun partitionRecent(
        sessions: List<Session>,
        folders: List<Folder>,
        unread: Map<String, Double>,
        activeAt: Map<String, Double>,
        running: Set<String>,
        searchActive: Boolean,
        enabled: Boolean,
        maxVisible: Int,
        collapsed: Boolean,
        showAll: Boolean,
        anchorCount: Int? = null,
        activationThreshold: Int = ACTIVATION_THRESHOLD,
        now: Double? = null,
        keep: Set<String> = emptySet(),
    ): Output {
        val off = Output(null, emptySet())
        if (!enabled || searchActive || (unread.isEmpty() && activeAt.isEmpty() && running.isEmpty())) return off
        if (!isActive(anchorCount ?: anchorCount(sessions, folders), activationThreshold)) return off
        val source = sourceOf(folders)
        val seen = HashSet<String>()
        val members = sessions.filter {
            !it.isChild && (it.id in unread || it.id in running || it.id in activeAt) && seen.add(it.id) &&
                (now == null || it.id in unread || it.id in running || it.id in keep ||
                    now - (activeAt[it.id] ?: 0.0) < HomeSection.RECENT_KEEP_SECONDS)
        }
        val unreadRows = members.filter { it.id in unread }.sortedWith(newestFirst(unread))
        val rest = members.filter { it.id !in unread }.sortedWith(newestFirst(activeAt))
        val all = unreadRows + rest
        if (all.isEmpty()) return off

        val shown = when {
            showAll -> all
            now != null -> recentVisible(all, { unread[it.id] ?: activeAt[it.id] ?: 0.0 }, now)
            else -> all.take(maxOf(1, maxVisible))
        }
        val rows = shown.map {
            val isRunning = it.id in running
            Row(it.id, source(it), isRead = it.id !in unread && !isRunning, isRunning = isRunning)
        }
        val section = Section(
            rows = if (collapsed) emptyList() else rows,
            hiddenCount = if (collapsed) 0 else all.size - shown.size,
            totalUnread = unreadRows.size,
            readCount = rest.size,
            collapsed = collapsed,
            unreadIds = unreadRows.map { it.id },
        )
        return Output(section, all.mapTo(LinkedHashSet()) { it.id })
    }

    /**
     * [FEAT-261127-RECENT12H] The rows of [ordered] on screen, in its order:
     * every row whose time ([timeOf], seconds) is less than
     * [HomeSection.RECENT_WINDOW_SECONDS] before [now] (a time after [now]
     * counts as within), however many; then the other rows, first come
     * first, until [cap] rows show. The rest go behind "Show N More".
     */
    fun <T> recentVisible(ordered: List<T>, timeOf: (T) -> Double, now: Double, cap: Int = HomeSection.RECENT_CAP): List<T> {
        val inHour = ordered.map { now - timeOf(it) < HomeSection.RECENT_WINDOW_SECONDS }
        var room = cap - inHour.count { it }
        return ordered.filterIndexed { i, _ -> inHour[i] || (room > 0).also { if (it) room-- } }
    }

    /**
     * [FEAT-261127-RECENT12H] When [recentVisible] next changes by the clock
     * alone: the earliest time in [times] leaves the uncapped window. null:
     * none is within it at [now].
     */
    fun nextHourBoundary(times: Collection<Double>, now: Double): Double? =
        times.map { it + HomeSection.RECENT_WINDOW_SECONDS }.filter { it > now }.minOrNull()

    /** Newest first by [key] (missing = 0), then updatedAt desc, then id. */
    private fun newestFirst(key: Map<String, Double>) = Comparator<Session> { a, b ->
        val ka = key[a.id] ?: 0.0
        val kb = key[b.id] ?: 0.0
        when {
            ka != kb -> kb.compareTo(ka)
            a.updatedAt != b.updatedAt -> b.updatedAt.compareTo(a.updatedAt)
            else -> a.id.compareTo(b.id)
        }
    }

    /** The mirror row's label: a group outranks a pin. */
    private fun sourceOf(folders: List<Folder>): (Session) -> Source {
        val folderNames = HashMap<String, String>()
        for (f in folders) folderNames.putIfAbsent(f.id, f.name)
        return { s ->
            val fid = s.folderId
            val name = fid?.let { folderNames[it] }
            when {
                fid != null && name != null -> Source.InFolder(fid, name)
                s.isPinned -> Source.Pinned
                else -> Source.None
            }
        }
    }
}

/**
 * [FEAT-261107-09] The Recent section's rules as one state machine (spec v2
 * `recent.lifecycle`), the reference [com.openminis.app.service.SessionUnreadStore]
 * follows in Recent mode.
 *
 * activeAt is a LOCAL activity time per chat, kept with the unread marks and
 * never synced or backed up: session.updatedAt also moves on sync merges and
 * backup restores, which must not make a chat recent ([Event.RemoteUpdate] is
 * a no-op). Every activity is max-merged. A chat leaves [window] seconds after
 * its last activity, unless it is unread or running.
 */
internal object RecentRetention {
    data class State(
        val unread: Map<String, Double> = emptyMap(),
        val activeAt: Map<String, Double> = emptyMap(),
        val running: Set<String> = emptySet(),
        /** What Mark All as Read cleared, for Undo. */
        val undo: Map<String, Double>? = null,
    )

    sealed interface Event {
        /** A reply landed while away, or Mark as Unread: the first unread time is kept. */
        data class Unread(val id: String, val at: Double) : Event
        /** Opened, or Mark as Read: only an unread chat counts, so re-opening never renews. */
        data class Read(val id: String, val at: Double) : Event
        data class MarkAllRead(val at: Double) : Event
        /** Back to unread with the old times; activeAt keeps the Mark All time. */
        object Undo : Event
        /** Any other local change: a message while open, a rename, an edit, a new chat. */
        data class Active(val id: String, val at: Double) : Event
        data class RunStart(val id: String, val at: Double) : Event
        data class RunEnd(val id: String, val at: Double) : Event
        /** A sync merge, import or restore touched the chat: not activity. */
        data class RemoteUpdate(val id: String, val at: Double) : Event
        data class Expire(val at: Double, val window: Double) : Event
        data class Foreground(val at: Double, val window: Double) : Event
        /** Nothing runs across a process start, and the undo snapshot is gone. */
        data class ColdStart(val at: Double, val window: Double) : Event
    }

    /** activeAt entries whose time is up at [now] (exactly at the window they leave), except [keep] (unread or running). */
    fun expired(activeAt: Map<String, Double>, keep: Set<String>, now: Double, window: Double): Set<String> =
        activeAt.filter { (id, at) -> id !in keep && now - at >= window }.keys

    /** When the next member leaves; null: nothing to wait for. */
    fun nextExpiry(activeAt: Map<String, Double>, keep: Set<String>, window: Double): Double? =
        activeAt.filterKeys { it !in keep }.values.minOrNull()?.plus(window)

    private fun Map<String, Double>.bump(id: String, at: Double): Map<String, Double> =
        this + (id to maxOf(this[id] ?: at, at))

    private fun State.swept(now: Double, window: Double): State =
        copy(activeAt = activeAt - expired(activeAt, unread.keys + running, now, window))

    fun reduce(s: State, e: Event): State = when (e) {
        is Event.Unread -> s.copy(
            unread = if (e.id in s.unread) s.unread else s.unread + (e.id to e.at),
            activeAt = s.activeAt.bump(e.id, e.at),
        )
        is Event.Read -> if (e.id !in s.unread) s
            else s.copy(unread = s.unread - e.id, activeAt = s.activeAt.bump(e.id, e.at))
        is Event.MarkAllRead -> s.copy(
            undo = s.unread,
            activeAt = s.unread.keys.fold(s.activeAt) { m, id -> m.bump(id, e.at) },
            unread = emptyMap(),
        )
        is Event.Undo -> s.copy(unread = s.unread + (s.undo ?: emptyMap()).filterKeys { it !in s.unread }, undo = null)
        is Event.Active -> s.copy(activeAt = s.activeAt.bump(e.id, e.at))
        is Event.RunStart -> s.copy(running = s.running + e.id, activeAt = s.activeAt.bump(e.id, e.at))
        is Event.RunEnd -> s.copy(running = s.running - e.id, activeAt = s.activeAt.bump(e.id, e.at))
        is Event.RemoteUpdate -> s
        is Event.Expire -> s.swept(e.at, e.window)
        is Event.Foreground -> s.swept(e.at, e.window)
        is Event.ColdStart -> s.copy(running = emptySet(), undo = null).swept(e.at, e.window)
    }
}

/**
 * [PAR-261028-08] How long a chat read in the Unread section keeps its mirror
 * row there, in the read style. Port of iOS `UnreadRetention` (FEAT-261025-01).
 *
 * [PAR-261101-02] One rule, as on iOS since 1f6d8420a: a read row leaves
 * [DEFAULT_SECONDS] after it was read, on time - a timer for the earliest read
 * row ([nextExpiry] / [Event.Expire]), and a sweep at a return to the
 * foreground and at a cold start for the ones whose time passed while the app
 * was away. Running does not matter any more: a kept chat that starts running
 * keeps its read row to the end of its time.
 *
 * An unread chat never expires. A chat turned unread again loses its read time
 * at once, and every expiry looks at the current unread set again before
 * dropping anything, so a reply landing at that moment always wins. Read
 * again later, it counts from that read. Reading a kept chat again does not
 * extend it.
 */
internal object UnreadRetention {
    const val DEFAULT_SECONDS: Double = 30 * 60.0 // [UI-261031-02] 15 before

    /** The read rows whose time is up at [now]: read, not unread again, read at least [retention] ago. */
    fun expired(readAt: Map<String, Double>, unread: Set<String>, now: Double, retention: Double): Set<String> =
        readAt.filter { (id, at) -> id !in unread && now - at >= retention }.keys

    /** When the next read row's time is up; null: nothing to wait for. */
    fun nextExpiry(readAt: Map<String, Double>, unread: Set<String>, retention: Double): Double? =
        readAt.filterKeys { it !in unread }.values.minOrNull()?.plus(retention)

    /** The read rows still within [retention] of [now]; an unread one is never dropped here. */
    fun sweep(readAt: Map<String, Double>, unread: Set<String> = emptySet(), now: Double, retention: Double): Map<String, Double> =
        readAt - expired(readAt, unread, now, retention)

    /** The rules as one state machine: the reference the shared lifecycle cases replay. */
    data class State(
        val unread: Map<String, Double> = emptyMap(),
        val readAt: Map<String, Double> = emptyMap(),
        /** What Mark All as Read cleared, for Undo. */
        val undo: Map<String, Double>? = null,
    )

    sealed interface Event {
        /** A reply landed while away, or Mark as Unread. A chat already unread keeps its first time. */
        data class Unread(val id: String, val at: Double) : Event
        /** Opened from either row, or Mark as Read. Reading a kept chat again does not extend its stay. */
        data class Read(val id: String, val at: Double) : Event
        data class MarkAllRead(val at: Double) : Event
        /** Undo of Mark All as Read: back to unread with the old times. */
        object Undo : Event
        /** The expiry timer: read rows whose time is up leave, judged against the unread set as it is now. */
        data class Expire(val at: Double, val retention: Double) : Event
        data class Foreground(val at: Double, val retention: Double) : Event
        data class ColdStart(val at: Double, val retention: Double) : Event
    }

    fun reduce(s: State, e: Event): State = when (e) {
        is Event.Unread -> s.copy(
            unread = if (e.id in s.unread) s.unread else s.unread + (e.id to e.at),
            readAt = s.readAt - e.id,
        )
        is Event.Read -> if (e.id !in s.unread) s else s.copy(unread = s.unread - e.id, readAt = s.readAt + (e.id to e.at))
        is Event.MarkAllRead -> s.copy(
            undo = s.unread,
            readAt = s.readAt + s.unread.keys.associateWith { e.at },
            unread = emptyMap(),
        )
        is Event.Undo -> {
            val back = (s.undo ?: emptyMap()).filterKeys { it !in s.unread }
            s.copy(unread = s.unread + back, readAt = s.readAt - back.keys, undo = null)
        }
        is Event.Expire -> s.copy(readAt = sweep(s.readAt, s.unread.keys, e.at, e.retention))
        is Event.Foreground -> s.copy(readAt = sweep(s.readAt, s.unread.keys, e.at, e.retention))
        is Event.ColdStart -> s.copy(readAt = sweep(s.readAt, s.unread.keys, e.at, e.retention), undo = null)
    }
}

/**
 * [PAR-261028-09] How a change to the Unread section reaches the screen
 * (iOS UnreadListDiff / the coalescer, design section 10.3 / 11.7): changes are
 * gathered for [DEBOUNCE_MS] (but applied at least every [MAX_WAIT_MS] under a
 * steady stream), held while the list scrolls (up to [SCROLL_DEFER_MAX_MS]),
 * then applied as one batch. A batch animates row by row - new unread rows
 * slide in, their dot pops in and the row flashes once - unless the system
 * has animations off or more than [CROSSFADE_OVER] rows change, when the
 * batch just cross-fades.
 */
internal object UnreadBatch {
    const val DEBOUNCE_MS = 200L
    const val MAX_WAIT_MS = 500L
    const val SCROLL_DEFER_MAX_MS = 1_500L
    const val CROSSFADE_OVER = 12

    data class Plan(
        /** Mirror rows that just became unread: they get the arrival motion. */
        val arrivals: Set<String>,
        /** Animate the batch as one cross-fade, no slides or flashes. */
        val crossfade: Boolean,
    )

    /** How long to wait before applying, the first pending change having come at [pendingSinceMs]. */
    fun waitMs(pendingSinceMs: Long, nowMs: Long): Long =
        minOf(DEBOUNCE_MS, maxOf(0L, MAX_WAIT_MS - (nowMs - pendingSinceMs)))

    /**
     * An arrival is a row unread after the batch whose chat the section did
     * not mirror as unread before it - inserted, or read turned unread again.
     * A row coming out from behind "Show N More" or out of a folded section
     * was unread before, so it is not one.
     */
    fun plan(before: UnreadPartition.Section?, after: UnreadPartition.Section?, reduceMotion: Boolean): Plan {
        val was = before?.rows.orEmpty().associate { it.id to it.isRead }
        val now = after?.rows.orEmpty().associate { it.id to it.isRead }
        val changed = (was.keys + now.keys).count { was[it] != now[it] }
        val crossfade = reduceMotion || changed > CROSSFADE_OVER
        if (crossfade) return Plan(emptySet(), true)
        val unreadBefore = before?.unreadIds.orEmpty().toSet()
        // [FEAT-261107-09] Only a row that became unread arrives: in Recent
        // mode a running row is not read either, and gets no dot or flash.
        val unreadAfter = after?.unreadIds.orEmpty().toSet()
        return Plan(now.filter { (id, read) -> !read && id !in unreadBefore && id in unreadAfter }.keys, false)
    }
}
