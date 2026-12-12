package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261204-01] The "Markdown spacing" bullet in "Tone and style:" is the same
 * line, byte for byte, on iOS/macOS, Android and Windows. Models wrote a closing
 * `**` flush against punctuation and the following word, which CommonMark's
 * flanking rules do not treat as emphasis, so the asterisks showed literally.
 * The bullet sits right after "Be concise"; the blank line closing the section
 * stays after it. Sub agents build their prompt with the same
 * buildSystemPrompt(), so they get the bullet too.
 */
class SystemPromptMarkdownSpacingTest {
    private val vm by lazy { ProductionSources.read("ui/chat/ChatViewModel.kt") }

    private val line = "- Markdown spacing: inline markers (`**`, `*`, `~~`, bare URLs) and block markers (`#`, `-`, `1.`, `>`) only take effect when set off from adjacent text. Leave a space or punctuation-free boundary around inline markers, a space after block markers, and a blank line before lists, tables and code blocks. E.g. `a **b** c`, `# Title`, `- item`."

    @Test
    fun `the line is the shared four-platform text`() {
        assertEquals(342, line.length)
        val sha = java.security.MessageDigest.getInstance("SHA-256")
            .digest((line + "\n").toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        assertEquals("881ac9a361f00887a27872a2c8ccdf4d8e440f8e60073d0edad8e3aeb355525e", sha)
    }

    @Test
    fun `the system prompt carries the line once, right after Be concise`() {
        assertEquals(1, vm.split(line).size - 1)
        val concise = "- Be concise. Prefer action over explanation \u2014 when the user asks for something that can be done via shell, do it directly.\n"
        assertTrue(vm.contains(concise + line + "\n\nAndroid framework commands (available to run via shell_execute):"))
        val fn = vm.indexOf("private fun buildSystemPrompt(): String?")
        val at = vm.indexOf(line)
        assertTrue(fn in 0 until at)
        assertTrue(vm.indexOf("\n    private fun ", fn + 1) > at)
    }
}
