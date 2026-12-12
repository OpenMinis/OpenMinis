package com.openminis.app.quota

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.math.BigDecimal

/**
 * [FEAT-261116-06] Zhipu (BigModel / Z.ai) balance and Coding Plan windows,
 * StepFun, MiniMax's Coding Plan, OpenCode Go, ModelScope, Ollama Cloud and
 * AiHubMix: host detection, the request each sends, and what each reply
 * becomes. Offline; every reply is a sample.
 */
class QuotaVendorAdaptersTest {

    private val now = 1_800_000_000_000L
    private fun subject(v: QuotaVendor) = QuotaSubjectID(v, "abc")
    private fun dec(s: String) = BigDecimal(s)
    private fun same(a: BigDecimal?, b: String) = a != null && a.compareTo(BigDecimal(b)) == 0

    private fun desc(
        base: String?,
        kind: QuotaInstanceDescriptor.ProviderKind = QuotaInstanceDescriptor.ProviderKind.openAI,
        openCode: Boolean = false,
    ) = QuotaInstanceDescriptor("i1", "L", kind, false, true, base, isOpenCodeChannel = openCode)

    private class FakeTransport(private val status: Int, private val body: String) : QuotaHttpTransport {
        val urls = mutableListOf<String>()
        val bearers = mutableListOf<String>()
        val sentHeaders = mutableListOf<Map<String, String>>()
        override suspend fun get(url: String, bearer: String, headers: Map<String, String>): QuotaHttpResponse {
            urls += url; bearers += bearer; sentHeaders += headers
            return QuotaHttpResponse(status, body.toByteArray(), emptyMap())
        }
    }

    private fun fetch(d: QuotaInstanceDescriptor, status: Int, body: String): Pair<FakeTransport, Result<QuotaFetchOutcome>> {
        val t = FakeTransport(status, body)
        val adapter = QuotaAdapterRegistry.adapter(d)
        val r = runCatching {
            runBlocking { adapter.fetch(QuotaFetchContext(d, subject(adapter.vendor), "sk-secret-key", t, now)) }
        }
        return t to r
    }

    private fun failure(r: Result<*>): QuotaFetchError = r.exceptionOrNull() as QuotaFetchError

    // ── Detection, registry, console links ──────────────────────────────────

    @Test
    fun `hosts map to their vendors and adapters`() {
        val cases = listOf(
            "https://open.bigmodel.cn/api/paas/v4" to QuotaVendor.zhipu,
            "https://api.z.ai/api/paas/v4" to QuotaVendor.zhipu,
            "https://open.bigmodel.cn/api/coding/paas/v4" to QuotaVendor.zhipu,
            "https://api.stepfun.com/v1" to QuotaVendor.stepFun,
            "https://api.stepfun.ai/v1" to QuotaVendor.stepFun,
            "https://api.minimaxi.com/v1" to QuotaVendor.miniMax,
            "https://api.minimax.cn/v1" to QuotaVendor.miniMax,
            "https://api.minimax.io/v1" to QuotaVendor.miniMax,
            "https://api-inference.modelscope.cn/v1" to QuotaVendor.modelScope,
            "https://ollama.com/v1" to QuotaVendor.ollamaCloud,
            "https://aihubmix.com/v1" to QuotaVendor.aiHubMix,
        )
        for ((base, vendor) in cases) {
            val d = desc(base)
            assertEquals(base, vendor, QuotaVendorDetector.vendor(d))
            assertTrue("$base has an active query", QuotaAdapterRegistry.adapter(d).capability(d).active)
            assertFalse("$base is not probed as a relay", QuotaAdapterRegistry.adapter(d) is RelayQuotaAdapter)
            assertNotNull("$base has a console link", QuotaConsoleLink.url(d))
        }
        // A look-alike host is not the vendor.
        for (base in listOf("https://bigmodel.cn.example.invalid/v1", "https://api.ollama.com.example.invalid/v1", "https://my-aihubmix.com/v1")) {
            assertEquals(base, QuotaVendor.customRelay, QuotaVendorDetector.vendor(desc(base)))
        }
        // An Anthropic-protocol instance on the same host is the same vendor.
        assertEquals(
            QuotaVendor.zhipu,
            QuotaVendorDetector.vendor(desc("https://open.bigmodel.cn/api/anthropic", QuotaInstanceDescriptor.ProviderKind.anthropic)),
        )
    }

    @Test
    fun `console links follow the host`() {
        fun link(base: String) = QuotaConsoleLink.url(desc(base))
        assertEquals("https://open.bigmodel.cn/usercenter/proj-mgmt/apikeys", link("https://open.bigmodel.cn/api/paas/v4"))
        assertEquals("https://z.ai/manage-apikey/apikey-list", link("https://api.z.ai/api/paas/v4"))
        assertEquals("https://platform.stepfun.com/interface-key", link("https://api.stepfun.com/v1"))
        assertEquals("https://platform.stepfun.ai/interface-key", link("https://api.stepfun.ai/v1"))
        assertEquals("https://modelscope.cn/my/myaccesstoken", link("https://api-inference.modelscope.cn/v1"))
        assertEquals("https://ollama.com/settings/keys", link("https://ollama.com/v1"))
        assertEquals("https://console.aihubmix.com/token", link("https://aihubmix.com/v1"))
        assertEquals("https://platform.minimaxi.com/console/usage", link("https://api.minimax.cn/v1"))
        // Fixed per vendor: nothing of the user's URL ends up in a link.
        assertFalse(link("https://api.z.ai/evil?x=1")!!.contains("evil"))
    }

    @Test
    fun `the new vendor names are stable`() {
        for (name in listOf("zhipu", "stepFun", "modelScope", "ollamaCloud", "aiHubMix")) assertNotNull(QuotaVendor.valueOf(name))
    }

    // ── Zhipu balance ────────────────────────────────────────────────────────

    private val zhipuFunded = """{"code":200,"msg":"操作成功","data":{"balance":15.500000000,"rechargeAmount":20.000000,"giveAmount":0.000000,"totalSpendAmount":4.500000000,"todaySpendAmount":0.120000,"availableBalance":12.500000000,"frozenBalance":3.000000000,"creditBalance":null,"availableCreditBalance":null,"creditStatus":"NOT_OPEN","modelSpendAmountList":null,"isKA":false},"success":true}"""
    private val zhipuEmpty = """{"code":200,"msg":"操作成功","data":{"balance":0E-9,"rechargeAmount":0.000000,"giveAmount":0.000000,"totalSpendAmount":0E-9,"todaySpendAmount":null,"availableBalance":0E-9,"frozenBalance":0E-9,"creditBalance":null,"availableCreditBalance":null,"creditStatus":"NOT_OPEN","modelSpendAmountList":null,"isKA":false},"success":true}"""

    @Test
    fun `zhipu balance is availableBalance, yuan on BigModel and dollars on Z_ai`() {
        val cn = ZhipuQuotaAdapter.parseBalance(zhipuFunded.toByteArray(), "open.bigmodel.cn", subject(QuotaVendor.zhipu), now = now)
        val pool = cn.pools.single()
        assertEquals(QuotaPool.Kind.prepaidBalance, pool.kind)
        assertEquals(QuotaUnit.Currency("CNY"), pool.unit)
        assertTrue("what is left to spend, the frozen part taken out", same(pool.amounts?.remaining, "12.5"))
        assertEquals(QuotaPoolBinding.Target.Subject, cn.bindings.single().target)
        val intl = ZhipuQuotaAdapter.parseBalance(zhipuFunded.toByteArray(), "api.z.ai", subject(QuotaVendor.zhipu), now = now)
        assertEquals(QuotaUnit.Currency("USD"), intl.pools.single().unit)
        val zero = ZhipuQuotaAdapter.parseBalance(zhipuEmpty.toByteArray(), "open.bigmodel.cn", subject(QuotaVendor.zhipu), now = now)
        assertTrue("0E-9 is zero, not an error", same(zero.pools.single().amounts?.remaining, "0"))
    }

    @Test
    fun `zhipu refusals inside HTTP 200 are mapped by code and never read as a balance`() {
        fun kind(body: String) = failure(runCatching {
            ZhipuQuotaAdapter.parseBalance(body.toByteArray(), "open.bigmodel.cn", subject(QuotaVendor.zhipu), now = now)
        })
        val refused = kind("""{"code":1000,"msg":"身份验证失败。","success":false}""")
        assertEquals(QuotaError.Kind.unauthorized, refused.kind)
        assertEquals(401, refused.httpStatus)
        assertFalse("the vendor's words are not kept", refused.detail.contains("身份"))
        for (code in listOf(1001, 1002, 1003, 1004, 1005)) {
            assertEquals("$code", QuotaError.Kind.unauthorized, kind("""{"code":$code,"msg":"x","success":false}""").kind)
        }
        for (code in listOf(1113, 1302, 1303, 1399)) {
            assertEquals("$code", QuotaError.Kind.rateLimited, kind("""{"code":$code,"msg":"x","success":false}""").kind)
        }
        assertEquals(QuotaError.Kind.forbidden, kind("""{"code":1220,"msg":"x","success":false}""").kind)
        assertEquals(QuotaError.Kind.badResponse, kind("""{"code":1210,"msg":"x","success":false}""").kind)
        assertEquals("a code sent as text", QuotaError.Kind.unauthorized, kind("""{"code":"1002","msg":"x","success":false}""").kind)
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"code":200,"success":true}""").kind)
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"code":200,"data":{"balance":1},"success":true}""").kind)
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("not json").kind)
    }

    @Test
    fun `zhipu asks the account report with a Bearer on the instance's own host`() {
        val (cn, r1) = fetch(desc("https://open.bigmodel.cn/api/paas/v4"), 200, zhipuFunded)
        assertTrue(r1.isSuccess)
        assertEquals(listOf("https://open.bigmodel.cn/api/biz/account/query-customer-account-report"), cn.urls)
        assertEquals("sk-secret-key", cn.bearers.single())
        assertTrue("no Authorization of its own: the transport sends the Bearer", cn.sentHeaders.single().isEmpty())
        val (intl, _) = fetch(desc("https://api.z.ai/api/paas/v4"), 200, zhipuFunded)
        assertEquals(listOf("https://api.z.ai/api/biz/account/query-customer-account-report"), intl.urls)
        val (_, refused) = fetch(desc("https://open.bigmodel.cn/api/paas/v4"), 401, "{}")
        assertEquals(QuotaError.Kind.unauthorized, failure(refused).kind)
    }

    // ── Zhipu Coding Plan ────────────────────────────────────────────────────

    private val zhipuPlan = """{"success":true,"data":{"level":"pro","limits":[
        {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12,"nextResetTime":1790000000000},
        {"type":"TOKENS_LIMIT","unit":6,"number":7,"percentage":40,"nextResetTime":1790500000000},
        {"type":"TIME_LIMIT","unit":5,"number":1,"percentage":3,"nextResetTime":1791000000000}]}}"""

    @Test
    fun `zhipu coding plan windows - hours, week, and the month's tool calls apart`() {
        val snap = ZhipuQuotaAdapter.parsePlan(zhipuPlan.toByteArray(), "open.bigmodel.cn", subject(QuotaVendor.zhipu), now = now)
        assertEquals("pro", snap.plan?.rawId)
        val plan = snap.pools.single { it.id.rawValue.endsWith(":plan") }
        assertEquals(QuotaUnit.PercentOnly, plan.unit)
        assertEquals(listOf("5h", "7d"), plan.windows.map { it.id })
        val five = plan.windows[0]
        assertTrue(same(five.reportedUsedFraction, "0.12"))
        assertEquals(18_000L, five.durationSeconds)
        assertEquals(1790000000000L, five.resetsAt)
        assertTrue(same(plan.windows[1].reportedUsedFraction, "0.4"))
        assertEquals(604_800L, plan.windows[1].durationSeconds)
        val tools = snap.pools.single { it.id.rawValue.endsWith(":tools") }
        assertEquals("month", tools.windows.single().id)
        assertEquals(QuotaWindow.CalendarPeriod.month, tools.windows.single().calendarPeriod)
        assertTrue(same(tools.windows.single().reportedUsedFraction, "0.03"))
        assertEquals(
            "tool calls do not stop the models: bound to the product, the plan to the account",
            listOf(QuotaPoolBinding.Target.Subject, QuotaPoolBinding.Target.Product("mcp")), snap.bindings.map { it.target },
        )
    }

    @Test
    fun `zhipu plan variants - week as number 1, a team's hours without a number, no reset, percent out of range`() {
        fun windows(limits: String) = ZhipuQuotaAdapter.parsePlan(
            """{"success":true,"data":{"limits":[$limits]}}""".toByteArray(), "api.z.ai", subject(QuotaVendor.zhipu), now = now,
        ).pools.flatMap { it.windows }
        assertEquals("7d", windows("""{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":5}""").single().id)
        val team = windows("""{"type":"TOKENS_LIMIT","unit":3,"percentage":1}""").single()
        assertEquals("5h", team.id)
        assertNull("no nextResetTime: no reset", team.resetsAt)
        assertTrue(same(windows("""{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":250}""").single().reportedUsedFraction, "1"))
        assertEquals("allowance", windows("""{"type":"TOKENS_LIMIT","unit":9,"number":1,"percentage":7}""").single().id)
        // A limit without a percentage tells nothing and is left out.
        val none = runCatching { windows("""{"type":"TOKENS_LIMIT","unit":3,"number":5}""") }
        assertEquals(QuotaError.Kind.unsupportedResponse, failure(none).kind)
        assertNull(
            "no level: no plan name",
            ZhipuQuotaAdapter.parsePlan(
                """{"success":true,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":1}]}}""".toByteArray(),
                "api.z.ai", subject(QuotaVendor.zhipu), now = now,
            ).plan,
        )
    }

    @Test
    fun `zhipu plan refusals and rate limits arrive as HTTP 200`() {
        fun kind(body: String) = failure(runCatching {
            ZhipuQuotaAdapter.parsePlan(body.toByteArray(), "open.bigmodel.cn", subject(QuotaVendor.zhipu), now = now)
        }).kind
        assertEquals(QuotaError.Kind.unauthorized, kind("""{"code":1001,"msg":"令牌已过期","success":false}"""))
        assertEquals(QuotaError.Kind.rateLimited, kind("""{"code":1302,"msg":"并发数过高","success":false}"""))
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"success":true}"""))
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"success":true,"data":{"limits":[]}}"""))
    }

    @Test
    fun `a coding plan endpoint asks the plan with the bare key, any other endpoint the balance`() {
        val planDesc = desc("https://open.bigmodel.cn/api/coding/paas/v4")
        assertTrue(ZhipuQuotaAdapter.isCodingPlan(planDesc))
        assertTrue(ZhipuQuotaAdapter.isCodingPlan(desc("https://api.z.ai/api/coding/paas/v4/")))
        assertFalse(ZhipuQuotaAdapter.isCodingPlan(desc("https://open.bigmodel.cn/api/paas/v4")))
        assertFalse(ZhipuQuotaAdapter.isCodingPlan(desc("https://open.bigmodel.cn/api/anthropic")))
        val (t, r) = fetch(planDesc, 200, zhipuPlan)
        assertTrue(r.exceptionOrNull()?.toString(), r.isSuccess)
        assertEquals(listOf("https://open.bigmodel.cn/api/monitor/usage/quota/limit"), t.urls)
        assertEquals("the key as it is, with no Bearer prefix", "sk-secret-key", t.sentHeaders.single()["Authorization"])
        val (z, _) = fetch(desc("https://api.z.ai/api/coding/paas/v4"), 200, zhipuPlan)
        assertEquals(listOf("https://api.z.ai/api/monitor/usage/quota/limit"), z.urls)
    }

    // ── StepFun ──────────────────────────────────────────────────────────────

    @Test
    fun `stepfun balance, yuan on com and dollars on ai`() {
        val body = """{"object":"account","type":"prepaid","balance":26.00,"total_cash_balance":0.00,"total_voucher_balance":26.00}"""
        val cn = StepFunQuotaAdapter.parse(body.toByteArray(), "api.stepfun.com", subject(QuotaVendor.stepFun), now = now).pools.single()
        assertEquals(QuotaUnit.Currency("CNY"), cn.unit)
        assertTrue(same(cn.amounts?.remaining, "26"))
        assertTrue("lifetime totals are not a breakdown of what is left", cn.amounts!!.breakdown.isEmpty())
        val intl = StepFunQuotaAdapter.parse(
            """{"object":"account","type":"prepaid","balance":0.00,"total_cash_balance":0.00,"total_voucher_balance":0.00}""".toByteArray(),
            "api.stepfun.ai", subject(QuotaVendor.stepFun), now = now,
        ).pools.single()
        assertEquals(QuotaUnit.Currency("USD"), intl.unit)
        assertTrue(same(intl.amounts?.remaining, "0"))
        val missing = runCatching { StepFunQuotaAdapter.parse("""{"object":"account"}""".toByteArray(), "api.stepfun.com", subject(QuotaVendor.stepFun), now = now) }
        assertEquals(QuotaError.Kind.unsupportedResponse, failure(missing).kind)
        val (t, r) = fetch(desc("https://api.stepfun.ai/v1"), 200, body)
        assertTrue(r.isSuccess)
        assertEquals(listOf("https://api.stepfun.ai/v1/accounts"), t.urls)
        assertEquals(QuotaError.Kind.unauthorized, failure(fetch(desc("https://api.stepfun.com/v1"), 401, "{}").second).kind)
    }

    // ── MiniMax Coding Plan ──────────────────────────────────────────────────

    private val h = 3_600_000L

    @Test
    fun `minimax plan - remaining percentages become used, a used-up window is full, an absent bucket is left out`() {
        val body = """{"model_remains":[
            {"model_name":"general","start_time":1790800000000,"end_time":${1790800000000 + 5 * h},
             "current_interval_remaining_percent":72,"current_interval_status":1,"current_interval_total_count":0,
             "weekly_start_time":1790500000000,"weekly_end_time":${1790500000000 + 168 * h},
             "current_weekly_remaining_percent":90,"current_weekly_status":1,"current_weekly_total_count":0},
            {"model_name":"video","start_time":1790800000000,"end_time":${1790800000000 + 24 * h},
             "current_interval_remaining_percent":40,"current_interval_status":2,"current_interval_total_count":3,
             "current_weekly_status":3,"current_weekly_total_count":0},
            {"model_name":"music","current_interval_remaining_percent":100,"current_interval_status":3,"current_interval_total_count":0,
             "current_weekly_remaining_percent":100,"current_weekly_status":3,"current_weekly_total_count":0}],
            "base_resp":{"status_code":0,"status_msg":"success"}}"""
        val snap = MiniMaxPlanQuotaAdapter.parse(body.toByteArray(), subjectId = subject(QuotaVendor.miniMax), now = now)
        assertEquals("general and video; music is not in the plan", 2, snap.pools.size)
        val general = snap.pools[0]
        assertEquals("MiniMax Coding Plan", general.vendorLabel)
        assertEquals(listOf("5h", "7d"), general.windows.map { it.id })
        assertTrue(same(general.windows[0].reportedUsedFraction, "0.28"))
        assertEquals(18_000L, general.windows[0].durationSeconds)
        assertEquals(1790800000000 + 5 * h, general.windows[0].resetsAt)
        assertTrue(same(general.windows[1].reportedUsedFraction, "0.1"))
        assertEquals(QuotaUnit.PercentOnly, general.unit)
        val video = snap.pools[1]
        assertEquals("Video", video.vendorLabel)
        assertEquals("status 2 is used up whatever the percentage says; the unlimited week is no window", listOf("1d"), video.windows.map { it.id })
        assertTrue(same(video.windows.single().reportedUsedFraction, "1"))
        assertEquals(listOf(QuotaPoolBinding.Target.Subject, QuotaPoolBinding.Target.Product("video")), snap.bindings.map { it.target })
    }

    @Test
    fun `minimax counts - the usage field is read as used or as remaining, whichever the percentage agrees with`() {
        val body = """{"model_remains":[
            {"model_name":"general","start_time":1791100800000,"end_time":${1791100800000 + 5 * h},
             "current_interval_total_count":0,"current_interval_usage_count":0,"current_interval_remaining_percent":94,"current_interval_status":1,
             "weekly_start_time":1791043200000,"weekly_end_time":${1791043200000 + 168 * h},
             "current_weekly_total_count":0,"current_weekly_usage_count":0,"current_weekly_remaining_percent":93,"current_weekly_status":1},
            {"model_name":"video","start_time":1791043200000,"end_time":${1791043200000 + 24 * h},
             "current_interval_total_count":5,"current_interval_usage_count":1,"current_interval_remaining_percent":80,"current_interval_status":1,
             "weekly_start_time":1791043200000,"weekly_end_time":${1791043200000 + 168 * h},
             "current_weekly_total_count":35,"current_weekly_usage_count":34,"current_weekly_remaining_percent":97.14,"current_weekly_status":1}],
            "base_resp":{"status_code":0,"status_msg":"success"}}"""
        val snap = MiniMaxPlanQuotaAdapter.parse(body.toByteArray(), subjectId = subject(QuotaVendor.miniMax), now = now)
        assertTrue("a bucket metered in tokens has no count", snap.pools[0].windows.all { it.amounts == null })
        val video = snap.pools[1]
        assertEquals(QuotaUnit.Custom("videos"), video.unit)
        val day = video.windows[0]
        assertTrue("1 of 5 is what is used (80 % left)", same(day.amounts?.used, "1") && same(day.amounts?.total, "5"))
        val week = video.windows[1]
        assertTrue("34 of 35 is what remains (97.14 % left): 1 used", same(week.amounts?.used, "1") && same(week.amounts?.total, "35"))

        assertNull("a count the percentage does not agree with is no count", MiniMaxPlanQuotaAdapter.count(dec("2"), dec("5"), dec("50")))
        assertNull(MiniMaxPlanQuotaAdapter.count(dec("6"), dec("5"), dec("80")))
        assertNull(MiniMaxPlanQuotaAdapter.count(dec("1"), dec("0"), dec("80")))
        assertNull(MiniMaxPlanQuotaAdapter.count(null, dec("5"), dec("80")))
        val full = MiniMaxPlanQuotaAdapter.parse(
            """{"model_remains":[{"model_name":"video","start_time":1791043200000,"end_time":${1791043200000 + 24 * h},
               "current_interval_total_count":5,"current_interval_usage_count":2,"current_interval_remaining_percent":50,"current_interval_status":1,
               "weekly_start_time":1791043200000,"weekly_end_time":${1791043200000 + 168 * h},
               "current_weekly_total_count":35,"current_weekly_usage_count":0,"current_weekly_remaining_percent":0,"current_weekly_status":2}],
               "base_resp":{"status_code":0}}""".toByteArray(),
            subjectId = subject(QuotaVendor.miniMax), now = now,
        ).pools.single()
        assertNull("2 of 5 with 50 % left fits neither reading", full.windows[0].amounts)
        assertTrue(same(full.windows[0].reportedUsedFraction, "0.5"))
        assertTrue("used up: all of the total is used", same(full.windows[1].amounts?.used, "35") && same(full.windows[1].reportedUsedFraction, "1"))
    }

    @Test
    fun `minimax - seconds or milliseconds, a refused key, a key with no plan`() {
        val seconds = MiniMaxPlanQuotaAdapter.parse(
            """{"model_remains":[{"model_name":"general","start_time":1790800000,"end_time":${1790800000 + 5 * 3600},
               "current_interval_remaining_percent":10,"current_interval_status":1,"current_weekly_status":3}],"base_resp":{"status_code":0}}""".toByteArray(),
            subjectId = subject(QuotaVendor.miniMax), now = now,
        ).pools.single().windows.single()
        assertEquals("5h", seconds.id)
        assertEquals((1790800000L + 5 * 3600) * 1000, seconds.resetsAt)
        fun kind(body: String) = failure(runCatching {
            MiniMaxPlanQuotaAdapter.parse(body.toByteArray(), subjectId = subject(QuotaVendor.miniMax), now = now)
        })
        val refused = kind("""{"base_resp":{"status_code":1004,"status_msg":"login fail"}}""")
        assertEquals(QuotaError.Kind.unauthorized, refused.kind)
        assertFalse(refused.detail.contains("login fail"))
        assertEquals(QuotaError.Kind.unauthorized, kind("""{"base_resp":{"status_code":2049,"status_msg":"invalid api key"}}""").kind)
        assertEquals(QuotaError.Kind.badResponse, kind("""{"base_resp":{"status_code":1000,"status_msg":"unknown"}}""").kind)
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"model_remains":[]}""").kind)
        val none = MiniMaxPlanQuotaAdapter.parse(
            """{"model_remains":[],"base_resp":{"status_code":0}}""".toByteArray(), subjectId = subject(QuotaVendor.miniMax), now = now,
        )
        assertTrue("a pay-as-you-go key has no plan: no pool, no card, and no error", none.pools.isEmpty() && none.bindings.isEmpty())
        for (host in listOf("api.minimaxi.com", "api.minimax.cn", "api.minimax.io")) {
            val (t, r) = fetch(desc("https://$host/v1"), 200, """{"model_remains":[],"base_resp":{"status_code":0}}""")
            assertTrue(r.isSuccess)
            assertEquals(listOf("https://$host/v1/token_plan/remains"), t.urls)
            assertEquals("sk-secret-key", t.bearers.single())
        }
    }

    // ── OpenCode Go ──────────────────────────────────────────────────────────

    @Test
    fun `opencode go windows - a window at 0 percent has no reset`() {
        val body = """{"usage":{
            "rolling":{"status":"ok","percent":0,"resetsAt":"2026-09-25T20:00:00.000Z"},
            "weekly":{"status":"ok","percent":62,"resetsAt":"2026-09-28T00:00:00.000Z"},
            "monthly":{"status":"rate-limited","percent":100,"resetsAt":"2026-10-11T00:00:00.000Z"}}}"""
        val pool = OpenCodeGoQuotaAdapter.parse(body.toByteArray(), subject(QuotaVendor.openCode), now = now).pools.single()
        assertEquals("OpenCode Go", pool.vendorLabel)
        assertEquals(listOf("5h", "7d", "month"), pool.windows.map { it.id })
        assertTrue(same(pool.windows[0].reportedUsedFraction, "0"))
        assertNull("nothing happens at that time", pool.windows[0].resetsAt)
        assertEquals(18_000L, pool.windows[0].durationSeconds)
        assertTrue(same(pool.windows[1].reportedUsedFraction, "0.62"))
        assertEquals(java.time.Instant.parse("2026-09-28T00:00:00Z").toEpochMilli(), pool.windows[1].resetsAt)
        assertEquals(QuotaWindow.CalendarPeriod.month, pool.windows[2].calendarPeriod)
        assertTrue(same(pool.windows[2].reportedUsedFraction, "1"))
        val one = OpenCodeGoQuotaAdapter.parse("""{"usage":{"rolling":{"percent":5,"resetsAt":"2026-09-25T20:00:00Z"}}}""".toByteArray(), subject(QuotaVendor.openCode), now = now)
        assertEquals(listOf("5h"), one.pools.single().windows.map { it.id })
        for (body2 in listOf("""{"usage":{}}""", """{}""", """{"usage":{"rolling":{"status":"ok"}}}""")) {
            val e = failure(runCatching { OpenCodeGoQuotaAdapter.parse(body2.toByteArray(), subject(QuotaVendor.openCode), now = now) })
            assertEquals(body2, QuotaError.Kind.unsupportedResponse, e.kind)
        }
    }

    @Test
    fun `only the go channel is asked, at the fixed usage address with a session of its own`() {
        val go = desc("https://opencode.ai/zen/go/v1", openCode = true)
        val zen = desc("https://opencode.ai/zen/v1", openCode = true)
        assertTrue(OpenCodeGoQuotaAdapter.isGo(go))
        assertTrue(OpenCodeGoQuotaAdapter.isGo(desc("https://opencode.ai/zen/go", openCode = true)))
        assertFalse(OpenCodeGoQuotaAdapter.isGo(zen))
        assertFalse(OpenCodeGoQuotaAdapter.isGo(desc("https://opencode.ai/zen/gopher/v1", openCode = true)))
        assertFalse("not without the app's own channel detection", OpenCodeGoQuotaAdapter.isGo(desc("https://opencode.ai/zen/go/v1")))
        val (t, r) = fetch(go, 200, """{"usage":{"weekly":{"percent":10,"resetsAt":"2026-09-28T00:00:00Z"}}}""")
        assertTrue(r.exceptionOrNull()?.toString(), r.isSuccess)
        assertEquals(listOf("https://opencode.ai/zen/go/v1/usage"), t.urls)
        val session = t.sentHeaders.single()["x-opencode-session"]
        assertTrue("a session id of its own", session != null && session.length >= 32)
        assertNull("the Bearer is the transport's", t.sentHeaders.single()["Authorization"])
        val (zt, zr) = fetch(zen, 200, "{}")
        assertTrue("Zen: nothing is requested", zt.urls.isEmpty() && zr.isFailure)
        assertEquals(QuotaError.Kind.forbidden, failure(fetch(go, 403, "{}").second).kind)
        assertEquals("https://opencode.ai/auth", QuotaConsoleLink.url(zen))
    }

    // ── ModelScope ───────────────────────────────────────────────────────────

    @Test
    fun `modelscope balance is available_balance in its own credit`() {
        val body = """{"success":true,"data":{"total_balance":1500,"available_balance":1300,"frozen_amount":200},"request_id":"r1"}"""
        val pool = ModelScopeQuotaAdapter.parse(body.toByteArray(), subject(QuotaVendor.modelScope), now = now).pools.single()
        assertEquals(QuotaUnit.Credits("魔粒"), pool.unit)
        assertTrue("not the total, which holds what running tasks froze", same(pool.amounts?.remaining, "1300"))
        fun kind(b: String) = failure(runCatching { ModelScopeQuotaAdapter.parse(b.toByteArray(), subject(QuotaVendor.modelScope), now = now) })
        val refused = kind("""{"success":false,"message":"invalid token for user alice"}""")
        assertEquals(QuotaError.Kind.badResponse, refused.kind)
        assertFalse(refused.detail.contains("alice"))
        assertEquals(QuotaError.Kind.unsupportedResponse, kind("""{"success":true,"data":{"total_balance":1500}}""").kind)
        val (t, r) = fetch(desc("https://api-inference.modelscope.cn/v1"), 200, body)
        assertTrue(r.isSuccess)
        assertEquals("the account host, fixed", listOf("https://modelscope.cn/openapi/v1/magicubes/balance"), t.urls)
    }

    // ── Ollama Cloud ─────────────────────────────────────────────────────────

    private val ollamaPro = """{"included":{"balance_usd":72.5,"allowance_usd":100,
        "period":{"from":"2026-09-15T09:30:00Z","until":"2026-10-15T09:30:00Z"}},"purchased":{"balance_usd":25.0}}"""

    @Test
    fun `ollama - the month's included allowance and the bought credits`() {
        val snap = OllamaCloudQuotaAdapter.parse(ollamaPro.toByteArray(), subject(QuotaVendor.ollamaCloud), now = now)
        val allowance = snap.pools.single { it.kind == QuotaPool.Kind.allowance }
        assertEquals(QuotaUnit.Currency("USD"), allowance.unit)
        val w = allowance.windows.single()
        assertEquals("month", w.id)
        assertTrue(same(w.amounts?.total, "100") && same(w.amounts?.used, "27.5") && same(w.amounts?.remaining, "72.5"))
        assertEquals(java.time.Instant.parse("2026-10-15T09:30:00Z").toEpochMilli(), w.resetsAt)
        val credits = snap.pools.single { it.kind == QuotaPool.Kind.prepaidBalance }
        assertTrue(same(credits.amounts?.remaining, "25"))
        assertEquals(2, snap.bindings.size)
    }

    @Test
    fun `ollama - an early plan's session and weekly limits, as what is used`() {
        val legacy = """{"included":{"session":{"remaining_percent":75,"resets_at":"2026-10-01T07:00:00Z"},
            "weekly":{"remaining_percent":40,"resets_at":"2026-10-05T00:00:00Z"}},"purchased":{"balance_usd":25.0}}"""
        val snap = OllamaCloudQuotaAdapter.parse(legacy.toByteArray(), subject(QuotaVendor.ollamaCloud), now = now)
        val plan = snap.pools.single { it.kind == QuotaPool.Kind.usageWindow }
        assertEquals(listOf("session", "7d"), plan.windows.map { it.id })
        assertTrue(same(plan.windows[0].reportedUsedFraction, "0.25") && same(plan.windows[1].reportedUsedFraction, "0.6"))
        assertNull("the reply does not say how long a session is", plan.windows[0].durationSeconds)
        assertEquals(604_800L, plan.windows[1].durationSeconds)
        assertTrue(snap.pools.none { it.kind == QuotaPool.Kind.allowance })
        assertTrue(same(snap.pools.single { it.kind == QuotaPool.Kind.prepaidBalance }.amounts?.remaining, "25"))
    }

    @Test
    fun `ollama - what is left out is unknown, and a reply with no figure shows no card`() {
        fun parse(body: String) = OllamaCloudQuotaAdapter.parse(body.toByteArray(), subject(QuotaVendor.ollamaCloud), now = now)
        val noBought = parse("""{"included":{"balance_usd":0,"allowance_usd":20,"period":{"from":"2026-10-01T00:00:00Z","until":"2026-11-01T00:00:00Z"}}}""")
        assertEquals("no purchased: only the allowance, all of it used", 1, noBought.pools.size)
        assertTrue(same(noBought.pools.single().windows.single().amounts?.used, "20"))
        val spent = parse("""{"included":{"balance_usd":5,"allowance_usd":20,"period":null},"purchased":{"balance_usd":0}}""")
        assertEquals(2, spent.pools.size)
        assertEquals("no period: an allowance with no reset", "allowance", spent.pools[0].windows.single().id)
        assertNull(spent.pools[0].windows.single().resetsAt)
        assertTrue("credits bought and spent are $0, said", same(spent.pools[1].amounts?.remaining, "0"))
        assertTrue("more left than the allowance is not negative use", same(parse("""{"included":{"balance_usd":30,"allowance_usd":20}}""").pools.single().windows.single().amounts?.used, "0"))
        for (body in listOf("""{"included":{}}""", """{"included":{"allowance_usd":0,"balance_usd":0}}""", """{"purchased":{}}""", """{"included":{"allowance_usd":20}}""")) {
            assertTrue(body, parse(body).pools.isEmpty())
        }
        val e = failure(runCatching { parse("""{"user":"alice@example.com"}""") })
        assertEquals(QuotaError.Kind.unsupportedResponse, e.kind)
        assertFalse(e.detail.contains("alice"))
        val (t, r) = fetch(desc("https://ollama.com/v1"), 200, ollamaPro)
        assertTrue(r.isSuccess)
        assertEquals(listOf("https://ollama.com/api/balance"), t.urls)
        assertEquals(QuotaError.Kind.unauthorized, failure(fetch(desc("https://ollama.com/v1"), 401, """{"error":"invalid credentials"}""").second).kind)
    }

    // ── AiHubMix ─────────────────────────────────────────────────────────────

    @Test
    fun `aihubmix - total_usage is the dollars left, and a key without a limit shows no negative figure`() {
        fun pool(body: String) = AiHubMixQuotaAdapter.parse(body.toByteArray(), subject(QuotaVendor.aiHubMix), now = now).pools.single()
        val left = pool("""{"object":"list","total_usage":12.5}""")
        assertEquals(QuotaPool.Kind.prepaidBalance, left.kind)
        assertEquals(QuotaUnit.Currency("USD"), left.unit)
        assertTrue(same(left.amounts?.remaining, "12.5"))
        assertTrue(same(pool("""{"object":"list","total_usage":0}""").amounts?.remaining, "0"))
        for (body in listOf("""{"object":"list","total_usage":-1}""", """{"object":"list","total_usage":-0.000002}""")) {
            val none = pool(body)
            assertNull("no amount at all", none.amounts)
            assertTrue(none.unlimited)
            assertEquals(AiHubMixQuotaAdapter.NO_KEY_BALANCE, none.vendorLabel)
            assertEquals("titled by its label", QuotaPool.Kind.spendCap, none.kind)
        }
        val e = failure(runCatching { pool("""{"object":"list"}""") })
        assertEquals(QuotaError.Kind.unsupportedResponse, e.kind)
        val (t, r) = fetch(desc("https://aihubmix.com/v1"), 200, """{"object":"list","total_usage":12.5}""")
        assertTrue(r.isSuccess)
        assertEquals(listOf("https://aihubmix.com/dashboard/billing/remain"), t.urls)
    }

    // ── Shared ───────────────────────────────────────────────────────────────

    @Test
    fun `no request is built from the instance's path, and every one goes to https`() {
        val bases = listOf(
            "https://open.bigmodel.cn/api/paas/v4/../../evil", "https://api.stepfun.com/v1?x=https://evil.example.invalid",
            "https://api.minimax.io/v1/evil", "https://api-inference.modelscope.cn/evil/v1", "https://ollama.com/evil", "https://aihubmix.com/evil/v1",
        )
        for (base in bases) {
            val (t, _) = fetch(desc(base), 200, "{}")
            val url = t.urls.single()
            assertTrue(url, url.startsWith("https://") && !url.contains("evil"))
        }
    }

    @Test
    fun `percentages stay within 0 and 1`() {
        assertTrue(same(percentAsFraction(dec("-5")), "0"))
        assertTrue(same(percentAsFraction(dec("37")), "0.37"))
        assertTrue(same(percentAsFraction(dec("140")), "1"))
    }
}
