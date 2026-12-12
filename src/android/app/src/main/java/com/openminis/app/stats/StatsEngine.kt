package com.openminis.app.stats

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.util.UUID
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject

/** Wall clock and local date, replaceable in tests. */
internal interface StatsClock {
    fun nowMs(): Long
    fun localToday(): LocalDate

    object System : StatsClock {
        override fun nowMs() = java.lang.System.currentTimeMillis()
        override fun localToday(): LocalDate = LocalDate.now(ZoneId.systemDefault())
    }
}

/**
 * [FEAT-261115-06] The statistics client: counts the day, keeps the queue,
 * and talks to the server following PROTOCOL v3. Every method is blocking
 * and thread-safe (one lock around the state, which is saved after every
 * change); callers keep it off the main thread.
 *
 * Only constructed when [StatsSettings.configured]; see StatsModule.
 */
internal class StatsEngine(
    private val versionKey: ByteArray,
    private val store: StatsStore,
    private val client: StatsClient,
    private val env: () -> StatsEnvironment,
    private val clock: StatsClock = StatsClock.System,
    private val random: java.util.Random = java.security.SecureRandom(),
    private val solvePow: (String, String, Int) -> String? = { id, day, bits -> StatsCrypto.solvePow(id, day, bits) },
    /** [FEAT-261115-12] Dev builds only; null in release and beta. */
    private val dev: StatsDevMode? = null,
    /** One line per network step; never a key, token or install id. */
    private val log: (String) -> Unit = {},
) {
    enum class Outcome { OFF, NO_CONFIG, SERVER_DISABLED, NOT_ALLOWED, NOTHING_TO_SEND, REGISTERED, SENT, RETRY_LATER, STOPPED, IDENTITY_RESET, BUSY, CANCELLED }

    private val lock = Any()
    private var saveFailureLogged = false
    private val _state = MutableStateFlow(store.load())
    val state: StateFlow<StatsState> = _state.asStateFlow()

    private fun current(): StatsState = synchronized(lock) { _state.value }

    private fun update(change: (StatsState) -> StatsState): StatsState = synchronized(lock) {
        val next = change(_state.value)
        if (next != _state.value) {
            // [FIX-261115-10] A failed write keeps the state in memory: the
            // session goes on, and the next change tries the file again.
            if (!store.save(next) && !saveFailureLogged) {
                saveFailureLogged = true
                log("state file could not be written; keeping the state in memory")
            }
            _state.value = next
        }
        next
    }

    private fun today(): String = clock.localToday().toString()

    private fun serverNowSec(): Long = clock.nowMs() / 1000 + current().clockOffsetSec

    /** The server's date (UTC), from the device clock corrected by what the server last said. */
    private fun serverToday(): LocalDate = Instant.ofEpochSecond(serverNowSec()).atZone(ZoneOffset.UTC).toLocalDate()

    // ---------------------------------------------------------------- counting

    /**
     * Process start: a clean-exit marker still set means the last process
     * ended in the foreground without reaching the background - a crash or a
     * kill while in use.
     */
    fun onProcessStart() {
        update { s ->
            if (!s.running) s
            else StatsLogic.count(s, today()) { it.copy(crashes = it.crashes + 1) }.copy(running = false)
        }
    }

    /** Came to the foreground: one session, and the marker is set until the background. */
    fun onForeground() {
        update { s -> StatsLogic.count(s, today()) { it.copy(sessions = it.sessions + 1) }.copy(running = true) }
    }

    /** Went to the background: a clean point, the marker is cleared. */
    fun onBackground(foregroundSec: Int) {
        update { s -> addForeground(s, foregroundSec).copy(running = false) }
    }

    /** The foreground checkpoint (every 60 s while in use). */
    fun addForegroundSeconds(sec: Int) {
        if (sec > 0) update { s -> addForeground(s, sec) }
    }

    private fun addForeground(s: StatsState, sec: Int): StatsState =
        if (sec <= 0) s else StatsLogic.count(s, today()) { it.copy(fgSec = it.fgSec + sec) }

    /** An uncaught exception is about to end the process: count it and clear the marker (not counted twice). */
    fun onCrash() {
        update { s -> StatsLogic.count(s, today()) { it.copy(crashes = it.crashes + 1) }.copy(running = false) }
    }

    fun onChatCreated() {
        update { s -> StatsLogic.count(s, today()) { it.copy(chatsCreated = it.chatsCreated + 1) } }
    }

    fun onChatTurn(chatId: String) {
        val key = StatsLogic.chatKey(chatId)
        update { s -> StatsLogic.count(s, today()) { it.copy(chatTurns = it.chatTurns + 1, chatKeys = it.chatKeys + key) } }
    }

    /** A draft chat got its real id: today's distinct-chat count follows it. */
    fun onChatRenamed(oldId: String, newId: String) {
        val old = StatsLogic.chatKey(oldId)
        val new = StatsLogic.chatKey(newId)
        update { s ->
            val acc = s.acc ?: return@update s
            if (old !in acc.chatKeys) s else s.copy(acc = acc.copy(chatKeys = acc.chatKeys - old + new))
        }
    }

    // ---------------------------------------------------------------- choices

    /**
     * The startup notice still has to be shown (and the server config is
     * known, so its wording is). [FIX-261119-18] Where no consent is required
     * this decides only whether the banner is on screen, not whether anything
     * is sent ([StatsLogic.reportingAllowed]).
     */
    fun noticePending(): Boolean = current().let {
        // [FIX-261115-10] A choice made in Settings (on or off) answers the
        // notice too; switching off used to bring the banner back on every
        // return to the foreground.
        it.config != null && !it.noticeShown && it.userEnabled == null
    }

    /** Where no consent is required: "Got it" or "Go to turn off" (opens the switch) - the banner is dealt with and goes. */
    fun acknowledgeNotice() {
        update { it.copy(noticeShown = true) }
    }

    /** Where consent is required: the user's answer. */
    fun answerConsent(agree: Boolean) {
        update { s -> if (agree) s.copy(noticeShown = true, userEnabled = true) else StatsLogic.disable(s).copy(noticeShown = true) }
    }

    /**
     * The Settings switch. Off stops and forgets everything not yet sent,
     * and queues the opt-out record when this device was reporting
     * ([StatsLogic.turnOff]). On again before that record went: it is not sent.
     */
    fun setEnabled(on: Boolean) {
        update { s ->
            if (on) {
                if (s.userEnabled == true && s.optOut == null) return@update s.copy(noticeShown = true)
                val back = s.copy(userEnabled = true, noticeShown = true, optOut = null, epoch = s.epoch + 1)
                // [FIX-261115-17] An opt-out record already went out under
                // this identifier, so the server refuses its usage data:
                // counting goes on under a new identifier.
                return@update if (s.optOutTried) StatsLogic.resetIdentity(back) else back
            }
            if (s.userEnabled == false) return@update s
            val e = env()
            StatsLogic.turnOff(s, OptOutRecord(day = today(), appVer = e.appVer, channel = e.channel, queuedAtMs = clock.nowMs()))
        }
    }

    /** "Reset anonymous identifier": a new id next time, nothing of the old one is sent. */
    fun resetIdentity() {
        update { StatsLogic.resetIdentity(it) }
    }

    /** "See what will be sent": the next batch exactly as it would go out. */
    fun previewJson(): String = preview().json

    /** The next batch (today included, as if sealed now), for the Settings preview. */
    fun preview(): StatsPreview {
        val s = current()
        val pending = s.acc?.let { StatsLogic.enqueue(s.queue, it.seal()) } ?: s.queue
        val items = StatsLogic.sendable(pending, serverToday(), s.config?.maxBatch ?: StatsProtocol.MAX_BATCH)
        val e = env()
        return StatsPreview(items, e, JSONObject(StatsLogic.batchBody(items, e)).toString(2))
    }

    // ---------------------------------------------------------------- network

    /**
     * [FIX-261115-17] One round at a time: [sync] does not start while
     * another round (or a delete) is on the network, whoever asked.
     */
    private val net = java.util.concurrent.locks.ReentrantLock()

    /** A change applied only if no choice (off, on, reset, delete) was made since the round read [epoch]. */
    private fun updateIf(epoch: Int, change: (StatsState) -> StatsState): StatsState =
        update { if (it.epoch != epoch) it else change(it) }

    /**
     * Time for a round: past the server's interval since the last one, and
     * past any back-off. A waiting opt-out record does not wait for the
     * interval, only for a back-off.
     */
    fun isDue(): Boolean {
        val s = current()
        val now = clock.nowMs()
        if (s.optOut != null) return StatsLogic.due(s, now, 0)
        val interval = (dev?.minIntervalSec ?: s.config?.nextAfterSec ?: StatsProtocol.DEFAULT_NEXT_AFTER_SEC) * 1000
        return StatsLogic.due(s, now, interval)
    }

    /**
     * GET /v1/config when there is none or it is a day old (or [force]).
     * consent_required, once seen true, stays true. False on failure.
     */
    fun ensureConfig(force: Boolean = false): Boolean {
        val s = current()
        val fresh = s.config != null && clock.nowMs() - s.config.fetchedAtMs < StatsProtocol.CONFIG_MAX_AGE_MS
        if (fresh && !force) return true
        // [FIX-261115-10] With no config yet, a failed fetch backs off like
        // any other request; each return to the foreground used to retry.
        if (s.config == null && !force && clock.nowMs() < s.retryAtMs) return false
        val r = client.config(StatsProtocol.PLATFORM, env().appVer)
        val j = r.json
        log("GET /v1/config -> ${r.code}" + (j?.let { " enabled=${it.optBoolean("enabled", true)} consent_required=${it.optBoolean("consent_required")} next_after=${it.optLong("next_after")}" } ?: ""))
        if (!r.ok || j == null) {
            if (s.config == null) backoff(r, epoch = null)
            return s.config != null
        }
        val cfg = ServerConfig(
            enabled = j.optBoolean("enabled", true),
            nextAfterSec = j.optLong("next_after", StatsProtocol.DEFAULT_NEXT_AFTER_SEC).coerceAtLeast(60),
            maxBatch = j.optInt("max_batch", StatsProtocol.MAX_BATCH).coerceIn(1, StatsProtocol.MAX_BATCH),
            powBits = j.optInt("pow_bits", StatsProtocol.DEFAULT_POW_BITS).coerceIn(0, 32),
            fetchedAtMs = clock.nowMs(),
        )
        val consent = j.optBoolean("consent_required", false)
        update { st ->
            val next = st.copy(config = cfg, consentRequired = st.consentRequired || consent)
            // Consent became required after counting began without it: what was
            // counted is dropped unless the user had already agreed.
            if (consent && !st.consentRequired && st.userEnabled != true) next.copy(acc = null, queue = emptyList()) else next
        }
        return true
    }

    /**
     * One round: config, then (if allowed) register and send what is due.
     * [Outcome.BUSY] when another round is already on the network.
     */
    fun sync(): Outcome {
        if (!net.tryLock()) return Outcome.BUSY
        try {
            return round()
        } finally {
            net.unlock()
        }
    }

    private fun round(): Outcome {
        val start = current()
        if (start.optOut != null) return sendOptOut(start.epoch, clockRetried = false, reRegistered = false)
        if (start.userEnabled == false) return Outcome.OFF
        update { StatsLogic.roll(it, today()) }
        if (!ensureConfig()) return Outcome.NO_CONFIG
        val s = current()
        if (s.config?.enabled == false) {
            update { it.copy(lastAttemptMs = clock.nowMs()) }
            return Outcome.SERVER_DISABLED
        }
        if (!StatsLogic.reportingAllowed(s)) return Outcome.NOT_ALLOWED
        val e = env()
        // Days too old for the server go; so does a sealed day the server
        // already answered with exactly this payload (sent as "today" by a
        // dev build before the day ended).
        update {
            it.copy(
                queue = StatsLogic.changed(StatsLogic.dropStale(it.queue, serverToday()), it.acked, e),
                acked = StatsLogic.pruneAcked(it.acked, serverToday()),
            )
        }
        if (pending(current(), e).isEmpty()) {
            // [FIX-261115-17] Nothing new since the server's last answer: no
            // registration, no request. The round still counts as this
            // interval's, so the check is not repeated every minute.
            if (StatsLogic.firstRegistrationDue(current())) {
                // [FIX-261119-18] Registration only - no batch goes out.
                val epoch = current().epoch
                tokenOrRegister(epoch)?.let { return it }
                updateIf(epoch) { it.copy(lastAttemptMs = clock.nowMs(), failures = 0, retryAtMs = 0) }
                log("round: registered on the first day of counting, nothing to send yet")
                return Outcome.REGISTERED
            }
            update { it.copy(lastAttemptMs = clock.nowMs()) }
            log("round: nothing new to send (queue=${current().queue.size}, today included=${dev?.includeToday == true})")
            return Outcome.NOTHING_TO_SEND
        }
        return sendBatch(current().epoch, clockRetried = false, reRegistered = false)
    }

    /**
     * What the next batch holds: the days the server takes whose payload
     * differs from the one it last answered.
     */
    private fun pending(s: StatsState, e: StatsEnvironment): List<DayRecord> = StatsLogic.sendable(
        StatsLogic.changed(StatsLogic.candidates(s, dev?.includeToday == true), s.acked, e),
        serverToday(), s.config?.maxBatch ?: StatsProtocol.MAX_BATCH,
    )

    private fun sendBatch(epoch: Int, clockRetried: Boolean, reRegistered: Boolean): Outcome {
        tokenOrRegister(epoch)?.let { return it }
        val s = current()
        // Switched off, reset or deleted while registering: this round is over.
        if (s.epoch != epoch) return Outcome.CANCELLED
        val e = env()
        val items = pending(s, e)
        if (items.isEmpty()) return Outcome.NOTHING_TO_SEND
        val body = StatsLogic.batchBody(items, e).toByteArray(Charsets.UTF_8)
        val ts = serverNowSec()
        val nonce = StatsCrypto.hex(ByteArray(16).also { random.nextBytes(it) })
        val headers = mapOf(
            "X-Minis-Ts" to ts.toString(),
            "X-Minis-Nonce" to nonce,
            "X-Minis-Sig" to StatsCrypto.batchSignature(versionKey, ts, nonce, body),
            "X-Minis-Ver" to e.appVer,
            "X-Minis-Platform" to StatsProtocol.PLATFORM,
        )
        val r = client.batch(s.token!!, body, headers)
        val sentDays = items.map { it.day }.toSet()
        val digests = items.associate { it.day to StatsLogic.itemDigest(it, e) }
        log(
            "POST /v1/batch days=${items.joinToString(",") { it.day }} channel=${e.channel} payload=${digests.values.joinToString(",") { it.take(8) }} -> ${r.code}" +
                (r.json?.let { j -> " accepted=${j.optJSONArray("accepted")} rejected=${j.optJSONArray("rejected")} next_after=${j.optLong("next_after")}" } ?: "") +
                (r.error?.let { " error=$it" } ?: ""),
        )
        // Dev builds only: the counts that went out, for checking against the device.
        if (dev != null) log("batch items: ${items.joinToString(" | ") { it.toJson().toString() }}")
        val j = r.json
        return when {
            r.ok && j != null -> {
                // [FIX-261115-17] Only a day the server names is settled:
                // accepted, or rejected for good. A day it does not mention
                // stays for the next round. [FIX-261119-18] So does a day
                // rejected as "before_first".
                val accepted = j.optJSONArray("accepted")?.let { a -> (0 until a.length()).map { a.optString(it) } }.orEmpty().toSet()
                val rejected = j.optJSONArray("rejected")?.let { a ->
                    (0 until a.length()).mapNotNull { i -> a.optJSONObject(i)?.let { it.optString("day") to it.optString("reason") } }
                }.orEmpty().toMap()
                val settled = sentDays.filter { day ->
                    day in accepted || rejected[day]?.let(StatsLogic::rejectionIsFinal) == true
                }.toSet()
                val next = j.optLong("next_after", 0L).takeIf { it >= 60 }
                updateIf(epoch) { st ->
                    st.copy(
                        queue = st.queue.filterNot { it.day in settled },
                        acked = st.acked + digests.filterKeys { it in settled },
                        lastAttemptMs = clock.nowMs(), failures = 0, retryAtMs = 0,
                        config = if (next != null) st.config?.copy(nextAfterSec = next) else st.config,
                    )
                }
                if (rejected.values.any { it == "opted_out" }) {
                    // The server still holds an opt-out for this identifier,
                    // but statistics are on here: go on under a new one.
                    updateIf(epoch) { StatsLogic.resetIdentity(it) }
                    log("the server refuses this identifier (opted_out) while statistics are on: a new identifier is used")
                    return Outcome.IDENTITY_RESET
                }
                Outcome.SENT
            }
            r.ok -> {
                // 2xx without a readable answer: nothing is known to be accepted.
                backoff(r, epoch)
                Outcome.RETRY_LATER
            }
            r.code == 400 && r.error == "bad_ts" && !clockRetried && j?.has("server_time") == true -> {
                val serverTime = j.optLong("server_time")
                updateIf(epoch) { it.copy(clockOffsetSec = serverTime - clock.nowMs() / 1000) }
                sendBatch(epoch, clockRetried = true, reRegistered = reRegistered)
            }
            r.code == 400 && r.error == "bad_ts" -> {
                // The clock is still off after one correction: keep the days, back off.
                backoff(r, epoch)
                Outcome.STOPPED
            }
            r.code == 400 -> {
                // Refused as malformed: this payload is not sent again.
                updateIf(epoch) { st ->
                    st.copy(queue = st.queue.filterNot { it.day in sentDays }, acked = st.acked + digests, lastAttemptMs = clock.nowMs())
                }
                Outcome.STOPPED
            }
            r.code == 401 && !reRegistered -> {
                updateIf(epoch) { it.copy(token = null, tokenExpSec = 0) }
                sendBatch(epoch, clockRetried = clockRetried, reRegistered = true)
            }
            r.code == 410 -> {
                updateIf(epoch) { StatsLogic.resetIdentity(it) }
                backoff(r, epoch = null)
                Outcome.IDENTITY_RESET
            }
            r.code == 429 || r.code >= 500 || r.code == -1 -> {
                backoff(r, epoch)
                Outcome.RETRY_LATER
            }
            else -> {
                // 401 again, 403, anything else: the days stay, and the next try backs off.
                backoff(r, epoch)
                Outcome.STOPPED
            }
        }
    }

    /**
     * [FEAT-261115-14] The round of a switched-off device with its opt-out
     * record still waiting: that record alone, signed like any batch, and no
     * usage data. Accepted (or refused for good) it is gone and nothing is
     * sent again. It gets [StatsProtocol.OPT_OUT_MAX_ATTEMPTS] tries in all
     * (the first included) within [StatsProtocol.OPT_OUT_MAX_AGE_MS]; then it
     * is dropped unsent.
     */
    private fun sendOptOut(epoch: Int, clockRetried: Boolean, reRegistered: Boolean): Outcome {
        val record = current().optOut ?: return Outcome.OFF
        if (StatsLogic.optOutExpired(record, clock.nowMs())) {
            updateIf(epoch) { it.copy(optOut = null) }
            log("opt-out record dropped unsent (tries=${record.attempts})")
            return Outcome.OFF
        }
        // The server's off switch stops this too; the record waits out its day.
        if (current().config?.enabled == false) return Outcome.SERVER_DISABLED
        tokenOrRegister(epoch)?.let { outcome ->
            // A reset identity (410) already cleared the record.
            if (outcome != Outcome.IDENTITY_RESET && outcome != Outcome.CANCELLED) optOutTried(epoch)
            return outcome
        }
        val s = current()
        // Switched back on, reset or deleted while registering: nothing to send.
        if (s.epoch != epoch || s.optOut == null) return Outcome.CANCELLED
        val body = StatsLogic.optOutBody(record).toByteArray(Charsets.UTF_8)
        val ts = serverNowSec()
        val nonce = StatsCrypto.hex(ByteArray(16).also { random.nextBytes(it) })
        val headers = mapOf(
            "X-Minis-Ts" to ts.toString(),
            "X-Minis-Nonce" to nonce,
            "X-Minis-Sig" to StatsCrypto.batchSignature(versionKey, ts, nonce, body),
            "X-Minis-Ver" to record.appVer,
            "X-Minis-Platform" to StatsProtocol.PLATFORM,
        )
        // From here the server may know this identifier as opted out, whatever comes back.
        updateIf(epoch) { it.copy(optOutTried = true) }
        val r = client.batch(s.token!!, body, headers)
        log(
            "POST /v1/batch opted_out day=${record.day} channel=${record.channel} -> ${r.code}" +
                (r.json?.let { j -> " accepted=${j.optJSONArray("accepted")} rejected=${j.optJSONArray("rejected")}" } ?: "") +
                (r.error?.let { " error=$it" } ?: ""),
        )
        return when {
            r.ok -> {
                updateIf(epoch) { it.copy(optOut = null, lastAttemptMs = clock.nowMs(), failures = 0, retryAtMs = 0) }
                Outcome.SENT
            }
            r.code == 400 && r.error == "bad_ts" && !clockRetried && r.json?.has("server_time") == true -> {
                val serverTime = r.json.optLong("server_time")
                updateIf(epoch) { it.copy(clockOffsetSec = serverTime - clock.nowMs() / 1000) }
                sendOptOut(epoch, clockRetried = true, reRegistered = reRegistered)
            }
            r.code == 401 && !reRegistered -> {
                updateIf(epoch) { it.copy(token = null, tokenExpSec = 0) }
                sendOptOut(epoch, clockRetried = clockRetried, reRegistered = true)
            }
            r.code == 410 -> {
                updateIf(epoch) { StatsLogic.resetIdentity(it).copy(userEnabled = false, lastAttemptMs = clock.nowMs()) }
                Outcome.IDENTITY_RESET
            }
            r.code == 429 || r.code >= 500 || r.code == -1 -> {
                backoff(r, epoch)
                optOutTried(epoch)
                Outcome.RETRY_LATER
            }
            else -> {
                // 400, 401 again, 403: the server will not take it; do not ask again.
                updateIf(epoch) { it.copy(optOut = null, lastAttemptMs = clock.nowMs()) }
                Outcome.STOPPED
            }
        }
    }

    /** One failed try of the opt-out record; the last allowed one drops it. */
    private fun optOutTried(epoch: Int) {
        updateIf(epoch) { s ->
            val r = s.optOut ?: return@updateIf s
            val tried = r.copy(attempts = r.attempts + 1)
            s.copy(optOut = if (StatsLogic.optOutExpired(tried, clock.nowMs())) null else tried)
        }
    }

    /**
     * A valid token, registering first if needed. Null when there is one;
     * otherwise how the round ends. Nothing is stored once [epoch] has moved on.
     */
    private fun tokenOrRegister(epoch: Int): Outcome? {
        val s = current()
        if (s.epoch != epoch) return Outcome.CANCELLED
        if (s.token != null && s.tokenExpSec > serverNowSec() + 60) return null
        val id = s.installId ?: UUID.randomUUID().toString().also { fresh -> updateIf(epoch) { it.copy(installId = fresh) } }
        val day = serverToday().toString()
        val nonce = solvePow(id, day, current().config?.powBits ?: StatsProtocol.DEFAULT_POW_BITS)
        if (nonce == null) {
            // [FIX-261115-10] No solution within the limit: back off, or the
            // next round (a minute later while in use) runs the search again.
            backoff(null, epoch)
            return Outcome.RETRY_LATER
        }
        if (current().epoch != epoch) return Outcome.CANCELLED
        val e = env()
        val body = JSONObject()
            .put("v", 1).put("install_id", id).put("platform", StatsProtocol.PLATFORM)
            .put("app_ver", e.appVer).put("channel", e.channel).put("sig_fp", e.sigFp)
            .put("pow", JSONObject().put("day", day).put("nonce", nonce))
        val r = client.register(body)
        val token = r.json?.optString("token").orEmpty()
        // sig_fp is the public signing-certificate fingerprint, not a secret.
        log("POST /v1/register sig_fp=${e.sigFp} -> ${r.code}" + (r.json?.optString("trust")?.takeIf { it.isNotEmpty() }?.let { " trust=$it" } ?: ""))
        if (current().epoch != epoch) return Outcome.CANCELLED
        return when {
            r.ok && token.isNotEmpty() -> {
                val exp = r.json!!.optLong("exp", serverNowSec() + 30L * 86400)
                updateIf(epoch) { it.copy(token = token, tokenExpSec = exp, everRegistered = true) }
                if (current().epoch != epoch) Outcome.CANCELLED else null
            }
            r.code == 410 -> {
                updateIf(epoch) { StatsLogic.resetIdentity(it) }
                backoff(r, epoch = null)
                Outcome.IDENTITY_RESET
            }
            else -> {
                // 429, 5xx, no network - and 400 / 403 too: a refused
                // registration is not asked again every round.
                backoff(r, epoch)
                if (r.code == 429 || r.code >= 500 || r.code == -1) Outcome.RETRY_LATER else Outcome.STOPPED
            }
        }
    }

    /**
     * One more failure: the next round waits (failures + 1) hours, 24 h at
     * most, or as long as the server's Retry-After says (a day at most).
     * With [epoch], only while no choice was made since the round began.
     */
    private fun backoff(r: StatsClient.Response?, epoch: Int?) {
        update { s ->
            if (epoch != null && s.epoch != epoch) return@update s
            val wait = StatsLogic.retryAfterMs(r?.retryAfterSec) ?: StatsLogic.backoffMs(s.failures + 1, random)
            s.copy(failures = s.failures + 1, lastAttemptMs = clock.nowMs(), retryAtMs = clock.nowMs() + wait)
        }
    }

    /**
     * "Delete my statistics data": DELETE /v1/me, allowed whatever the
     * server's on/off switch says. Nothing on the server yet (never
     * registered) is a success too. On success the local identity, queue and
     * counts are gone and statistics are off. False when the server could
     * not be reached; then nothing local changes. Waits for a round that is
     * on the network to end, and ends its effects (the epoch moves on).
     */
    fun deleteServerData(): Boolean {
        // [FEAT-261115-14] Deleting wins: a waiting opt-out record is not sent first.
        update { it.copy(optOut = null, epoch = it.epoch + 1) }
        net.lock()
        try {
            return delete()
        } finally {
            net.unlock()
        }
    }

    private fun delete(): Boolean {
        val s = current()
        if (s.installId == null || !s.everRegistered) {
            update { StatsLogic.disable(StatsLogic.resetIdentity(it)) }
            return true
        }
        var deleted = false
        for (attempt in 1..2) {
            if (current().token == null || current().tokenExpSec <= serverNowSec() + 60) {
                // The user asked: try now, whatever the back-off says.
                if (!ensureConfig(force = current().config == null) && current().config == null) return false
                val reg = registerForDelete() ?: return false
                if (reg == 410) {
                    // Already deleted on the server (its record is a tombstone).
                    deleted = true
                    break
                }
            }
            val r = client.deleteMe(current().token!!)
            if (r.ok || r.code == 404 || r.code == 410) {
                deleted = true
                break
            }
            if (r.code != 401) return false
            update { it.copy(token = null, tokenExpSec = 0) }
        }
        if (!deleted) return false
        update { StatsLogic.disable(StatsLogic.resetIdentity(it)) }
        return true
    }

    /** Registration for a delete: the HTTP code, or null when it failed. */
    private fun registerForDelete(): Int? {
        val outcome = tokenOrRegister(current().epoch)
        return when (outcome) {
            null -> 200
            Outcome.IDENTITY_RESET -> 410
            else -> null
        }
    }
}
