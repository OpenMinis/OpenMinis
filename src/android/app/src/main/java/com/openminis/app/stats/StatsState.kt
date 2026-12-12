package com.openminis.app.stats

import org.json.JSONArray
import org.json.JSONObject

/**
 * [FEAT-261115-06] One local calendar day of activity, as reported.
 * Counts only; no chat id, content or path ever goes in here.
 */
internal data class DayRecord(
    val day: String,
    val sessions: Int = 0,
    val fgSec: Int = 0,
    val chatsCreated: Int = 0,
    val activeChats: Int = 0,
    val chatTurns: Int = 0,
    val crashes: Int = 0,
) {
    /** Same-day records are added together (a day sealed twice, e.g. after the clock moved back). */
    fun plus(o: DayRecord): DayRecord = copy(
        sessions = sessions + o.sessions,
        fgSec = fgSec + o.fgSec,
        chatsCreated = chatsCreated + o.chatsCreated,
        activeChats = activeChats + o.activeChats,
        chatTurns = chatTurns + o.chatTurns,
        crashes = crashes + o.crashes,
    )

    /** Clamped to the protocol's ranges. */
    fun clamped(): DayRecord = copy(
        sessions = sessions.coerceIn(0, 1000),
        fgSec = fgSec.coerceIn(0, 86400),
        chatsCreated = chatsCreated.coerceIn(0, 500),
        activeChats = activeChats.coerceIn(0, 500),
        chatTurns = chatTurns.coerceIn(0, 5000),
        crashes = crashes.coerceIn(0, 50),
    )

    val isEmpty: Boolean
        get() = sessions == 0 && fgSec == 0 && chatsCreated == 0 && activeChats == 0 && chatTurns == 0 && crashes == 0

    fun toJson(): JSONObject = JSONObject()
        .put("day", day).put("sessions", sessions).put("fg_sec", fgSec)
        .put("chats_created", chatsCreated).put("active_chats", activeChats)
        .put("chat_turns", chatTurns).put("crashes", crashes)

    companion object {
        fun fromJson(o: JSONObject) = DayRecord(
            day = o.getString("day"),
            sessions = o.optInt("sessions"),
            fgSec = o.optInt("fg_sec"),
            chatsCreated = o.optInt("chats_created"),
            activeChats = o.optInt("active_chats"),
            chatTurns = o.optInt("chat_turns"),
            crashes = o.optInt("crashes"),
        )
    }
}

/**
 * The day being counted. [chatKeys] holds a short hash of each chat that had
 * a turn today, so a chat is counted once however often it is used; it is
 * dropped when the day is sealed (only its size is kept) and never sent.
 */
internal data class Accumulator(
    val day: String,
    val sessions: Int = 0,
    val fgSec: Int = 0,
    val chatsCreated: Int = 0,
    val chatTurns: Int = 0,
    val crashes: Int = 0,
    val chatKeys: Set<String> = emptySet(),
) {
    fun seal(): DayRecord = DayRecord(
        day = day, sessions = sessions, fgSec = fgSec, chatsCreated = chatsCreated,
        activeChats = chatKeys.size, chatTurns = chatTurns, crashes = crashes,
    )

    fun toJson(): JSONObject = JSONObject()
        .put("day", day).put("sessions", sessions).put("fg_sec", fgSec)
        .put("chats_created", chatsCreated).put("chat_turns", chatTurns).put("crashes", crashes)
        .put("chat_keys", JSONArray(chatKeys.sorted()))

    companion object {
        fun fromJson(o: JSONObject): Accumulator {
            val keys = o.optJSONArray("chat_keys")
            return Accumulator(
                day = o.getString("day"),
                sessions = o.optInt("sessions"),
                fgSec = o.optInt("fg_sec"),
                chatsCreated = o.optInt("chats_created"),
                chatTurns = o.optInt("chat_turns"),
                crashes = o.optInt("crashes"),
                chatKeys = if (keys == null) emptySet() else (0 until keys.length()).map { keys.getString(it) }.toSet(),
            )
        }
    }
}

/**
 * [FEAT-261115-14] The one record sent when the user switches statistics
 * off: the day, the app version and the channel, nothing about usage.
 * [queuedAtMs] and [attempts] bound its retries (PROTOCOL: 24 hours or 3
 * tries, then it is dropped).
 */
internal data class OptOutRecord(
    val day: String,
    val appVer: String,
    val channel: String,
    val queuedAtMs: Long,
    val attempts: Int = 0,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("day", day).put("app_ver", appVer).put("channel", channel)
        .put("queued_at", queuedAtMs).put("attempts", attempts)

    companion object {
        fun fromJson(o: JSONObject) = OptOutRecord(
            day = o.getString("day"),
            appVer = o.optString("app_ver"),
            channel = o.optString("channel"),
            queuedAtMs = o.optLong("queued_at"),
            attempts = o.optInt("attempts"),
        )
    }
}

/** What the server's /v1/config said, as last seen. */
internal data class ServerConfig(
    val enabled: Boolean = true,
    val nextAfterSec: Long = StatsProtocol.DEFAULT_NEXT_AFTER_SEC,
    val maxBatch: Int = StatsProtocol.MAX_BATCH,
    val powBits: Int = StatsProtocol.DEFAULT_POW_BITS,
    val fetchedAtMs: Long = 0,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("enabled", enabled).put("next_after", nextAfterSec).put("max_batch", maxBatch)
        .put("pow_bits", powBits).put("fetched_at", fetchedAtMs)

    companion object {
        fun fromJson(o: JSONObject) = ServerConfig(
            enabled = o.optBoolean("enabled", true),
            nextAfterSec = o.optLong("next_after", StatsProtocol.DEFAULT_NEXT_AFTER_SEC),
            maxBatch = o.optInt("max_batch", StatsProtocol.MAX_BATCH),
            powBits = o.optInt("pow_bits", StatsProtocol.DEFAULT_POW_BITS),
            fetchedAtMs = o.optLong("fetched_at"),
        )
    }
}

/**
 * Everything the statistics client keeps, in one file. Only ever created
 * when the build carries an endpoint and a version key.
 *
 * [userEnabled]: null = the user has not decided (on by default where no
 * consent is required); true / false = their choice. [consentRequired] is
 * sticky: once the server has said consent is required, it stays required.
 * [running] is the clean-exit marker: true between coming to the foreground
 * and going to the background; still true at the next start means the
 * process ended in the foreground without saying so.
 */
internal data class StatsState(
    val installId: String? = null,
    val token: String? = null,
    val tokenExpSec: Long = 0,
    val everRegistered: Boolean = false,
    val config: ServerConfig? = null,
    val consentRequired: Boolean = false,
    val noticeShown: Boolean = false,
    val userEnabled: Boolean? = null,
    val acc: Accumulator? = null,
    val queue: List<DayRecord> = emptyList(),
    val lastAttemptMs: Long = 0,
    val retryAtMs: Long = 0,
    val failures: Int = 0,
    val clockOffsetSec: Long = 0,
    val running: Boolean = false,
    /** [FEAT-261115-14] Waiting to be sent after a switch-off; null otherwise. */
    val optOut: OptOutRecord? = null,
    /**
     * [FIX-261115-17] Bumped by every choice that must stop a round already
     * on the network (off, on, reset, delete): a round applies its result
     * only when this is still what it started with.
     */
    val epoch: Int = 0,
    /**
     * [FIX-261115-17] Per day, the digest of the payload the server last
     * accepted (StatsLogic.itemDigest). A day whose payload is unchanged is
     * not sent again; this is what stops a dev build's "today" snapshot from
     * going out every round. Kept for the days the server still takes.
     */
    val acked: Map<String, String> = emptyMap(),
    /**
     * [FIX-261115-17] An opt-out record went onto the network under the
     * current identifier (accepted or not known): the server may refuse this
     * identifier's usage data from now on, so switching back on starts a new one.
     */
    val optOutTried: Boolean = false,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("v", 1)
        installId?.let { put("install_id", it) }
        token?.let { put("token", it) }
        put("token_exp", tokenExpSec)
        put("ever_registered", everRegistered)
        config?.let { put("config", it.toJson()) }
        put("consent_required", consentRequired)
        put("notice_shown", noticeShown)
        userEnabled?.let { put("enabled", it) }
        acc?.let { put("acc", it.toJson()) }
        put("queue", JSONArray().apply { queue.forEach { put(it.toJson()) } })
        put("last_attempt", lastAttemptMs)
        put("retry_at", retryAtMs)
        put("failures", failures)
        put("clock_offset", clockOffsetSec)
        put("running", running)
        optOut?.let { put("opt_out", it.toJson()) }
        put("epoch", epoch)
        put("acked", JSONObject().apply { acked.toSortedMap().forEach { (day, digest) -> put(day, digest) } })
        put("opt_out_tried", optOutTried)
    }

    companion object {
        fun fromJson(o: JSONObject): StatsState {
            val q = o.optJSONArray("queue")
            return StatsState(
                installId = o.optString("install_id").ifEmpty { null },
                token = o.optString("token").ifEmpty { null },
                tokenExpSec = o.optLong("token_exp"),
                everRegistered = o.optBoolean("ever_registered"),
                config = o.optJSONObject("config")?.let { ServerConfig.fromJson(it) },
                consentRequired = o.optBoolean("consent_required"),
                noticeShown = o.optBoolean("notice_shown"),
                userEnabled = if (o.has("enabled")) o.getBoolean("enabled") else null,
                acc = o.optJSONObject("acc")?.let { Accumulator.fromJson(it) },
                queue = if (q == null) emptyList() else (0 until q.length()).map { DayRecord.fromJson(q.getJSONObject(it)) },
                lastAttemptMs = o.optLong("last_attempt"),
                retryAtMs = o.optLong("retry_at"),
                failures = o.optInt("failures"),
                clockOffsetSec = o.optLong("clock_offset"),
                running = o.optBoolean("running"),
                optOut = o.optJSONObject("opt_out")?.let { runCatching { OptOutRecord.fromJson(it) }.getOrNull() },
                epoch = o.optInt("epoch"),
                acked = o.optJSONObject("acked")?.let { a -> a.keys().asSequence().associateWith { a.optString(it) } } ?: emptyMap(),
                optOutTried = o.optBoolean("opt_out_tried"),
            )
        }
    }
}

internal object StatsProtocol {
    const val PLATFORM = "android"
    /** [FEAT-261115-11] Rounds an hour apart unless the server's next_after says otherwise. */
    const val DEFAULT_NEXT_AFTER_SEC = 3600L
    const val MAX_BATCH = 7
    const val DEFAULT_POW_BITS = 16
    const val QUEUE_DAYS = 14
    const val CONFIG_MAX_AGE_MS = 24L * 3600 * 1000
    /** [FEAT-261115-11] Back-off after the n-th failure in a row: (n + 1) h, at most 24 h, +-10 %. */
    const val BACKOFF_STEP_MS = 3600_000L
    const val BACKOFF_CAP_MS = 24L * 3600 * 1000
    const val BACKOFF_JITTER = 0.10
    /** [FIX-261115-10] The longest Retry-After that is followed: one day. */
    const val RETRY_AFTER_MAX_SEC = 86_400L
    const val TIMEOUT_SEC = 5L
    /** [FEAT-261115-14] The opt-out record is tried at most this often, for at most this long. */
    const val OPT_OUT_MAX_ATTEMPTS = 3
    const val OPT_OUT_MAX_AGE_MS = 24L * 3600 * 1000
}
