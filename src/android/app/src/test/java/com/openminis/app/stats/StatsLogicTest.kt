package com.openminis.app.stats

import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FEAT-261115-06] Day counting, sealing, the queue and the reporting rules. */
class StatsLogicTest {

    private val on = StatsState(config = ServerConfig(), noticeShown = true)

    @Test
    fun `counts add up within a day`() {
        var s = on
        s = StatsLogic.count(s, "2026-11-15") { it.copy(sessions = it.sessions + 1) }
        s = StatsLogic.count(s, "2026-11-15") { it.copy(sessions = it.sessions + 1, fgSec = it.fgSec + 90) }
        assertEquals(Accumulator("2026-11-15", sessions = 2, fgSec = 90), s.acc)
        assertTrue(s.queue.isEmpty())
    }

    @Test
    fun `a new day seals the old one into the queue before counting the new one`() {
        var s = StatsLogic.count(on, "2026-11-14") { it.copy(sessions = 3, chatKeys = setOf("a", "b")) }
        s = StatsLogic.count(s, "2026-11-15") { it.copy(sessions = it.sessions + 1) }
        assertEquals(listOf(DayRecord("2026-11-14", sessions = 3, activeChats = 2)), s.queue)
        assertEquals(Accumulator("2026-11-15", sessions = 1), s.acc)
    }

    @Test
    fun `roll alone moves the day to the queue and clears it, and leaves an empty day out`() {
        val s = StatsLogic.roll(on.copy(acc = Accumulator("2026-11-14", chatTurns = 4)), "2026-11-15")
        assertEquals(listOf(DayRecord("2026-11-14", chatTurns = 4)), s.queue)
        assertNull(s.acc)
        assertTrue(StatsLogic.roll(on.copy(acc = Accumulator("2026-11-14")), "2026-11-15").queue.isEmpty())
        val same = on.copy(acc = Accumulator("2026-11-15", sessions = 1))
        assertEquals(same, StatsLogic.roll(same, "2026-11-15"))
    }

    @Test
    fun `a day sealed twice is added together`() {
        val q = StatsLogic.enqueue(listOf(DayRecord("2026-11-14", sessions = 2, crashes = 1)), DayRecord("2026-11-14", sessions = 1, fgSec = 30))
        assertEquals(listOf(DayRecord("2026-11-14", sessions = 3, fgSec = 30, crashes = 1)), q)
    }

    @Test
    fun `the queue keeps the latest 14 days, dropping the oldest`() {
        var q = emptyList<DayRecord>()
        for (d in 1..16) q = StatsLogic.enqueue(q, DayRecord(LocalDate.of(2026, 11, d).toString(), sessions = 1))
        assertEquals(14, q.size)
        assertEquals("2026-11-03", q.first().day)
        assertEquals("2026-11-16", q.last().day)
    }

    @Test
    fun `sendable - the server's window, oldest first, at most the batch size, clamped`() {
        val today = LocalDate.of(2026, 11, 15)
        val q = listOf("2026-11-07", "2026-11-08", "2026-11-14", "2026-11-16", "2026-11-17").map { DayRecord(it, sessions = 2000) }
        val sent = StatsLogic.sendable(q, today, 7)
        assertEquals(listOf("2026-11-08", "2026-11-14", "2026-11-16"), sent.map { it.day })
        assertEquals(1000, sent.first().sessions)
        assertEquals(1, StatsLogic.sendable(q, today, 1).size)
        assertEquals(listOf("2026-11-08", "2026-11-14", "2026-11-16", "2026-11-17"), StatsLogic.dropStale(q, today).map { it.day })
    }

    @Test
    fun `reporting needs the config, and consent where required - the notice alone holds nothing back`() {
        assertFalse(StatsLogic.reportingAllowed(on.copy(config = null)))
        assertTrue(StatsLogic.reportingAllowed(on))
        // [FIX-261119-18] Opt-out: a banner nobody tapped does not stop reporting.
        assertTrue(StatsLogic.reportingAllowed(on.copy(noticeShown = false)))
        assertFalse(StatsLogic.reportingAllowed(on.copy(noticeShown = false, config = null)))
        assertFalse(StatsLogic.reportingAllowed(on.copy(userEnabled = false)))
        assertFalse(StatsLogic.reportingAllowed(on.copy(noticeShown = false, userEnabled = false)))
        assertFalse("consent required, not given", StatsLogic.reportingAllowed(on.copy(consentRequired = true)))
        assertFalse("consent required, notice not answered", StatsLogic.reportingAllowed(on.copy(consentRequired = true, noticeShown = false)))
        assertFalse("consent required, declined", StatsLogic.reportingAllowed(on.copy(consentRequired = true, userEnabled = false)))
        assertTrue(StatsLogic.reportingAllowed(on.copy(consentRequired = true, userEnabled = true)))
        assertFalse("nothing counted without consent", StatsLogic.collecting(on.copy(consentRequired = true)))
        assertEquals(on.copy(consentRequired = true), StatsLogic.count(on.copy(consentRequired = true), "2026-11-15") { it.copy(sessions = 1) })
    }

    @Test
    fun `switching off forgets everything unsent, a new identity too`() {
        val s = on.copy(installId = "id", token = "t", tokenExpSec = 9, everRegistered = true,
            acc = Accumulator("2026-11-15", sessions = 1), queue = listOf(DayRecord("2026-11-14", sessions = 1)))
        val off = StatsLogic.disable(s)
        assertEquals(false, off.userEnabled)
        assertNull(off.acc)
        assertTrue(off.queue.isEmpty())
        val reset = StatsLogic.resetIdentity(s)
        assertNull(reset.installId)
        assertNull(reset.token)
        assertNull(reset.acc)
        assertTrue(reset.queue.isEmpty())
        assertFalse(reset.everRegistered)
    }

    @Test
    fun `back-off is linear - 2 h then 3 h then 4 h - capped at 24 h, within 10 percent`() {
        val r = java.util.Random(1)
        val hour = 3_600_000.0
        for (n in 1..30) {
            val expected = minOf(24.0, n + 1.0) * hour
            repeat(50) {
                val b = StatsLogic.backoffMs(n, r)
                assertTrue("failure $n: $b", b >= expected * 0.9 && b <= expected * 1.1)
            }
        }
        // The jitter spreads devices that failed at the same moment.
        assertTrue((1..50).map { StatsLogic.backoffMs(1, r) }.toSet().size > 40)
    }

    @Test
    fun `the locale is language and country only, never cut short`() {
        assertEquals("en-US", StatsLogic.localeTag(java.util.Locale.forLanguageTag("en-US-u-fw-mon-mu-celsius")))
        assertEquals("zh-CN", StatsLogic.localeTag(java.util.Locale.forLanguageTag("zh-Hans-CN-u-ca-chinese")))
        assertEquals("zh-TW", StatsLogic.localeTag(java.util.Locale.forLanguageTag("zh-Hant-TW")))
        assertEquals("ja", StatsLogic.localeTag(java.util.Locale.forLanguageTag("ja")))
        assertEquals("und", StatsLogic.localeTag(java.util.Locale.ROOT))
    }

    @Test
    fun `preview tiers match the server's ranges`() {
        assertEquals(listOf(0, 1, 1, 2, 2, 3, 3, 4), listOf(0, 1, 2, 3, 5, 6, 10, 11).map(StatsLogic::sessionsTier))
        assertEquals(listOf(0, 1, 1, 2, 2, 3, 3, 4), listOf(59, 60, 299, 300, 1799, 1800, 7199, 7200).map(StatsLogic::fgTier))
        assertEquals(listOf(0, 1, 2, 2, 3, 3, 4), listOf(0, 1, 2, 3, 4, 10, 11).map(StatsLogic::chatsTier))
        assertEquals(listOf(0, 1, 1, 2, 2, 3, 3, 4), listOf(0, 1, 5, 6, 20, 21, 50, 51).map(StatsLogic::turnsTier))
        assertEquals(listOf("Release", "Beta", "Dev"), listOf("release", "beta", "dev").map(StatsLogic::channelLabel))
    }

    @Test
    fun `the default interval is one hour`() {
        assertEquals(3600L, StatsProtocol.DEFAULT_NEXT_AFTER_SEC)
        assertEquals(3600L, ServerConfig().nextAfterSec)
    }

    @Test
    fun `the batch body carries counts and the environment, never a chat key`() {
        val body = StatsLogic.batchBody(
            listOf(DayRecord("2026-11-14", sessions = 5, fgSec = 1830, chatsCreated = 2, activeChats = 3, chatTurns = 14)),
            StatsEnvironment("1.16.0", "Android 15", "release", "zh-CN", "fp"),
        )
        // Key order is up to the JSON library; the signature covers the exact bytes sent.
        val o = org.json.JSONObject(body)
        assertEquals(3, o.getInt("v"))
        val item = o.getJSONArray("items").getJSONObject(0)
        val expected = mapOf(
            "day" to "2026-11-14", "sessions" to 5, "fg_sec" to 1830, "chats_created" to 2, "active_chats" to 3,
            "chat_turns" to 14, "crashes" to 0, "app_ver" to "1.16.0", "os" to "Android 15",
            "channel" to "release", "locale" to "zh-CN",
        )
        assertEquals(expected.keys, item.keys().asSequence().toSet())
        for ((k, v) in expected) assertEquals(k, v, item.get(k))
    }

    @Test
    fun `state survives a JSON round trip`() {
        val s = on.copy(installId = "id", token = "t", tokenExpSec = 5, userEnabled = true, consentRequired = true,
            acc = Accumulator("2026-11-15", 1, 2, 3, 4, 5, setOf("k1", "k2")),
            queue = listOf(DayRecord("2026-11-14", 1, 2, 3, 4, 5, 6)), lastAttemptMs = 7, retryAtMs = 8,
            failures = 2, clockOffsetSec = -30, running = true)
        assertEquals(s, StatsState.fromJson(org.json.JSONObject(s.toJson().toString())))
    }
}
