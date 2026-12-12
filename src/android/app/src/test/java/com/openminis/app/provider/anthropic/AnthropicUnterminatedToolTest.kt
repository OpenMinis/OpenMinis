package com.openminis.app.provider.anthropic

import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261031-17] An Anthropic-compatible relay ended the stream right after a
 * tool call's arguments - no content_block_stop, message_delta or
 * message_stop - and the call was dropped, so the turn read as an empty reply
 * twice and the run gave up. A tool block the server never closed is now
 * closed by the client when its arguments are one complete JSON object, and
 * the stream fails as truncated when they are not. Standard streams are
 * unchanged.
 */
class AnthropicUnterminatedToolTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private fun sse(vararg events: String): String =
        events.joinToString("") { "data: $it\n\n" }

    private val start = """{"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":5,"output_tokens":0}}}"""
    private fun toolStart(id: String, input: String = "{}") =
        """{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"$id","name":"shell_execute","input":$input}}"""
    private fun argDelta(json: String) =
        """{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":${JSONObject.quote(json)}}}"""
    private val blockStop = """{"type":"content_block_stop","index":1}"""
    private val toolUseStop = """{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":9}}"""
    private val messageStop = """{"type":"message_stop"}"""
    private val thinking = """{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan"}}"""

    private class Result(val chunks: List<LLMStreamChunk>, val error: Throwable?) {
        val tools get() = chunks.filterIsInstance<LLMStreamChunk.ToolCallComplete>()
        val finish get() = chunks.filterIsInstance<LLMStreamChunk.Finished>().lastOrNull()?.stopReason
    }

    private fun run(body: String): Result {
        server.enqueue(MockResponse().setHeader("Content-Type", "text/event-stream").setBody(body))
        val provider = AnthropicProvider(
            apiKey = "test-key",
            model = LLMModel("deepseek-v4.1-flash", "DeepSeek", "Relay"),
            basePath = server.url("/").toString().trimEnd('/'),
        )
        val chunks = mutableListOf<LLMStreamChunk>()
        val error = runCatching {
            runBlocking {
                chunks += provider.streamMessageClamped(
                    messages = listOf(LLMMessage(LLMMessage.Role.USER, "clone the repo")),
                    systemPrompt = null,
                    maxTokens = 1_000,
                    temperature = null,
                    imageParts = emptyList(),
                    tools = emptyList(),
                    thinkingLevel = ThinkingLevel.OFF,
                ).toList()
            }
        }.exceptionOrNull()
        // The provider fails a stream with cancel("Stream error", cause); the
        // agent loop walks the cause chain to the LLMError
        // (ChatViewModel.unwrapFlowException), and so does this.
        val llmError = generateSequence(error) { it.cause }.firstOrNull { it is LLMError }
        return Result(chunks, llmError ?: error)
    }

    private val args = """{"tool_title":"Clone repo","command":"git clone https://example.com/r.git"}"""

    @Test fun `a standard tool stream is unchanged`() {
        val r = run(sse(start, thinking, toolStart("t1"), argDelta(args.take(20)), argDelta(args.drop(20)), blockStop, toolUseStop, messageStop))
        assertNull(r.error)
        assertEquals(1, r.tools.size)
        assertEquals(JSONObject(args).toString(), r.tools[0].args.toString())
        assertEquals("tool_use", r.finish)
    }

    @Test fun `a tool call cut off by EOF with complete arguments is closed and run`() {
        val r = run(sse(start, thinking, toolStart("t1"), argDelta(args.take(30)), argDelta(args.drop(30))))
        assertNull(r.error)
        assertEquals(listOf("t1"), r.tools.map { it.id })
        assertEquals("git clone https://example.com/r.git", r.tools[0].args.getString("command"))
        assertNull("no stop reason is invented", r.finish)
    }

    @Test fun `a tool call ended by DONE is closed the same way`() {
        val r = run(sse(start, toolStart("t1"), argDelta(args), "[DONE]"))
        assertNull(r.error)
        assertEquals(listOf("t1"), r.tools.map { it.id })
    }

    @Test fun `a tool call with truncated arguments is never run and fails as truncated`() {
        val r = run(sse(start, thinking, toolStart("t1"), argDelta("""{"command":"git clone https://exa""")))
        assertTrue(r.tools.isEmpty())
        assertTrue("${r.error}", r.error is LLMError.TransientError)
        assertTrue(r.error!!.message!!.contains("middle of a tool call"))
    }

    @Test fun `arguments followed by junk are not taken as complete`() {
        val r = run(sse(start, toolStart("t1"), argDelta("""{"command":"ls"}{"command":"rm""")))
        assertTrue(r.tools.isEmpty())
        assertTrue(r.error is LLMError.TransientError)
    }

    @Test fun `a tool block opened with no arguments at all is not run`() {
        val r = run(sse(start, toolStart("t1")))
        assertTrue(r.tools.isEmpty())
        assertTrue(r.error is LLMError.TransientError)
    }

    @Test fun `input sent whole in content_block_start is used when no delta follows`() {
        val r = run(sse(start, toolStart("t1", args), blockStop, toolUseStop, messageStop))
        assertNull(r.error)
        assertEquals("Clone repo", r.tools.single().args.getString("tool_title"))
    }

    @Test fun `input in content_block_start with no stop at all is used too`() {
        val r = run(sse(start, toolStart("t1", args)))
        assertNull(r.error)
        assertEquals("t1", r.tools.single().id)
    }

    @Test fun `deltas win over a start input`() {
        val r = run(sse(start, toolStart("t1", """{"command":"old"}"""), argDelta("""{"command":"new"}"""), blockStop, toolUseStop))
        assertEquals("new", r.tools.single().args.getString("command"))
    }

    @Test fun `a missing stop between two tool blocks closes the first`() {
        val second = toolStart("t2").replace("\"index\":1", "\"index\":2")
        val r = run(sse(start, toolStart("t1"), argDelta("""{"command":"a"}"""), second, argDelta("""{"command":"b"}"""), blockStop, toolUseStop, messageStop))
        assertNull(r.error)
        assertEquals(listOf("t1", "t2"), r.tools.map { it.id })
        assertEquals(listOf("a", "b"), r.tools.map { it.args.getString("command") })
    }

    @Test fun `message_delta with a tool block still open closes it first`() {
        val r = run(sse(start, toolStart("t1"), argDelta(args), toolUseStop, messageStop))
        assertNull(r.error)
        val order = r.chunks.filter { it is LLMStreamChunk.ToolCallComplete || it is LLMStreamChunk.Finished }
        assertTrue(order[0] is LLMStreamChunk.ToolCallComplete && order[1] is LLMStreamChunk.Finished)
    }

    @Test fun `a text-only stream without stop events stays as it was`() {
        val text = """{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}"""
        val r = run(sse(start, text))
        assertNull(r.error)
        assertTrue(r.tools.isEmpty())
        assertNull(r.finish)
        assertEquals("hello", r.chunks.filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text })
    }

    @Test fun `a mid-stream error frame still fails as before and runs nothing`() {
        val err = """{"type":"error","error":{"type":"overloaded_error","message":"busy"}}"""
        val r = run(sse(start, toolStart("t1"), argDelta(args), err))
        assertTrue(r.tools.isEmpty())
        assertTrue(r.error is LLMError.TransientError)
        assertTrue(r.error!!.message!!.contains("overloaded_error"))
    }

    @Test fun `completeJsonObject accepts exactly one object`() {
        assertEquals("ls", completeJsonObject("""  {"command":"ls"}  """)!!.getString("command"))
        assertNull(completeJsonObject("""{"command":"ls"""))
        assertNull(completeJsonObject("""{"a":1} x"""))
        assertNull(completeJsonObject("""[1,2]"""))
        assertNull(completeJsonObject(""))
    }
}
