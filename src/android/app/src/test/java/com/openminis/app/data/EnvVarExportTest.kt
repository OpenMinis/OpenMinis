package com.openminis.app.data

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * OpenMinis/OpenMinis#548: the exporter against the shared vectors
 * (`src/shared/envvars/export-cases.json`, never edited here). Each case must
 * produce the expected file text exactly, and that text must parse back
 * through [EnvVarImport] to the same key/value pairs in the same order.
 */
class EnvVarExportTest {

    /** Unit tests run with the module directory (src/android/app) as cwd. */
    private fun vectorFile(): File {
        val candidates = listOf("../../shared/envvars/export-cases.json", "../../../src/shared/envvars/export-cases.json")
        return candidates.map { File(it) }.firstOrNull { it.isFile }
            ?: error("export-cases.json not found from ${File(".").absolutePath}")
    }

    private fun JsonObject.str(k: String) = this[k]?.jsonPrimitive?.content

    private fun mode(wire: String) = when (wire) {
        "template" -> ExportMode.TEMPLATE
        "base64" -> ExportMode.BASE64
        "plain" -> ExportMode.PLAIN
        else -> error("unknown mode $wire")
    }

    @Test fun sharedVectors() {
        val root = Json.parseToJsonElement(vectorFile().readText()).jsonObject
        assertEquals("1", root.str("specVersion"))
        val cases = root["cases"]!!.jsonArray.map { it.jsonObject }
        assertEquals(12, cases.size)
        val failures = mutableListOf<String>()
        for (c in cases) {
            val name = c.str("name")!!
            val mode = mode(c.str("mode")!!)
            val entries = c["entries"]!!.jsonArray.map { it.jsonObject }
                .map { EnvVarExport.Entry(it.str("key")!!, it.str("value")!!, it.str("note").orEmpty()) }
            val text = EnvVarExport.serialize(entries, mode)
            val expect = c.str("expect")!!
            if (text != expect) failures += "$name: expected <$expect> but was <$text>"

            // Round trip: the file parses back to the same pairs, in order.
            // A template carries no values, so only its keys come back.
            val parsed = EnvVarImport.parse(text, EnvVarImport.Format.ENV)
            if (parsed.fileError != null) failures += "$name: round trip fileError ${parsed.fileError}"
            val want = entries.map { it.key to if (mode == ExportMode.TEMPLATE) "" else it.value }
            val got = parsed.entries.map { it.key to it.value }
            if (want != got) failures += "$name: round trip expected <$want> but was <$got>"
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test fun base64IsTheDefaultAndOnlyTemplateCarriesNoSecrets() {
        assertEquals(ExportMode.BASE64, ExportMode.DEFAULT)
        assertFalse(ExportMode.TEMPLATE.carriesSecrets)
        assertTrue(ExportMode.BASE64.carriesSecrets)
        assertTrue(ExportMode.PLAIN.carriesSecrets)
        assertEquals("# minis-env-export v1 values=base64\n", EnvVarExport.serialize(emptyList()))
    }

    @Test fun bareSafe() {
        for (v in listOf("8080", "https://a.b/c?", "a b", " x", "x ", "", "base64:x", "a#b", "café", "a\nb", "a\tb")) {
            val expected = v in setOf("8080")
            assertEquals(v, expected, EnvVarExport.isBareSafe(v))
        }
        assertTrue(EnvVarExport.isBareSafe("user@host:/p_a-t.h+x=y,z"))
    }

    /** Section 8: an empty value is bare `KEY=` in every mode, never `KEY=base64:`. */
    @Test fun emptyValueIsBareInEveryMode() {
        for (mode in ExportMode.values()) {
            val text = EnvVarExport.serialize(listOf(EnvVarExport.Entry("EMPTY", "")), mode)
            assertEquals(mode.name, EnvVarExport.header(mode) + "\nEMPTY=\n", text)
        }
    }

    @Test fun crlfNotesCollapseToOneLine() {
        val text = EnvVarExport.serialize(listOf(EnvVarExport.Entry("A", "1", "one\r\n  two\n")), ExportMode.BASE64)
        assertEquals("# minis-env-export v1 values=base64\n# one two\nA=base64:MQ==\n", text)
    }
}
