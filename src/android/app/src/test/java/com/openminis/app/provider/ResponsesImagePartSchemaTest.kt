package com.openminis.app.provider

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261128-01 / GH#622] Every Responses `input_image` part this client sends
 * is schema-complete, and an image that cannot be sent degrades to text.
 *
 * Field report: an OpenAI-compatible relay that converts Responses requests to
 * Chat Completions forwarded the read_image carrier
 * `[input_text, input_image]` as `[text, {"type":"unknown"}]`, so every later
 * send of that chat 400'd. The Responses schema marks `input_image.detail` as
 * required (openai-python `ResponseInputImageParam`); we never sent it.
 *
 * Covered: the three ways an image reaches the Responses input (tool-result
 * carrier, a user turn's ImageData part, top-level imageParts), the exact wire
 * shape of the part, the degraded paths (no bytes, unsendable bytes, a
 * text-only model) and that no part type outside the Responses vocabulary is
 * ever emitted. Chat Completions is asserted unchanged.
 */
class ResponsesImagePartSchemaTest {

    private val pngBytes = byteArrayOf(
        0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    )

    /** An ISO-BMFF header that sniffs as HEIF and cannot be decoded on the JVM. */
    private val heicHeaderOnly = byteArrayOf(
        0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // ....ftyp
        0x68, 0x65, 0x69, 0x63, 0x00, 0x00, 0x00, 0x00, // heic....
        0x6D, 0x69, 0x66, 0x31, 0x68, 0x65, 0x69, 0x63, // mif1heic
    )

    private val visionModel = LLMModel(
        id = "agnes-3.0-flash",
        displayName = "Strict Vision Model",
        provider = "test",
        inputModalities = listOf("text", "image_input"),
    )

    private val textOnlyModel = visionModel.copy(id = "text-model", inputModalities = listOf("text"))

    /** Part types the Responses API defines for message content. */
    private val responsesPartTypes = setOf("input_text", "input_image", "input_audio", "input_file", "output_text")

    private fun provider(model: LLMModel = visionModel, responses: Boolean = true) = OpenAIProvider(
        apiKey = "test-key",
        model = model,
        basePath = "https://relay.invalid/v1",
        useResponsesAPI = responses,
    )

    private fun readImageHistory(bytes: ByteArray?) = listOf(
        LLMMessage(LLMMessage.Role.USER, "look at the screenshot"),
        LLMMessage(
            role = LLMMessage.Role.ASSISTANT,
            content = "",
            contentParts = listOf(
                AgentContentPart.ToolUse(id = "call_8537b4d3|fc_e129a666", name = "read_image", input = JSONObject()),
            ),
        ),
        LLMMessage(
            role = LLMMessage.Role.USER,
            content = "",
            contentParts = listOf(
                AgentContentPart.ToolResult(
                    id = "call_8537b4d3|fc_e129a666",
                    name = "read_image",
                    content = "[/var/minis/attachments/screenshots/a11y_1.png | 360x805 | 140820 bytes]",
                    imageData = bytes,
                    imageMimeType = "image/png",
                ),
            ),
        ),
        // The plain text turn that 400'd in the report.
        LLMMessage(LLMMessage.Role.USER, "reply with the number 1"),
    )

    private fun responsesBody(
        messages: List<LLMMessage>,
        model: LLMModel = visionModel,
        images: List<LLMMessage.ImagePart> = emptyList(),
    ): JSONObject = provider(model).buildResponsesAPIBody(
        messages = messages,
        systemPrompt = null,
        maxTokens = 1024,
        stream = false,
        imageParts = images,
    )

    /** Every content part of every message item in `input`. */
    private fun contentParts(body: JSONObject): List<JSONObject> {
        val input = body.getJSONArray("input")
        val out = mutableListOf<JSONObject>()
        for (i in 0 until input.length()) {
            val content = input.getJSONObject(i).opt("content") as? JSONArray ?: continue
            for (j in 0 until content.length()) out.add(content.getJSONObject(j))
        }
        return out
    }

    private fun images(body: JSONObject) = contentParts(body).filter { it.optString("type") == "input_image" }

    private fun assertOnlyResponsesPartTypes(body: JSONObject) {
        val types = contentParts(body).map { it.optString("type") }
        assertTrue(
            "only Responses content-part types may be emitted (never unknown/image/image_url); got $types",
            types.all { it in responsesPartTypes },
        )
    }

    private fun assertSchemaComplete(part: JSONObject) {
        assertEquals(
            "input_image carries exactly type, image_url and detail: $part",
            setOf("type", "image_url", "detail"),
            part.keys().asSequence().toSet(),
        )
        assertEquals("input_image", part.getString("type"))
        assertEquals("detail is the schema's documented default", "auto", part.getString("detail"))
        val url = part.get("image_url")
        assertTrue("image_url is a bare data: string on Responses, got $url", url is String && url.startsWith("data:image/png;base64,"))
    }

    // ---- the reported path: read_image result in history --------------------

    @Test
    fun `read_image carrier is input_text plus a schema-complete input_image`() {
        val body = responsesBody(readImageHistory(pngBytes))
        val input = body.getJSONArray("input")
        val carrier = (0 until input.length()).map { input.getJSONObject(it) }
            .single { it.optString("role") == "user" && it.opt("content") is JSONArray }
        val content = carrier.getJSONArray("content")
        assertEquals(2, content.length())
        val caption = content.getJSONObject(0)
        assertEquals(setOf("type", "text"), caption.keys().asSequence().toSet())
        assertEquals("input_text", caption.getString("type"))
        assertEquals("[Image returned by read_image]", caption.getString("text"))
        assertSchemaComplete(content.getJSONObject(1))
        assertOnlyResponsesPartTypes(body)
    }

    @Test
    fun `function_call_output output stays a plain string`() {
        val body = responsesBody(readImageHistory(pngBytes))
        val input = body.getJSONArray("input")
        val out = (0 until input.length()).map { input.getJSONObject(it) }
            .single { it.optString("type") == "function_call_output" }
        assertTrue("output must be a string, not a part array: $out", out.get("output") is String)
    }

    @Test
    fun `tool result without bytes sends no image part at all`() {
        for (bytes in listOf(null, ByteArray(0))) {
            val body = responsesBody(readImageHistory(bytes))
            assertEquals("no pixels, no carrier (bytes=${bytes?.size})", 0, images(body).size)
            assertFalse(body.toString().contains("[Image returned by read_image]"))
            assertOnlyResponsesPartTypes(body)
        }
    }

    @Test
    fun `tool result with unsendable bytes degrades to the text placeholder`() {
        val body = responsesBody(readImageHistory(heicHeaderOnly))
        assertEquals(0, images(body).size)
        assertTrue(
            contentParts(body).any {
                it.optString("type") == "input_text" && it.optString("text") == ImageBudget.UNSENDABLE_IMAGE_PLACEHOLDER
            },
        )
        assertOnlyResponsesPartTypes(body)
    }

    @Test
    fun `text-only model never gets a tool-result image part`() {
        val body = responsesBody(readImageHistory(pngBytes), model = textOnlyModel)
        assertEquals(0, images(body).size)
        assertOnlyResponsesPartTypes(body)
    }

    // ---- the other two image sources share the same encoder -----------------

    @Test
    fun `user turn ImageData part is schema-complete`() {
        val msg = LLMMessage(
            role = LLMMessage.Role.USER,
            content = "",
            contentParts = listOf(
                AgentContentPart.Text("what is this"),
                AgentContentPart.ImageData(data = pngBytes, mimeType = "image/png"),
            ),
        )
        val body = responsesBody(listOf(msg))
        assertSchemaComplete(images(body).single())
        assertOnlyResponsesPartTypes(body)
    }

    @Test
    fun `user turn ImageData placeholders are unchanged`() {
        val unsendable = LLMMessage(
            role = LLMMessage.Role.USER,
            content = "",
            contentParts = listOf(AgentContentPart.ImageData(data = heicHeaderOnly, mimeType = "image/heic")),
        )
        assertEquals(
            ImageBudget.UNSENDABLE_IMAGE_PLACEHOLDER,
            contentParts(responsesBody(listOf(unsendable))).single().getString("text"),
        )
        val noVision = LLMMessage(
            role = LLMMessage.Role.USER,
            content = "",
            contentParts = listOf(AgentContentPart.ImageData(data = pngBytes, mimeType = "image/png")),
        )
        assertEquals(
            "[Image attached but this model does not support vision input]",
            contentParts(responsesBody(listOf(noVision), model = textOnlyModel)).single().getString("text"),
        )
    }

    @Test
    fun `top-level image is schema-complete`() {
        val body = responsesBody(
            listOf(LLMMessage(LLMMessage.Role.USER, "describe")),
            images = listOf(LLMMessage.ImagePart(data = pngBytes, mimeType = "image/png")),
        )
        assertSchemaComplete(images(body).single())
        assertOnlyResponsesPartTypes(body)
    }

    @Test
    fun `the part builder emits the exact wire shape`() {
        // org.json's key order is not stable on the JVM: compare as a map.
        val part = OpenAIProvider.responsesInputImagePart("data:image/png;base64,AQI=")
        assertEquals(
            mapOf("type" to "input_image", "image_url" to "data:image/png;base64,AQI=", "detail" to "auto"),
            part.keys().asSequence().associateWith { part.get(it) },
        )
    }

    // ---- Chat Completions is not touched ------------------------------------

    @Test
    fun `chat completions keeps image_url objects without detail`() {
        val body = provider(responses = false).buildRequestBody(
            messages = readImageHistory(pngBytes),
            systemPrompt = null,
            maxTokens = 1024,
            stream = false,
            temperature = null,
            imageParts = emptyList(),
        )
        val s = body.toString()
        assertFalse("no Responses part types on Chat Completions", s.contains("input_image"))
        val messages = body.getJSONArray("messages")
        val parts = (0 until messages.length()).mapNotNull { messages.getJSONObject(it).opt("content") as? JSONArray }
            .flatMap { arr -> (0 until arr.length()).map { arr.getJSONObject(it) } }
            .filter { it.optString("type") == "image_url" }
        assertEquals(1, parts.size)
        assertEquals(setOf("url"), parts[0].getJSONObject("image_url").keys().asSequence().toSet())
    }
}
