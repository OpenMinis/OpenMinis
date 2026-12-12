package com.openminis.app.provider.voice

import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.VoiceProviderTemplate
import com.openminis.app.provider.BailianEndpoint
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261103-13, OpenMinis#520] A Bailian per-workspace domain
 * (`*.maas.aliyuncs.com`) routes to [AlibabaVoiceProvider] exactly like
 * dashscope.aliyuncs.com, and other OpenAI-compatible bases are left alone.
 */
class BailianVoiceRoutingTest {

    private val maas = "https://llm-0123456789abcdef.cn-beijing.maas.aliyuncs.com/compatible-mode"
    private val dashscope = "https://dashscope.aliyuncs.com/compatible-mode"

    private fun instance(base: String?) = ProviderInstance(
        id = "p",
        label = "p",
        providerType = ProviderType.openAI,
        credentialType = ProviderCredential.apiKey,
        customBaseURL = base,
    )

    private fun make(base: String?) = VoiceProviderFactory.make(instance(base), "sk-test")

    @Test
    fun `workspace maas domain gets the Alibaba provider`() {
        val p = make(maas)
        assertEquals(AlibabaVoiceProvider::class, p!!::class)
        // The user's base is kept, so ASR goes to the workspace domain.
        assertEquals("$maas/v1/chat/completions", p.composedUrlString("/v1/chat/completions"))
    }

    @Test
    fun `dashscope domain still gets the Alibaba provider`() {
        assertEquals(AlibabaVoiceProvider::class, make(dashscope)!!::class)
    }

    @Test
    fun `a plain OpenAI base still gets the generic provider`() {
        assertEquals(VoiceProvider::class, make("https://api.openai.com")!!::class)
        assertEquals(VoiceProvider::class, make(null)!!::class)
    }

    @Test
    fun `the template and the matcher agree on both domains`() {
        assertEquals("alibaba", VoiceProviderTemplate.template(maas)?.id)
        assertEquals("alibaba", VoiceProviderTemplate.template(dashscope)?.id)
        assertTrue(BailianEndpoint.matches(maas.uppercase()))
        for (b in listOf("https://api.openai.com/v1", "https://openrouter.ai/api", "https://aliyuncs.example.com", null)) {
            assertFalse("$b", BailianEndpoint.matches(b))
        }
    }

    @Test
    fun `the default Alibaba base is unchanged`() {
        val tpl = VoiceProviderTemplate.all.first { it.id == "alibaba" }
        assertEquals(dashscope, tpl.baseURL)
    }
}
