package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PERF-261126-01] ChatViewModel.systemPromptFor read the required OAuth
 * identifier before knowing whether the provider was OAuth, so a build
 * without the identifier threw on every provider switch. Only OAuth reads it
 * now, still failing closed.
 */
class OAuthSystemPromptTest {

    private val unconfigured: () -> String = { "" }
    private val failClosed: () -> String = { throw IllegalStateException("ANTHROPIC_OAUTH_IDENTIFIER_PROMPT is not configured") }

    @Test fun `a non-OAuth provider never reads the required identifier`() {
        assertEquals("sys", OAuthSystemPrompt.forProvider(false, "sys", configured = unconfigured, required = failClosed))
        assertNull(OAuthSystemPrompt.forProvider(false, null, configured = unconfigured, required = failClosed))
    }

    @Test fun `an OAuth provider without the identifier still fails closed, prompt or not`() {
        assertThrows(IllegalStateException::class.java) {
            OAuthSystemPrompt.forProvider(true, "sys", configured = unconfigured, required = failClosed)
        }
        assertThrows(IllegalStateException::class.java) {
            OAuthSystemPrompt.forProvider(true, null, configured = unconfigured, required = failClosed)
        }
    }

    @Test fun `with the identifier configured the prefix is added for OAuth and stripped for anything else`() {
        val id: () -> String = { "ID" }
        assertEquals("ID\n\nsys", OAuthSystemPrompt.forProvider(true, "sys", configured = id, required = id))
        assertEquals("ID\n\nsys", OAuthSystemPrompt.forProvider(true, "ID\n\nsys", configured = id, required = id))
        assertEquals("sys", OAuthSystemPrompt.forProvider(false, "ID\n\nsys", configured = id, required = failClosed))
        assertEquals("sys", OAuthSystemPrompt.forProvider(false, "sys", configured = id, required = failClosed))
        assertNull(OAuthSystemPrompt.forProvider(true, null, configured = id, required = id))
    }

    @Test fun `systemPromptFor goes through the guarded helper`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val body = vm.substringAfter("private fun systemPromptFor(").substringBefore("\n    }\n")
        assertTrue(body.contains("OAuthSystemPrompt.forProvider("))
        assertTrue(!body.contains("ClaudeOAuthManager.ANTHROPIC_OAUTH_IDENTIFIER_PROMPT"))
    }
}
