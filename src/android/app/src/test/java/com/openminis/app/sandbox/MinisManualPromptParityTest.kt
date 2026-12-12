package com.openminis.app.sandbox

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261103-02] The system prompt line that discloses /var/minis/docs is
 * the same text on iOS, Android and Windows, and sits right after the
 * /var/minis directory list.
 *
 * Another platform's source is checked once it mentions the manual: it must
 * then carry [GOLDEN] verbatim as one string piece (not split across a
 * concatenation), so a reword on any side fails here until all three agree.
 */
class MinisManualPromptParityTest {

    private val GOLDEN =
        "Minis manual: /var/minis/docs/ (read-only). For anything about Minis itself — config, providers, models, " +
            "image/voice, env vars, mounts, network, scheduled tasks, deeplinks, Minis CLI commands, or an " +
            "unclear tool error — search it before guessing: rg -il '<keyword>' /var/minis/docs ; " +
            "errors: rg -F '<text>' /var/minis/docs/errors"

    private val repo: File by lazy {
        var dir: File? = ProductionSources.mainRoot()
        while (dir != null && !File(dir, "src/shared").isDirectory) dir = dir.parentFile
        dir ?: error("repository root not found")
    }

    @Test
    fun `android carries the golden line`() {
        assertEquals(GOLDEN, MinisManual.PROMPT_LINE)
    }

    @Test
    fun `android puts it right after the var-minis directory list`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val mounts = vm.indexOf("  /var/minis/mounts/<name>/      — User-mounted external folders")
        assertTrue("mounts line not found", mounts >= 0)
        val next = vm.substring(vm.indexOf('\n', mounts) + 1).substringBefore('\n')
        assertEquals("\${com.openminis.app.sandbox.MinisManual.PROMPT_LINE}", next)
    }

    @Test
    fun `ios and windows say the same thing once they mention the manual`() {
        val sources = mapOf(
            "iOS" to listOf(File(repo, "src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift")),
            "Windows" to listOf(File(repo, "src/windows/crates/minis-agent/src/chat/prompt.rs")),
        )
        for ((platform, files) in sources) {
            val text = files.filter { it.isFile }.joinToString("\n") { it.readText() }
            if (!text.contains("Minis manual:")) {
                println("$platform prompt does not mention the Minis manual yet; skipped")
                continue
            }
            assertTrue(
                "$platform prompt mentions the Minis manual but not with the shared line verbatim",
                text.contains(GOLDEN),
            )
        }
    }
}
