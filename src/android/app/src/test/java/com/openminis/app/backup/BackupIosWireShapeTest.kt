package com.openminis.app.backup

import com.openminis.app.IosSources
import com.openminis.app.ProductionSources
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderEntity
import java.io.File
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * An Android backup restored on an iPhone must decode there.
 *
 * iOS reads backup records with synthesized `Codable`, which rejects a record
 * missing a required key and silently drops that line (`try?`). Android used
 * to write sessions flat while iOS requires `{"session": {…}, …}`, so every
 * session — and with it every message and all group membership — vanished
 * from an Android -> iOS restore that still reported success.
 *
 * These tests check the REAL exporter output against the Swift declarations
 * parsed from the iOS sources, so either side drifting breaks the build here.
 */
class BackupIosWireShapeTest {

    // -- Swift declarations -------------------------------------------------

    private data class SwiftProp(val name: String, val optional: Boolean)

    private val repoRoot: File by lazy {
        var dir: File? = ProductionSources.mainRoot()
        while (dir != null && !File(dir, "src/ios").isDirectory) dir = dir.parentFile
        requireNotNull(dir) { "repo root with src/ios not found" }
    }

    private fun swiftSource(rel: String): String = File(repoRoot, rel).readText()

    /** Stored properties of `struct <name>` (computed `{ … }` ones excluded). */
    private fun storedProps(source: String, header: String): List<SwiftProp> {
        val start = source.indexOf(header)
        require(start >= 0) { "declaration not found: $header" }
        // Walk braces to the end of the struct body.
        var depth = 0
        var i = source.indexOf('{', start)
        val bodyStart = i
        while (i < source.length) {
            when (source[i]) {
                '{' -> depth++
                '}' -> { depth--; if (depth == 0) break }
            }
            i++
        }
        val body = source.substring(bodyStart + 1, i)
        // [FEAT-261113-06] A default value may follow the type
        // (`var categorySource: String? = nil`).
        val prop = Regex("""^\s+(?:let|var) (\w+): ([^=/{\n]+?)\s*(?:= [^/{\n]+?)?\s*(?://.*)?$""")
        return body.lines().mapNotNull { line ->
            val m = prop.find(line) ?: return@mapNotNull null
            if (line.contains("{")) return@mapNotNull null
            SwiftProp(m.groupValues[1], m.groupValues[2].trim().endsWith("?"))
        }
    }

    // Found wherever iOS declares them (f492946c7 moved both out of ChatStore.swift).
    private val iosSession by lazy { storedProps(IosSources.declaring("struct ChatSession: "), "struct ChatSession: ") }
    private val iosFolder by lazy { storedProps(IosSources.declaring("struct ChatFolder: "), "struct ChatFolder: ") }
    private val iosSessionRecord by lazy {
        storedProps(
            swiftSource("src/ios/Agent/Backup/BackupImporter+Categories.swift"),
            "struct SessionRecord: ",
        )
    }

    // -- Fixtures -------------------------------------------------------------

    private val session = ChatSessionEntity(
        id = "S-1",
        title = "Trip plan",
        modelId = "claude-sonnet-5",
        createdAt = 1_758_000_000_000,
        updatedAt = 1_758_000_060_000,
        category = "travel",
        lastMessage = "done",
        modelBinding = "group:default",
        source = "share",
        memoryEnabled = 0,
        pinnedAt = 1_758_000_030_000,
        editCount = 3,
        thinkingOverride = "high",
        folderId = "F-1",
        parentSessionId = null,
        parentToolUseId = null,
    )

    private val folder = FolderEntity(
        id = "F-1",
        name = "Work",
        icon = "briefcase",
        color = "blue",
        origin = FolderEntity.ORIGIN_AI,
        sortIndex = 2,
        pinnedAt = 1_758_000_010_000,
        description = "Things for the office",
        createdAt = 1_757_000_000_000,
        updatedAt = 1_757_000_500_000,
        autoAssign = true, // [FEAT-261104-02]
    )

    private val record: JsonObject get() = BackupExporter.sessionRecord(session).jsonObject
    private val folderRec: JsonObject get() = BackupExporter.folderRecord(folder).jsonObject

    // -- Session: iOS shape -------------------------------------------------

    @Test
    fun `the Swift declarations were found`() {
        assertTrue(iosSession.any { it.name == "folderId" })
        assertEquals(listOf("session", "memoryEnabled", "modelBinding"), iosSessionRecord.map { it.name })
        assertTrue(iosFolder.any { it.name == "desc" })
    }

    @Test
    fun `a session is nested under session, as iOS's SessionRecord requires`() {
        assertNotNull("iOS decodes rec.session — the key is required", record["session"] as? JsonObject)
        assertNull("nothing of the ChatSession proper may sit at the top", record["id"])
        for (p in iosSessionRecord.filter { !it.optional }) {
            assertTrue("iOS SessionRecord requires '${p.name}' at the top level", record.containsKey(p.name))
        }
        assertEquals(false, record["memoryEnabled"]!!.jsonPrimitive.booleanOrNull)
        assertEquals("group:default", record["modelBinding"]!!.jsonPrimitive.content)
    }

    @Test
    fun `the inner object carries every required ChatSession field, non-null`() {
        val inner = record["session"]!!.jsonObject
        for (p in iosSession.filter { !it.optional }) {
            val v = inner[p.name]
            assertTrue("iOS ChatSession requires '${p.name}'", v != null && v !is JsonNull)
        }
    }

    @Test
    fun `the inner object only uses ChatSession's own names`() {
        val known = iosSession.map { it.name }.toSet()
        val strays = record["session"]!!.jsonObject.keys - known
        assertTrue("keys iOS's ChatSession does not declare: $strays", strays.isEmpty())
    }

    @Test
    fun `group membership travels inside the session`() {
        assertEquals("F-1", record["session"]!!.jsonObject["folderId"]!!.jsonPrimitive.content)
    }

    @Test
    fun `dates are whole-second ISO-8601, which Swift's iso8601 strategy parses`() {
        val iso = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z""")
        val inner = record["session"]!!.jsonObject
        for (k in listOf("createdAt", "updatedAt", "pinnedAt")) {
            assertTrue(k, iso.matches(inner[k]!!.jsonPrimitive.content))
        }
        for (k in listOf("createdAt", "updatedAt", "pinnedAt")) {
            assertTrue("folder $k", iso.matches(folderRec[k]!!.jsonPrimitive.content))
        }
    }

    @Test
    fun `Android-only columns stay in the package, outside ChatSession`() {
        assertEquals(3, record["editCount"]!!.jsonPrimitive.content.toInt())
        assertEquals("high", record["thinkingOverride"]!!.jsonPrimitive.content)
    }

    // -- Folder -----------------------------------------------------------------

    @Test
    fun `a folder carries every required ChatFolder field, and desc for iOS`() {
        for (p in iosFolder.filter { !it.optional }) {
            val v = folderRec[p.name]
            assertTrue("iOS ChatFolder requires '${p.name}'", v != null && v !is JsonNull)
        }
        assertEquals("Things for the office", folderRec["desc"]!!.jsonPrimitive.content)
        assertEquals(
            "older Android importers read 'description'",
            "Things for the office", folderRec["description"]!!.jsonPrimitive.content,
        )
    }

    // -- Android -> Android: new AND old packages ---------------------------

    /** The pre-change flat shape, as packages made by 1.13 and earlier hold it. */
    private fun legacyFlat(): JsonObject {
        val r = record
        return JsonObject(r["session"]!!.jsonObject + r.filterKeys { it != "session" })
    }

    @Test
    fun `the Android importer restores the same session from the new and the old shape`() {
        fun decode(rec: JsonObject) =
            (BackupRecordMapper.session(rec, existing = null) as BackupRecordMapper.Decoded.Apply).entity
        assertEquals(session, decode(record))
        assertEquals(session, decode(legacyFlat()))
    }

    @Test
    fun `a folder written by the new exporter reads back with its description on Android`() {
        val back = (BackupRecordMapper.folder(folderRec, existing = null) as BackupRecordMapper.Decoded.Apply).entity
        assertEquals(folder, back)
    }

    // -- Skills: data/skills.jsonl [FIX-261119-A] ---------------------------

    /** `let a: T, b: U?` lines too, which the importer's local struct uses. */
    private fun declaredProps(source: String, header: String): List<SwiftProp> {
        val start = source.indexOf(header)
        require(start >= 0) { "declaration not found: $header" }
        val body = source.substring(source.indexOf('{', start) + 1, source.indexOf("\n        }", start))
        return body.lines().map { it.trim() }.filter { it.startsWith("let ") || it.startsWith("var ") }.flatMap { line ->
            line.drop(4).split(", ").mapNotNull { part ->
                val name = part.substringBefore(":").trim()
                val type = part.substringAfter(":", "").trim()
                if (name.isEmpty() || type.isEmpty()) null else SwiftProp(name, type.endsWith("?"))
            }
        }
    }

    @Test
    fun `a skill record has exactly the fields iOS writes, and every one iOS requires to read it`() {
        val written = storedProps(swiftSource("src/ios/Agent/Backup/BackupExporter.swift"), "private struct SkillRecord: Codable")
        val read = declaredProps(swiftSource("src/ios/Agent/Backup/BackupImporter+Categories.swift"), "struct SkillRecord: Codable")
        assertEquals(
            listOf("id", "name", "description", "version", "isEnabled", "installedAt", "updatedAt", "body", "sourceURL"),
            written.map { it.name },
        )
        assertEquals(written.map { it.name }.toSet(), read.map { it.name }.toSet())
        assertEquals(listOf("sourceURL"), read.filter { it.optional }.map { it.name })
        assertTrue(swiftSource("src/ios/Agent/Backup/BackupExporter.swift").contains("BackupRecordEnvelope(t: \"SkillV2\", d: row)"))
        assertEquals("SkillV2", BackupRestoreSkills.RECORD_TYPE)

        val row = com.openminis.app.data.repository.SkillRepository.Skill(
            id = "notes", name = "My Notes", description = "d", version = "2.0.0", isEnabled = false,
            installedAt = 1_758_000_000_000, updatedAt = 1_758_000_060_000, sourceURL = "https://example.com/s",
        )
        val full = BackupRestoreSkills.exportRecord("notes", row, "just text", 0)
        assertEquals(written.map { it.name }.toSet(), full.keys)
        // No row and no source: every field iOS requires is still there.
        val bare = BackupRestoreSkills.exportRecord("notes", null, "just text", 1_758_000_000_000)
        assertEquals(read.filter { !it.optional }.map { it.name }.toSet(), bare.keys)
        val iso = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z""")
        for (key in listOf("installedAt", "updatedAt")) {
            assertTrue(key, iso.matches(full[key]!!.jsonPrimitive.content) && iso.matches(bare[key]!!.jsonPrimitive.content))
        }
        assertEquals(false, full["isEnabled"]!!.jsonPrimitive.booleanOrNull)
    }
}
