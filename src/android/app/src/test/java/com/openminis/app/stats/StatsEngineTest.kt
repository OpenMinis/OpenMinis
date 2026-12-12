package com.openminis.app.stats

import java.io.File
import java.nio.file.Files
import java.time.Instant
import java.time.LocalDate
import java.util.zip.GZIPInputStream
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261115-06] The client's state machine against a mock server: config,
 * notice and consent gates, registration with PoW, the signed gzip batch, and
 * every error path of PROTOCOL v3. Offline; the version key is the test
 * vectors' (derived from the public test master key).
 */
class StatsEngineTest {

    private class FakeClock(var nowMs: Long, var local: LocalDate) : StatsClock {
        override fun nowMs() = nowMs
        override fun localToday() = local
    }

    private lateinit var server: MockWebServer
    private lateinit var dir: File
    private val clock = FakeClock(Instant.parse("2026-11-15T12:00:00Z").toEpochMilli(), LocalDate.of(2026, 11, 15))
    private val versionKey = StatsCrypto.deriveVersionKey("test-master-key", "android", "1.16.0")
    private val env = StatsEnvironment("1.16.0", "Android 15", "release", "zh-CN", "ab".repeat(32))

    @Before
    fun setUp() {
        server = MockWebServer()
        // An unexpected request gets an immediate error instead of waiting forever.
        (server.dispatcher as okhttp3.mockwebserver.QueueDispatcher).setFailFast(MockResponse().setResponseCode(599))
        server.start()
        dir = Files.createTempDirectory("stats-test").toFile()
    }

    @After
    fun tearDown() {
        server.shutdown()
        dir.deleteRecursively()
    }

    private fun engine(
        store: StatsStore = StatsStore(dir),
        dev: StatsDevMode? = null,
        log: (String) -> Unit = {},
        solvePow: (String, String, Int) -> String? = { id, day, bits -> StatsCrypto.solvePow(id, day, bits) },
    ) = StatsEngine(
        versionKey = versionKey,
        store = store,
        client = StatsClient(server.url("/").toString().trimEnd('/'), env.appVer),
        env = { env },
        clock = clock,
        random = java.util.Random(7),
        solvePow = solvePow,
        dev = dev,
        log = log,
    )

    /** Today counted, nothing sealed yet, config known and the notice shown. */
    private fun todayOnly(dev: StatsDevMode?, log: (String) -> Unit = {}): StatsEngine {
        val e = engine(dev = dev, log = log)
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onBackground(200)
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        take()
        e.acknowledgeNotice()
        return e
    }

    @Test
    fun `release and beta send only sealed days - today waits for the day to end`() {
        for (channel in listOf("release", "beta")) {
            assertNull("$channel gets no dev mode", StatsDevMode.forChannel(channel, "120"))
        }
        val e = todayOnly(dev = StatsDevMode.forChannel("release", "120"))
        // [FIX-261119-18] The first day registers, and sends no batch.
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertEquals("/v1/register", take().path)
        assertEquals("a register, no batch", 1, server.requestCount - 1)
        // Next day: yesterday is sealed and sent, today is not in the batch.
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 86_400_000
        e.onForeground()
        server.enqueue(config()) // a day later the config is refreshed first
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take()
        val days = JSONObject(gunzip(take())).getJSONArray("items").let { a -> (0 until a.length()).map { a.getJSONObject(it).getString("day") } }
        assertEquals(listOf("2026-11-15"), days)
        assertEquals("the release interval is the server's", 3600L, e.state.value.config?.nextAfterSec)
    }

    @Test
    fun `dev sends today before the day ends, keeps counting, and sends it again next round`() {
        val lines = mutableListOf<String>()
        val dev = StatsDevMode.forChannel("dev", "120")!!
        assertEquals(120L, dev.minIntervalSec)
        val e = todayOnly(dev, log = { lines += it })
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take()
        val first = JSONObject(gunzip(take())).getJSONArray("items").getJSONObject(0)
        assertEquals("2026-11-15", first.getString("day"))
        assertEquals(200, first.getInt("fg_sec"))
        assertTrue("today stays in the counter, not the queue", e.state.value.queue.isEmpty())
        assertEquals(200, e.state.value.acc?.fgSec)

        // 120 s later (not 3600) the next round is due, with the larger count.
        assertFalse(e.isDue())
        clock.nowMs += 120_000
        assertTrue(e.isDue())
        e.onForeground()
        e.onBackground(100)
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(300, JSONObject(gunzip(take())).getJSONArray("items").getJSONObject(0).getInt("fg_sec"))

        // The log names the steps and never the token or install id.
        assertTrue(lines.toString(), lines.any { it.startsWith("POST /v1/batch days=2026-11-15 channel=${env.channel} payload=") && it.contains(" -> 200 accepted=") })
        assertTrue(lines.toString(), lines.any { it.startsWith("POST /v1/register sig_fp=${env.sigFp} -> 200") })
        val id = e.state.value.installId!!
        assertTrue(lines.none { it.contains("tok-1") || it.contains(id) })
    }

    @Test
    fun `the dev interval has a floor and an unset value falls back to the server's`() {
        assertEquals(60L, StatsDevMode.forChannel("dev", "5")!!.minIntervalSec)
        assertNull(StatsDevMode.forChannel("dev", "")!!.minIntervalSec)
        assertNull(StatsDevMode.forChannel("dev", "abc")!!.minIntervalSec)
    }

    private fun json(code: Int, body: String, vararg headers: Pair<String, String>) =
        MockResponse().setResponseCode(code).setBody(body).also { r -> headers.forEach { r.setHeader(it.first, it.second) } }

    private fun config(enabled: Boolean = true, consent: Boolean = false) =
        json(200, """{"enabled":$enabled,"consent_required":$consent,"min_ver":"1.0.0","next_after":3600,"max_batch":7,"pow_bits":4,"schema":3}""")

    private fun registered(exp: Long = clock.nowMs / 1000 + 30 * 86400) = json(200, """{"token":"tok-1","exp":$exp,"trust":"unknown"}""")

    private fun accepted(vararg days: String) =
        json(200, """{"accepted":[${days.joinToString(",") { "\"$it\"" }}],"rejected":[],"next_after":3600}""")

    private fun take(): RecordedRequest =
        server.takeRequest(5, java.util.concurrent.TimeUnit.SECONDS) ?: throw AssertionError("expected a request")

    private fun gunzip(r: RecordedRequest): String = GZIPInputStream(r.body.inputStream()).readBytes().toString(Charsets.UTF_8)

    /** A configured engine past the notice, with yesterday counted. */
    private fun readyWithYesterday(): StatsEngine {
        val e = engine()
        clock.local = LocalDate.of(2026, 11, 14)
        e.onForeground()
        e.onChatCreated()
        e.onChatTurn("chat-a")
        e.onChatTurn("chat-a")
        e.onChatTurn("chat-b")
        e.onBackground(125)
        clock.local = LocalDate.of(2026, 11, 15)
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        take()
        e.acknowledgeNotice()
        return e
    }

    // ---------------------------------------------------------------- the happy path

    @Test
    fun `register with a valid PoW, then a signed gzip batch of the sealed day`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-14"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())

        val reg = take()
        assertEquals("/v1/register", reg.path)
        assertEquals("Minis/1.16.0 (android)", reg.getHeader("User-Agent"))
        val rb = JSONObject(reg.body.readUtf8())
        assertEquals("android", rb.getString("platform"))
        assertEquals(env.sigFp, rb.getString("sig_fp"))
        val pow = rb.getJSONObject("pow")
        assertEquals("2026-11-15", pow.getString("day"))
        assertTrue(StatsCrypto.powValid(rb.getString("install_id"), pow.getString("day"), pow.getString("nonce"), 4))

        val batch = take()
        assertEquals("/v1/batch", batch.path)
        assertEquals("Bearer tok-1", batch.getHeader("Authorization"))
        assertEquals("gzip", batch.getHeader("Content-Encoding"))
        assertEquals("Minis/1.16.0 (android)", batch.getHeader("User-Agent"))
        assertEquals("1.16.0", batch.getHeader("X-Minis-Ver"))
        assertEquals("android", batch.getHeader("X-Minis-Platform"))
        val body = gunzip(batch)
        val ts = batch.getHeader("X-Minis-Ts")!!
        val nonce = batch.getHeader("X-Minis-Nonce")!!
        assertTrue(Regex("^\\d{10}$").matches(ts))
        assertTrue(Regex("^[0-9a-f]{32}$").matches(nonce))
        assertEquals(StatsCrypto.batchSignature(versionKey, ts.toLong(), nonce, body.toByteArray()), batch.getHeader("X-Minis-Sig"))
        val item = JSONObject(body).getJSONArray("items").getJSONObject(0)
        assertEquals("2026-11-14", item.getString("day"))
        assertEquals(1, item.getInt("sessions"))
        assertEquals(125, item.getInt("fg_sec"))
        assertEquals(1, item.getInt("chats_created"))
        assertEquals(3, item.getInt("chat_turns"))
        assertEquals("two distinct chats", 2, item.getInt("active_chats"))
        assertFalse("no chat id leaves the device", body.contains("chat-a"))

        assertTrue(e.state.value.queue.isEmpty())
        assertNotNull(e.state.value.installId)
        assertEquals(0, e.state.value.failures)
        assertFalse("the next round waits next_after", e.isDue())
    }

    @Test
    fun `where consent is required nothing is sent or counted before it is given`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config(consent = true))
        assertEquals(StatsEngine.Outcome.NOT_ALLOWED, e.sync())
        assertEquals("only the config request", 1, server.requestCount)
        assertTrue("counts from before the consent rule are dropped", e.state.value.queue.isEmpty() && e.state.value.acc == null)
        e.onForeground()
        assertNull("not counting without consent", e.state.value.acc)
        assertNull("no install id without consent", e.state.value.installId)

        e.answerConsent(false)
        assertEquals(false, e.state.value.userEnabled)
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        e.answerConsent(true)
        e.onForeground()
        assertEquals(1, e.state.value.acc?.sessions)
    }

    @Test
    fun `consent required stays required after the server stops saying so`() {
        val e = engine()
        server.enqueue(config(consent = true))
        e.ensureConfig()
        server.enqueue(config(consent = false))
        e.ensureConfig(force = true)
        assertTrue(e.state.value.consentRequired)
    }

    @Test
    fun `the server switch off sends nothing and keeps the queue`() {
        val e = readyWithYesterday()
        server.enqueue(config(enabled = false))
        e.ensureConfig(force = true)
        take()
        assertEquals(StatsEngine.Outcome.SERVER_DISABLED, e.sync())
        assertEquals("config twice, no register, no batch", 2, server.requestCount)
        assertEquals(1, e.state.value.queue.size)
    }

    // ---------------------------------------------------------------- error paths

    @Test
    fun `bad_ts - the clock is corrected from server_time and the batch is sent once more`() {
        val e = readyWithYesterday()
        val serverTime = clock.nowMs / 1000 + 900
        server.enqueue(registered())
        server.enqueue(json(400, """{"error":"bad_ts","server_time":$serverTime}"""))
        server.enqueue(accepted("2026-11-14"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take()
        val first = take()
        val second = take()
        assertEquals((clock.nowMs / 1000).toString(), first.getHeader("X-Minis-Ts"))
        assertEquals(serverTime.toString(), second.getHeader("X-Minis-Ts"))
        assertEquals(900, e.state.value.clockOffsetSec)
    }

    @Test
    fun `401 clears the token, registers again and resends once`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(json(401, """{"error":"unauthorized"}"""))
        server.enqueue(json(200, """{"token":"tok-2","exp":${clock.nowMs / 1000 + 86400},"trust":"unknown"}"""))
        server.enqueue(accepted("2026-11-14"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        val paths = (1..4).map { take().path }
        assertEquals(listOf("/v1/register", "/v1/batch", "/v1/register", "/v1/batch"), paths)
        assertEquals("tok-2", e.state.value.token)
    }

    @Test
    fun `410 - a tombstone resets the identity and drops the old queue`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(json(410, """{"error":"gone"}"""))
        assertEquals(StatsEngine.Outcome.IDENTITY_RESET, e.sync())
        assertNull(e.state.value.installId)
        assertNull(e.state.value.token)
        assertTrue(e.state.value.queue.isEmpty())
    }

    @Test
    fun `503 with Retry-After backs off that long and keeps the queue`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(json(503, """{"error":"internal"}""", "Retry-After" to "120"))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertEquals(clock.nowMs + 120_000, e.state.value.retryAtMs)
        assertEquals(1, e.state.value.failures)
        assertEquals(1, e.state.value.queue.size)
        assertFalse(e.isDue())
    }

    @Test
    fun `a network failure backs off with full jitter`() {
        val e = readyWithYesterday()
        server.shutdown()
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        val wait = e.state.value.retryAtMs - clock.nowMs
        assertTrue("first failure waits 2 h +-10 %: $wait", wait in 6_480_000..7_920_000)
        assertEquals(1, e.state.value.queue.size)
    }

    @Test
    fun `consecutive failures wait 2 h then 3 h then 4 h, success goes back to the hourly round`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        val hour = 3_600_000L
        for ((i, h) in listOf(2L, 3L, 4L).withIndex()) {
            server.enqueue(json(503, "{}"))
            assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
            val wait = e.state.value.retryAtMs - clock.nowMs
            assertTrue("failure ${i + 1}: $wait", wait in (h * hour * 9 / 10)..(h * hour * 11 / 10))
            assertFalse(e.isDue())
            clock.nowMs = e.state.value.retryAtMs
        }
        server.enqueue(accepted("2026-11-14"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(0, e.state.value.failures)
        assertEquals(0, e.state.value.retryAtMs)
        assertFalse("an hour must pass", e.isDue())
        clock.nowMs += 3_599_000
        assertFalse(e.isDue())
        clock.nowMs += 1_000
        assertTrue(e.isDue())
    }

    @Test
    fun `without a server value the round is hourly`() {
        val e = engine()
        e.onForeground()
        assertTrue("never attempted: due now", e.isDue())
        server.enqueue(json(200, """{"enabled":true,"consent_required":false}"""))
        e.ensureConfig()
        e.acknowledgeNotice()
        server.enqueue(registered()) // the first day of counting registers
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertEquals(3600L, e.state.value.config?.nextAfterSec)
        clock.nowMs += 3_600_000
        assertTrue(e.isDue())
    }

    @Test
    fun `another 400 drops that batch`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(json(400, """{"error":"bad_items"}"""))
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertTrue(e.state.value.queue.isEmpty())
    }

    @Test
    fun `403 stops the round and keeps the queue`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(json(403, """{"error":"blocked"}"""))
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertEquals(1, e.state.value.queue.size)
    }

    // ---------------------------------------------------------------- user choices

    @Test
    fun `switching off clears the queue and the day and sends no usage data`() {
        val e = readyWithYesterday()
        e.onForeground()
        e.setEnabled(false)
        assertTrue(e.state.value.queue.isEmpty())
        assertNull(e.state.value.acc)
        // [FEAT-261115-14] The one thing that still goes out is the opt-out
        // record (StatsOptOutTest); here it is refused, and then nothing.
        server.enqueue(registered())
        server.enqueue(json(403, """{"error":"blocked"}"""))
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertEquals("/v1/register", take().path)
        val body = gunzip(take())
        assertFalse("no usage field leaves the device", listOf("sessions", "fg_sec", "chat_turns", "crashes", "os", "locale").any { body.contains(it) })
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals("config, register, the opt-out record - and no more", 3, server.requestCount)
        e.onForeground()
        assertNull("nothing counted while off", e.state.value.acc)
    }

    @Test
    fun `delete calls DELETE v1 me with the token, then forgets the identity and switches off`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-14"))
        e.sync()
        take()
        take()
        server.enqueue(MockResponse().setResponseCode(204))
        assertTrue(e.deleteServerData())
        val del = take()
        assertEquals("DELETE", del.method)
        assertEquals("/v1/me", del.path)
        assertEquals("Bearer tok-1", del.getHeader("Authorization"))
        assertNull(e.state.value.installId)
        assertEquals(false, e.state.value.userEnabled)
    }

    @Test
    fun `delete works while the server switch is off`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-14"))
        e.sync()
        take()
        take()
        server.enqueue(config(enabled = false))
        e.ensureConfig(force = true)
        take()
        server.enqueue(MockResponse().setResponseCode(204))
        assertTrue(e.deleteServerData())
        assertEquals("/v1/me", take().path)
    }

    @Test
    fun `delete with nothing registered needs no request`() {
        val e = readyWithYesterday()
        val before = server.requestCount
        assertTrue(e.deleteServerData())
        assertEquals(before, server.requestCount)
        assertEquals(false, e.state.value.userEnabled)
    }

    @Test
    fun `a delete the server cannot answer changes nothing locally`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-14"))
        e.sync()
        server.enqueue(json(503, "{}"))
        val id = e.state.value.installId
        assertFalse(e.deleteServerData())
        assertEquals(id, e.state.value.installId)
        assertNotEquals(false, e.state.value.userEnabled)
    }

    @Test
    fun `reset identity - a new install id at the next registration, the old queue is gone`() {
        val e = readyWithYesterday()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-14"))
        e.sync()
        val old = e.state.value.installId
        e.resetIdentity()
        assertNull(e.state.value.installId)
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 86_400_000
        e.onForeground()
        clock.local = LocalDate.of(2026, 11, 17)
        clock.nowMs += 86_400_000
        server.enqueue(config())
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-16"))
        e.sync()
        assertNotNull(e.state.value.installId)
        assertNotEquals(old, e.state.value.installId)
    }

    // ---------------------------------------------------------------- crashes and persistence

    @Test
    fun `clean-exit marker - a process that ended in the foreground counts one crash, a handled crash is not counted twice`() {
        val store = StatsStore(dir)
        engine(store).onForeground()
        engine(store).onProcessStart()
        assertEquals(1, StatsStore(dir).load().acc?.crashes)

        val e = engine(store)
        e.onForeground()
        e.onCrash()
        engine(store).onProcessStart()
        assertEquals(2, StatsStore(dir).load().acc?.crashes)

        val e3 = engine(store)
        e3.onForeground()
        e3.onBackground(10)
        engine(store).onProcessStart()
        assertEquals("a clean background is not a crash", 2, StatsStore(dir).load().acc?.crashes)
    }

    @Test
    fun `everything is saved and read back by a new instance`() {
        val e = readyWithYesterday()
        e.onForeground()
        val reread = StatsStore(dir).load()
        assertEquals(e.state.value, reread)
        assertEquals(1, reread.queue.size)
    }

    @Test
    fun `a draft's turn follows it to its saved id`() {
        val e = engine()
        e.onChatTurn("__new__x")
        e.onChatRenamed("__new__x", "real-1")
        e.onChatTurn("real-1")
        assertEquals(1, e.state.value.acc?.chatKeys?.size)
        assertEquals(2, e.state.value.acc?.chatTurns)
    }

    @Test
    fun `the queue keeps 14 days across long absences`() {
        val e = engine()
        for (d in 1..16) {
            clock.local = LocalDate.of(2026, 11, d)
            e.onForeground()
        }
        clock.local = LocalDate.of(2026, 11, 17)
        e.onForeground()
        assertEquals(14, e.state.value.queue.size)
        assertEquals("2026-11-03", e.state.value.queue.first().day)
    }

    @Test
    fun `the preview is the next batch as JSON`() {
        val e = readyWithYesterday()
        val preview = JSONObject(e.previewJson())
        assertEquals(3, preview.getInt("v"))
        assertEquals("2026-11-14", preview.getJSONArray("items").getJSONObject(0).getString("day"))
        assertEquals(0, server.requestCount - 1)
    }

    // ---------------------------------------------------------------- FIX-261115-10

    @Test
    fun `a state file that cannot be written does not throw and the state stays in memory`() {
        // The directory's place is taken by a file, so every write fails.
        val blocked = File(dir, "blocked").apply { writeText("x") }
        val lines = mutableListOf<String>()
        val e = engine(store = StatsStore(File(blocked, "stats")), log = { lines += it })
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onChatTurn("chat-a")
        assertEquals(2, e.state.value.acc?.chatTurns)
        assertEquals("the failure is logged once", 1, lines.count { "could not be written" in it })
        assertFalse(StatsStore(File(blocked, "stats")).save(StatsState()))
    }

    @Test
    fun `a choice in Settings answers the notice - switching off does not bring the banner back`() {
        val e = engine()
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        assertTrue(e.noticePending())
        e.setEnabled(false)
        assertFalse(e.noticePending())
        e.setEnabled(true)
        assertFalse(e.noticePending())
    }

    @Test
    fun `no proof-of-work solution backs off instead of searching again next round`() {
        var searches = 0
        val e = engine(solvePow = { _, _, _ -> searches++; null })
        clock.local = LocalDate.of(2026, 11, 14)
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onBackground(60)
        clock.local = LocalDate.of(2026, 11, 15)
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        take()
        e.acknowledgeNotice()
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertEquals(1, searches)
        assertEquals(1, e.state.value.failures)
        clock.nowMs += 60_000
        assertFalse("not due a minute later", e.isDue())
        assertEquals(1, e.state.value.queue.size)
    }

    @Test
    fun `a first config fetch that failed is not repeated before the back-off ends`() {
        val e = engine()
        server.enqueue(json(503, "{}"))
        assertFalse(e.ensureConfig())
        val before = server.requestCount
        assertFalse(e.ensureConfig())
        assertEquals("no second request", before, server.requestCount)
        clock.nowMs = e.state.value.retryAtMs
        server.enqueue(config())
        assertTrue(e.ensureConfig())
    }

    @Test
    fun `Retry-After is followed up to one day`() {
        assertNull(StatsLogic.retryAfterMs(null))
        assertNull(StatsLogic.retryAfterMs(0))
        assertNull(StatsLogic.retryAfterMs(-5))
        assertEquals(1_000L, StatsLogic.retryAfterMs(1))
        assertEquals(86_400_000L, StatsLogic.retryAfterMs(Long.MAX_VALUE))
        val e = engine()
        // 429, not 503: OkHttp reads a 503's Retry-After itself and fails the
        // call on a value this large, which already ends in the plain back-off.
        server.enqueue(json(429, "{}", "Retry-After" to "99999999999999999"))
        assertFalse(e.ensureConfig())
        assertEquals(clock.nowMs + 86_400_000L, e.state.value.retryAtMs)
    }
}
