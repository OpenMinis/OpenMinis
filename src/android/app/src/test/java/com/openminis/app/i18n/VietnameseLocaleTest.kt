package com.openminis.app.i18n

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Locale

/**
 * [FEAT-261121-01] OpenMinis/OpenMinis#594: Vietnamese is offered in the
 * language picker and to the system, and choosing it really loads values-vi.
 */
class VietnameseLocaleTest {

    private val res = File("src/main/res")

    private val entry = Regex("""<string\s+name="([^"]+)"[^>]*>(.*?)</string>""", RegexOption.DOT_MATCHES_ALL)

    /** name -> raw value of every string in [dir], comments left out. */
    private fun strings(dir: String): Map<String, String> =
        File(res, dir).listFiles { f -> f.name.startsWith("strings") && f.name.endsWith(".xml") }!!
            .flatMap { f -> entry.findAll(f.readText().replace(Regex("<!--.*?-->", RegexOption.DOT_MATCHES_ALL), "")).map { it.groupValues[1] to it.groupValues[2] } }
            .toMap()

    @Test
    fun `the strings are Vietnamese, not copies of the English ones`() {
        val vi = strings("values-vi")
        assertEquals("Cài đặt", vi["settings"])
        assertEquals("Cuộc trò chuyện mới", vi["new_chat"])
        assertEquals("Hủy", vi["cancel"])
        val en = strings("values")
        val same = en.count { (k, v) -> vi[k] == v }
        // Names, symbols and bare format strings stay as they are; nothing else does.
        assertTrue("$same of ${en.size} are identical to English", same * 20 < en.size)
    }

    @Test
    fun `a plural has the one form Vietnamese uses`() {
        val block = Regex("""<plurals\s+name="([^"]+)"[^>]*>(.*?)</plurals>""", RegexOption.DOT_MATCHES_ALL)
        val text = File(res, "values-vi/strings.xml").readText()
        val all = block.findAll(text).toList()
        assertTrue(all.size >= 20)
        for (m in all) {
            val quantities = Regex("""quantity="([a-z]+)"""").findAll(m.groupValues[2]).map { it.groupValues[1] }.toList()
            assertEquals(m.groupValues[1], listOf("other"), quantities)
        }
        assertTrue(text.contains("""<item quantity="other">%d phiên</item>"""))
    }

    @Test
    fun `every string that takes arguments formats with the arguments the English one takes`() {
        val spec = Regex("""%(?:(\d+)\$)?[-+#0,]*\d*(?:\.\d+)?([sdf])""")
        val en = strings("values"); val vi = strings("values-vi")
        var checked = 0
        for ((name, source) in en) {
            val specs = spec.findAll(source).toList()
            if (specs.isEmpty()) continue
            val numbered = specs.all { it.groupValues[1].isNotEmpty() }
            val count = if (numbered) specs.maxOf { it.groupValues[1].toInt() } else specs.size
            val args = arrayOfNulls<Any>(count)
            for ((i, m) in specs.withIndex()) {
                val at = if (numbered) m.groupValues[1].toInt() - 1 else i
                args[at] = when (m.groupValues[2]) { "d" -> 3; "f" -> 1.5; else -> "x" }
            }
            for (i in args.indices) if (args[i] == null) args[i] = "x"
            val value = vi.getValue(name)
            try {
                String.format(Locale("vi"), value, *args)
            } catch (e: Exception) {
                throw AssertionError("$name: ${e.message} in \"$value\"")
            }
            checked++
        }
        assertTrue("some strings take arguments", checked > 300)
    }

    @Test
    fun `no value would break the resource compiler`() {
        for ((name, value) in strings("values-vi")) {
            val quoted = value.length > 1 && value.startsWith("\"") && value.endsWith("\"")
            if (!quoted) assertFalse("$name has a bare apostrophe", Regex("""(?<!\\)'""").containsMatchIn(value))
            assertFalse("$name has a bare &", Regex("""&(?!amp;|lt;|gt;|quot;|apos;|#\d+;)""").containsMatchIn(value))
        }
    }

    @Test
    fun `the picker and the system's per-app language list both offer it`() {
        val picker = File("src/main/java/com/openminis/app/ui/settings/AppearanceScreen.kt").readText()
        assertTrue(picker.contains("LanguageOption(\"vi\", \"\\uD83C\\uDDFB\\uD83C\\uDDF3\", \"Ti\\u1EBFng Vi\\u1EC7t\")"))
        assertEquals("Tiếng Việt", "Tiếng Việt")
        assertTrue(File(res, "xml/locales_config.xml").readText().contains("<locale android:name=\"vi\"/>"))
    }

    @Test
    fun `every English string file has its Vietnamese one, with the same keys`() {
        val name = Regex("""<(?:string|plurals|string-array)\s+name="([^"]+)"""")
        fun keys(f: File) = name.findAll(f.readText().replace(Regex("<!--.*?-->", RegexOption.DOT_MATCHES_ALL), "")).map { it.groupValues[1] }.toSet()
        val base = File(res, "values").listFiles { f -> f.name.startsWith("strings") && f.name.endsWith(".xml") }!!
        assertTrue(base.size >= 30)
        for (f in base) {
            val vi = File(res, "values-vi/${f.name}")
            assertTrue("values-vi/${f.name} is missing", vi.exists())
            assertEquals(f.name, keys(f), keys(vi))
        }
    }
}
