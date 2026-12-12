package com.openminis.app.stats

import java.time.LocalDate

/**
 * [FEAT-261115-06] The statistics client's state transitions, as pure
 * functions of [StatsState]: what is counted, when a day is sealed, what the
 * queue keeps, what may be sent. No I/O here, so every rule is a unit test.
 */
internal object StatsLogic {

    /** Activity is counted (locally): not switched off, and consent given where it is required. */
    fun collecting(s: StatsState): Boolean =
        s.userEnabled != false && (!s.consentRequired || s.userEnabled == true)

    /**
     * Something may be sent. Never before the server's config is known (it
     * says whether consent is required).
     *
     * [FIX-261119-18] Where no consent is required this is opt-out: the user
     * did not switch it off, and that is all. The notice only informs - a
     * banner nobody tapped used to hold every report back, so a device that
     * never answered it was never counted. Where consent is required the user
     * must have agreed, in the notice or with the Settings switch.
     */
    fun reportingAllowed(s: StatsState): Boolean {
        if (s.config == null) return false
        return if (s.consentRequired) s.noticeShown && s.userEnabled == true else collecting(s)
    }

    /**
     * [FIX-261119-18] Counting began under an identity the server has not
     * seen: the round registers even with no day to send yet, so the server's
     * first day for this install is the day it really started, and a new
     * install shows up that day. Without it the first registration came with
     * the first sealed day - a day late - and that first day was then refused
     * as older than the registration.
     */
    fun firstRegistrationDue(s: StatsState): Boolean =
        reportingAllowed(s) && !s.everRegistered && (s.acc != null || s.queue.isNotEmpty())

    /**
     * [FIX-261119-18] A rejection that settles the day for good. "before_first"
     * (the day is older than the server's first day for this install) does
     * not: the day stays queued and goes again next round, until it is too
     * old to send at all ([dropStale]).
     */
    fun rejectionIsFinal(reason: String): Boolean = reason != "before_first"

    /**
     * Seal the counted day once the local date has moved on: the record goes
     * into the queue first, and only then is the day cleared, so a crash in
     * between can at worst leave it counted, never lost.
     */
    fun roll(s: StatsState, today: String): StatsState {
        val acc = s.acc ?: return s
        if (acc.day == today) return s
        val sealed = acc.seal()
        val queued = if (sealed.isEmpty) s.queue else enqueue(s.queue, sealed)
        return s.copy(queue = queued, acc = null)
    }

    /** Apply [change] to today's counts (sealing a previous day first); nothing while not collecting. */
    fun count(s: StatsState, today: String, change: (Accumulator) -> Accumulator): StatsState {
        if (!collecting(s)) return s
        val rolled = roll(s, today)
        return rolled.copy(acc = change(rolled.acc ?: Accumulator(today)))
    }

    /**
     * Add a sealed day to the queue: a day already there is added to, the
     * queue stays in date order and keeps the latest [StatsProtocol.QUEUE_DAYS]
     * days (the oldest go first).
     */
    fun enqueue(queue: List<DayRecord>, record: DayRecord): List<DayRecord> {
        val merged = queue.toMutableList()
        val i = merged.indexOfFirst { it.day == record.day }
        if (i >= 0) merged[i] = merged[i].plus(record) else merged += record
        return merged.sortedBy { it.day }.takeLast(StatsProtocol.QUEUE_DAYS)
    }

    /**
     * What to send now, oldest first: days the server accepts (no more than 7
     * days back, no more than 1 ahead of its date). A later day waits (the
     * device clock is ahead); an earlier one is dropped by [dropStale].
     */
    fun sendable(queue: List<DayRecord>, serverToday: LocalDate, max: Int): List<DayRecord> {
        val first = serverToday.minusDays(7).toString()
        val last = serverToday.plusDays(1).toString()
        return queue.filter { it.day in first..last }.take(max.coerceIn(1, StatsProtocol.MAX_BATCH)).map { it.clamped() }
    }

    /**
     * [FEAT-261115-12] What may go in the next batch: the sealed days in the
     * queue and, only when [includeToday] (dev builds, see [StatsDevMode]),
     * today's running count as one more record. Today is not moved into the
     * queue: it keeps counting after it was sent and goes again next round
     * (the server keeps the larger value per day).
     */
    fun candidates(s: StatsState, includeToday: Boolean): List<DayRecord> {
        val acc = s.acc
        if (!includeToday || acc == null) return s.queue
        val today = acc.seal()
        return if (today.isEmpty) s.queue else enqueue(s.queue, today)
    }

    /**
     * [FIX-261115-17] One day's payload exactly as it is sent (counts clamped,
     * with the environment fields), as a digest. Two rounds send the same
     * thing exactly when this is equal; the timestamp, nonce, signature and
     * gzip bytes of a request are not part of it.
     */
    fun itemDigest(r: DayRecord, env: StatsEnvironment): String =
        StatsCrypto.sha256Hex(batchBody(listOf(r.clamped()), env))

    /** Of [records], those whose payload differs from what the server last accepted for that day. */
    fun changed(records: List<DayRecord>, acked: Map<String, String>, env: StatsEnvironment): List<DayRecord> =
        records.filter { acked[it.day] != itemDigest(it, env) }

    /** [acked] without the days the server no longer takes. */
    fun pruneAcked(acked: Map<String, String>, serverToday: LocalDate): Map<String, String> {
        val first = serverToday.minusDays(8).toString()
        return acked.filterKeys { it >= first }
    }

    /** Days the server would refuse as too old; there is no point keeping them. */
    fun dropStale(queue: List<DayRecord>, serverToday: LocalDate): List<DayRecord> {
        val first = serverToday.minusDays(7).toString()
        return queue.filter { it.day >= first }
    }

    /** Switched off: stop, and forget everything not yet sent. */
    fun disable(s: StatsState): StatsState =
        s.copy(userEnabled = false, acc = null, queue = emptyList(), optOut = null, epoch = s.epoch + 1)

    /**
     * [FEAT-261115-14] The Settings switch going off: stop, forget what was
     * not sent, and - only on a device that really was reporting (config
     * known and on, switch not off, and where consent is required the user
     * had agreed) - queue the one opt-out record. A user
     * who never agreed queues nothing. The back-off of earlier failures is
     * cleared so the record goes in the next round.
     */
    fun turnOff(s: StatsState, record: OptOutRecord): StatsState {
        val wasReporting = reportingAllowed(s) && s.config?.enabled != false
        val off = disable(s)
        return if (wasReporting) off.copy(optOut = record, retryAtMs = 0, failures = 0) else off
    }

    /** The opt-out record has had its tries or its day: it is dropped. */
    fun optOutExpired(r: OptOutRecord, nowMs: Long): Boolean =
        r.attempts >= StatsProtocol.OPT_OUT_MAX_ATTEMPTS || nowMs - r.queuedAtMs >= StatsProtocol.OPT_OUT_MAX_AGE_MS

    /** POST /v1/batch's body for the opt-out record: day, opted_out, app_ver, channel - nothing else. */
    fun optOutBody(r: OptOutRecord): String = org.json.JSONObject().put("v", 3).put(
        "items",
        org.json.JSONArray().put(
            org.json.JSONObject().put("day", r.day).put("opted_out", true).put("app_ver", r.appVer).put("channel", r.channel),
        ),
    ).toString()

    /**
     * A new identity: the next registration uses a fresh install id, and
     * nothing counted under the old one is sent under the new one.
     */
    fun resetIdentity(s: StatsState): StatsState = s.copy(
        installId = null, token = null, tokenExpSec = 0, everRegistered = false,
        acc = null, queue = emptyList(), optOut = null,
        epoch = s.epoch + 1, acked = emptyMap(), optOutTried = false,
    )

    /**
     * [FIX-261115-10] The server's Retry-After in milliseconds, or null when
     * there is none to follow. Kept between one second and one day: a huge
     * value used to overflow or stop reporting for years.
     */
    fun retryAfterMs(sec: Long?): Long? =
        sec?.takeIf { it > 0 }?.coerceAtMost(StatsProtocol.RETRY_AFTER_MAX_SEC)?.times(1000)

    /**
     * [FEAT-261115-11] Linear back-off: after the [failure]-th failure in a
     * row (counted from 1) wait (failure + 1) hours - 2 h, 3 h, 4 h ... -
     * spread by +-10 % so devices that failed together do not retry together.
     * [FIX-261115-17] Never more than 24 h, the spread included.
     */
    fun backoffMs(failure: Int, random: java.util.Random): Long {
        val base = minOf(StatsProtocol.BACKOFF_CAP_MS, StatsProtocol.BACKOFF_STEP_MS * (failure.coerceIn(1, 1000) + 1))
        val spread = (random.nextDouble() * 2 - 1) * StatsProtocol.BACKOFF_JITTER
        return (base * (1 + spread)).toLong().coerceIn(StatsProtocol.BACKOFF_STEP_MS, StatsProtocol.BACKOFF_CAP_MS)
    }

    /**
     * [FIX-261115-17] Whether a round may start at [nowMs]: past any back-off
     * and [intervalMs] after the last one. A back-off further away than the
     * 24 h cap, or a last round "in the future", can only come from a clock
     * that was moved; neither holds a round back for longer than the cap.
     */
    fun due(s: StatsState, nowMs: Long, intervalMs: Long): Boolean {
        val retryAt = minOf(s.retryAtMs, nowMs + StatsProtocol.BACKOFF_CAP_MS)
        if (nowMs < retryAt) return false
        val since = nowMs - s.lastAttemptMs
        return since < 0 || since >= intervalMs
    }

    /**
     * [FEAT-261115-11] The reported locale: language and country only
     * ("en-US", "zh-CN", "ja"), never cut short. The default locale's tag can
     * carry a script and Unicode extensions - first day of week, measurement
     * units, calendar - which the protocol does not ask for (the server folds
     * the value to a language) and which only add detail to each report.
     */
    fun localeTag(locale: java.util.Locale): String {
        val language = locale.language.ifEmpty { return "und" }
        return if (locale.country.isEmpty()) language else "$language-${locale.country}"
    }

    // [FEAT-261115-11] The server's tiers (PROTOCOL v3, section 3), for the
    // "View data to be sent" list: it shows the range the server will keep,
    // not the exact count the device sends.

    fun sessionsTier(n: Int): Int = when {
        n <= 0 -> 0
        n <= 2 -> 1
        n <= 5 -> 2
        n <= 10 -> 3
        else -> 4
    }

    fun fgTier(sec: Int): Int = when {
        sec < 60 -> 0
        sec < 5 * 60 -> 1
        sec < 30 * 60 -> 2
        sec < 120 * 60 -> 3
        else -> 4
    }

    /** chats_created and active_chats. */
    fun chatsTier(n: Int): Int = when {
        n <= 0 -> 0
        n == 1 -> 1
        n <= 3 -> 2
        n <= 10 -> 3
        else -> 4
    }

    fun turnsTier(n: Int): Int = when {
        n <= 0 -> 0
        n <= 5 -> 1
        n <= 20 -> 2
        n <= 50 -> 3
        else -> 4
    }

    /** The channel as shown: Release / Beta / Dev. */
    fun channelLabel(channel: String): String = channel.replaceFirstChar { it.uppercaseChar() }

    /** A chat's key for today's distinct-chat count: a short local hash, never sent. */
    fun chatKey(chatId: String): String = StatsCrypto.sha256Hex("minis-chat|$chatId").take(16)

    /** The JSON body of a batch (bytes are what the signature covers). */
    fun batchBody(items: List<DayRecord>, env: StatsEnvironment): String {
        val arr = org.json.JSONArray()
        for (r in items) {
            arr.put(
                r.toJson()
                    .put("app_ver", env.appVer).put("os", env.os)
                    .put("channel", env.channel).put("locale", env.locale),
            )
        }
        return org.json.JSONObject().put("v", 3).put("items", arr).toString()
    }
}

/**
 * [FEAT-261115-12] Verification aids for dev builds only (channel "dev" -
 * debug and perf): today's count is sent before the day ends, and the round
 * interval may be shortened. Release and beta builds never get one
 * ([forChannel] returns null), so they send sealed days on the server's
 * interval only.
 */
internal data class StatsDevMode(val includeToday: Boolean = true, val minIntervalSec: Long? = null) {
    companion object {
        /** Shortest interval accepted from MINIS_STATS_NEXT_AFTER. */
        const val MIN_INTERVAL_FLOOR_SEC = 60L

        fun forChannel(channel: String, nextAfterOverride: String): StatsDevMode? {
            if (channel != "dev") return null
            val interval = nextAfterOverride.trim().toLongOrNull()?.coerceAtLeast(MIN_INTERVAL_FLOOR_SEC)
            return StatsDevMode(includeToday = true, minIntervalSec = interval)
        }
    }
}

/** What "View data to be sent" shows: the next batch's days, its environment, and the raw body. */
internal data class StatsPreview(
    val items: List<DayRecord>,
    val env: StatsEnvironment,
    val json: String,
)

/** The environment fields every reported day carries. */
internal data class StatsEnvironment(
    val appVer: String,
    val os: String,
    val channel: String,
    val locale: String,
    val sigFp: String,
)
