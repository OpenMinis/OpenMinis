package com.openminis.app.widget

import com.openminis.app.quota.PoolStatus
import com.openminis.app.quota.QuotaBarRules
import com.openminis.app.quota.QuotaFreshnessPolicy
import com.openminis.app.quota.QuotaHeadline
import com.openminis.app.quota.QuotaPool
import com.openminis.app.quota.QuotaState
import com.openminis.app.quota.QuotaStatus
import com.openminis.app.quota.QuotaThresholds
import com.openminis.app.usage.LiveInstance
import com.openminis.app.usage.UsageQuery
import com.openminis.app.usage.UsageRange
import com.openminis.app.usage.UsageReportBuilder
import com.openminis.app.usage.UsageRow
import java.time.ZoneId

/**
 * [FEAT-WIDGET-V1.5-ANDROID] What the "Usage & Balance" widget shows, worked
 * out apart from any view so it can be tested.
 *
 * Two sources that must not be mixed (PLAN 6.3):
 *  - token usage is Minis's own count, from `messages.token_usage`;
 *  - a balance is what the provider itself reported, from the quota cache.
 */
object WidgetUsageData {

    /** The widget's periods. Rolling windows, the same as the app's Usage page. */
    enum class Period(val key: String) {
        TODAY("today"), WEEK("week"), MONTH("month");

        companion object {
            fun fromKey(key: String?): Period = entries.firstOrNull { it.key == key } ?: TODAY
        }
    }

    /**
     * Token totals (cache reads included, the Usage page's headline figure).
     * Field names follow the shared widget spec, section 4 `usage`.
     */
    data class Figures(
        val today: Long,
        /** The last 7 local days, today included. */
        val week: Long,
        /** The last 30 local days, today included. */
        val month: Long,
        /** One value per local day, oldest first, today last. Always 7. */
        val buckets7d: List<Long>,
        /**
         * [FEAT-WIDGET-USAGE-POLISH-ANDROID] The window of the same length
         * right before each period: yesterday, the 7 days before the last 7,
         * the 30 days before the last 30. null where that window is not
         * fully counted (a counting period began inside or after it): a
         * comparison against part of a window would be made up.
         */
        val previous: Previous = Previous(),
    ) {
        data class Previous(val today: Long? = null, val week: Long? = null, val month: Long? = null)

        fun of(period: Period): Long = when (period) {
            Period.TODAY -> today
            Period.WEEK -> week
            Period.MONTH -> month
        }

        fun previousOf(period: Period): Long? = when (period) {
            Period.TODAY -> previous.today
            Period.WEEK -> previous.week
            Period.MONTH -> previous.month
        }

        fun change(period: Period): Change = change(of(period), previousOf(period))

        companion object {
            val EMPTY = Figures(0, 0, 0, List(7) { 0L })
        }
    }

    /** How a period compares with the window before it. */
    sealed class Change {
        /** Nothing to compare with: no earlier window, or it held no usage. Shown as a dash. */
        data object None : Change()

        /**
         * @param percent whole percent of the previous total, always >= 0;
         *   [direction] carries the sign. Capped at [MAX_PERCENT] for display.
         * @param delta current minus previous, signed.
         */
        data class Value(val direction: Direction, val percent: Int, val delta: Long, val capped: Boolean) : Change()
    }

    enum class Direction { UP, DOWN, SAME }

    /** Beyond this the figure says nothing more than "a lot": shown as ">999%". */
    const val MAX_PERCENT = 999

    /**
     * [FEAT-WIDGET-USAGE-POLISH-ANDROID] Current against previous. A previous
     * of zero (or none) has no percent - never infinity, never NaN.
     */
    fun change(current: Long, previous: Long?): Change {
        if (previous == null || previous <= 0L) return Change.None
        val delta = current - previous
        val exact = Math.round(Math.abs(delta).toDouble() * 100.0 / previous.toDouble())
        val direction = when {
            delta > 0 -> Direction.UP
            delta < 0 -> Direction.DOWN
            else -> Direction.SAME
        }
        return Change.Value(direction, minOf(exact, MAX_PERCENT.toLong()).toInt(), delta, capped = exact > MAX_PERCENT)
    }

    /** How many days of rows [figures] needs: the 30 days and the 30 before them. */
    const val DAYS_NEEDED = 60L

    /**
     * @param rows usage rows from at least [DAYS_NEEDED] days back.
     * @param instanceId null = every provider; otherwise only rows recorded
     *   for that provider instance. A row with no recorded instance belongs to
     *   no single provider and is left out of a filtered figure. The
     *   comparison is filtered the same way.
     * @param countFromMs, hideRemovedInstances the Usage page's own counting
     *   options, so the widget and the page agree.
     */
    fun figures(
        rows: List<UsageRow>,
        nowMs: Long,
        zone: ZoneId,
        instanceId: String? = null,
        countFromMs: Long? = null,
        hideRemovedInstances: Boolean = false,
        liveInstances: List<LiveInstance> = emptyList(),
    ): Figures {
        val scoped = if (instanceId == null) rows else rows.filter { it.providerInstanceId == instanceId }
        fun report(atMs: Long) = UsageReportBuilder.build(
            scoped,
            UsageQuery(
                range = UsageRange.LAST_30_DAYS, zone = zone, nowMs = atMs,
                liveInstances = liveInstances, countFromMs = countFromMs,
                hideRemovedInstances = hideRemovedInstances,
            ),
        )
        val report = report(nowMs)
        // One bucket per local day, today last. A counting period that began
        // inside the 30 days makes the series shorter: pad the missing days
        // at the front with zero.
        val days = report.series.map { it.tokens.total }
        val padded = List(30) { 0L } + days
        val last7 = padded.takeLast(7)

        // The windows before: yesterday and days 7..13 ago are buckets of the
        // same report; the 30 days before come from the report "as of 30 days
        // ago" (the same builder, so the same counting rules).
        val today = java.time.Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
        fun startOfDay(daysAgo: Long) = today.minusDays(daysAgo).atStartOfDay(zone).toInstant().toEpochMilli()
        // A window counts only if the counting period began at or before its first day.
        fun complete(firstDayAgo: Long) = countFromMs == null || countFromMs <= startOfDay(firstDayAgo)
        val thirtyDaysAgoMs = java.time.Instant.ofEpochMilli(nowMs).atZone(zone).minusDays(30).toInstant().toEpochMilli()
        val previous = Figures.Previous(
            today = if (complete(1)) padded[padded.size - 2] else null,
            week = if (complete(13)) padded.subList(padded.size - 14, padded.size - 7).sum() else null,
            month = if (complete(59)) report(thirtyDaysAgoMs).totals.tokens.total else null,
        )
        return Figures(
            today = days.lastOrNull() ?: 0L,
            week = last7.sum(),
            month = report.totals.tokens.total,
            buckets7d = last7,
            previous = previous,
        )
    }

    /** Shared spec: amber from 80% used, red from 95%. */
    enum class BalanceLevel { NORMAL, WARNING, DANGER }

    const val WARNING_AT = 0.80
    const val DANGER_AT = 0.95

    fun level(fractionUsed: Double?): BalanceLevel = when {
        fractionUsed == null -> BalanceLevel.NORMAL
        fractionUsed >= DANGER_AT -> BalanceLevel.DANGER
        fractionUsed >= WARNING_AT -> BalanceLevel.WARNING
        else -> BalanceLevel.NORMAL
    }

    /** One provider's cached balance, reduced to what the widget draws. */
    data class Balance(
        val pool: QuotaPool,
        val status: PoolStatus,
        /** 0..1 used, null when the provider reports no percent (a prepaid balance). */
        val fractionUsed: Double?,
        val planName: String?,
        /** When the deciding window resets, if the provider said. */
        val resetsAt: Long?,
        /** When the provider's figures were captured. */
        val capturedAt: Long,
    ) {
        /**
         * Amber / red by the share used; and by the provider's own verdict
         * where there is no share to go by - a prepaid balance at zero is
         * "used up" with nothing to draw a bar from.
         */
        val level: BalanceLevel
            get() {
                val byShare = level(fractionUsed)
                val byStatus = when (status.status) {
                    QuotaStatus.exhausted -> BalanceLevel.DANGER
                    QuotaStatus.low, QuotaStatus.rateLimited -> BalanceLevel.WARNING
                    else -> BalanceLevel.NORMAL
                }
                return if (byStatus > byShare) byStatus else byShare
            }
    }

    /**
     * How old cached figures may be for the widget. The app greys a balance
     * out after 15 minutes and hides it after hours, because there a person
     * can refresh. The widget cannot refresh, and it says how old its figures
     * are ("Updated 3 hr. ago"), so it keeps showing them: an old figure with
     * its age beats an empty widget. A window whose reset time has passed is
     * still dropped - after the reset the old figure is simply wrong.
     */
    val FRESHNESS = QuotaFreshnessPolicy(
        activeAmountsStaleMs = Long.MAX_VALUE / 4,
        activeWindowStaleMs = Long.MAX_VALUE / 4,
    )

    /**
     * The balance to show for [instanceId], from the quota cache as it is.
     * Never refreshes: the widget must not cause a network request. null =
     * no balance data for this provider.
     */
    fun balance(
        state: QuotaState,
        instanceId: String,
        now: Long,
        thresholds: QuotaThresholds = QuotaThresholds(),
    ): Balance? {
        val sid = state.instanceSubjects[instanceId] ?: return null
        val (pool, status) = QuotaHeadline.pick(state.poolsOf(sid), now, FRESHNESS, thresholds) ?: return null
        val subject = state.instanceSubjects[instanceId]?.let { state.subjects[it] }
        val window = status.decidingWindowId?.let { id -> pool.windows.firstOrNull { it.id == id } }
        val fraction = QuotaBarRules.fraction(status.utilization)
            ?: window?.let { QuotaBarRules.windowFraction(it, pool) }
            ?: QuotaBarRules.poolFraction(pool)
        return Balance(
            pool = pool,
            status = status,
            fractionUsed = fraction,
            planName = subject?.plan?.let { it.tierName ?: it.rawId }?.takeIf { it.isNotBlank() },
            resetsAt = window?.resetsAt ?: pool.windows.mapNotNull { it.resetsAt }.minOrNull(),
            capturedAt = pool.observedAt,
        )
    }

    /**
     * [FEAT-WIDGET-USAGE-POLISH-ANDROID] One line of the balance widget's
     * list: a pool's own amounts, or one window of a pool.
     */
    data class PoolLine(
        val pool: QuotaPool,
        /** null = the pool's own amounts. */
        val window: com.openminis.app.quota.QuotaWindow?,
        /** 0..1 used, null when nothing measures it (a prepaid balance). Never invented. */
        val fractionUsed: Double?,
        val remaining: java.math.BigDecimal?,
        val total: java.math.BigDecimal?,
        val used: java.math.BigDecimal?,
        val resetsAt: Long?,
    ) {
        val level: BalanceLevel get() = level(fractionUsed)
    }

    private fun remainingOf(a: com.openminis.app.quota.QuotaAmounts?): java.math.BigDecimal? {
        a ?: return null
        a.remaining?.let { return it }
        val total = a.total
        val used = a.used
        return if (total != null && used != null) total.subtract(used) else null
    }

    private fun usedOf(a: com.openminis.app.quota.QuotaAmounts?): java.math.BigDecimal? {
        a ?: return null
        a.used?.let { return it }
        val total = a.total
        val remaining = a.remaining
        return if (total != null && remaining != null) total.subtract(remaining) else null
    }

    /**
     * Every pool and window of the provider's account worth a line, the
     * tightest first (highest share used; lines without a share after them,
     * in the cache's stable order). Rate limits are left out, as the app's
     * headline does; a window whose reset time has passed is dropped.
     */
    fun poolLines(state: QuotaState, instanceId: String, now: Long): List<PoolLine> {
        val sid = state.instanceSubjects[instanceId] ?: return emptyList()
        val lines = ArrayList<PoolLine>()
        for (pool in state.poolsOf(sid)) {
            if (pool.kind == QuotaPool.Kind.rateLimit) continue
            val live = pool.windows.filter { w -> w.resetsAt?.let { it > now } ?: true }
            if (pool.amounts != null || pool.windows.isEmpty()) {
                lines += PoolLine(
                    pool = pool, window = null,
                    fractionUsed = QuotaBarRules.poolFraction(pool),
                    remaining = remainingOf(pool.amounts), total = pool.amounts?.total,
                    used = usedOf(pool.amounts), resetsAt = null,
                )
            }
            for (w in live) {
                lines += PoolLine(
                    pool = pool, window = w,
                    fractionUsed = QuotaBarRules.windowFraction(w, pool),
                    remaining = remainingOf(w.amounts), total = w.amounts?.total,
                    used = usedOf(w.amounts), resetsAt = w.resetsAt,
                )
            }
        }
        // sortedWith is stable: equal shares keep the cache's order.
        return lines.sortedWith(compareByDescending { it.fractionUsed ?: -1.0 })
    }

    // --- Items to Show [PAR-261117-01] (iOS FIX-261116-W) ----------------------

    /** At most this many items are offered and kept. */
    const val MAX_ITEMS = 8

    /**
     * A line's id in a widget's choice: the pool key without its
     * "<vendor>:<account key>:" front (the account key is a masked credential
     * and stays out of the preferences), plus "/<window>" for a window -
     * "account/5h". Stable across refreshes; iOS writes the same ids.
     */
    fun itemId(line: PoolLine): String {
        val raw = line.pool.id.rawValue
        val pool = raw.split(":", limit = 3).getOrNull(2) ?: raw
        return line.window?.let { "$pool/${it.id}" } ?: pool
    }

    /**
     * The chosen lines, in the order they were chosen. An id the account no
     * longer has (a plan change, another provider picked since) and a repeat
     * are skipped; an empty result means the automatic layout.
     */
    fun chosenLines(lines: List<PoolLine>, ids: List<String>): List<PoolLine> {
        if (ids.isEmpty()) return emptyList()
        val byId = lines.associateBy(::itemId)
        return ids.distinct().mapNotNull { byId[it] }.take(MAX_ITEMS)
    }

    /** A tap on an item in the settings: added at the end, or taken out. */
    fun toggledItem(ids: List<String>, id: String): List<String> =
        if (id in ids) ids - id else (ids + id).take(MAX_ITEMS)

    /** The headline pool's own line among [lines], so the list can leave it out. */
    fun isHeadline(line: PoolLine, balance: Balance): Boolean =
        line.pool.id == balance.pool.id &&
            line.window?.id == balance.status.decidingWindowId?.takeIf { id -> balance.pool.windows.any { it.id == id } }

    /** The remaining amount of a pool's own figures, or of its deciding window. */
    fun remaining(balance: Balance): java.math.BigDecimal? {
        val window = balance.status.decidingWindowId?.let { id -> balance.pool.windows.firstOrNull { it.id == id } }
        for (a in listOfNotNull(window?.amounts, balance.pool.amounts)) {
            a.remaining?.let { return it }
            val total = a.total
            val used = a.used
            if (total != null && used != null) return total.subtract(used)
        }
        return null
    }
}
