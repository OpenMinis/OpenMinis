package com.openminis.app.data

import com.openminis.app.data.repository.EnvVarRepository
import com.openminis.app.data.repository.EnvVarRepository.ConflictPolicy
import com.openminis.app.data.repository.EnvVarRepository.ImportItem
import com.openminis.app.data.repository.EnvVarRepository.ImportOutcome
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * OpenMinis/OpenMinis#548: the parser against the shared conformance vectors
 * (`src/shared/envvars/dotenv-cases.json`, never edited here), plus the
 * Android batch write rules from import-spec.md section 7.
 */
class EnvVarImportTest {

    /** Unit tests run with the module directory (src/android/app) as cwd. */
    private fun vectorFile(): File {
        val candidates = listOf("../../shared/envvars/dotenv-cases.json", "../../../src/shared/envvars/dotenv-cases.json")
        return candidates.map { File(it) }.firstOrNull { it.isFile }
            ?: error("dotenv-cases.json not found from ${File(".").absolutePath}")
    }

    @Test fun sharedVectors() {
        val root = Json.parseToJsonElement(vectorFile().readText()).jsonObject
        assertEquals("1", root["specVersion"]!!.jsonPrimitive.content)
        val cases = root["cases"]!!.jsonArray
        assertTrue(cases.size >= 20)
        val failures = mutableListOf<String>()
        fun check(tag: String, expected: Any?, actual: Any?) {
            if (expected != actual) failures += "$tag: expected <$expected> but was <$actual>"
        }
        for (c in cases.map { it.jsonObject }) {
            val name = c["name"]!!.jsonPrimitive.content
            val format = if (c["format"]!!.jsonPrimitive.content == "json") EnvVarImport.Format.JSON else EnvVarImport.Format.ENV
            val result = EnvVarImport.parse(c["input"]!!.jsonPrimitive.content, format)
            check("$name: fileError", c["fileError"]?.jsonPrimitive?.content, result.fileError?.wire)
            val expect = c["expect"]!!.jsonArray.map { it.jsonObject }
            check("$name: entry count", expect.size, result.entries.size)
            expect.zip(result.entries).forEachIndexed { i, (e, got) ->
                val tag = "$name[$i]"
                check("$tag key", e.str("key"), got.key)
                check("$tag value", e.str("value"), got.value)
                check("$tag status", e.str("status"), got.status.wire)
                check("$tag warnings", e["warnings"]!!.jsonArray.map { it.jsonPrimitive.content }, got.warnings.map { it.wire })
            }
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    private fun JsonObject.str(k: String) = this[k]!!.jsonPrimitive.content

    @Test fun storeLookupDecidesConflictAndIdentical() {
        val stored = mapOf("A" to "1", "B" to "2")
        val r = EnvVarImport.parse("A=1\nB=3\nC=4\n", EnvVarImport.Format.ENV) { stored[it] }
        assertEquals(listOf("identical", "conflict", "new"), r.entries.map { it.status.wire })
    }

    @Test fun limits() {
        val many = (1..501).joinToString("\n") { "K$it=v" }
        assertEquals(EnvVarImport.FileError.TOO_MANY_ENTRIES, EnvVarImport.parse(many, EnvVarImport.Format.ENV).fileError)
        val big = "K=" + "x".repeat(EnvVarImport.MAX_BYTES)
        assertEquals(EnvVarImport.FileError.TOO_LARGE, EnvVarImport.parse(big, EnvVarImport.Format.ENV).fileError)
        val longKey = "K" + "A".repeat(255) + "=v"
        assertEquals("invalid_key", EnvVarImport.parse(longKey, EnvVarImport.Format.ENV).entries.single().status.wire)
        assertEquals(EnvVarImport.FileError.INVALID_JSON, EnvVarImport.parse("{nope", EnvVarImport.Format.JSON).fileError)
    }

    // ---- batch write ----------------------------------------------------

    private lateinit var dir: File
    private val secrets = HashMap<String, String>()
    private val valueStore = object : EnvVarRepository.ValueStore {
        override fun get(key: String) = secrets[key]
        override fun put(key: String, value: String) { secrets[key] = value }
        override fun remove(key: String) { secrets.remove(key) }
    }

    @Before fun setUp() { dir = Files.createTempDirectory("envimport").toFile() }
    @After fun tearDown() { dir.deleteRecursively() }

    private fun repo() = EnvVarRepository(dir, valueStore)

    @Test fun overwriteKeepsIdDisabledStateAndNote() {
        val r = repo()
        r.add("TOKEN", "old", note = "keep me")
        val id = r.entries.value.single().id
        r.setEnabled(id, false)

        val res = r.importBatch(listOf(ImportItem("token", "new")), ConflictPolicy.OVERWRITE)
        assertEquals(ImportOutcome.UPDATED, res.single().outcome)
        val e = r.entries.value.single()
        assertEquals(id, e.id)
        assertFalse(e.enabled)
        assertEquals("keep me", e.note)
        assertEquals("new", r.getValue("TOKEN"))

        // Survives a reload: the state book is keyed by the same id.
        val reloaded = repo().entries.value.single()
        assertEquals(id, reloaded.id)
        assertFalse(reloaded.enabled)
    }

    @Test fun skipIsDefaultAndPerItemOverrideWins() {
        val r = repo()
        r.add("A", "1"); r.add("B", "2")
        val res = r.importBatch(listOf(
            ImportItem("A", "x"),
            ImportItem("B", "y", overwrite = true),
            ImportItem("C", "3", note = "n"),
            ImportItem("C", "4"),
            ImportItem("1BAD", "z"),
        ))
        assertEquals(
            listOf(ImportOutcome.SKIPPED_EXISTING, ImportOutcome.UPDATED, ImportOutcome.ADDED,
                ImportOutcome.DUPLICATE_IN_BATCH, ImportOutcome.INVALID_KEY),
            res.map { it.outcome },
        )
        assertEquals("1", r.getValue("A"))
        assertEquals("y", r.getValue("B"))
        assertEquals("3", r.getValue("C"))
        assertEquals("n", r.entries.value.first { it.key == "C" }.note)
        assertTrue(r.entries.value.all { it.enabled })
    }

    @Test fun fileNoteOverridesAndIdenticalIsUnchanged() {
        val r = repo()
        r.add("A", "1", note = "old")
        assertEquals(ImportOutcome.UNCHANGED, r.importBatch(listOf(ImportItem("A", "1")), ConflictPolicy.OVERWRITE).single().outcome)
        r.importBatch(listOf(ImportItem("A", "1", note = "new")), ConflictPolicy.OVERWRITE)
        assertEquals("new", r.entries.value.single().note)
        assertNull(r.entries.value.firstOrNull { it.key == "B" })
    }
}
