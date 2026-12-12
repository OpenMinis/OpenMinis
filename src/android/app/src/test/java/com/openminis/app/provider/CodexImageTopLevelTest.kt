package com.openminis.app.provider

import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * [FIX-261105-16] (INV-261105-04) The outer `model` of a Codex image request.
 *
 * It only triggers the image_generation tool, but the Codex backend refuses a
 * model the ChatGPT account cannot use: a fixed "gpt-5.5" failed on the
 * Pixel 6 account with "The 'gpt-5.5' model is not supported when using Codex
 * with a ChatGPT account". These pin the choice (iOS
 * `resolveCodexTopLevelModel`) and the bounded fallback.
 */
class CodexImageTopLevelTest {

    private fun text(id: String) = LLMModel(
        id = id, displayName = id, provider = "OpenAI",
        inputModalities = listOf("text", "image"), outputModalities = listOf("text"),
    )

    private fun image(id: String) = LLMModel(
        id = id, displayName = id, provider = "OpenAI",
        inputModalities = listOf("text", "image"), outputModalities = listOf("image"),
    )

    /** The list on the Pixel 6 "OpenAI (2)" instance, in its stored order. */
    private val pixelList = listOf(
        text("gpt-6.1-sol"), text("gpt-6-astra"), text("gpt-6.1-terra"), text("gpt-6-sol"),
        text("gpt-6-luna"), text("gpt-5.6-sol"), text("gpt-5.6-terra"), text("gpt-5.6-luna"),
        image("gpt-image-2"), image("gpt-image-2.5-sunburst"), image("gpt-image-2.5-flare"),
        text("gpt-5.5"), text("gpt-5.4"), text("gpt-5.4-mini"),
    )

    private fun refused(model: String) =
        LLMError.ProviderError("[400] The '$model' model is not supported when using Codex with a ChatGPT account.", httpStatus = 400)

    @Test
    fun `highest version text model first, image models never, three at most`() {
        assertEquals(
            listOf("gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra"),
            OpenAIProvider.codexImageTopLevelCandidates(pixelList, cached = null),
        )
    }

    @Test
    fun `the outer model that worked last time goes first`() {
        assertEquals(
            listOf("gpt-5.6-sol", "gpt-6.1-sol", "gpt-6.1-terra"),
            OpenAIProvider.codexImageTopLevelCandidates(pixelList, cached = "gpt-5.6-sol"),
        )
        // A cached value that is already the top candidate is not repeated.
        assertEquals(
            listOf("gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra"),
            OpenAIProvider.codexImageTopLevelCandidates(pixelList, cached = "gpt-6.1-sol"),
        )
    }

    @Test
    fun `gpt-5_5 is the last resort only when nothing is listed`() {
        assertEquals(listOf("gpt-5.5"), OpenAIProvider.codexImageTopLevelCandidates(emptyList(), null))
        assertEquals(
            listOf("gpt-5.5"),
            OpenAIProvider.codexImageTopLevelCandidates(listOf(image("gpt-image-2"), text("o3"), text("codex-mini")), null),
        )
        // Same version: the instance's own order decides.
        assertEquals(
            listOf("gpt-5.4-mini", "gpt-5.4"),
            OpenAIProvider.codexImageTopLevelCandidates(listOf(text("gpt-5.4-mini"), text("gpt-5.4")), null),
        )
    }

    @Test
    fun `version ordering compares numerically, not as text`() {
        assertEquals(
            listOf("gpt-10", "gpt-5.10", "gpt-5.9"),
            OpenAIProvider.codexImageTopLevelCandidates(
                listOf(text("gpt-5.9"), text("gpt-10"), text("gpt-5.10"), text("gpt-5")), null,
            ),
        )
        assertEquals(listOf(6, 1), OpenAIProvider.gptVersionTuple("gpt-6.1-sol"))
        assertEquals(listOf(5), OpenAIProvider.gptVersionTuple("gpt-5"))
    }

    @Test
    fun `a refused outer model moves on to the next and the one that works is reported`() = runBlocking {
        val tried = mutableListOf<String>()
        var succeeded: String? = null
        val out = OpenAIProvider.withCodexTopLevelFallback(
            candidates = listOf("gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra"),
            onSuccess = { succeeded = it },
        ) { top ->
            tried += top
            if (top == "gpt-6.1-sol") flow { throw refused(top) } else flowOf("image from $top")
        }.toList()
        assertEquals(listOf("image from gpt-6.1-terra"), out)
        assertEquals(listOf("gpt-6.1-sol", "gpt-6.1-terra"), tried)
        assertEquals("gpt-6.1-terra", succeeded)
    }

    @Test
    fun `when every candidate is refused the last refusal is the error`() = runBlocking {
        val tried = mutableListOf<String>()
        try {
            OpenAIProvider.withCodexTopLevelFallback(listOf("a", "b", "c")) { top ->
                tried += top
                flow<String> { throw refused(top) }
            }.toList()
            fail("expected the refusal")
        } catch (e: LLMError.ProviderError) {
            assertTrue(e.message!!.contains("'c'"))
        }
        assertEquals(listOf("a", "b", "c"), tried)
    }

    @Test
    fun `any other error is the answer, no second attempt`() = runBlocking {
        val tried = mutableListOf<String>()
        try {
            OpenAIProvider.withCodexTopLevelFallback(listOf("a", "b")) { top ->
                tried += top
                flow<String> { throw LLMError.ProviderError("[400] Complexity 'low' is not supported", httpStatus = 400) }
            }.toList()
            fail("expected the error")
        } catch (e: LLMError.ProviderError) {
            assertTrue(e.message!!.contains("Complexity"))
        }
        assertEquals(listOf("a"), tried)
    }

    @Test
    fun `a failure after output started is not retried`() = runBlocking {
        val tried = mutableListOf<String>()
        try {
            OpenAIProvider.withCodexTopLevelFallback(listOf("a", "b")) { top ->
                tried += top
                flow { emit("partial"); throw refused(top) }
            }.toList()
            fail("expected the error")
        } catch (_: LLMError.ProviderError) {
        }
        assertEquals(listOf("a"), tried)
    }

    @Test
    fun `the remembered outer model is per instance`() {
        OpenAIProvider.clearCodexImageTopLevelCache()
        OpenAIProvider.rememberCodexImageTopLevel("inst-1", "gpt-6.1-terra")
        assertEquals("gpt-6.1-terra", OpenAIProvider.cachedCodexImageTopLevel("inst-1"))
        assertEquals(null, OpenAIProvider.cachedCodexImageTopLevel("inst-2"))
        OpenAIProvider.clearCodexImageTopLevelCache()
    }

    @Test
    fun `image model family and which ids name themselves in the tool`() {
        for (id in listOf("gpt-image-2", "gpt-image-2.5-sunburst", "gpt-image-2.5-flare", "gpt-image-2.6-sunburst", "gpt-image-2.6-flare")) {
            assertTrue(id, OpenAIProvider.isCodexImageModelId(id))
        }
        for (id in listOf("gpt-image-1", "gpt-image-20", "gpt-5.5", "dall-e-3")) {
            assertFalse(id, OpenAIProvider.isCodexImageModelId(id))
        }
        assertFalse(OpenAIProvider.codexImageToolNamesModel("gpt-image-2"))
        assertTrue(OpenAIProvider.codexImageToolNamesModel("gpt-image-2.5-flare"))
        assertTrue(OpenAIProvider.codexImageToolNamesModel("gpt-image-2.6-sunburst"))
        assertFalse(OpenAIProvider.codexImageToolNamesModel("gpt-5.5"))
    }

    @Test
    fun `only the account refusal counts as a refused outer model`() {
        assertTrue(OpenAIProvider.isCodexTopLevelModelRejected(refused("gpt-5.5")))
        assertFalse(OpenAIProvider.isCodexTopLevelModelRejected(LLMError.ProviderError("[400] model_not_found", httpStatus = 400)))
        assertFalse(OpenAIProvider.isCodexTopLevelModelRejected(RuntimeException()))
    }
}
