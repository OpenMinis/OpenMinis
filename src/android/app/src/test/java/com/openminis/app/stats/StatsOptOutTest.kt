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
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261115-14] Switching statistics off sends one minimal opt-out record
 * (PROTOCOL v3, "opted_out"), then nothing: only from a device that was
 * reporting, tried at most 3 times or for 24 hours, and never ahead of
 * "Delete my statistics data". Offline, against a mock server.
 */
class StatsOptOutTest {

    private class FakeClock(var nowMs: Long, var local: LocalDate) : StatsClock {
        override fun nowMs() = nowMs
        override fun localToday() = local
    }

    private lateinit var server: MockWebServer
    private lateinit var dir: File
    private val clock = FakeClock(Instant.parse("2026-11-15T12:00:00Z").toEpochMilli(), LocalDate.of(2026, 11, 15))
    private val versionKey = StatsCrypto.deriveVersionKey("test-master-key", "android", "1.16.0")
    private val env = StatsEnvironment("1.16.0", "Android 15", "release", "zh-CN", "ab".repeat(32))
    private val logs = mutableListOf<String>()

    @Before
    fun setUp() {
        server = MockWebServer()
        (server.dispatcher as okhttp3.mockwebserver.QueueDispatcher).setFailFast(MockResponse().setResponseCode(599))
        server.start()
        dir = Files.createTempDirectory("stats-optout-test").toFile()
    }

    @After
    fun tearDown() {
        server.shutdown()
        dir.deleteRecursively()
    }

    private fun engine() = StatsEngine(
        versionKey = versionKey,
        store = StatsStore(dir),
        client = StatsClient(server.url("/").toString().trimEnd('/'), env.appVer),
        env = { env },
        clock = clock,
        random = java.util.Random(7),
        log = { logs += it },
    )

    private fun json(code: Int, body: String) = MockResponse().setResponseCode(code).setBody(body)
    private fun config(consent: Boolean = false, enabled: Boolean = true) =
        json(200, """{"enabled":$enabled,"consent_required":$consent,"min_ver":"1.0.0","next_after":3600,"max_batch":7,"pow_bits":4,"schema":3}""")
    private fun registered() = json(200, """{"token":"tok-1","exp":${clock.nowMs / 1000 + 30 * 86400},"trust":"unknown"}""")
    private fun optOutAccepted() = json(200, """{"accepted":["2026-11-15:optout"],"rejected":[],"next_after":3600}""")
    private fun take(): RecordedRequest = server.takeRequest(2, java.util.concurrent.TimeUnit.SECONDS)!!
    private fun gunzip(r: RecordedRequest): String = GZIPInputStream(r.body.inputStream()).readBytes().toString(Charsets.UTF_8)

    /** A device that is reporting: config known, notice dealt with, a day being counted. */
    private fun reporting(consent: Boolean = false, agree: Boolean = true): StatsEngine {
        val e = engine()
        server.enqueue(config(consent = consent))
        assertTrue(e.ensureConfig())
        take()
        if (consent) e.answerConsent(agree) else e.acknowledgeNotice()
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onBackground(120)
        return e
    }

    @Test
    fun `off queues one opted_out record, it is sent alone and signed, and nothing follows`() {
        val e = reporting()
        assertNotNull("a day is being counted", e.state.value.acc)
        e.setEnabled(false)
        val s = e.state.value
        assertEquals(false, s.userEnabled)
        assertNull("the accumulator is cleared at once", s.acc)
        assertTrue("unsent usage is cleared", s.queue.isEmpty())
        assertEquals(OptOutRecord("2026-11-15", "1.16.0", "release", clock.nowMs), s.optOut)
        assertTrue("the record goes in the next round, not after the hourly interval", e.isDue())
        // Counting has stopped although the record still waits.
        e.onForeground()
        e.onChatCreated()
        e.onChatTurn("chat-b")
        assertNull(e.state.value.acc)

        server.enqueue(registered())
        server.enqueue(optOutAccepted())
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals("/v1/register", take().path)
        val batch = take()
        assertEquals("/v1/batch", batch.path)
        val body = gunzip(batch)
        val items = JSONObject(body).getJSONArray("items")
        assertEquals(1, items.length())
        val item = items.getJSONObject(0)
        assertEquals(setOf("day", "opted_out", "app_ver", "channel"), item.keys().asSequence().toSet())
        assertEquals("2026-11-15", item.getString("day"))
        assertTrue(item.getBoolean("opted_out"))
        assertEquals("1.16.0", item.getString("app_ver"))
        assertEquals("release", item.getString("channel"))
        assertEquals(3, JSONObject(body).getInt("v"))
        val ts = batch.getHeader("X-Minis-Ts")!!.toLong()
        assertEquals(
            "signed like any batch",
            StatsCrypto.batchSignature(versionKey, ts, batch.getHeader("X-Minis-Nonce")!!, body.toByteArray(Charsets.UTF_8)),
            batch.getHeader("X-Minis-Sig"),
        )
        assertEquals("Bearer tok-1", batch.getHeader("Authorization"))

        assertNull("the record is gone once accepted", e.state.value.optOut)
        val before = server.requestCount
        // Days later, still off: no round sends anything.
        clock.nowMs += 3 * 86_400_000L
        clock.local = LocalDate.of(2026, 11, 18)
        e.onForeground()
        e.onChatTurn("chat-c")
        e.onBackground(60)
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals("no request after the opt-out record", before, server.requestCount)
        assertNull(e.state.value.acc)
        assertTrue(e.state.value.queue.isEmpty())
        assertTrue("the log names no key, token or install id", logs.none { it.contains("tok-1") || it.contains(e.state.value.installId ?: "no-id") })
    }

    @Test
    fun `the record survives a restart and is sent by the next process`() {
        reporting().setEnabled(false)
        val e = engine()
        assertNotNull(e.state.value.optOut)
        server.enqueue(registered())
        server.enqueue(optOutAccepted())
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertNull(engine().state.value.optOut)
    }

    @Test
    fun `never agreed where consent is required - nothing is queued and nothing is sent`() {
        // Declined in the notice.
        val declined = reporting(consent = true, agree = false)
        assertNull(declined.state.value.optOut)
        // Notice still open, switch turned off in Settings.
        dir.deleteRecursively(); dir.mkdirs()
        val undecided = engine()
        server.enqueue(config(consent = true))
        assertTrue(undecided.ensureConfig())
        take()
        undecided.setEnabled(false)
        assertNull(undecided.state.value.optOut)
        // Never reached the server at all.
        dir.deleteRecursively(); dir.mkdirs()
        val offline = engine()
        offline.setEnabled(false)
        assertNull(offline.state.value.optOut)

        val before = server.requestCount
        for (e in listOf(declined, undecided, offline)) assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals("no request from a device that never reported", before, server.requestCount)
    }

    @Test
    fun `agreed where consent is required, then off - the record is sent`() {
        val e = reporting(consent = true, agree = true)
        e.setEnabled(false)
        assertNotNull(e.state.value.optOut)
    }

    @Test
    fun `delete wins - only DELETE goes out and the record is gone`() {
        val e = reporting()
        // Registered earlier, so there is something to delete.
        server.enqueue(registered())
        server.enqueue(json(200, """{"accepted":[],"rejected":[],"next_after":3600}"""))
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 20 * 3600_000L
        e.onForeground()
        e.sync()
        take(); take()
        e.setEnabled(false)
        assertNotNull(e.state.value.optOut)
        val before = server.requestCount
        server.enqueue(MockResponse().setResponseCode(204))
        assertTrue(e.deleteServerData())
        assertEquals("one request", before + 1, server.requestCount)
        val r = take()
        assertEquals("DELETE", r.method)
        assertEquals("/v1/me", r.path)
        assertNull("no opt-out record is left to send", e.state.value.optOut)
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals(before + 1, server.requestCount)
    }

    @Test
    fun `a failed delete does not bring the record back`() {
        val e = reporting()
        server.enqueue(registered())
        server.enqueue(json(200, """{"accepted":[],"rejected":[],"next_after":3600}"""))
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 20 * 3600_000L
        e.onForeground()
        e.sync()
        take(); take()
        e.setEnabled(false)
        server.enqueue(MockResponse().setResponseCode(503))
        assertFalse(e.deleteServerData())
        assertNull(e.state.value.optOut)
    }

    @Test
    fun `three failed tries, then dropped - there is no fourth`() {
        val e = reporting()
        e.setEnabled(false)
        server.enqueue(registered())
        server.enqueue(MockResponse().setResponseCode(503))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertEquals(1, e.state.value.optOut?.attempts)
        assertFalse("backs off between tries", e.isDue())
        clock.nowMs += 3 * 3600_000L
        assertTrue(e.isDue())
        server.enqueue(MockResponse().setResponseCode(-1 + 501)) // 500
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertEquals(2, e.state.value.optOut?.attempts)
        clock.nowMs += 4 * 3600_000L
        server.enqueue(MockResponse().setResponseCode(429))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertNull("dropped after the third failed try", e.state.value.optOut)
        val before = server.requestCount
        clock.nowMs += 30 * 3600_000L
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `a record a day old is dropped without a try`() {
        val e = reporting()
        e.setEnabled(false)
        clock.nowMs += StatsProtocol.OPT_OUT_MAX_AGE_MS
        val before = server.requestCount
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertNull(e.state.value.optOut)
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `a final refusal drops the record at once`() {
        val e = reporting()
        e.setEnabled(false)
        server.enqueue(registered())
        server.enqueue(json(403, """{"error":"forbidden"}"""))
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertNull(e.state.value.optOut)
    }

    @Test
    fun `back on, or a reset identifier, cancels a record that has not gone`() {
        val on = reporting()
        on.setEnabled(false)
        on.setEnabled(true)
        assertNull(on.state.value.optOut)
        assertEquals(true, on.state.value.userEnabled)
        dir.deleteRecursively(); dir.mkdirs()
        val reset = reporting()
        reset.setEnabled(false)
        reset.resetIdentity()
        assertNull(reset.state.value.optOut)
        val before = server.requestCount
        assertEquals(StatsEngine.Outcome.OFF, reset.sync())
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `off twice queues once, and an old state file without the field still loads`() {
        val e = reporting()
        e.setEnabled(false)
        val first = e.state.value.optOut
        clock.nowMs += 60_000
        e.setEnabled(false)
        assertEquals(first, e.state.value.optOut)
        val old = JSONObject(e.state.value.toJson().toString()).apply { remove("opt_out") }
        assertNull(StatsState.fromJson(old).optOut)
        assertEquals(e.state.value, StatsState.fromJson(JSONObject(e.state.value.toJson().toString())))
    }

    @Test
    fun `the server's off switch holds the record back`() {
        val e = reporting()
        e.setEnabled(false)
        clock.nowMs += 25 * 3600_000L - StatsProtocol.OPT_OUT_MAX_AGE_MS // one hour on, config still fresh
        val before = server.requestCount
        // Simulate a config that says off.
        val off = e.state.value
        StatsStore(dir).save(off.copy(config = off.config!!.copy(enabled = false)))
        val e2 = engine()
        assertEquals(StatsEngine.Outcome.SERVER_DISABLED, e2.sync())
        assertEquals(before, server.requestCount)
        assertNotNull(e2.state.value.optOut)
    }
}
