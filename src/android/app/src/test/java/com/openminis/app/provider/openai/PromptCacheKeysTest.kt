package com.openminis.app.provider.openai

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261029-10] GH #504 (D5) + the iOS key allowlist on Android. */
class PromptCacheKeysTest {

    @Test fun `azure GPT-5_6+ and GPT-6 share the key, older or unnamed deployments do not`() {
        for (id in listOf("gpt-6", "gpt-6-sol", "gpt-6.1-sol", "GPT-6-Luna", "gpt-5.6-terra", "gpt-5.7", "gpt-7", "azure/gpt-6")) {
            assertTrue(id, PromptCacheKeys.azureShares(true, id))
        }
        for (id in listOf("gpt-5.5", "gpt-5", "gpt-4.1", "gpt-4o", "o3", "my-deployment", "gpt-", "gpt-x")) {
            assertFalse(id, PromptCacheKeys.azureShares(true, id))
        }
        assertFalse(PromptCacheKeys.azureShares(false, "gpt-6"))
    }

    @Test fun `the shared key is model + system prompt, the same bytes as iOS`() {
        val a = PromptCacheKeys.azureSharedKey("gpt-6-luna", "sys")
        assertEquals(a, PromptCacheKeys.azureSharedKey("gpt-6-luna", "sys"))
        assertNotEquals(a, PromptCacheKeys.azureSharedKey("gpt-6-sol", "sys"))
        assertNotEquals(a, PromptCacheKeys.azureSharedKey("gpt-6-luna", "other"))
        assertEquals(PromptCacheKeys.hashed("azure-prefix|gpt-6-luna|sys"), a)
        assertTrue(a.matches(Regex("minis-[0-9a-f]{32}")))
    }

    @Test fun `the allowlist mirrors iOS`() {
        assertTrue(PromptCacheKeys.allowed(officialBase = true, isAzure = false, codexOAuth = false, responsesOptIn = false))
        assertTrue(PromptCacheKeys.allowed(officialBase = false, isAzure = false, codexOAuth = true, responsesOptIn = false))
        assertTrue(PromptCacheKeys.allowed(officialBase = false, isAzure = false, codexOAuth = false, responsesOptIn = true))
        assertFalse("a strict-schema gateway", PromptCacheKeys.allowed(officialBase = false, isAzure = false, codexOAuth = false, responsesOptIn = false))
        assertFalse("Azure on Chat (only its GPT-5.6+ / 6 case is added)",
            PromptCacheKeys.allowed(officialBase = false, isAzure = true, codexOAuth = false, responsesOptIn = false))
    }
}
