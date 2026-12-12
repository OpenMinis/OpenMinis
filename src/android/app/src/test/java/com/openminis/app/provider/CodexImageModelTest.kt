package com.openminis.app.provider

import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-codex-gpt-image25-android] Pins what actually goes on the wire for the
 * Codex image models.
 *
 * The distinction these cover is invisible in a diff: gpt-image-2 sends a bare
 * `{type:image_generation}` and lets the backend pick the model, while the 2.5
 * variants name themselves in that same object. Getting it backwards would
 * either pin gpt-image-2's behaviour to something the backend currently
 * chooses, or silently route sunburst/flare to the default model — and both
 * failures look like a correct request in the logs.
 *
 * `buildCodexImageBody` is private and the Codex constructor hardcodes
 * chatgpt.com, so this reaches it reflectively rather than through
 * MockWebServer. That is the honest trade: it tests body construction, not the
 * transport.
 */
class CodexImageModelTest {

    private companion object {
        val ALL_IMAGE_IDS = listOf(
            "gpt-image-2", "gpt-image-2.5-sunburst", "gpt-image-2.5-flare",
            "gpt-image-2.6-sunburst", "gpt-image-2.6-flare",
        )
    }

    private fun imageModel(id: String) = LLMModel(
        id = id,
        displayName = id,
        provider = "OpenAI",
        inputModalities = listOf("text", "image"),
        outputModalities = listOf("image"),
    )

    private fun bodyFor(modelId: String, topLevel: String = "gpt-5.5"): JSONObject {
        val provider = OpenAIProvider(
            oauthTokenProvider = { "test-token" },
            model = imageModel(modelId),
        )
        val m = OpenAIProvider::class.java
            .getDeclaredMethod("buildCodexImageBody", List::class.java, String::class.java)
            .apply { isAccessible = true }
        val messages = listOf(LLMMessage(role = LLMMessage.Role.USER, content = "a red bicycle"))
        return m.invoke(provider, messages, topLevel) as JSONObject
    }

    private fun imageTool(body: JSONObject): JSONObject =
        body.getJSONArray("tools").getJSONObject(0)

    @Test
    fun `gpt-image-2 sends a bare image_generation tool`() {
        val tool = imageTool(bodyFor("gpt-image-2"))
        assertEquals("image_generation", tool.getString("type"))
        assertFalse(
            "gpt-image-2 must not pin a model — the backend picks it",
            tool.has("model"),
        )
    }

    @Test
    fun `the 2 point 5 variants name themselves in the tool`() {
        for (id in listOf(
            "gpt-image-2.5-sunburst", "gpt-image-2.5-flare",
            "gpt-image-2.6-sunburst", "gpt-image-2.6-flare",
        )) {
            val tool = imageTool(bodyFor(id))
            assertEquals("image_generation", tool.getString("type"))
            assertEquals("tool must name $id", id, tool.getString("model"))
        }
    }

    /**
     * The envelope is the same for all three: the wire model stays gpt-5.5 and
     * only the tool object varies. A change here would mean the 2.5 variants
     * took a different request shape, not just a different image model.
     */
    @Test
    fun `every codex image model keeps the same wire envelope`() {
        for (id in ALL_IMAGE_IDS) {
            val body = bodyFor(id)
            assertEquals("wire model for $id", "gpt-5.5", body.getString("model"))
            assertEquals("outer model is the one chosen", "gpt-6.1-sol", bodyFor(id, "gpt-6.1-sol").getString("model"))
            assertTrue("$id must still stream", body.getBoolean("stream"))
            assertEquals("$id must send exactly one tool", 1, body.getJSONArray("tools").length())
        }
    }

    /**
     * [FIX-261105-15] (INV-261105-04) The Codex image request carries no
     * `reasoning` at all. With `reasoning.effort=low` on the envelope, the
     * backend now copies that effort into the image tool's `complexity` when
     * the tool has none, and gpt-image-2 / 2.5 answer 400 "Complexity 'low' is
     * not supported for this image model". Leaving the field out (not null) is
     * what both older and newer backends accept; `complexity` is not sent
     * either, so the backend keeps choosing it.
     */
    @Test
    fun `the codex image request sends no reasoning and no complexity`() {
        for (id in ALL_IMAGE_IDS) {
            val body = bodyFor(id)
            assertFalse("$id must not send reasoning", body.has("reasoning"))
            assertFalse("$id tool must not send complexity", imageTool(body).has("complexity"))
            assertEquals(
                "$id envelope keys",
                setOf("model", "instructions", "input", "store", "tools", "include", "tool_choice", "parallel_tool_calls", "stream"),
                body.keys().asSequence().toSet(),
            )
            val expectedTool = if (id == "gpt-image-2") setOf("type") else setOf("type", "model")
            assertEquals("$id tool keys", expectedTool, imageTool(body).keys().asSequence().toSet())
            assertEquals("auto", body.getString("tool_choice"))
            assertTrue(body.getBoolean("parallel_tool_calls"))
            assertFalse(body.getBoolean("store"))
            assertEquals(0, body.getJSONArray("include").length())
        }
    }

    /**
     * [FIX-261105-16] /codex/images/generations takes the Images-API shape:
     * the image model itself, the prompt and n. No outer model, reasoning,
     * complexity, stream or tool fields.
     */
    @Test
    fun `the images endpoint body is model, prompt and n for every image model`() {
        for (id in ALL_IMAGE_IDS) {
            val provider = OpenAIProvider(oauthTokenProvider = { "t" }, model = imageModel(id))
            val body = provider.buildCodexImagesEndpointBody("a red bicycle")
            assertEquals("$id keys", setOf("model", "prompt", "n"), body.keys().asSequence().toSet())
            assertEquals(id, body.getString("model"))
            assertEquals("a red bicycle", body.getString("prompt"))
            assertEquals(1, body.getInt("n"))
        }
    }

    @Test
    fun `the default codex image route is the images endpoint with fallback`() {
        val provider = OpenAIProvider(oauthTokenProvider = { "t" }, model = imageModel("gpt-image-2"))
        assertEquals(OpenAIProvider.CodexImageRoute.AUTO, provider.codexImageRoute)
    }

    @Test
    fun `which images endpoint failures fall back to responses`() {
        fun pe(status: Int?) = com.openminis.app.data.model.LLMError.ProviderError("x", httpStatus = status)
        assertTrue(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(pe(404)))
        assertTrue(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(pe(403)))
        assertTrue(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(pe(400)))
        assertTrue("unreadable reply", OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(pe(null)))
        assertFalse(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(pe(500)))
        assertFalse(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(com.openminis.app.data.model.LLMError.InvalidApiKey()))
        assertFalse(OpenAIProvider.shouldTryResponsesAfterImagesEndpoint(
            com.openminis.app.data.model.LLMError.NetworkError(java.io.IOException("x"))))
    }

    /**
     * [FEAT-261106-02] Every image model the picker offers takes the Codex
     * image route, and the tool object names the model for all of them except
     * gpt-image-2. A picker entry the router did not recognise would go down
     * the Responses text path and fail as an unknown model.
     */
    @Test
    fun `every listed codex image model is routed and named consistently`() {
        val listed = com.openminis.app.provider.openai.OpenAIModelsApi.codexImageModels()
        assertEquals(ALL_IMAGE_IDS, listed.map { it.id })
        for (m in listed) {
            assertTrue("${m.id} must take the Codex image route", OpenAIProvider.isCodexImageModelId(m.id))
            assertEquals(listOf("text", "image"), m.inputModalities)
            assertEquals(listOf("image"), m.outputModalities)
            val tool = imageTool(bodyFor(m.id))
            if (m.id == "gpt-image-2") {
                assertFalse("gpt-image-2 stays bare", tool.has("model"))
            } else {
                assertEquals(m.id, tool.getString("model"))
            }
        }
        assertEquals("GPT Image 2.6 Sunburst", listed.first { it.id == "gpt-image-2.6-sunburst" }.displayName)
        assertEquals("GPT Image 2.6 Flare", listed.first { it.id == "gpt-image-2.6-flare" }.displayName)
        assertFalse("no bare 2.6 id", listed.any { it.id == "gpt-image-2.6" })
    }

    /** The prompt is carried through, so a body that builds is not an empty one. */
    @Test
    fun `the user prompt reaches the request`() {
        val input = bodyFor("gpt-image-2.5-flare").getJSONArray("input").getJSONObject(0)
        assertTrue(input.getString("content").contains("a red bicycle"))
    }
}
