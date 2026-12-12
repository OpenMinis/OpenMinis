package com.openminis.app.widget

import com.openminis.app.quota.QuotaAmounts
import com.openminis.app.quota.QuotaConfidence
import com.openminis.app.quota.QuotaPlan
import com.openminis.app.quota.QuotaPool
import com.openminis.app.quota.QuotaPoolKey
import com.openminis.app.quota.QuotaProvenance
import com.openminis.app.quota.QuotaSource
import com.openminis.app.quota.QuotaState
import com.openminis.app.quota.QuotaSubject
import com.openminis.app.quota.QuotaSubjectID
import com.openminis.app.quota.QuotaUnit
import com.openminis.app.quota.QuotaVendor
import com.openminis.app.quota.QuotaWindow
import com.openminis.app.usage.LiveInstance
import com.openminis.app.usage.UsageRow
import com.openminis.app.widget.WidgetUsageData.BalanceLevel
import com.openminis.app.widget.WidgetUsageData.Period
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import java.math.BigDecimal
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId

/**
 * [FEAT-WIDGET-V1.5-ANDROID] The usage widget's figures: token totals per
 * period and per provider, the seven day bars, and a provider's balance from
 * the quota cache.
 */
class WidgetUsageDataTest {

    private val zone = ZoneId.of("Asia/Shanghai")
    private val today = LocalDate.of(2026, 11, 14)
    private val now = today.atTime(LocalTime.of(15, 0)).atZone(zone).toInstant().toEpochMilli()

    private fun at(daysAgo: Long, hour: Int = 10) =
        today.minusDays(daysAgo).atTime(LocalTime.of(hour, 0)).atZone(zone).toInstant().toEpochMilli()

    private fun row(daysAgo: Long, tokens: Long, instance: String? = "p1", hour: Int = 10) = UsageRow(
        atMs = at(daysAgo, hour), sessionId = "s", modelId = "m", providerType = "openai",
        providerInstanceId = instance, usageJson = """{"inputTokens":$tokens,"outputTokens":0}""",
    )

    private fun figures(rows: List<UsageRow>, instance: String? = null, countFrom: Long? = null) =
        WidgetUsageData.figures(rows, now, zone, instance, countFrom)

    // ---- token usage ----

    @Test
    fun `today, the last 7 days and the last 30 days are nested totals`() {
        val f = figures(listOf(row(0, 100), row(0, 20, hour = 1), row(3, 1_000), row(6, 10_000), row(7, 50_000), row(29, 7), row(30, 999_999)))
        assertEquals(120L, f.today)
        assertEquals("days 0..6", 11_120L, f.week)
        assertEquals("days 0..29; day 30 is outside", 61_127L, f.month)
        assertEquals(120L, f.of(Period.TODAY))
        assertEquals(11_120L, f.of(Period.WEEK))
        assertEquals(61_127L, f.of(Period.MONTH))
    }

    @Test
    fun `seven day bars are oldest first with today last and zero for empty days`() {
        val f = figures(listOf(row(0, 5), row(2, 30), row(6, 700), row(7, 9_999)))
        assertEquals(listOf(700L, 0L, 0L, 0L, 30L, 0L, 5L), f.buckets7d)
    }

    @Test
    fun `no usage is seven zero bars, not an empty chart`() {
        val f = figures(emptyList())
        assertEquals(List(7) { 0L }, f.buckets7d)
        assertEquals(0L, f.today + f.week + f.month)
        // The windows before were counted and held nothing: zero, which is shown as a dash.
        assertEquals(WidgetUsageData.Figures.Previous(0, 0, 0), f.previous)
        assertEquals(WidgetUsageData.Change.None, f.change(Period.WEEK))
    }

    @Test
    fun `a provider filter counts only that provider's recorded rows`() {
        val rows = listOf(row(0, 100, "p1"), row(0, 40, "p2"), row(1, 7, "p2"), row(0, 1_000, instance = null))
        assertEquals(1_147L, figures(rows).today + figures(rows).buckets7d[5])
        assertEquals(100L, figures(rows, "p1").today)
        assertEquals(40L, figures(rows, "p2").today)
        assertEquals(47L, figures(rows, "p2").week)
        assertEquals("unknown provider: nothing, not everything", 0L, figures(rows, "gone").month)
    }

    @Test
    fun `a counting period that began this week still yields seven bars`() {
        // "Start a new period" two days ago: earlier rows are not counted and
        // the report's series is only three days long.
        val f = figures(listOf(row(0, 5), row(1, 6), row(4, 1_000)), countFrom = at(2, hour = 0))
        assertEquals(listOf(0L, 0L, 0L, 0L, 0L, 6L, 5L), f.buckets7d)
        assertEquals(11L, f.week)
        assertEquals(11L, f.month)
    }

    @Test
    fun `rows of a deleted provider leave when the Usage page hides them`() {
        val rows = listOf(row(0, 100, "live"), row(0, 900, "deleted"))
        val live = listOf(LiveInstance("live", "openai", "Live"))
        assertEquals(1_000L, WidgetUsageData.figures(rows, now, zone, liveInstances = live).today)
        assertEquals(100L, WidgetUsageData.figures(rows, now, zone, hideRemovedInstances = true, liveInstances = live).today)
    }

    @Test
    fun `cache reads are part of the total, as on the Usage page`() {
        val r = UsageRow(
            atMs = at(0), sessionId = "s", modelId = "m", providerType = "anthropic", providerInstanceId = "p1",
            usageJson = """{"inputTokens":10,"outputTokens":5,"cacheReadTokens":1000,"cacheCreationTokens":200}""",
        )
        assertEquals(1_215L, figures(listOf(r)).today)
    }

    // ---- [FEAT-WIDGET-USAGE-POLISH-ANDROID] compared with the previous period ----

    @Test
    fun `each period is compared with the window of the same length right before it`() {
        val f = figures(
            listOf(
                row(0, 100), row(1, 80),                 // today, yesterday
                row(6, 20), row(7, 300), row(13, 100), row(14, 5_000), // 7-day edges
                row(29, 1), row(30, 2_000), row(59, 3_000), row(60, 99_999), // 30-day edges
            ),
        )
        assertEquals(100L, f.today)
        assertEquals(80L, f.previous.today)
        assertEquals("days 0..6", 200L, f.week)
        assertEquals("days 7..13", 400L, f.previous.week)
        assertEquals("days 0..29", 5_601L, f.month)
        assertEquals("days 30..59; day 60 is outside", 5_000L, f.previous.month)
        assertEquals(80L, f.previousOf(Period.TODAY))
        assertEquals(400L, f.previousOf(Period.WEEK))
        assertEquals(5_000L, f.previousOf(Period.MONTH))
    }

    @Test
    fun `the comparison is filtered to the chosen provider too`() {
        val rows = listOf(row(0, 100, "p1"), row(1, 50, "p1"), row(1, 900, "p2"), row(8, 70, "p1"), row(40, 10, "p2"))
        val p1 = figures(rows, "p1")
        assertEquals(50L, p1.previous.today)
        assertEquals(70L, p1.previous.week)
        assertEquals(0L, p1.previous.month)
        assertEquals(10L, figures(rows, "p2").previous.month)
    }

    @Test
    fun `a window the counting period does not fully cover has no comparison`() {
        val rows = listOf(row(0, 100), row(1, 80), row(8, 70), row(40, 10))
        // The period began 5 days ago: yesterday is counted in full, the week before and the month before are not.
        val f = figures(rows, countFrom = at(5, hour = 0))
        assertEquals(80L, f.previous.today)
        assertNull(f.previous.week)
        assertNull(f.previous.month)
        // Began today: not even yesterday.
        assertNull(figures(rows, countFrom = at(0, hour = 0)).previous.today)
        // Began exactly at the first midnight of the previous week: that week counts.
        assertEquals(70L, figures(rows, countFrom = at(13, hour = 0)).previous.week)
    }

    @Test
    fun `up, down and the same, as a whole percent of the previous total`() {
        val up = WidgetUsageData.change(123, 100) as WidgetUsageData.Change.Value
        assertEquals(WidgetUsageData.Direction.UP, up.direction)
        assertEquals(23, up.percent)
        assertEquals(23L, up.delta)
        val down = WidgetUsageData.change(92, 100) as WidgetUsageData.Change.Value
        assertEquals(WidgetUsageData.Direction.DOWN, down.direction)
        assertEquals(8, down.percent)
        assertEquals(-8L, down.delta)
        val same = WidgetUsageData.change(100, 100) as WidgetUsageData.Change.Value
        assertEquals(WidgetUsageData.Direction.SAME, same.direction)
        assertEquals(0, same.percent)
        val toZero = WidgetUsageData.change(0, 100) as WidgetUsageData.Change.Value
        assertEquals(100, toZero.percent)
        assertEquals(WidgetUsageData.Direction.DOWN, toZero.direction)
    }

    @Test
    fun `a previous period of zero or none has no percent - never infinity or NaN`() {
        assertEquals(WidgetUsageData.Change.None, WidgetUsageData.change(500, 0))
        assertEquals(WidgetUsageData.Change.None, WidgetUsageData.change(0, 0))
        assertEquals(WidgetUsageData.Change.None, WidgetUsageData.change(500, null))
        assertEquals(WidgetUsageData.Change.None, WidgetUsageData.Figures.EMPTY.change(Period.TODAY))
    }

    @Test
    fun `a huge rise is capped for display and says so`() {
        val v = WidgetUsageData.change(1_000_000, 10) as WidgetUsageData.Change.Value
        assertEquals(WidgetUsageData.MAX_PERCENT, v.percent)
        assertEquals(true, v.capped)
        assertEquals(999_990L, v.delta)
        val edge = WidgetUsageData.change(1_099, 100) as WidgetUsageData.Change.Value
        assertEquals(999, edge.percent)
        assertEquals(false, edge.capped)
    }

    @Test
    fun `figures need the 30 days and the 30 before them`() {
        assertEquals(60L, WidgetUsageData.DAYS_NEEDED)
    }

    // ---- [FEAT-WIDGET-USAGE-POLISH-ANDROID] the pool list ----

    @Test
    fun `DeepSeek's real shape - a balance per currency with its parts, no total and no share`() {
        fun cur(code: String, total: String, granted: String, topped: String) = QuotaPool(
            id = QuotaPoolKey.of(sub, "balance", code), subjectId = sub, kind = QuotaPool.Kind.prepaidBalance,
            unit = QuotaUnit.Currency(code), vendorLabel = "$code balance",
            amounts = QuotaAmounts(
                remaining = BigDecimal(total),
                breakdown = listOf(
                    QuotaAmounts.Part(QuotaAmounts.Role.Granted, BigDecimal(granted)),
                    QuotaAmounts.Part(QuotaAmounts.Role.ToppedUp, BigDecimal(topped)),
                ),
            ),
            verdict = QuotaPool.Verdict.allowed, provenance = prov, observedAt = now,
        )
        val st = state(cur("CNY", "28.26", "0.00", "28.26"), cur("USD", "0.00", "0.00", "0.00"))
        val lines = WidgetUsageData.poolLines(st, "p1", now)
        assertEquals(2, lines.size)
        lines.forEach {
            assertNull("no share is invented for a balance", it.fractionUsed)
            assertNull("and no total", it.total)
            assertNull(it.window)
        }
        val head = WidgetUsageData.balance(st, "p1", now)!!
        assertEquals("the funded currency is the headline", "CNY", (head.pool.unit as QuotaUnit.Currency).code)
        assertEquals(2, head.pool.amounts!!.breakdown.size)
        assertEquals(1, lines.count { WidgetUsageData.isHeadline(it, head) })
        assertEquals("USD", (lines.first { !WidgetUsageData.isHeadline(it, head) }.pool.unit as QuotaUnit.Currency).code)
    }

    @Test
    fun `windows are lines of their own, the tightest first, and the headline's can be told`() {
        val pool = QuotaPool(
            id = QuotaPoolKey.of(sub, "subscription"), subjectId = sub, kind = QuotaPool.Kind.usageWindow,
            unit = QuotaUnit.PercentOnly,
            windows = listOf(
                QuotaWindow(id = "5h", isRolling = true, reportedUsedFraction = BigDecimal("0.20"), resetsAt = now + 1_000, observedAt = now, provenance = prov),
                QuotaWindow(id = "7d", isRolling = true, reportedUsedFraction = BigDecimal("0.97"), resetsAt = now + 9_000, observedAt = now, provenance = prov),
                QuotaWindow(id = "gone", isRolling = true, reportedUsedFraction = BigDecimal("0.99"), resetsAt = now - 1, observedAt = now, provenance = prov),
            ),
            provenance = prov, observedAt = now,
        )
        val st = state(pool)
        val lines = WidgetUsageData.poolLines(st, "p1", now)
        assertEquals("a window past its reset is dropped", listOf("7d", "5h"), lines.map { it.window!!.id })
        assertEquals(BalanceLevel.DANGER, lines[0].level)
        assertEquals(BalanceLevel.NORMAL, lines[1].level)
        assertEquals(now + 9_000, lines[0].resetsAt)
        val head = WidgetUsageData.balance(st, "p1", now)!!
        assertEquals(listOf(true, false), lines.map { WidgetUsageData.isHeadline(it, head) })
    }

    @Test
    fun `a pool with a total gives used, left and its share, and rate limits are not listed`() {
        val cap = QuotaPool(
            id = QuotaPoolKey.of(sub, "cap"), subjectId = sub, kind = QuotaPool.Kind.spendCap,
            unit = QuotaUnit.Currency("USD"), amounts = QuotaAmounts(total = BigDecimal("100"), used = BigDecimal("85")),
            provenance = prov, observedAt = now,
        )
        val rate = QuotaPool(
            id = QuotaPoolKey.of(sub, "rpm"), subjectId = sub, kind = QuotaPool.Kind.rateLimit,
            unit = QuotaUnit.Requests, amounts = QuotaAmounts(total = BigDecimal("60"), remaining = BigDecimal("1")),
            provenance = prov, observedAt = now,
        )
        val line = WidgetUsageData.poolLines(state(cap, rate), "p1", now).single()
        assertEquals(0.85, line.fractionUsed!!, 0.0001)
        assertEquals(BigDecimal("15"), line.remaining)
        assertEquals(BigDecimal("85"), line.used)
        assertEquals(BigDecimal("100"), line.total)
        assertEquals(BalanceLevel.WARNING, line.level)
    }

    @Test
    fun `no cached figures is no lines`() {
        assertEquals(emptyList<WidgetUsageData.PoolLine>(), WidgetUsageData.poolLines(QuotaState(), "p1", now))
        assertEquals(emptyList<WidgetUsageData.PoolLine>(), WidgetUsageData.poolLines(state(), "p1", now))
    }

    // ---- balance level ----

    @Test
    fun `amber from 80 percent used and red from 95`() {
        assertEquals(BalanceLevel.NORMAL, WidgetUsageData.level(null))
        assertEquals(BalanceLevel.NORMAL, WidgetUsageData.level(0.0))
        assertEquals(BalanceLevel.NORMAL, WidgetUsageData.level(0.799))
        assertEquals(BalanceLevel.WARNING, WidgetUsageData.level(0.80))
        assertEquals(BalanceLevel.WARNING, WidgetUsageData.level(0.949))
        assertEquals(BalanceLevel.DANGER, WidgetUsageData.level(0.95))
        assertEquals(BalanceLevel.DANGER, WidgetUsageData.level(1.0))
    }

    // ---- balance from the quota cache ----

    private val prov = QuotaProvenance(QuotaSource.officialQuery, QuotaConfidence.documented, "test")
    // --- Items to Show [PAR-261117-01] ------------------------------------------

    private fun twoPools(): List<WidgetUsageData.PoolLine> {
        val plan = QuotaPool(
            id = QuotaPoolKey.of(sub, "subscription"), subjectId = sub, kind = QuotaPool.Kind.usageWindow,
            unit = QuotaUnit.PercentOnly,
            windows = listOf(
                QuotaWindow(id = "5h", isRolling = true, reportedUsedFraction = BigDecimal("0.20"), resetsAt = now + 1_000, observedAt = now, provenance = prov),
                QuotaWindow(id = "7d", isRolling = true, reportedUsedFraction = BigDecimal("0.50"), resetsAt = now + 9_000, observedAt = now, provenance = prov),
            ),
            provenance = prov, observedAt = now,
        )
        val model = QuotaPool(
            id = QuotaPoolKey.of(sub, "model", "fable"), subjectId = sub, kind = QuotaPool.Kind.usageWindow,
            unit = QuotaUnit.PercentOnly,
            windows = listOf(
                QuotaWindow(id = "7d", isRolling = true, reportedUsedFraction = BigDecimal("0.97"), resetsAt = now + 9_000, observedAt = now, provenance = prov),
            ),
            provenance = prov, observedAt = now,
        )
        return WidgetUsageData.poolLines(state(plan, model), "p1", now)
    }

    @Test
    fun `an item's id is its pool without the account, plus the window`() {
        val ids = twoPools().map(WidgetUsageData::itemId)
        assertEquals(listOf("model:fable/7d", "subscription/7d", "subscription/5h"), ids)
        assertTrue("the masked account key never enters a widget's preferences", ids.none { "abcd1234" in it })
    }

    @Test
    fun `chosen items come in the order chosen - unknown ids and repeats are skipped`() {
        val lines = twoPools()
        val chosen = WidgetUsageData.chosenLines(lines, listOf("subscription/5h", "gone/1d", "model:fable/7d", "subscription/5h"))
        assertEquals(listOf("subscription/5h", "model:fable/7d"), chosen.map(WidgetUsageData::itemId))
        assertEquals("nothing chosen is the automatic layout", emptyList<Any>(), WidgetUsageData.chosenLines(lines, emptyList()))
        assertEquals("nothing chosen that the account still has, too", emptyList<Any>(), WidgetUsageData.chosenLines(lines, listOf("gone/1d")))
    }

    @Test
    fun `a tap adds an item at the end or takes it out, eight at most`() {
        assertEquals(listOf("a", "b"), WidgetUsageData.toggledItem(listOf("a"), "b"))
        assertEquals(listOf("b"), WidgetUsageData.toggledItem(listOf("a", "b"), "a"))
        val full = (1..WidgetUsageData.MAX_ITEMS).map { "i$it" }
        assertEquals(full, WidgetUsageData.toggledItem(full, "one-more"))
    }

    @Test
    fun `the widget draws the first chosen item as its figure and keeps the rest as rows`() {
        val updater = java.io.File("src/main/java/com/openminis/app/widget/WidgetUpdater.kt").readText()
        assertTrue(updater.contains("val chosen = WidgetUsageData.chosenLines(lines, config.items)"))
        assertTrue(updater.contains("val others = if (pick != null) chosen.drop(1) else lines.filterNot { WidgetUsageData.isHeadline(it, balance) }"))
        assertTrue(updater.contains("val level = pick?.level ?: balance.level"))
        val prefs = java.io.File("src/main/java/com/openminis/app/widget/WidgetPrefs.kt").readText()
        assertTrue(prefs.contains("usageKey(appWidgetId, \"items\")"))
        val config = java.io.File("src/main/java/com/openminis/app/widget/WidgetConfigActivity.kt").readText()
        assertTrue(config.contains("R.string.widget_usage_items"))
        assertTrue("another provider's items are dropped",
            config.contains("items = if (p.id == config.instanceId) config.items else emptyList()"))
    }

    private val sub = QuotaSubjectID(QuotaVendor.deepSeek, "abcd1234abcd1234")

    private fun state(vararg pools: QuotaPool, plan: QuotaPlan? = null) = QuotaState(
        subjects = mapOf(sub to QuotaSubject(id = sub, instanceIds = setOf("p1"), plan = plan)),
        pools = pools.associateBy { it.id },
        instanceSubjects = mapOf("p1" to sub),
    )

    private fun window(used: String, observedAt: Long = now, resetsAt: Long? = now + 3_600_000) = QuotaPool(
        id = QuotaPoolKey.of(sub, "subscription"), subjectId = sub, kind = QuotaPool.Kind.usageWindow,
        unit = QuotaUnit.PercentOnly,
        windows = listOf(
            QuotaWindow(
                id = "5h", isRolling = true, reportedUsedFraction = BigDecimal(used),
                resetsAt = resetsAt, observedAt = observedAt, provenance = prov,
            ),
        ),
        provenance = prov, observedAt = observedAt,
    )

    private fun prepaid(amount: String, observedAt: Long = now) = QuotaPool(
        id = QuotaPoolKey.of(sub, "balance", "CNY"), subjectId = sub, kind = QuotaPool.Kind.prepaidBalance,
        unit = QuotaUnit.Currency("CNY"), amounts = QuotaAmounts(remaining = BigDecimal(amount)),
        verdict = QuotaPool.Verdict.allowed, provenance = prov, observedAt = observedAt,
    )

    @Test
    fun `a usage window gives a share, its reset time and its plan`() {
        val b = WidgetUsageData.balance(state(window("0.42"), plan = QuotaPlan("pro", "Pro")), "p1", now)
        assertNotNull(b)
        assertEquals(0.42, b!!.fractionUsed!!, 0.0001)
        assertEquals(BalanceLevel.NORMAL, b.level)
        assertEquals("Pro", b.planName)
        assertEquals(now + 3_600_000, b.resetsAt)
        assertEquals(now, b.capturedAt)
    }

    @Test
    fun `the level follows the share`() {
        assertEquals(BalanceLevel.WARNING, WidgetUsageData.balance(state(window("0.85")), "p1", now)!!.level)
        assertEquals(BalanceLevel.DANGER, WidgetUsageData.balance(state(window("0.97")), "p1", now)!!.level)
    }

    @Test
    fun `a prepaid balance has an amount and no share`() {
        val b = WidgetUsageData.balance(state(prepaid("12.30")), "p1", now)!!
        assertNull("no bar for a balance nothing measures", b.fractionUsed)
        assertEquals(BalanceLevel.NORMAL, b.level)
        assertEquals(BigDecimal("12.30"), WidgetUsageData.remaining(b))
        assertNull(b.planName)
    }

    @Test
    fun `a prepaid balance at zero is danger although it has no share`() {
        val b = WidgetUsageData.balance(state(prepaid("0")), "p1", now)!!
        assertNull(b.fractionUsed)
        assertEquals(BalanceLevel.DANGER, b.level)
    }

    @Test
    fun `figures the app would call expired are still shown, with their capture time`() {
        val dayOld = now - 26 * 3_600_000L
        val b = WidgetUsageData.balance(state(prepaid("5", observedAt = dayOld)), "p1", now)
        assertNotNull("the widget cannot refresh, so it keeps the last figures", b)
        assertEquals(dayOld, b!!.capturedAt)
    }

    @Test
    fun `a window whose reset time has passed is dropped`() {
        val old = now - 6 * 3_600_000L
        assertNull(WidgetUsageData.balance(state(window("0.9", observedAt = old, resetsAt = now - 1)), "p1", now))
    }

    @Test
    fun `a provider with no cached figures has no balance`() {
        assertNull(WidgetUsageData.balance(QuotaState(), "p1", now))
        assertNull(WidgetUsageData.balance(state(), "p1", now))
        assertNull(WidgetUsageData.balance(state(prepaid("5")), "other", now))
    }

    // ---- stored choice ----

    @Test
    fun `an unknown period key is today`() {
        assertEquals(Period.TODAY, Period.fromKey(null))
        assertEquals(Period.TODAY, Period.fromKey("year"))
        assertEquals(Period.MONTH, Period.fromKey("month"))
    }
}
