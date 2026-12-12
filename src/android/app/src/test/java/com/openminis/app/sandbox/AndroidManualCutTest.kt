package com.openminis.app.sandbox

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [DOC-261106-03] The APK ships the Android cut of the manual
 * (src/android/manual, written by scripts/manual/gen_manual.py), not the
 * shared union, so /var/minis/docs never tells the model about another
 * platform's commands or features.
 *
 * Whether src/android/manual is current is `gen_manual.py --check`'s job;
 * this test pins what it must never contain, and that the build packs it.
 */
class AndroidManualCutTest {

    private val repo: File by lazy {
        var dir: File? = ProductionSources.mainRoot()
        while (dir != null && !File(dir, "src/shared").isDirectory) dir = dir.parentFile
        dir ?: error("repository root not found")
    }

    private val manual get() = File(repo, "src/android/manual")

    private fun pages(): List<File> =
        manual.walkTopDown().filter { it.isFile && !it.name.startsWith(".") }.toList()

    @Test
    fun `the Android manual is checked in with a platform version`() {
        assertTrue("src/android/manual is missing - run scripts/manual/gen_manual.py", manual.isDirectory)
        val version = File(manual, "VERSION").readText().lineSequence().first().trim()
        assertTrue("VERSION is '$version'", Regex("manual-[0-9a-f]{12}").matches(version))
        for (p in listOf("README.md", "INDEX.md", "platforms.md", "cli/_map.md", "errors/tool-errors.md")) {
            assertTrue("$p missing", File(manual, p).isFile)
        }
    }

    @Test
    fun `no other platform's pages or text are in it`() {
        // The same vocabulary gen_manual.py's FORBIDDEN["android"] rejects.
        val caseless = listOf("apple-", "windows-", "powershell", "%LOCALAPPDATA%", "Save Environment Variable to Minis")
        val exact = listOf(Regex("\\biSH\\b"), Regex("iCloud"), Regex("\\bShortcuts\\b"), Regex("快捷指令"),
            Regex("\\bWSL\\b"), Regex("\\.exe\\b", RegexOption.IGNORE_CASE))
        val hits = mutableListOf<String>()
        for (f in pages()) {
            val rel = f.relativeTo(manual).invariantSeparatorsPath
            if (rel.startsWith("cli/apple-") || rel.startsWith("cli/windows-")) hits += "$rel: other platform's page"
            val text = f.readText()
            if ("<!--@" in text) hits += "$rel: platform marker"
            caseless.filter { text.contains(it, ignoreCase = true) }.forEach { hits += "$rel: '$it'" }
            exact.filter { it.containsMatchIn(text) }.forEach { hits += "$rel: /${it.pattern}/" }
        }
        assertEquals("foreign content in src/android/manual", emptyList<String>(), hits)
    }

    @Test
    fun `the build packs the Android cut, not the shared union`() {
        val gradle = File(repo, "src/android/app/build.gradle.kts").readText()
        assertTrue(gradle.contains("rootProject.layout.projectDirectory.dir(\"manual\")"))
        assertTrue("still packs src/shared/manual", !gradle.contains("dir(\"../shared/manual\")"))
    }

    @Test
    fun `Android command help names no Apple command`() {
        // The manual prints help verbatim; a help that says it "mirrors
        // apple-x" sends the model looking for a command that does not exist.
        val offload = File(repo, "src/android/app/src/main/java/com/openminis/app/sandbox/offload")
        val help = Regex("""const val (?:HELP|HELP_TEXT|TOP_HELP)\s*=\s*""" + "\"\"\"" + """(.*?)""" + "\"\"\"",
            RegexOption.DOT_MATCHES_ALL)
        val hits = offload.listFiles { f -> f.name.endsWith(".kt") }!!.sorted().flatMap { f ->
            help.findAll(f.readText()).filter { it.groupValues[1].contains("apple", ignoreCase = true) }
                .map { "${f.name}: ${it.groupValues[1].lineSequence().first { l -> l.contains("apple", true) }.trim()}" }
        }
        assertEquals(emptyList<String>(), hits)
    }
}
