package com.openminis.app.usage

import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant
import java.time.ZoneId

/**
 * [FEAT-261031-03, GH #449] "Start a new period" and "Hide deleted
 * providers" on the Usage page. Both only narrow what the report counts;
 * nothing is deleted, and clearing them counts every row again.
 */
class UsageCountingTest {

    private val zone = ZoneId.of("Asia/Shanghai")
    private fun ms(s: String) = Instant.parse(s).toEpochMilli()
    private val now = ms("2026-10-31T12:00:00Z")

    private fun row(at: String, instance: String?, input: Long) = UsageRow(
        atMs = ms(at),
        sessionId = "s1",
        modelId = "deepseek-v4-flash",
        providerType = "openAI",
        providerInstanceId = instance,
        usageJson = """{"inputTokens":$input,"outputTokens":0}""",
    )

    private val rows = listOf(
        row("2026-10-20T02:00:00Z", "live", 100),
        row("2026-10-30T02:00:00Z", "live", 10),
        row("2026-10-31T03:00:00Z", "gone", 1),
        row("2026-10-31T04:00:00Z", null, 1000),
    )

    private fun report(range: UsageRange, countFrom: Long? = null, hideRemoved: Boolean = false) =
        UsageReportBuilder.build(
            rows,
            UsageQuery(
                range = range,
                zone = zone,
                nowMs = now,
                liveInstances = listOf(LiveInstance("live", "openAI", "DeepSeek")),
                countFromMs = countFrom,
                hideRemovedInstances = hideRemoved,
            ),
        )

    @Test
    fun `without a period everything is counted`() {
        assertEquals(1111L, report(UsageRange.ALL).totals.tokens.total)
    }

    @Test
    fun `a new period leaves out every row before it, in every range`() {
        val from = ms("2026-10-30T00:00:00Z")
        assertEquals(1011L, report(UsageRange.ALL, from).totals.tokens.total)
        assertEquals(1011L, report(UsageRange.LAST_30_DAYS, from).totals.tokens.total)
        assertEquals(1011L, report(UsageRange.LAST_7_DAYS, from).totals.tokens.total)
    }

    @Test
    fun `a period that began inside the range starts the range on its day`() {
        val from = ms("2026-10-30T00:00:00Z") // 08:00 on 30 Oct in Shanghai
        val r = report(UsageRange.LAST_30_DAYS, from)
        assertEquals(java.time.LocalDate.of(2026, 10, 30).atStartOfDay(zone).toInstant().toEpochMilli(), r.rangeStartMs)
        assertEquals(2, r.calendarDays)
        assertEquals(2, r.series.size)
    }

    @Test
    fun `a period older than the range changes nothing about the range`() {
        val r = report(UsageRange.LAST_7_DAYS, ms("2026-01-01T00:00:00Z"))
        assertEquals(7, r.calendarDays)
        assertEquals(1011L, r.totals.tokens.total)
    }

    @Test
    fun `hiding deleted providers drops only rows of instances that are gone`() {
        // The row with no recorded instance stays: it is not known to be deleted.
        assertEquals(1110L, report(UsageRange.ALL, hideRemoved = true).totals.tokens.total)
    }

    @Test
    fun `the loader reads nothing older than the period`() {
        val q = UsageQuery(UsageRange.LAST_30_DAYS, zone, now, countFromMs = ms("2026-10-30T00:00:00Z"))
        assertEquals(ms("2026-10-30T00:00:00Z"), UsageReportLoader.sinceMs(q))
        assertEquals(ms("2026-10-30T00:00:00Z"), UsageReportLoader.sinceMs(q.copy(range = UsageRange.ALL)))
        assertEquals(0L, UsageReportLoader.sinceMs(q.copy(range = UsageRange.ALL, countFromMs = null)))
    }
}
