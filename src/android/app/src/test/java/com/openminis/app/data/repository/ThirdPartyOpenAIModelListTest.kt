package com.openminis.app.data.repository

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FIX-261118-01] An OpenAI-compatible server added through "OpenAI > Or
 * Configure Manually" (a token and a base URL) is saved as a sign-in
 * instance. It got the built-in GPT list, and its refresh asked ChatGPT's
 * backend instead of the server.
 */
class ThirdPartyOpenAIModelListTest {
    private fun third(base: String?, openAI: Boolean = true) = ModelListReconcile.isThirdPartyOpenAI(openAI, base)

    @Test fun `a base URL that is not OpenAI's own is a third party`() {
        assertTrue(third("http://10.0.0.5:8000/v1"))
        assertTrue(third("https://llm.example.co.kr"))
        assertFalse(third(null))
        assertFalse(third("  "))
        assertFalse(third("https://api.openai.com/v1"))
        assertFalse(third("https://API.OpenAI.com"))
        assertFalse(third("https://chatgpt.com/backend-api"))
        assertFalse("other provider types have their own lists", third("http://10.0.0.5:8000", openAI = false))
    }

    @Test fun `a third-party instance is never seeded, a sign-in or a key on the official endpoint is`() {
        assertFalse(ModelListReconcile.seedsBuiltIn(isThirdPartyOpenAI = true))
        assertTrue(ModelListReconcile.seedsBuiltIn(isThirdPartyOpenAI = false))
    }

    @Test fun `only an OpenAI sign-in on OpenAI's own endpoint asks the Codex backend`() {
        assertTrue(ModelListReconcile.usesCodexDiscovery(isOpenAIType = true, isOAuth = true, customBaseURL = null))
        assertTrue(ModelListReconcile.usesCodexDiscovery(true, true, "https://chatgpt.com/backend-api"))
        assertFalse("a token for someone else's server", ModelListReconcile.usesCodexDiscovery(true, true, "http://10.0.0.5:8000/v1"))
        assertFalse(ModelListReconcile.usesCodexDiscovery(true, false, null))
        assertFalse(ModelListReconcile.usesCodexDiscovery(false, true, null))
    }

    @Test fun `the repository decides both by the base URL before the credential`() {
        val repo = File("src/main/java/com/openminis/app/data/repository/ProviderRepository.kt").readText()
        assertTrue(repo.contains("ModelListReconcile.seedsBuiltIn(isThirdPartyOpenAI = isThirdPartyOpenAICompat(instance))"))
        assertFalse("the credential no longer overrides the check",
            repo.contains("instance.credentialType == ProviderCredential.oauth ||\n            !isThirdPartyOpenAICompat(instance)"))
        assertTrue(repo.contains("if (ModelListReconcile.usesCodexDiscovery("))
    }
}
