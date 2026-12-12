package com.openminis.app.data.model

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261111-03] A hosted vendor's endpoint needs its key however the base
 * URL is typed (iOS 0ce35e612 + 682682a70, ProviderTemplateTests [4b]).
 */
class ProviderEndpointTraitsTest {

    private fun instance(type: ProviderType, base: String?) = ProviderInstance(
        id = "t",
        label = "t",
        providerType = type,
        credentialType = ProviderCredential.apiKey,
        customBaseURL = base,
    )

    private val sharedTemplates: File =
        listOf(
            File("../shared/provider-templates/ProviderTemplates.json"),    // CWD = src/android
            File("../../shared/provider-templates/ProviderTemplates.json"), // CWD = src/android/app
        ).firstOrNull { it.isFile } ?: File("../../shared/provider-templates/ProviderTemplates.json")

    /** Every endpoint of the shared templates, with its template's noKey. */
    private fun sharedEndpoints(): List<Pair<String, Boolean>> {
        val root = Json.parseToJsonElement(sharedTemplates.readText()).jsonArray
        return root.flatMap { t ->
            val noKey = t.jsonObject["noKey"]?.jsonPrimitive?.boolean ?: false
            t.jsonObject["endpoints"]!!.jsonArray.map { e ->
                e.jsonObject["baseURL"]!!.jsonPrimitive.content to noKey
            }
        }
    }

    @Test
    fun `keyed hosts are exactly the shared templates' cloud hosts`() {
        val expected = sharedEndpoints().filter { !it.second }.mapNotNull { ProviderEndpointTraits.host(it.first) }.toSet()
        assertEquals(expected, ProviderEndpointTraits.KEYED_HOSTS)
    }

    @Test
    fun `every cloud endpoint needs a key however it is typed, no local one does`() {
        for ((url, noKey) in sharedEndpoints()) {
            val variants = listOf(url, "$url/", url.trimEnd('/') + "/v1", url.uppercase(), url.substringAfter("://"))
            for (v in variants) assertEquals(v, !noKey, ProviderEndpointTraits.requiresApiKey(v))
        }
    }

    @Test
    fun `every Android voice template needs a key`() {
        for (t in VoiceProviderTemplate.all) {
            assertTrue(t.name, ProviderEndpointTraits.requiresApiKey(t.baseURL))
            assertFalse(t.name, instance(ProviderType.openAI, t.baseURL).allowsEmptyAPIKey)
        }
    }

    @Test
    fun `OpenCode and DeepSeek in any spelling or path`() {
        for (u in listOf(
            "https://opencode.ai/zen/go/v1", "https://opencode.ai/zen/v1", "opencode.ai/zen/go/v1",
            "HTTPS://OPENCODE.AI/ZEN/GO/V1/", "https://opencode.ai/another/path", "https://api.deepseek.com",
            "https://api.deepseek.com/anthropic",
        )) {
            assertTrue(u, ProviderEndpointTraits.requiresApiKey(u))
            assertFalse(u, instance(ProviderType.openAI, u).allowsEmptyAPIKey)
            assertFalse(u, instance(ProviderType.anthropic, u).allowsEmptyAPIKey)
        }
    }

    @Test
    fun `relays, LAN, look-alikes and blanks stay keyless`() {
        for (u in listOf(
            "http://192.168.1.10:11434/v1", "http://localhost:1234/v1", "https://my-relay.example.com/v1",
            "https://opencode.ai.example.com/v1", "https://zen.opencode.ai/v1", "https://opencode.ai@example.com/v1",
        )) {
            assertFalse(u, ProviderEndpointTraits.requiresApiKey(u))
            assertTrue(u, instance(ProviderType.openAI, u).allowsEmptyAPIKey)
        }
        assertFalse(ProviderEndpointTraits.requiresApiKey(null))
        assertFalse(ProviderEndpointTraits.requiresApiKey("   "))
    }

    @Test
    fun `the add form uses the same rule`() {
        val form = com.openminis.app.ProductionSources.read("ui/settings/AddProviderScreen.kt")
        assertTrue(form.contains("!com.openminis.app.data.model.ProviderEndpointTraits.requiresApiKey(customBaseURL)"))
        val cfg = com.openminis.app.ProductionSources.read("data/model/ProviderConfig.kt")
        assertTrue(cfg.contains("!ProviderEndpointTraits.requiresApiKey(customBaseURL)"))
    }
}
