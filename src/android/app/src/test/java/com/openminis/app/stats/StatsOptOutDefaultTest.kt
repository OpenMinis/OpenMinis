package com.openminis.app.stats

import java.io.File
import java.nio.file.Files
import java.time.Instant
import java.time.LocalDate
import java.util.concurrent.TimeUnit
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
 * [FIX-261119-18] Opt-out means on unless switched off: the notice informs
 * and does not gate reporting where no consent is required; the first day of
 * counting registers; a day refused as "before_first" is kept and retried.
 * Offline, against a mock server, as a release build (today is never sent).
 */
class StatsOptOutDefaultTest {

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
        (server.dispatcher as okhttp3.mockwebserver.QueueDispatcher).setFailFast(MockResponse().setResponseCode(599))
        server.start()
        dir = Files.createTempDirectory("stats-optout-default-test").toFile()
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
        dev = null,
    )

    private fun json(code: Int, body: String) = MockResponse().setResponseCode(code).setBody(body)
    private fun config(consent: Boolean = false) =
        json(200, """{"enabled":true,"consent_required":$consent,"min_ver":"1.0.0","next_after":3600,"max_batch":7,"pow_bits":4,"schema":3}""")
    private fun registered() = json(200, """{"token":"tok-1","exp":${clock.nowMs / 1000 + 30 * 86400},"trust":"unknown"}""")
    private fun answer(accepted: List<String>, rejected: Map<String, String> = emptyMap()) = json(
        200,
        """{"accepted":[${accepted.joinToString(",") { "\"$it\"" }}],"rejected":[${rejected.entries.joinToString(",") { """{"day":"${it.key}","reason":"${it.value}"}""" }}],"next_after":3600}""",
    )
    private fun take(): RecordedRequest = server.takeRequest(5, TimeUnit.SECONDS) ?: throw AssertionError("expected a request")
    private fun days(r: RecordedRequest): List<String> =
        JSONObject(GZIPInputStream(r.body.inputStream()).readBytes().toString(Charsets.UTF_8)).getJSONArray("items")
            .let { a -> (0 until a.length()).map { a.getJSONObject(it).getString("day") } }

    private fun nextDay(e: StatsEngine, day: Int) {
        clock.local = LocalDate.of(2026, 11, day)
        clock.nowMs += 24 * 3600_000L
        e.onForeground()
        e.onBackground(60)
    }

    // ---------------------------------------------------------------- the notice does not gate

    @Test
    fun `no consent needed - a banner nobody tapped does not hold reporting back`() {
        val e = engine()
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onBackground(200)
        // Day 1: config, then the registration. The banner is still pending.
        server.enqueue(config())
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertEquals("/v1/config", take().path?.substringBefore('?'))
        assertEquals("/v1/register", take().path)
        assertTrue("the banner is still offered", e.noticePending())
        assertFalse(e.state.value.noticeShown)
        assertNull("no choice was made", e.state.value.userEnabled)

        // Day 2: day 1 goes out, the banner still untouched.
        nextDay(e, 16)
        server.enqueue(config())
        server.enqueue(answer(listOf("2026-11-15")))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take()
        val batch = take()
        assertEquals("/v1/batch", batch.path)
        assertEquals(listOf("2026-11-15"), days(batch))
        assertTrue(e.noticePending())
    }

    @Test
    fun `the banner's buttons only put it away - reporting is the same before and after`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        val before = e.state.value
        assertTrue(StatsLogic.reportingAllowed(before))
        e.acknowledgeNotice()
        val after = e.state.value
        assertFalse(e.noticePending())
        assertTrue(StatsLogic.reportingAllowed(after))
        assertEquals("nothing but the banner flag changed", before.copy(noticeShown = true), after)
    }

    @Test
    fun `switched off without ever touching the banner - nothing more is counted or sent but the opt-out record`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        take()
        e.setEnabled(false)
        assertNotNull("it was reporting, so the opt-out record is queued", e.state.value.optOut)
        assertFalse("a choice in Settings puts the banner away", e.noticePending())
        assertFalse(StatsLogic.reportingAllowed(e.state.value))
        e.onForeground()
        assertNull("nothing is counted while off", e.state.value.acc)
    }

    @Test
    fun `no config yet - nothing is sent, banner or not`() {
        val e = engine()
        e.onForeground()
        server.enqueue(json(503, "{}"))
        assertEquals(StatsEngine.Outcome.NO_CONFIG, e.sync())
        assertEquals("only the config request", 1, server.requestCount)
        assertNull(e.state.value.installId)
    }

    // ---------------------------------------------------------------- consent regions are unchanged

    @Test
    fun `consent required - no registration and no batch until the user agrees`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config(consent = true))
        assertEquals(StatsEngine.Outcome.NOT_ALLOWED, e.sync())
        assertEquals("only the config request", 1, server.requestCount)
        assertNull(e.state.value.installId)
        e.onForeground()
        assertNull("nothing is counted before consent", e.state.value.acc)
        assertTrue(e.noticePending())

        // Days pass with the notice unanswered: still nothing.
        nextDay(e, 16)
        server.enqueue(config(consent = true))
        assertEquals(StatsEngine.Outcome.NOT_ALLOWED, e.sync())
        assertEquals(2, server.requestCount)
        assertTrue(e.state.value.queue.isEmpty())

        // Declined: off.
        e.answerConsent(false)
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `consent required and given - it counts and registers from that day`() {
        val e = engine()
        server.enqueue(config(consent = true))
        assertTrue(e.ensureConfig())
        take()
        e.answerConsent(true)
        e.onForeground()
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertEquals("/v1/register", take().path)
    }

    // ---------------------------------------------------------------- first-day registration

    @Test
    fun `the first day registers once and sends no batch, and later empty rounds stay off the network`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config())
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        take()
        val register = take()
        assertEquals("/v1/register", register.path)
        // The proof of work names the server's day: that is the install's first day.
        assertEquals("2026-11-15", JSONObject(register.body.readUtf8()).getJSONObject("pow").getString("day"))
        assertTrue(e.state.value.everRegistered)
        assertFalse("the round counts as this interval's", e.isDue())
        val after = server.requestCount
        repeat(3) {
            clock.nowMs += 3600_000
            assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        }
        assertEquals("no register again, no batch", after, server.requestCount)
    }

    @Test
    fun `nothing counted yet - no registration`() {
        val e = engine()
        server.enqueue(config())
        assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        assertEquals("only the config request", 1, server.requestCount)
        assertNull(e.state.value.installId)
        assertFalse(StatsLogic.firstRegistrationDue(e.state.value))
    }

    @Test
    fun `a first registration that fails backs off and is tried again later`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config())
        server.enqueue(json(503, "{}"))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertFalse(e.state.value.everRegistered)
        assertFalse("backed off", e.isDue())
        clock.nowMs += 3 * 3600_000L
        assertTrue(e.isDue())
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertTrue(e.state.value.everRegistered)
        assertEquals(0, e.state.value.failures)
    }

    @Test
    fun `after an identifier reset the next counted day registers the new identifier`() {
        val e = engine()
        e.onForeground()
        server.enqueue(config())
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        val first = e.state.value.installId
        e.resetIdentity()
        assertFalse("nothing counted under the new identifier yet", StatsLogic.firstRegistrationDue(e.state.value))
        e.onForeground()
        clock.nowMs += 3600_000
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertNotNull(e.state.value.installId)
        assertFalse(first == e.state.value.installId)
    }

    // ---------------------------------------------------------------- before_first is kept

    @Test
    fun `a day refused as before_first stays queued and goes again next round`() {
        val e = engine()
        e.onForeground()
        e.onBackground(60)
        nextDay(e, 16)
        nextDay(e, 17)
        // Registered only now: 15 and 16 are before the server's first day.
        server.enqueue(config())
        server.enqueue(registered())
        server.enqueue(answer(accepted = listOf("2026-11-16"), rejected = mapOf("2026-11-15" to "before_first")))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take(); take()
        assertEquals(listOf("2026-11-15", "2026-11-16"), days(take()))
        assertEquals("the refused day is kept", listOf("2026-11-15"), e.state.value.queue.map { it.day })
        assertFalse("and not marked as answered", "2026-11-15" in e.state.value.acked)
        assertTrue("2026-11-16" in e.state.value.acked)
        assertEquals("a refusal is not a failure", 0, e.state.value.failures)

        // Next round, an hour later: it goes again, alone, and is taken.
        assertFalse(e.isDue())
        clock.nowMs += 3600_000
        assertTrue(e.isDue())
        server.enqueue(answer(accepted = listOf("2026-11-15")))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(listOf("2026-11-15"), days(take()))
        assertTrue(e.state.value.queue.isEmpty())
    }

    @Test
    fun `a day refused as before_first every time is given up once it is too old to send`() {
        val e = engine()
        e.onForeground()
        e.onBackground(60)
        nextDay(e, 16)
        server.enqueue(config())
        server.enqueue(registered())
        server.enqueue(answer(emptyList(), mapOf("2026-11-15" to "before_first")))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(listOf("2026-11-15"), e.state.value.queue.map { it.day })
        // Eight days on, the server's window no longer holds the day.
        clock.local = LocalDate.of(2026, 11, 24)
        clock.nowMs += 8 * 24 * 3600_000L
        server.enqueue(config())
        server.enqueue(answer(listOf("2026-11-16")))
        e.sync()
        assertFalse("2026-11-15" in e.state.value.queue.map { it.day })
    }

    @Test
    fun `any other rejection still settles the day`() {
        assertFalse(StatsLogic.rejectionIsFinal("before_first"))
        for (reason in listOf("stale", "future", "opted_out", "bad_item", "")) assertTrue(reason, StatsLogic.rejectionIsFinal(reason))
        val e = engine()
        e.onForeground()
        e.onBackground(60)
        nextDay(e, 16)
        server.enqueue(config())
        server.enqueue(registered())
        server.enqueue(answer(emptyList(), mapOf("2026-11-15" to "stale")))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertTrue(e.state.value.queue.isEmpty())
        assertTrue("2026-11-15" in e.state.value.acked)
    }
}
