package com.openminis.app.stats

import java.io.File
import java.nio.file.Files
import java.time.Instant
import java.time.LocalDate
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream
import kotlin.concurrent.thread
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
 * [FIX-261115-17] The upload state machine under audit: nothing is sent
 * without a change, one round at a time, every retry bounded, and a round on
 * the network cannot write over a choice made meanwhile. Offline, against a
 * mock server.
 */
class StatsUploadAuditTest {

    private class FakeClock(var nowMs: Long, var local: LocalDate) : StatsClock {
        override fun nowMs() = nowMs
        override fun localToday() = local
    }

    private lateinit var server: MockWebServer
    private lateinit var dir: File
    private val clock = FakeClock(Instant.parse("2026-11-15T12:00:00Z").toEpochMilli(), LocalDate.of(2026, 11, 15))
    private val versionKey = StatsCrypto.deriveVersionKey("test-master-key", "android", "1.16.0")
    private val env = StatsEnvironment("1.16.0", "Android 15", "dev", "zh-CN", "ab".repeat(32))
    private val devMode = StatsDevMode.forChannel("dev", "120")

    @Before
    fun setUp() {
        server = MockWebServer()
        (server.dispatcher as okhttp3.mockwebserver.QueueDispatcher).setFailFast(MockResponse().setResponseCode(599))
        server.start()
        dir = Files.createTempDirectory("stats-audit-test").toFile()
    }

    @After
    fun tearDown() {
        server.shutdown()
        dir.deleteRecursively()
    }

    private fun engine(dev: StatsDevMode? = devMode, random: java.util.Random = java.util.Random(7)) = StatsEngine(
        versionKey = versionKey,
        store = StatsStore(dir),
        client = StatsClient(server.url("/").toString().trimEnd('/'), env.appVer),
        env = { env },
        clock = clock,
        random = random,
        dev = dev,
    )

    private fun json(code: Int, body: String) = MockResponse().setResponseCode(code).setBody(body)
    private fun config() = json(200, """{"enabled":true,"consent_required":false,"min_ver":"1.0.0","next_after":3600,"max_batch":7,"pow_bits":4,"schema":3}""")
    private fun registered(token: String = "tok-1") = json(200, """{"token":"$token","exp":${clock.nowMs / 1000 + 30 * 86400},"trust":"unknown"}""")
    private fun accepted(vararg days: String) = json(200, """{"accepted":[${days.joinToString(",") { "\"$it\"" }}],"rejected":[],"next_after":3600}""")
    private fun take(): RecordedRequest = server.takeRequest(5, TimeUnit.SECONDS) ?: throw AssertionError("expected a request")
    private fun items(r: RecordedRequest) = JSONObject(GZIPInputStream(r.body.inputStream()).readBytes().toString(Charsets.UTF_8)).getJSONArray("items")

    /** The daily config refresh, queued when the next round will ask for it. */
    private fun configIfStale(e: StatsEngine) {
        val fetched = e.state.value.config?.fetchedAtMs ?: return
        if (clock.nowMs - fetched >= StatsProtocol.CONFIG_MAX_AGE_MS) server.enqueue(config())
    }

    /** Config known, notice dealt with, today counted (one session, one turn, 200 s). */
    private fun counting(dev: StatsDevMode? = devMode): StatsEngine {
        val e = engine(dev)
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        take()
        e.acknowledgeNotice()
        e.onForeground()
        e.onChatTurn("chat-a")
        e.onBackground(200)
        return e
    }

    /** [counting], registered, and today's snapshot accepted once. */
    private fun sentOnce(): StatsEngine {
        val e = counting()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        take(); take()
        return e
    }

    // ------------------------------------------------------------ change gate

    @Test
    fun `the same snapshot is never sent twice, however often a round is asked for`() {
        val e = sentOnce()
        val before = server.requestCount
        repeat(6) {
            clock.nowMs += 3600_000
            assertTrue(e.isDue())
            assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
            assertFalse("the check is this interval's round; it is not repeated a minute later", e.isDue())
        }
        assertEquals("no register, no batch, no config", before, server.requestCount)
        assertEquals(1, e.state.value.acked.size)
    }

    @Test
    fun `a change before the interval waits, and the changes of an interval go as one batch`() {
        val e = sentOnce()
        val before = server.requestCount
        clock.nowMs += 30_000
        e.onForeground()
        e.onChatTurn("chat-b")
        e.onBackground(30)
        assertFalse("changed, but not yet due", e.isDue())
        clock.nowMs += 30_000
        e.onForeground()
        e.onChatCreated()
        e.onBackground(30)
        assertFalse(e.isDue())
        assertEquals(before, server.requestCount)
        clock.nowMs += 60_000
        assertTrue(e.isDue())
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        val sent = items(take())
        assertEquals("one batch for everything since the last one", before + 1, server.requestCount)
        assertEquals(1, sent.length())
        assertEquals(3, sent.getJSONObject(0).getInt("sessions"))
        assertEquals(2, sent.getJSONObject(0).getInt("chat_turns"))
        assertEquals(1, sent.getJSONObject(0).getInt("chats_created"))
        assertEquals(260, sent.getJSONObject(0).getInt("fg_sec"))
        // And again nothing until something changes.
        clock.nowMs += 3600_000
        assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        assertEquals(before + 1, server.requestCount)
    }

    @Test
    fun `the accepted snapshot is remembered across a restart and a day change`() {
        sentOnce()
        val before = server.requestCount
        val e = engine()
        clock.nowMs += 3600_000
        assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        assertEquals("the next process does not resend it", before, server.requestCount)
        // The day ends unchanged: the sealed day equals what was accepted as "today".
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 20 * 3600_000L
        assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        assertTrue("the delivered day leaves the queue", e.state.value.queue.isEmpty())
        assertEquals(before, server.requestCount)
    }

    @Test
    fun `the digest follows the payload, not the request - counts or environment, nothing else`() {
        val day = DayRecord("2026-11-15", sessions = 2, fgSec = 100)
        assertEquals(StatsLogic.itemDigest(day, env), StatsLogic.itemDigest(day.copy(), env))
        assertNotEquals(StatsLogic.itemDigest(day, env), StatsLogic.itemDigest(day.copy(fgSec = 101), env))
        assertNotEquals(StatsLogic.itemDigest(day, env), StatsLogic.itemDigest(day, env.copy(appVer = "1.16.1")))
        assertEquals("values past the protocol's range are the same payload", StatsLogic.itemDigest(day.copy(sessions = 1000), env),
            StatsLogic.itemDigest(day.copy(sessions = 5000), env))
        assertEquals(listOf(day.copy(fgSec = 101)), StatsLogic.changed(listOf(day.copy(fgSec = 101)), mapOf(day.day to StatsLogic.itemDigest(day, env)), env))
        assertTrue(StatsLogic.changed(listOf(day), mapOf(day.day to StatsLogic.itemDigest(day, env)), env).isEmpty())
    }

    @Test
    fun `a release build sends a sealed day once and today never`() {
        val e = counting(dev = null)
        // [FIX-261119-18] The first day registers; today itself is not sent.
        server.enqueue(registered())
        assertEquals(StatsEngine.Outcome.REGISTERED, e.sync())
        assertEquals("today is not sent: config and register, no batch", 2, server.requestCount)
        clock.local = LocalDate.of(2026, 11, 16)
        clock.nowMs += 24 * 3600_000L
        e.onForeground()
        server.enqueue(config())
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        val before = server.requestCount
        repeat(3) {
            clock.nowMs += 3600_000
            assertEquals(StatsEngine.Outcome.NOTHING_TO_SEND, e.sync())
        }
        assertEquals(before, server.requestCount)
    }

    // ------------------------------------------------------------ what counts as delivered

    @Test
    fun `only days the server names are settled - an unmentioned day stays, a rejected one goes`() {
        val e = engine(dev = null)
        for (d in 12..14) {
            clock.local = LocalDate.of(2026, 11, d)
            e.onForeground()
            e.onBackground(60)
        }
        clock.local = LocalDate.of(2026, 11, 15)
        server.enqueue(config())
        assertTrue(e.ensureConfig())
        e.acknowledgeNotice()
        server.enqueue(registered())
        server.enqueue(json(200, """{"accepted":["2026-11-12"],"rejected":[{"day":"2026-11-13","reason":"stale"}],"next_after":3600}"""))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(listOf("2026-11-14"), e.state.value.queue.map { it.day })
        assertEquals(setOf("2026-11-12", "2026-11-13"), e.state.value.acked.keys)
        // The day left over goes again next round - alone.
        take(); take(); take()
        clock.nowMs += 3600_000
        server.enqueue(accepted("2026-11-14"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        val again = items(take())
        assertEquals(1, again.length())
        assertEquals("2026-11-14", again.getJSONObject(0).getString("day"))
        assertTrue(e.state.value.queue.isEmpty())
    }

    @Test
    fun `a lost or empty answer settles nothing and backs off`() {
        for (answer in listOf(MockResponse().setResponseCode(200), MockResponse().setResponseCode(200).setBody("not json"),
                              MockResponse().setSocketPolicy(okhttp3.mockwebserver.SocketPolicy.DISCONNECT_AFTER_REQUEST))) {
            dir.deleteRecursively(); dir.mkdirs()
            val e = counting()
            server.enqueue(registered())
            server.enqueue(answer)
            assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
            assertTrue("nothing is marked as accepted", e.state.value.acked.isEmpty())
            assertNotNull("today is still counted", e.state.value.acc)
            assertEquals(1, e.state.value.failures)
            assertFalse(e.isDue())
            // The retry sends the same day again; the server keeps the larger value per day.
            clock.nowMs += 3 * 3600_000L
            server.enqueue(accepted("2026-11-15"))
            assertEquals(StatsEngine.Outcome.SENT, e.sync())
            assertEquals(0, e.state.value.failures)
        }
    }

    // ------------------------------------------------------------ one round at a time

    @Test
    fun `two triggers at once make one round`() {
        val e = counting()
        server.enqueue(registered().setHeadersDelay(700, TimeUnit.MILLISECONDS))
        server.enqueue(accepted("2026-11-15"))
        val before = server.requestCount
        val started = CountDownLatch(1)
        var first: StatsEngine.Outcome? = null
        val t = thread { started.countDown(); first = e.sync() }
        started.await()
        Thread.sleep(200)
        val others = (1..5).map { e.sync() }
        t.join(5000)
        assertEquals(StatsEngine.Outcome.SENT, first)
        assertTrue(others.toString(), others.all { it == StatsEngine.Outcome.BUSY })
        assertEquals("one register and one batch", before + 2, server.requestCount)
    }

    // ------------------------------------------------------------ a choice during a round

    @Test
    fun `switched off while the batch is on the network - the round's answer changes nothing`() {
        val e = counting()
        server.enqueue(registered())
        server.enqueue(accepted("2026-11-15").setHeadersDelay(700, TimeUnit.MILLISECONDS))
        var outcome: StatsEngine.Outcome? = null
        val t = thread { outcome = e.sync() }
        take() // register
        take() // the batch has left
        e.setEnabled(false)
        val off = e.state.value
        t.join(5000)
        assertNotNull(outcome)
        val after = e.state.value
        assertEquals("the late answer writes nothing", off, after)
        assertEquals(false, after.userEnabled)
        assertNull(after.acc)
        assertTrue(after.queue.isEmpty() && after.acked.isEmpty())
        assertNotNull("the opt-out record queued by the switch is still there", after.optOut)
        assertEquals("no back-off was put in its way", 0L, after.retryAtMs)
    }

    @Test
    fun `identifier reset while registering - the old registration's token is not kept and no batch goes out`() {
        val e = counting()
        server.enqueue(registered("tok-old").setHeadersDelay(700, TimeUnit.MILLISECONDS))
        var outcome: StatsEngine.Outcome? = null
        val t = thread { outcome = e.sync() }
        take() // register is on the network
        e.resetIdentity()
        t.join(5000)
        assertEquals(StatsEngine.Outcome.CANCELLED, outcome)
        assertNull(e.state.value.token)
        assertNull(e.state.value.installId)
        assertFalse(e.state.value.everRegistered)
        assertEquals("only config and the register", 2, server.requestCount)
    }

    @Test
    fun `a failure during a round does not delay the opt-out record of a switch-off made meanwhile`() {
        val e = counting()
        server.enqueue(registered())
        server.enqueue(MockResponse().setResponseCode(503).setHeadersDelay(700, TimeUnit.MILLISECONDS))
        val t = thread { e.sync() }
        take(); take()
        e.setEnabled(false)
        t.join(5000)
        assertEquals(0, e.state.value.failures)
        assertTrue("the record can go in the next round", e.isDue())
    }

    // ------------------------------------------------------------ bounded retries

    @Test
    fun `failures wait 2 h, 3 h, 4 h and never more than 24 h - a success goes back to the interval`() {
        val e = counting()
        server.enqueue(registered())
        val waits = mutableListOf<Double>()
        var configs = 0
        repeat(6) {
            if (clock.nowMs - e.state.value.config!!.fetchedAtMs >= StatsProtocol.CONFIG_MAX_AGE_MS) configs += 1
            configIfStale(e)
            server.enqueue(MockResponse().setResponseCode(503))
            assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
            val wait = e.state.value.retryAtMs - clock.nowMs
            waits += wait / 3600_000.0
            assertTrue("never above 24 h: ${wait / 3600_000.0}", wait <= StatsProtocol.BACKOFF_CAP_MS)
            assertFalse(e.isDue())
            clock.nowMs += wait - 1
            assertFalse("not a millisecond early", e.isDue())
            clock.nowMs += 1
            assertTrue(e.isDue())
        }
        assertTrue(waits.take(3).toString(), waits[0] in 1.8..2.2 && waits[1] in 2.7..3.3 && waits[2] in 3.6..4.4)
        assertTrue("each wait is longer than the one before", waits.zipWithNext().all { (x, y) -> y > x })
        assertEquals("one request per wait (and the daily config), no more", 2 + 6 + configs, server.requestCount)
        // Far down the row of failures the wait is the cap, never more.
        StatsStore(dir).save(e.state.value.copy(failures = 60, retryAtMs = 0, lastAttemptMs = 0))
        val late = engine()
        configIfStale(late)
        server.enqueue(MockResponse().setResponseCode(503))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, late.sync())
        val capped = late.state.value.retryAtMs - clock.nowMs
        assertTrue("${capped / 3600_000.0} h", capped <= StatsProtocol.BACKOFF_CAP_MS && capped > 21 * 3600_000L)
        StatsStore(dir).save(e.state.value)
        configIfStale(e)
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertEquals(0, e.state.value.failures)
        assertEquals(0L, e.state.value.retryAtMs)
        // The back-off survives a restart.
        e.onForeground(); e.onBackground(5)
        clock.nowMs += 200_000
        server.enqueue(MockResponse().setResponseCode(500))
        assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
        assertFalse(engine().isDue())
    }

    @Test
    fun `the spread never takes a wait past 24 h, and a moved clock cannot hold rounds back for longer`() {
        val high = object : java.util.Random() { override fun nextDouble() = 0.999999 }
        val low = object : java.util.Random() { override fun nextDouble() = 0.0 }
        for (n in 1..200) {
            assertTrue(StatsLogic.backoffMs(n, high) <= StatsProtocol.BACKOFF_CAP_MS)
            assertTrue(StatsLogic.backoffMs(n, low) >= StatsProtocol.BACKOFF_STEP_MS)
        }
        assertEquals(86_400_000L, StatsLogic.retryAfterMs(10_000_000))
        val now = clock.nowMs
        // A back-off or a last round far in the "future" (the clock was set back).
        val stuck = StatsState(retryAtMs = now + 400L * 86_400_000, lastAttemptMs = now + 400L * 86_400_000)
        assertFalse(StatsLogic.due(stuck, now, 3600_000))
        assertTrue("after the cap at the latest", StatsLogic.due(stuck.copy(retryAtMs = 0), now, 3600_000))
        assertTrue(StatsLogic.due(StatsState(retryAtMs = now + 23 * 3600_000L), now + 23 * 3600_000L, 0))
    }

    @Test
    fun `401 registers again once, bad_ts corrects once, 403 and a refused registration back off`() {
        // 401 twice: one extra register, two batches, then a wait.
        var e = counting()
        server.enqueue(registered())
        server.enqueue(MockResponse().setResponseCode(401))
        server.enqueue(registered("tok-2"))
        server.enqueue(MockResponse().setResponseCode(401))
        var before = server.requestCount
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertEquals(4, server.requestCount - before)
        assertFalse("no immediate third try", e.isDue())
        assertNotNull(e.state.value.acc)

        // bad_ts twice: one correction, two batches, then a wait.
        dir.deleteRecursively(); dir.mkdirs()
        e = counting()
        val serverTime = clock.nowMs / 1000 + 900
        server.enqueue(registered())
        repeat(2) { server.enqueue(json(400, """{"error":"bad_ts","server_time":$serverTime}""")) }
        before = server.requestCount
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertEquals(3, server.requestCount - before)
        assertFalse(e.isDue())
        assertTrue("the day is kept", e.state.value.acked.isEmpty() && e.state.value.acc != null)

        // 403: nothing is retried at once, and the next try backs off.
        dir.deleteRecursively(); dir.mkdirs()
        e = counting()
        server.enqueue(registered())
        server.enqueue(json(403, """{"error":"forbidden"}"""))
        before = server.requestCount
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        assertEquals(2, server.requestCount - before)
        clock.nowMs += 3600_000
        assertFalse("an hour is not enough after a 403", e.isDue())

        // A refused registration is not repeated every round either.
        dir.deleteRecursively(); dir.mkdirs()
        e = counting()
        server.enqueue(json(403, """{"error":"forbidden"}"""))
        assertEquals(StatsEngine.Outcome.STOPPED, e.sync())
        clock.nowMs += 3600_000
        assertFalse(e.isDue())
    }

    @Test
    fun `410 resets the identifier once per round and backs off - it cannot register in a loop`() {
        val e = counting()
        server.enqueue(registered())
        server.enqueue(MockResponse().setResponseCode(410))
        val before = server.requestCount
        assertEquals(StatsEngine.Outcome.IDENTITY_RESET, e.sync())
        assertEquals("no new registration in the same round", 2, server.requestCount - before)
        assertNull(e.state.value.installId)
        assertFalse(e.isDue())
        // Tombstoned registrations, round after round: one request each, further and further apart.
        var last = 0L
        repeat(4) {
            e.onForeground(); e.onBackground(10)
            clock.nowMs = e.state.value.retryAtMs
            val at = server.requestCount
            server.enqueue(MockResponse().setResponseCode(410))
            assertEquals(StatsEngine.Outcome.IDENTITY_RESET, e.sync())
            assertEquals(1, server.requestCount - at)
            val wait = e.state.value.retryAtMs - clock.nowMs
            assertTrue(wait > last * 0.8)
            last = wait
        }
    }

    // ------------------------------------------------------------ the opt-out record

    @Test
    fun `back on after an opt-out record went out - a new identifier, so data is taken again`() {
        val e = sentOnce()
        val oldId = e.state.value.installId
        e.setEnabled(false)
        server.enqueue(json(200, """{"accepted":["2026-11-15:optout"],"rejected":[],"next_after":3600}"""))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        assertTrue(e.state.value.optOutTried)
        assertEquals("off keeps the identifier", oldId, e.state.value.installId)
        take()
        e.setEnabled(true)
        assertNull("the opted-out identifier is not used again", e.state.value.installId)
        assertNull(e.state.value.token)
        assertFalse(e.state.value.optOutTried)
        e.onForeground()
        e.onBackground(30)
        clock.nowMs += 200_000
        server.enqueue(registered("tok-new"))
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
        val register = JSONObject(take().body.readUtf8())
        assertNotEquals(oldId, register.getString("install_id"))
        assertEquals("Bearer tok-new", take().getHeader("Authorization"))
    }

    @Test
    fun `back on before the record ever left - the identifier is kept`() {
        val e = sentOnce()
        val id = e.state.value.installId
        e.setEnabled(false)
        e.setEnabled(true)
        assertEquals(id, e.state.value.installId)
        assertNull(e.state.value.optOut)
    }

    @Test
    fun `usage data refused as opted_out while on - one reset, then it flows`() {
        val e = counting()
        server.enqueue(registered())
        server.enqueue(json(200, """{"accepted":[],"rejected":[{"day":"2026-11-15","reason":"opted_out"}],"next_after":3600}"""))
        assertEquals(StatsEngine.Outcome.IDENTITY_RESET, e.sync())
        assertNull(e.state.value.installId)
        assertEquals(true, e.state.value.userEnabled != false)
        take(); take()
        e.onForeground(); e.onBackground(20)
        clock.nowMs += 200_000
        server.enqueue(registered("tok-new"))
        server.enqueue(accepted("2026-11-15"))
        assertEquals(StatsEngine.Outcome.SENT, e.sync())
    }

    @Test
    fun `the opt-out record gets three tries in all, the first included, and off stays off`() {
        val e = sentOnce()
        e.setEnabled(false)
        val before = server.requestCount
        repeat(3) {
            server.enqueue(MockResponse().setResponseCode(503))
            assertEquals(StatsEngine.Outcome.RETRY_LATER, e.sync())
            clock.nowMs = maxOf(clock.nowMs, e.state.value.retryAtMs)
        }
        assertNull(e.state.value.optOut)
        assertEquals("three requests, no fourth", 3, server.requestCount - before)
        clock.nowMs += 48 * 3600_000L
        assertEquals(StatsEngine.Outcome.OFF, e.sync())
        assertEquals(3, server.requestCount - before)
        assertEquals("switching off again queues no second record", null, e.also { it.setEnabled(false) }.state.value.optOut)
    }

    @Test
    fun `the new fields load from an older state file and round-trip`() {
        val e = sentOnce()
        val now = e.state.value
        assertEquals(now, StatsState.fromJson(JSONObject(now.toJson().toString())))
        val old = JSONObject(now.toJson().toString()).apply { remove("epoch"); remove("acked"); remove("opt_out_tried") }
        val loaded = StatsState.fromJson(old)
        assertEquals(0, loaded.epoch)
        assertTrue(loaded.acked.isEmpty())
        assertFalse(loaded.optOutTried)
    }
}
