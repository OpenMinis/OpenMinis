package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.CodexClientVersion
import com.openminis.app.provider.openai.CodexModelsApi
import com.openminis.app.provider.openai.DeveloperInstructions
import com.openminis.app.provider.openai.OpenAIModelsApi
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.thinking.ThinkingRuleResolver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261212-01] GPT-6.3 Astra on the ChatGPT sign-in and the Codex client
 * version that unlocks it. Port of iOS a9f665b01 (the model, Max ceiling,
 * off sends "low") and 4499e19d1 (the version is the newer of a 0.177.3 floor
 * and npm's latest release of @openai/codex).
 */
class GPT63AstraTest {

    private val id = "gpt-6.3-astra"

    // ---- built-in list ----

    @Test
    fun `gpt-6_3-astra is in the codex oauth list, not first, with its catalogue data`() {
        val list = OpenAIModelsApi.fetchModelsOAuth()
        val ids = list.map { it.id }
        assertEquals(1, ids.count { it == id })
        assertNotEquals("a new sign-in must not start on an unprobed, plan-gated id", id, ids.first())
        assertEquals(ids.indexOf("gpt-6.2-sol") + 1, ids.indexOf(id))
        val m = list.first { it.id == id }
        assertEquals("GPT-6.3 Astra", m.displayName)
        assertEquals("OpenAI", m.provider)
        assertEquals(272_000, m.contextWindow)
        assertEquals(272_000, m.contextWindowTokens)
        assertEquals(128_000, m.maxOutputTokens)
        assertEquals(true, m.supportsReasoning)
        // The 6.2 pair still leads, as GPT62Test pins.
        assertEquals(listOf("gpt-6.2-astra", "gpt-6.2-sol"), ids.take(2))
    }

    // ---- thinking ----

    @Test
    fun `the ceiling is MAX for both spellings`() {
        for (s in listOf(id, "gpt-6-3-astra", "GPT-6.3-Astra", "gpt-6.3-astra-2026-12-11")) {
            assertEquals(s, ThinkingLevel.MAX, ThinkingLevelCatalog.declaredMaxLevel(s))
        }
        assertEquals(ThinkingLevel.MAX, OpenAIModelsApi.fetchModelsOAuth().first { it.id == id }.catalogMaxThinkingLevel)
        assertFalse(id.startsWith("gpt-6-astra"))
    }

    @Test
    fun `off never becomes none for gpt-6_3-astra`() {
        val r = ThinkingRuleResolver
        for (s in listOf(id, "gpt-6-3-astra", "openai/gpt-6.3-astra")) {
            assertTrue(s, r.rejectsNoneEffort(s))
            assertEquals(s, "low", r.offEffortForModel("none", s, null))
            assertEquals(s, "low", r.offEffortForModel("none", s, listOf("none", "low", "high"), clampDeclared = true))
            assertEquals(s, "minimal", r.offEffortForModel("minimal", s, null))
        }
        // A dated gpt-6 id is not a 6.3 id.
        assertFalse(r.rejectsNoneEffort("gpt-6-2026-01-01"))
        assertEquals("none", r.offEffortForModel("none", "gpt-6-astra", null))
    }

    @Test
    fun `thinking off on the responses path sends low`() {
        val m = LLMModel(id, id, "OpenAI", supportsReasoning = true)
        val body = OpenAIProvider(apiKey = "k", model = m, basePath = "https://api.openai.com/v1", useResponsesAPI = true)
            .buildResponsesAPIBody(
                messages = listOf(LLMMessage(LLMMessage.Role.USER, "hi")),
                systemPrompt = null,
                maxTokens = 4096,
                stream = false,
                thinkingLevel = ThinkingLevel.OFF,
            )
        assertEquals("low", body.optJSONObject("reasoning")?.optString("effort"))
    }

    @Test
    fun `the system prompt goes in as the first input item, as for 6_2`() {
        assertTrue(DeveloperInstructions.appliesTo(id))
        assertTrue(DeveloperInstructions.appliesTo("gpt-6-3-astra"))
    }

    // ---- client version ----

    @Test
    fun `the floor is 0_177_3 and npm can only raise it`() {
        val v = CodexClientVersion
        val floor = OpenAIProvider.CODEX_CLIENT_VERSION_FLOOR
        assertEquals("0.177.3", floor)
        assertEquals(floor, v.newer(floor, null))
        assertEquals(floor, v.newer(floor, "0.177.1"))
        assertEquals(floor, v.newer(floor, "0.169.0"))
        assertEquals("0.177.10", v.newer(floor, "0.177.10"))
        assertEquals("0.180.0", v.newer(floor, "0.180.0"))
        assertEquals("1.0.0", v.newer(floor, "1.0.0"))
        // Only a release counts: no alpha, no junk.
        assertEquals(floor, v.newer(floor, "0.180.0-alpha.1"))
        assertEquals(floor, v.newer(floor, "0.180"))
        assertEquals(floor, v.newer(floor, ""))
        assertEquals(floor, v.newer(floor, "a.b.c"))
        assertEquals(floor, v.newer(floor, "0.1234567.0"))
    }

    @Test
    fun `versions compare per part, numerically`() {
        val v = CodexClientVersion
        assertTrue(v.compare("0.177.10", "0.177.9") > 0)
        assertTrue(v.compare("0.99.0", "0.177.3") < 0)
        assertEquals(0, v.compare("0.177.3", "0.177.3"))
        assertTrue(v.isRelease("0.177.3"))
        assertFalse(v.isRelease("0.177.3-alpha.2"))
        assertFalse(v.isRelease("v0.177.3"))
    }

    @Test
    fun `npm's package document is read for its release version only`() {
        val v = CodexClientVersion
        assertEquals("0.177.3", v.parseNpmLatest("""{"name":"@openai/codex","version":"0.177.3"}"""))
        assertNull(v.parseNpmLatest("""{"version":"0.178.0-alpha.1"}"""))
        assertNull(v.parseNpmLatest("""{"name":"x"}"""))
        assertNull(v.parseNpmLatest("not json"))
    }

    @Test
    fun `a new version re-fetches the discovery catalogue`() {
        assertNotEquals(
            CodexModelsApi.cacheKey("acct-1", "tok", "0.169.0"),
            CodexModelsApi.cacheKey("acct-1", "tok", "0.177.3"),
        )
    }

    @Test
    fun `every codex call reads the one version, and discovery asks npm first`() {
        val provider = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        assertTrue(provider.contains("internal val CODEX_CLIENT_VERSION: String get() = CodexClientVersion.current"))
        assertFalse(provider.contains("\"0.169.0\""))
        val repo = ProductionSources.read("data/repository/ProviderRepository.kt")
        val ask = repo.indexOf("CodexClientVersion.refreshIfDue(ctx)")
        val fetch = repo.indexOf("CodexModelsApi.fetchModels(", ask)
        assertTrue(ask >= 0 && fetch > ask)
        assertTrue(ProductionSources.read("MinisApp.kt").contains("CodexClientVersion.load(this)"))
        // The npm request is the public package document and nothing else.
        val cv = ProductionSources.read("provider/openai/CodexClientVersion.kt")
        assertTrue(cv.contains("\"https://registry.npmjs.org/@openai/codex/latest\""))
        assertFalse(cv.contains("Authorization"))
    }
}
