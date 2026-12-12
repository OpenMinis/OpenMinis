package com.openminis.app.quota

import kotlinx.serialization.json.JsonObject
import java.math.BigDecimal

// [FEAT-261116-06] Balance and plan-window adapters for Zhipu (BigModel /
// Z.ai), StepFun, MiniMax's Coding Plan, OpenCode Go, ModelScope, Ollama
// Cloud and AiHubMix.
//
// Every adapter follows the rules at the top of QuotaAdapters.kt: the
// credential goes only to the vendor's own fixed HTTPS host (the host the
// instance is already configured for, or the vendor's single account host),
// no URL is built from a user-supplied path, and nothing of a reply is kept
// beyond the structured figures. Each has a pure `parse` that the unit tests
// feed with sample replies.

private val HUNDRED = BigDecimal(100)

/** A percentage (0-100) as a 0..1 fraction, kept inside that range. */
internal fun percentAsFraction(percent: BigDecimal): BigDecimal =
    percent.max(BigDecimal.ZERO).min(HUNDRED).divide(HUNDRED).canonical()

private fun dashboardProvenance(adapterId: String, endpoint: String) =
    QuotaProvenance(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient, adapterId, endpoint)

private fun subjectWide(key: QuotaPoolKey) =
    QuotaPoolBinding(key, QuotaPoolBinding.Target.Subject, QuotaPoolBinding.Evidence.assumedSubjectWide)

/** A Unix time in seconds or milliseconds, as milliseconds. */
private fun epochMillis(value: Long): Long = if (value < 1_000_000_000_000L) value * 1000 else value

// MARK: - Zhipu (BigModel / Z.ai)

/**
 * One vendor on two hosts: `open.bigmodel.cn` (China, CNY) and `api.z.ai`
 * (international, USD). Which query applies follows the instance's base URL:
 *
 * - a Coding Plan endpoint (its path holds `/api/coding/`) has usage windows:
 *   `GET https://<host>/api/monitor/usage/quota/limit`, with the key in
 *   `Authorization` as it is - no `Bearer` prefix;
 *   `{"success":true,"data":{"level":"pro","limits":[
 *     {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12,"nextResetTime":1758800000000},
 *     {"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":40,"nextResetTime":...},
 *     {"type":"TIME_LIMIT","unit":5,"number":1,"percentage":3,"nextResetTime":...}]}}`
 *   `unit` 3 is hours and 6 weeks; `TIME_LIMIT` is the month's MCP tool calls,
 *   which do not stop the models, so it is a pool of its own bound to that
 *   product. `percentage` is what is used; `nextResetTime` is in milliseconds.
 * - any other endpoint is pay-as-you-go and has a balance:
 *   `GET https://<host>/api/biz/account/query-customer-account-report`, Bearer;
 *   `{"code":200,"data":{"availableBalance":12.5,"balance":...,"frozenBalance":...},"success":true}`
 *   `availableBalance` is what is left to spend (the frozen part taken out).
 *
 * Both answer a refusal with HTTP 200 and `{"code":1000,"msg":"...","success":false}`,
 * so the envelope is checked before anything is read ([envelopeError]).
 * Neither endpoint is in the public API reference: labelled
 * providerDashboardAPI / observedClient.
 */
object ZhipuQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "zhipu.account"
    override val vendor = QuotaVendor.zhipu
    val hosts = listOf("open.bigmodel.cn", "api.z.ai")
    const val BALANCE_PATH = "/api/biz/account/query-customer-account-report"
    const val PLAN_PATH = "/api/monitor/usage/quota/limit"

    override fun capability(d: QuotaInstanceDescriptor) =
        QuotaCapability.activeQuery(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient)

    /** The instance talks to a Coding Plan endpoint. */
    fun isCodingPlan(d: QuotaInstanceDescriptor): Boolean =
        d.customBaseURL?.lowercase()?.contains("/api/coding/") == true

    fun currencyForHost(host: String): String = if (host == "api.z.ai") "USD" else "CNY"

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val host = ctx.descriptor.vendorHost(hosts)
        if (isCodingPlan(ctx.descriptor)) {
            val endpoint = host + PLAN_PATH
            // The key as it is: this endpoint refuses a "Bearer " prefix.
            val r = ctx.transport.get("https://$endpoint", ctx.credential, mapOf("Authorization" to ctx.credential))
            QuotaHttp.error(r, endpoint, ctx.now)?.let { throw it }
            return QuotaFetchOutcome(parsePlan(r.body, host, ctx.subjectId, adapterId, ctx.now), isComplete = true)
        }
        val endpoint = host + BALANCE_PATH
        val r = ctx.transport.get("https://$endpoint", ctx.credential)
        QuotaHttp.error(r, endpoint, ctx.now)?.let { throw it }
        val snap = parseBalance(r.body, host, ctx.subjectId, adapterId, ctx.now, QuotaHttp.clockOffset(r, ctx.now))
        return QuotaFetchOutcome(snap, isComplete = true)
    }

    /**
     * The platform's refusal inside an HTTP 200: `success` false with a
     * `code`. 1000-1005 are the key itself (not taken, expired); 1113 and
     * 1302-1399 are balance and rate limits; 1220 is no permission. null when
     * the reply is not a refusal. The vendor's `msg` is never kept.
     */
    fun envelopeError(obj: JsonObject, endpoint: String): QuotaFetchError? {
        if (obj.bool("success") != false) return null
        val code = obj.dec("code")?.toInt() ?: 0
        val detail = "code $code $endpoint"
        return when {
            code in 1000..1005 -> QuotaFetchError(QuotaError.Kind.unauthorized, detail, 401)
            code == 1113 || code in 1302..1399 -> QuotaFetchError(QuotaError.Kind.rateLimited, detail, 429)
            code == 1220 -> QuotaFetchError(QuotaError.Kind.forbidden, detail, 403)
            else -> QuotaFetchError(QuotaError.Kind.badResponse, detail)
        }
    }

    fun parseBalance(
        data: ByteArray,
        host: String,
        subjectId: QuotaSubjectID,
        adapterId: String = "zhipu.account",
        now: Long,
        clockOffset: Long? = null,
    ): UpstreamQuotaSnapshot {
        val endpoint = host + BALANCE_PATH
        val obj = QuotaHttp.jsonObject(data, endpoint)
        envelopeError(obj, endpoint)?.let { throw it }
        val available = obj.obj("data")?.dec("availableBalance")
            ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "missing data.availableBalance")
        val cur = currencyForHost(host)
        val key = QuotaPoolKey.of(subjectId, "balance", cur)
        val prov = dashboardProvenance(adapterId, endpoint)
        val pool = QuotaPool(
            id = key, subjectId = subjectId, kind = QuotaPool.Kind.prepaidBalance, unit = QuotaUnit.Currency(cur),
            vendorLabel = "$cur balance", amounts = QuotaAmounts(remaining = available),
            provenance = prov, observedAt = now,
        )
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, serverClockOffset = clockOffset,
            pools = listOf(pool), bindings = listOf(accountWideBinding(key)),
        )
    }

    fun parsePlan(
        data: ByteArray,
        host: String,
        subjectId: QuotaSubjectID,
        adapterId: String = "zhipu.account",
        now: Long,
    ): UpstreamQuotaSnapshot {
        val endpoint = host + PLAN_PATH
        val obj = QuotaHttp.jsonObject(data, endpoint)
        envelopeError(obj, endpoint)?.let { throw it }
        val d = obj.obj("data") ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "no plan in $endpoint")
        val prov = dashboardProvenance(adapterId, endpoint)
        val planWindows = mutableListOf<QuotaWindow>()
        val toolWindows = mutableListOf<QuotaWindow>()
        val used = HashSet<String>()
        for (element in d.arr("limits").orEmpty()) {
            val limit = element.asObject() ?: continue
            val percentage = limit.dec("percentage") ?: continue
            val resetsAt = limit.dec("nextResetTime")?.toLong()?.takeIf { it > 0 }
            val unit = limit.dec("unit")?.toInt()
            val number = limit.dec("number")?.toInt() ?: 0
            val isTools = limit.str("type").equals("TIME_LIMIT", ignoreCase = true)
            val window = when {
                isTools -> QuotaWindow(
                    id = "month", calendarPeriod = QuotaWindow.CalendarPeriod.month, isRolling = false,
                    reportedUsedFraction = percentAsFraction(percentage), resetsAt = resetsAt,
                    observedAt = now, provenance = prov,
                )
                unit == 3 -> {
                    // A team plan's five hours come with no number.
                    val hours = if (number <= 0) 5 else number
                    QuotaWindow(
                        id = CodexSubscriptionQuotaAdapter.windowId(hours * 60), durationSeconds = hours * 3600L,
                        isRolling = true, reportedUsedFraction = percentAsFraction(percentage), resetsAt = resetsAt,
                        observedAt = now, provenance = prov,
                    )
                }
                // Both number 1 and number 7 have been seen for the week.
                unit == 6 -> QuotaWindow(
                    id = "7d", durationSeconds = 7 * 86_400L, isRolling = true,
                    reportedUsedFraction = percentAsFraction(percentage), resetsAt = resetsAt,
                    observedAt = now, provenance = prov,
                )
                else -> QuotaWindow(
                    id = "allowance", isRolling = false, reportedUsedFraction = percentAsFraction(percentage),
                    resetsAt = resetsAt, observedAt = now, provenance = prov,
                )
            }
            val family = if (isTools) "tools" else "plan"
            if (!used.add("$family|${window.id}")) continue
            if (isTools) toolWindows += window else planWindows += window
        }
        if (planWindows.isEmpty() && toolWindows.isEmpty()) {
            throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "no usable limits in $endpoint")
        }
        val pools = mutableListOf<QuotaPool>()
        val bindings = mutableListOf<QuotaPoolBinding>()
        if (planWindows.isNotEmpty()) {
            val key = QuotaPoolKey.of(subjectId, "plan")
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.usageWindow, unit = QuotaUnit.PercentOnly,
                vendorLabel = "GLM Coding Plan", windows = planWindows, provenance = prov, observedAt = now,
            )
            bindings += subjectWide(key)
        }
        if (toolWindows.isNotEmpty()) {
            val key = QuotaPoolKey.of(subjectId, "tools")
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.usageWindow, unit = QuotaUnit.PercentOnly,
                vendorLabel = "MCP tools", windows = toolWindows, provenance = prov, observedAt = now,
            )
            // Tool calls running out does not stop any model.
            bindings += QuotaPoolBinding(key, QuotaPoolBinding.Target.Product("mcp"), QuotaPoolBinding.Evidence.assumedSubjectWide)
        }
        val level = d.str("level")?.trim()?.takeIf { it.isNotEmpty() }
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, plan = level?.let { QuotaPlan(it) },
            pools = pools, bindings = bindings,
        )
    }
}

// MARK: - StepFun

/**
 * `GET https://api.stepfun.com/v1/accounts` (the international platform,
 * `api.stepfun.ai`, bills in USD).
 * `{"object":"account","type":"prepaid","balance":26.00,
 *   "total_cash_balance":0.00,"total_voucher_balance":26.00}`
 * `balance` is what is left to spend, vouchers included. The two `total_*`
 * fields are what was ever paid in and given, not what remains, so they are
 * not read as a breakdown.
 */
object StepFunQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "stepfun.accounts"
    override val vendor = QuotaVendor.stepFun
    val hosts = listOf("api.stepfun.com", "api.stepfun.ai")

    override fun capability(d: QuotaInstanceDescriptor) = QuotaCapability.activeQuery()

    fun currencyForHost(host: String): String = if (host.endsWith(".ai")) "USD" else "CNY"

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val host = ctx.descriptor.vendorHost(hosts)
        val endpoint = "$host/v1/accounts"
        val r = ctx.transport.get("https://$endpoint", ctx.credential)
        QuotaHttp.error(r, endpoint, ctx.now)?.let { throw it }
        val snap = parse(r.body, host, ctx.subjectId, adapterId, ctx.now, QuotaHttp.clockOffset(r, ctx.now))
        return QuotaFetchOutcome(snap, isComplete = true)
    }

    fun parse(
        data: ByteArray,
        host: String,
        subjectId: QuotaSubjectID,
        adapterId: String = "stepfun.accounts",
        now: Long,
        clockOffset: Long? = null,
    ): UpstreamQuotaSnapshot {
        val endpoint = "$host/v1/accounts"
        val obj = QuotaHttp.jsonObject(data, endpoint)
        val balance = obj.dec("balance") ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "missing balance")
        val cur = currencyForHost(host)
        val key = QuotaPoolKey.of(subjectId, "balance", cur)
        val prov = officialProvenance(adapterId, endpoint)
        val pool = QuotaPool(
            id = key, subjectId = subjectId, kind = QuotaPool.Kind.prepaidBalance, unit = QuotaUnit.Currency(cur),
            vendorLabel = "$cur balance", amounts = QuotaAmounts(remaining = balance),
            provenance = prov, observedAt = now,
        )
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, serverClockOffset = clockOffset,
            pools = listOf(pool), bindings = listOf(accountWideBinding(key)),
        )
    }
}

// MARK: - MiniMax Coding Plan

/**
 * `GET https://<host>/v1/token_plan/remains` on the instance's own host
 * (api.minimaxi.com, api.minimax.cn or api.minimax.io), Bearer.
 * `{"model_remains":[{"model_name":"general",
 *     "start_time":...,"end_time":...,"current_interval_remaining_percent":100,
 *     "current_interval_status":1,"current_interval_total_count":0,
 *     "weekly_start_time":...,"weekly_end_time":...,"current_weekly_remaining_percent":100,
 *     "current_weekly_status":1,"current_weekly_total_count":0},
 *    {"model_name":"video",...,"current_interval_total_count":5,"current_interval_usage_count":4}],
 *   "base_resp":{"status_code":0,"status_msg":"success"}}`
 *
 * Each entry is one metered bucket with a rolling interval and a week.
 * - The percentages are what REMAINS; a status of 2 means used up whatever
 *   the percentage says, and 3 means unlimited (no window).
 * - A bucket the plan does not include comes with both windows unlimited and
 *   both totals 0, and is left out.
 * - "general" is what the models draw on; any other bucket (video, image ...)
 *   is metered apart, does not stop the models, and is bound to its product.
 * - `*_usage_count` has been seen holding what is used AND what remains. It
 *   is read as whichever agrees with the remaining percentage within one
 *   point, and ignored when neither does ([count]).
 * - Times are Unix seconds or milliseconds.
 * - A refused key is answered HTTP 200 with a non-zero `base_resp.status_code`.
 * A pay-as-you-go key has no plan: every bucket is unlimited, so the snapshot
 * has no pool and no card is shown.
 */
object MiniMaxPlanQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "minimax.token-plan"
    override val vendor = QuotaVendor.miniMax
    val hosts = listOf("api.minimaxi.com", "api.minimax.cn", "api.minimax.io")

    override fun capability(d: QuotaInstanceDescriptor) =
        QuotaCapability.activeQuery(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient)

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val host = ctx.descriptor.vendorHost(hosts)
        val endpoint = "$host/v1/token_plan/remains"
        val r = ctx.transport.get("https://$endpoint", ctx.credential)
        QuotaHttp.error(r, endpoint, ctx.now)?.let { throw it }
        return QuotaFetchOutcome(parse(r.body, endpoint, ctx.subjectId, adapterId, ctx.now), isComplete = true)
    }

    /**
     * A window's count as (used, total): `count` is what is used or what
     * remains, whichever the remaining percentage [left] agrees with within
     * a point. null when there is no positive total, the count is outside
     * it, or neither reading agrees.
     */
    fun count(count: BigDecimal?, total: BigDecimal?, left: BigDecimal?): Pair<BigDecimal, BigDecimal>? {
        if (count == null || total == null || left == null) return null
        if (total <= BigDecimal.ZERO || count < BigDecimal.ZERO || count > total) return null
        val c = count.toDouble()
        val t = total.toDouble()
        val asUsed = kotlin.math.abs((t - c) / t * 100 - left.toDouble())
        val asLeft = kotlin.math.abs(c / t * 100 - left.toDouble())
        return when {
            minOf(asUsed, asLeft) > 1 -> null
            asUsed < asLeft -> count to total
            else -> (total - count).canonical() to total
        }
    }

    fun parse(
        data: ByteArray,
        endpoint: String = "api.minimaxi.com/v1/token_plan/remains",
        subjectId: QuotaSubjectID,
        adapterId: String = "minimax.token-plan",
        now: Long,
    ): UpstreamQuotaSnapshot {
        val obj = QuotaHttp.jsonObject(data, endpoint)
        val base = obj.obj("base_resp")
            ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "no base_resp in $endpoint")
        val status = base.dec("status_code")?.toInt() ?: 0
        if (status != 0) {
            // 1004 and 2049 are the key being refused; anything else is said as it came.
            val kind = if (status == 1004 || status == 2049) QuotaError.Kind.unauthorized else QuotaError.Kind.badResponse
            throw QuotaFetchError(kind, "status_code $status $endpoint", if (kind == QuotaError.Kind.unauthorized) 401 else null)
        }
        val prov = dashboardProvenance(adapterId, endpoint)
        val pools = mutableListOf<QuotaPool>()
        val bindings = mutableListOf<QuotaPoolBinding>()
        val seen = HashSet<String>()
        for (element in obj.arr("model_remains").orEmpty()) {
            val bucket = element.asObject() ?: continue
            val name = bucket.str("model_name")?.trim().orEmpty()
            if (name.isEmpty() || !seen.add(name.lowercase())) continue
            val intervalStatus = bucket.dec("current_interval_status")?.toInt() ?: 0
            val weekStatus = bucket.dec("current_weekly_status")?.toInt() ?: 0
            val intervalTotal = bucket.dec("current_interval_total_count")
            val weekTotal = bucket.dec("current_weekly_total_count")
            val isZero = { v: BigDecimal? -> v != null && v.signum() == 0 }
            // Not in the plan.
            if (intervalStatus == 3 && weekStatus == 3 && isZero(intervalTotal) && isZero(weekTotal)) continue

            val windows = mutableListOf<QuotaWindow>()
            var counted = false
            fun add(week: Boolean, left: BigDecimal?, state: Int, startRaw: Long?, endRaw: Long?, usage: BigDecimal?, total: BigDecimal?) {
                // Unlimited, or nothing told.
                if (state == 3 || (left == null && state != 2)) return
                val usedFraction = if (state == 2) BigDecimal.ONE else percentAsFraction(HUNDRED - left!!)
                val start = startRaw?.takeIf { it > 0 }?.let(::epochMillis)
                val end = endRaw?.takeIf { it > 0 }?.let(::epochMillis)
                val seconds = when {
                    start != null && end != null && end > start -> (end - start) / 1000
                    week -> 7 * 86_400L
                    else -> null
                }
                val id = when {
                    week -> "7d"
                    seconds != null && seconds >= 60 -> CodexSubscriptionQuotaAdapter.windowId((seconds / 60).toInt())
                    else -> "allowance"
                }
                if (windows.any { it.id == id }) return
                val amounts = count(usage, total, left)?.let { (used, of) ->
                    counted = true
                    QuotaAmounts(total = of, used = if (state == 2) of else used)
                }
                windows += QuotaWindow(
                    id = id, durationSeconds = seconds, isRolling = seconds != null, amounts = amounts,
                    reportedUsedFraction = usedFraction, resetsAt = end, observedAt = now, provenance = prov,
                )
            }
            add(
                week = false, left = bucket.dec("current_interval_remaining_percent"), state = intervalStatus,
                startRaw = bucket.dec("start_time")?.toLong(), endRaw = bucket.dec("end_time")?.toLong(),
                usage = bucket.dec("current_interval_usage_count"), total = intervalTotal,
            )
            add(
                week = true, left = bucket.dec("current_weekly_remaining_percent"), state = weekStatus,
                startRaw = bucket.dec("weekly_start_time")?.toLong(), endRaw = bucket.dec("weekly_end_time")?.toLong(),
                usage = bucket.dec("current_weekly_usage_count"), total = weekTotal,
            )
            if (windows.isEmpty()) continue

            val general = name.equals("general", ignoreCase = true)
            val key = if (general) QuotaPoolKey.of(subjectId, "plan") else QuotaPoolKey.of(subjectId, "bucket", name.lowercase())
            val unit: QuotaUnit = when {
                !counted -> QuotaUnit.PercentOnly
                name.equals("video", ignoreCase = true) -> QuotaUnit.Custom("videos")
                else -> QuotaUnit.Requests
            }
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.usageWindow, unit = unit,
                vendorLabel = if (general) "MiniMax Coding Plan" else name.replaceFirstChar { it.uppercaseChar() },
                windows = windows, provenance = prov, observedAt = now,
            )
            bindings += if (general) {
                subjectWide(key)
            } else {
                QuotaPoolBinding(key, QuotaPoolBinding.Target.Product(name.lowercase()), QuotaPoolBinding.Evidence.assumedSubjectWide)
            }
        }
        return UpstreamQuotaSnapshot(subjectId = subjectId, provenance = prov, capturedAt = now, pools = pools, bindings = bindings)
    }
}

// MARK: - OpenCode Go

/**
 * `GET https://opencode.ai/zen/go/v1/usage`, Bearer - only for an instance
 * on the Go channel (its base URL is under `/zen/go`); the Zen channel has no
 * usage query and keeps its console link.
 * `{"usage":{"rolling":{"status":"ok","percent":37,"resetsAt":"2026-08-26T14:12:03.000Z"},
 *            "weekly":{...},"monthly":{"status":"rate-limited","percent":100,...}}}`
 * `percent` is what is used. `rolling` is the five-hour window. A window at
 * 0 % reports "now + its length" as `resetsAt` - a time at which nothing
 * happens - so its reset is left out.
 *
 * The gateway routes only requests that name a session, so the query carries
 * a one-off `x-opencode-session` value of its own (never a chat's id).
 */
object OpenCodeGoQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "opencode.go-usage"
    override val vendor = QuotaVendor.openCode
    const val ENDPOINT = "opencode.ai/zen/go/v1/usage"

    /** The instance is on the Go channel (as opposed to Zen). */
    fun isGo(d: QuotaInstanceDescriptor): Boolean {
        val path = runCatching { java.net.URI(d.customBaseURL?.trim().orEmpty()).path }.getOrNull()?.lowercase().orEmpty()
        return d.isOpenCodeChannel && (path == "/zen/go" || path.startsWith("/zen/go/"))
    }

    override fun capability(d: QuotaInstanceDescriptor) =
        if (isGo(d)) QuotaCapability.activeQuery(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient)
        else QuotaCapability.unsupported(QuotaSubject.UnsupportedReason.vendorHasNoQuotaAPI)

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        if (!isGo(ctx.descriptor)) {
            throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "no usage query for the OpenCode Zen channel")
        }
        val session = java.util.UUID.randomUUID().toString()
        val r = ctx.transport.get(
            "https://$ENDPOINT", ctx.credential,
            mapOf(com.openminis.app.provider.OpenCodeSessionHeader.HEADER to session),
        )
        QuotaHttp.error(r, ENDPOINT, ctx.now)?.let { throw it }
        return QuotaFetchOutcome(parse(r.body, ctx.subjectId, adapterId, ctx.now), isComplete = true)
    }

    fun parse(
        data: ByteArray,
        subjectId: QuotaSubjectID,
        adapterId: String = "opencode.go-usage",
        now: Long,
    ): UpstreamQuotaSnapshot {
        val obj = QuotaHttp.jsonObject(data, ENDPOINT)
        val usage = obj.obj("usage")
        val prov = dashboardProvenance(adapterId, ENDPOINT)
        val windows = mutableListOf<QuotaWindow>()
        fun add(name: String, id: String, seconds: Long?, period: QuotaWindow.CalendarPeriod?) {
            val w = usage?.obj(name) ?: return
            val percent = w.dec("percent") ?: return
            val resetsAt = w.str("resetsAt")?.takeIf { percent.signum() > 0 }?.let(KimiCodeQuotaAdapter::parseISO)
            windows += QuotaWindow(
                id = id, durationSeconds = seconds, calendarPeriod = period, isRolling = seconds != null,
                reportedUsedFraction = percentAsFraction(percent), resetsAt = resetsAt,
                observedAt = now, provenance = prov,
            )
        }
        add("rolling", "5h", 5 * 3600L, null)
        add("weekly", "7d", 7 * 86_400L, null)
        add("monthly", "month", null, QuotaWindow.CalendarPeriod.month)
        if (windows.isEmpty()) {
            throw QuotaFetchError(
                QuotaError.Kind.unsupportedResponse,
                "no rolling, weekly or monthly window in $ENDPOINT; shape=${QuotaResponseShape.describe(obj)}",
            )
        }
        val key = QuotaPoolKey.of(subjectId, "subscription")
        val pool = QuotaPool(
            id = key, subjectId = subjectId, kind = QuotaPool.Kind.usageWindow, unit = QuotaUnit.PercentOnly,
            vendorLabel = "OpenCode Go", windows = windows, provenance = prov, observedAt = now,
        )
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, pools = listOf(pool), bindings = listOf(subjectWide(key)),
        )
    }
}

// MARK: - ModelScope

/**
 * `GET https://modelscope.cn/openapi/v1/magicubes/balance`, Bearer - the
 * account host of the API-Inference service (`api-inference.modelscope.cn`),
 * with the same token.
 * `{"success":true,"data":{"total_balance":1500,"available_balance":1300,"frozen_amount":200},"request_id":"..."}`
 * The unit is ModelScope's own credit (魔粒). What can be spent is
 * `available_balance`; `total_balance` still holds what running tasks froze.
 * A refusal is `{"success":false,"message":"..."}`.
 */
object ModelScopeQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "modelscope.magicubes"
    override val vendor = QuotaVendor.modelScope
    const val ENDPOINT = "modelscope.cn/openapi/v1/magicubes/balance"
    const val UNIT = "魔粒"

    override fun capability(d: QuotaInstanceDescriptor) = QuotaCapability.activeQuery()

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val r = ctx.transport.get("https://$ENDPOINT", ctx.credential)
        QuotaHttp.error(r, ENDPOINT, ctx.now)?.let { throw it }
        val snap = parse(r.body, ctx.subjectId, adapterId, ctx.now, QuotaHttp.clockOffset(r, ctx.now))
        return QuotaFetchOutcome(snap, isComplete = true)
    }

    fun parse(
        data: ByteArray,
        subjectId: QuotaSubjectID,
        adapterId: String = "modelscope.magicubes",
        now: Long,
        clockOffset: Long? = null,
    ): UpstreamQuotaSnapshot {
        val obj = QuotaHttp.jsonObject(data, ENDPOINT)
        if (obj.bool("success") == false) {
            throw QuotaFetchError(QuotaError.Kind.badResponse, "refused $ENDPOINT")
        }
        val available = obj.obj("data")?.dec("available_balance")
            ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "missing data.available_balance")
        val key = QuotaPoolKey.of(subjectId, "balance", "magicubes")
        val prov = officialProvenance(adapterId, ENDPOINT)
        val pool = QuotaPool(
            id = key, subjectId = subjectId, kind = QuotaPool.Kind.prepaidBalance, unit = QuotaUnit.Credits(UNIT),
            vendorLabel = "$UNIT balance", amounts = QuotaAmounts(remaining = available),
            provenance = prov, observedAt = now,
        )
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, serverClockOffset = clockOffset,
            pools = listOf(pool), bindings = listOf(accountWideBinding(key)),
        )
    }
}

// MARK: - Ollama Cloud

/**
 * `GET https://ollama.com/api/balance`, Bearer. One reply holds the plan's
 * included allowance and the credits bought on top of it:
 * `{"included":{"balance_usd":72.5,"allowance_usd":100,
 *      "period":{"from":"2026-09-15T09:30:00Z","until":"2026-10-15T09:30:00Z"}},
 *   "purchased":{"balance_usd":25.0}}`
 * An early plan has no allowance in dollars but a session and a weekly
 * limit, each as what is left of it:
 * `{"included":{"session":{"remaining_percent":75,"resets_at":"..."},
 *                "weekly":{"remaining_percent":40,"resets_at":"..."}},"purchased":{...}}`
 *
 * Pools:
 * - `allowance` (USD): what the period has spent of the included allowance,
 *   renewing at the period's end;
 * - `plan`: the early plan's session and weekly limits, as used fractions.
 *   How long a session is the reply does not say, so it has no duration;
 * - `balance` (USD): the bought credits.
 * An amount that is left out is unknown, never $0. A reply naming none of
 * these gives a snapshot with no pool, so no card is shown.
 */
object OllamaCloudQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "ollama.balance"
    override val vendor = QuotaVendor.ollamaCloud
    const val ENDPOINT = "ollama.com/api/balance"

    override fun capability(d: QuotaInstanceDescriptor) =
        QuotaCapability.activeQuery(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient)

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val r = ctx.transport.get("https://$ENDPOINT", ctx.credential)
        QuotaHttp.error(r, ENDPOINT, ctx.now)?.let { throw it }
        return QuotaFetchOutcome(parse(r.body, ctx.subjectId, adapterId, ctx.now), isComplete = true)
    }

    fun parse(
        data: ByteArray,
        subjectId: QuotaSubjectID,
        adapterId: String = "ollama.balance",
        now: Long,
    ): UpstreamQuotaSnapshot {
        val obj = QuotaHttp.jsonObject(data, ENDPOINT)
        val included = obj.obj("included")
        val purchased = obj.obj("purchased")
        if (included == null && purchased == null) {
            throw QuotaFetchError(
                QuotaError.Kind.unsupportedResponse,
                "no included or purchased balance in $ENDPOINT; shape=${QuotaResponseShape.describe(obj)}",
            )
        }
        val prov = dashboardProvenance(adapterId, ENDPOINT)
        val pools = mutableListOf<QuotaPool>()
        val bindings = mutableListOf<QuotaPoolBinding>()

        // The early plan's limits.
        val limitWindows = mutableListOf<QuotaWindow>()
        fun limit(name: String, id: String, seconds: Long?) {
            val l = included?.obj(name) ?: return
            val left = l.dec("remaining_percent") ?: return
            limitWindows += QuotaWindow(
                id = id, durationSeconds = seconds, isRolling = seconds != null,
                reportedUsedFraction = percentAsFraction(HUNDRED - left),
                resetsAt = l.str("resets_at")?.let(KimiCodeQuotaAdapter::parseISO),
                observedAt = now, provenance = prov,
            )
        }
        limit("session", "session", null)
        limit("weekly", "7d", 7 * 86_400L)
        if (limitWindows.isNotEmpty()) {
            val key = QuotaPoolKey.of(subjectId, "plan")
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.usageWindow, unit = QuotaUnit.PercentOnly,
                vendorLabel = "Ollama Cloud plan", windows = limitWindows, provenance = prov, observedAt = now,
            )
            bindings += subjectWide(key)
        }

        // The included allowance of the current period.
        val allowance = included?.dec("allowance_usd")
        val left = included?.dec("balance_usd")
        if (allowance != null && left != null && allowance.signum() > 0) {
            val used = (allowance - left).max(BigDecimal.ZERO).min(allowance).canonical()
            val period = included.obj("period")
            val from = period?.str("from")?.let(KimiCodeQuotaAdapter::parseISO)
            val until = period?.str("until")?.let(KimiCodeQuotaAdapter::parseISO)
            val seconds = if (from != null && until != null && until > from) (until - from) / 1000 else null
            val days = seconds?.let { it / 86_400.0 }
            val monthly = days != null && days >= 27 && days <= 32
            val window = QuotaWindow(
                id = if (monthly) "month" else "allowance",
                durationSeconds = if (monthly) null else seconds,
                calendarPeriod = if (monthly) QuotaWindow.CalendarPeriod.month else null,
                isRolling = false,
                amounts = QuotaAmounts(total = allowance, used = used, remaining = (allowance - used).canonical()),
                resetsAt = until, observedAt = now, provenance = prov,
            )
            val key = QuotaPoolKey.of(subjectId, "allowance", "USD")
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.allowance, unit = QuotaUnit.Currency("USD"),
                vendorLabel = "Included allowance", windows = listOf(window), provenance = prov, observedAt = now,
            )
            bindings += subjectWide(key)
        }

        // Credits bought on top of the plan.
        purchased?.dec("balance_usd")?.let { credits ->
            val key = QuotaPoolKey.of(subjectId, "balance", "USD")
            pools += QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.prepaidBalance, unit = QuotaUnit.Currency("USD"),
                vendorLabel = "USD balance", amounts = QuotaAmounts(remaining = credits),
                provenance = prov, observedAt = now,
            )
            bindings += subjectWide(key)
        }
        return UpstreamQuotaSnapshot(subjectId = subjectId, provenance = prov, capturedAt = now, pools = pools, bindings = bindings)
    }
}

// MARK: - AiHubMix

/**
 * `GET https://aihubmix.com/dashboard/billing/remain`, Bearer.
 * `{"object":"list","total_usage":12.5}` - despite its name, `total_usage`
 * is the US dollars LEFT on the key. A key without a limit of its own
 * answers -1: it has no balance to show (the account's balance is not told
 * to a key), so the pool says "no balance of its own" with no amount,
 * never a negative figure.
 */
object AiHubMixQuotaAdapter : ProviderQuotaAdapter {
    override val adapterId = "aihubmix.remain"
    override val vendor = QuotaVendor.aiHubMix
    const val ENDPOINT = "aihubmix.com/dashboard/billing/remain"
    /** Marks the pool of a key with no limit; the UI shows its localized wording. */
    const val NO_KEY_BALANCE = "This key has no balance of its own"

    override fun capability(d: QuotaInstanceDescriptor) =
        QuotaCapability.activeQuery(QuotaSource.providerDashboardAPI, QuotaConfidence.observedClient)

    override suspend fun fetch(ctx: QuotaFetchContext): QuotaFetchOutcome {
        val r = ctx.transport.get("https://$ENDPOINT", ctx.credential)
        QuotaHttp.error(r, ENDPOINT, ctx.now)?.let { throw it }
        val snap = parse(r.body, ctx.subjectId, adapterId, ctx.now, QuotaHttp.clockOffset(r, ctx.now))
        return QuotaFetchOutcome(snap, isComplete = true)
    }

    fun parse(
        data: ByteArray,
        subjectId: QuotaSubjectID,
        adapterId: String = "aihubmix.remain",
        now: Long,
        clockOffset: Long? = null,
    ): UpstreamQuotaSnapshot {
        val obj = QuotaHttp.jsonObject(data, ENDPOINT)
        val remain = obj.dec("total_usage") ?: throw QuotaFetchError(QuotaError.Kind.unsupportedResponse, "missing total_usage")
        val prov = dashboardProvenance(adapterId, ENDPOINT)
        val key = QuotaPoolKey.of(subjectId, "balance", "USD")
        val pool = if (remain.signum() < 0) {
            // A spend cap with no limit: titled by its label, shown as "No limit".
            QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.spendCap, unit = QuotaUnit.Currency("USD"),
                vendorLabel = NO_KEY_BALANCE, unlimited = true, provenance = prov, observedAt = now,
            )
        } else {
            QuotaPool(
                id = key, subjectId = subjectId, kind = QuotaPool.Kind.prepaidBalance, unit = QuotaUnit.Currency("USD"),
                vendorLabel = "USD balance", amounts = QuotaAmounts(remaining = remain),
                provenance = prov, observedAt = now,
            )
        }
        return UpstreamQuotaSnapshot(
            subjectId = subjectId, provenance = prov, capturedAt = now, serverClockOffset = clockOffset,
            pools = listOf(pool), bindings = listOf(subjectWide(key)),
        )
    }
}
