package com.openminis.app.backup

import com.openminis.app.data.repository.SkillRepository
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261117-05] A package from an iPhone restored as "done" while most of its
 * skills never reached the skill list: their SKILL.md had no frontmatter, which
 * iOS lists and the Android scan leaves out. These are the rules the restore
 * now registers by.
 */
class BackupRestoreSkillsTest {

    private fun json(text: String): JsonObject = BackupFormat.json.parseToJsonElement(text).jsonObject

    private fun file(path: String, skipped: String? = null, directory: Boolean? = null) =
        BackupFileIndexEntry(
            path = path, size = 1, sha256 = if (skipped == null) "ab" else null,
            category = BackupCategory.SKILLS.key, skipped = skipped, isDirectory = directory,
        )

    // MARK: - Which skills a package holds

    @Test
    fun `a package's skills are its SKILL md files, one per directory`() {
        val ids = BackupRestoreSkills.packageSkillIds(
            listOf(
                file("skills/zt-big/SKILL.md"),
                file("skills/zt-big/data/f1.txt"),
                file("skills/zt-big/scripts/SKILL.md"),
                file("skills/amap/SKILL.md"),
                file("skills/amap/SKILL.md"),
                file("skills/loose.txt"),
                BackupFileIndexEntry(path = "shared/x/SKILL.md", sha256 = "ab", category = BackupCategory.SHARED_FILES.key),
            )
        )
        assertEquals(listOf("amap", "zt-big"), ids)
    }

    @Test
    fun `a SKILL md the export left out is not a skill to register`() {
        val ids = BackupRestoreSkills.packageSkillIds(
            listOf(
                file("skills/huge/SKILL.md", skipped = "size"),
                file("skills/dir/SKILL.md", directory = true),
                file("skills/../SKILL.md"),
                file("skills/./SKILL.md"),
                file("skills//SKILL.md"),
            )
        )
        assertTrue(ids.isEmpty())
    }

    // MARK: - The package's own record of a skill

    @Test
    fun `an iOS skill record gives the name, description, version and state`() {
        val (id, record) = BackupRestoreSkills.recorded(
            json(
                """{"id":"gitee-image","name":"gitee-image","description":"Generate images","version":"1.0.0",
                   "isEnabled":false,"installedAt":"2026-11-17T02:53:20Z","updatedAt":"2026-11-17T02:53:20Z",
                   "body":"# Gitee image","sourceURL":"https://github.com/a/b"}"""
            )
        )!!
        assertEquals("gitee-image", id)
        assertEquals("gitee-image", record.name)
        assertEquals("Generate images", record.description)
        assertEquals("1.0.0", record.version)
        assertEquals(false, record.isEnabled)
        assertEquals("https://github.com/a/b", record.sourceURL)
    }

    @Test
    fun `a record with fields missing or of another type still reads`() {
        val (_, record) = BackupRestoreSkills.recorded(json("""{"id":"x","name":{"a":1},"isEnabled":"yes"}"""))!!
        assertEquals("", record.name)
        assertNull(record.isEnabled)
        assertNull(record.sourceURL)
        assertNull(BackupRestoreSkills.recorded(json("""{"name":"no id"}""")))
        assertNull(BackupRestoreSkills.recorded(json("""{"id":"  "}""")))
    }

    // MARK: - What a restored skill is registered as

    private val gitee = BackupRestoreSkills.Recorded("gitee-image", "Generate images", "1.3.0", true, null)

    @Test
    fun `the file's own frontmatter wins over the package's record`() {
        val identity = BackupRestoreSkills.identity("gitee-image", "Gitee", "From the file", "2.0.0", gitee)
        assertEquals(BackupRestoreSkills.Identity("Gitee", "From the file", "2.0.0"), identity)
    }

    @Test
    fun `a SKILL md without frontmatter is registered from the package's record`() {
        val identity = BackupRestoreSkills.identity("gitee-image", null, null, null, gitee)
        assertEquals(BackupRestoreSkills.Identity("gitee-image", "Generate images", "1.3.0"), identity)
    }

    @Test
    fun `the placeholder name iOS gives an unnamed skill becomes the directory name`() {
        val unnamed = BackupRestoreSkills.Recorded(BackupRestoreSkills.IOS_PLACEHOLDER_NAME, "", "1.0.0", true, null)
        val identity = BackupRestoreSkills.identity("zt-nofm-fresh", null, null, null, unnamed)
        assertEquals(BackupRestoreSkills.Identity("zt-nofm-fresh", "", "1.0.0"), identity)
    }

    @Test
    fun `a package without a record still registers the skill, by its directory name`() {
        val identity = BackupRestoreSkills.identity("persona-switch", null, null, null, null)
        assertEquals(BackupRestoreSkills.Identity("persona-switch", "", "1.0.0"), identity)
    }

    @Test
    fun `frontmatter with no description takes the package's`() {
        val identity = BackupRestoreSkills.identity("gitee-image", "Gitee", "", "1.0.0", gitee)
        assertEquals("Generate images", identity.description)
        assertEquals("1.0.0", identity.version)
    }

    // MARK: - The body of a SKILL.md without frontmatter

    @Test
    fun `a SKILL md without frontmatter is all body`() {
        val text = "# Gitee image\n\nUse the script.\n"
        assertNull(SkillRepository.parseSkillMd(text))
        assertEquals("# Gitee image\n\nUse the script.", SkillRepository.headlessBody(text))
        assertEquals("# T", SkillRepository.headlessBody("﻿# T"))
    }

    @Test
    fun `a file that opens a frontmatter block is not read as a bare body`() {
        assertNull(SkillRepository.headlessBody("---\nname: half written\n"))
        assertNull(SkillRepository.headlessBody("\n  ---\nname: a\n---\nbody"))
        assertNull(SkillRepository.headlessBody("  \n"))
    }

    // MARK: - The report

    @Test
    fun `the skills category counts skills, and names the ones that did not register`() {
        val report = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applySkillRegistration(
            report,
            SkillRepository.RestoreRegistration(
                added = listOf("a", "b", "c"),
                alreadyKnown = listOf("d"),
                notRegistered = listOf("e" to "its SKILL.md could not be read after the restore"),
            ),
            packageSkills = 5,
        )
        assertEquals(3, report.imported)
        // [FIX-261119-A2] "d" was here and the backup changed nothing of it.
        assertEquals(0, report.updated)
        assertEquals(1, report.skipped)
        assertEquals(1, report.unreadable)
        assertEquals(4, report.declaredAccounted)
        assertEquals(1, report.warnings.size)
        assertTrue(report.warnings.single().contains("1 of 5 skill(s)"))
        assertTrue(report.warnings.single().endsWith(": e"))
        assertEquals("not registered", report.items.single { it.name == "e" }.outcome)
        assertEquals(5, report.items.size)
        // Short of what the manifest declared: said in the log.
        assertNotNull(BackupImporter.shortfallWarning(report, 5))
    }

    @Test
    fun `a restore that registered every skill is not short and has nothing to say`() {
        val report = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applySkillRegistration(
            report,
            SkillRepository.RestoreRegistration((1..61).map { "s$it" }, listOf("a", "b", "c", "d"), emptyList()),
            packageSkills = 65,
        )
        assertEquals(61, report.imported)
        assertEquals(0, report.updated)
        assertEquals(4, report.skipped)
        assertEquals(0, report.unreadable)
        assertTrue(report.warnings.isEmpty())
        // [FIX-261119-A] Every skill has its line in the record all the same.
        assertEquals(65, report.items.size)
        assertEquals(61, report.items.count { it.outcome == "restored" })
        assertEquals(4, report.items.count { it.outcome == "kept" })
        assertNull(BackupImporter.shortfallWarning(report, 65))
    }

    @Test
    fun `a long list of unregistered skills is cut in the notice, whole in the record`() {
        val report = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applySkillRegistration(
            report,
            SkillRepository.RestoreRegistration(emptyList(), emptyList(), (1..11).map { "s$it" to "r" }),
            packageSkills = 11,
        )
        assertTrue(report.warnings.single().endsWith("s8 and 3 more"))
        assertEquals(11, report.items.size)
    }

    // MARK: - MCP servers

    @Test
    fun `a restore adds and updates servers and keeps the ones only this device has`() {
        val local = json("""{"mcpServers":{"mine":{"url":"https://mine"},"same":{"url":"https://s"},"old":{"url":"https://v1"}},"localOnlyKey":1}""")
        val backup = json("""{"mcpServers":{"same":{"url":"https://s"},"old":{"url":"https://v2"},"new":{"command":"npx"}},"version":2}""")
        val merge = BackupRestoreSkills.mergedMcpServers(local, backup)
        assertEquals(1, merge.added)
        assertEquals(1, merge.updated)
        assertEquals(1, merge.unchanged)
        val servers = merge.merged["mcpServers"]!!.jsonObject
        assertEquals(setOf("mine", "same", "old", "new"), servers.keys)
        assertEquals(json("""{"url":"https://v2"}"""), servers["old"])
        assertEquals(json("""{"url":"https://mine"}"""), servers["mine"])
        assertTrue("localOnlyKey" in merge.merged && "version" in merge.merged)
    }

    @Test
    fun `onto a device with no servers file every server of the package is added`() {
        val backup = json("""{"mcpServers":{"a":{},"b":{},"c":{},"d":{},"e":{},"f":{}}}""")
        val merge = BackupRestoreSkills.mergedMcpServers(null, backup)
        assertEquals(6, merge.added)
        assertEquals(0, merge.updated + merge.unchanged)
        assertEquals(backup, merge.merged)
    }

    @Test
    fun `a package with no servers leaves this device's as they are`() {
        val local = json("""{"mcpServers":{"mine":{"url":"https://mine"}}}""")
        val merge = BackupRestoreSkills.mergedMcpServers(local, json("""{}"""))
        assertEquals(0, merge.added + merge.updated + merge.unchanged)
        assertEquals(local, merge.merged)
    }

    // MARK: - [FIX-261119-A] every skill in the record, absent skills, the export record

    @Test
    fun `each restored skill's line says where its name came from`() {
        val report = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applySkillRegistration(
            report,
            SkillRepository.RestoreRegistration(
                added = listOf("a", "b", "c"),
                alreadyKnown = listOf("d", "e", "f"),
                notRegistered = emptyList(),
                nameSources = mapOf(
                    "a" to SkillRepository.NameSource.FRONTMATTER,
                    "b" to SkillRepository.NameSource.BACKUP_RECORD,
                    "c" to SkillRepository.NameSource.DIRECTORY,
                ),
                overwritten = mapOf("f" to listOf("name", "enabled state")),
            ),
            packageSkills = 6,
            recorded = mapOf(
                "d" to BackupRestoreSkills.Recorded("D", "", "", true, null),
                "f" to BackupRestoreSkills.Recorded("F", "", "", false, null),
            ),
        )
        fun item(id: String) = report.items.single { it.name == id }
        assertEquals("restored" to "name from its SKILL.md frontmatter", item("a").outcome to item("a").reason)
        assertEquals("name from the backup's record", item("b").reason)
        assertEquals("named after its directory", item("c").reason)
        // [FIX-261119-A2] Three ways of being here already, three words.
        assertEquals("unchanged" to "already as the backup records it; its files were rewritten", item("d").outcome to item("d").reason)
        assertEquals("kept", item("e").outcome)
        assertTrue(item("e").reason!!.startsWith("the backup has no record for it"))
        assertEquals("updated" to "overwritten from backup: name, enabled state", item("f").outcome to item("f").reason)
        assertEquals(Triple(3, 1, 2), Triple(report.imported, report.updated, report.skipped))
        assertEquals(6, report.declaredAccounted)
        assertTrue(report.warnings.isEmpty())
    }

    @Test
    fun `a skill the records list without a SKILL_md in the package is absent, by name`() {
        val recorded = mapOf(
            "here" to BackupRestoreSkills.Recorded("Here", "", "", true, null),
            "ghost" to BackupRestoreSkills.Recorded("Ghost Skill", "", "", true, null),
            "bare" to BackupRestoreSkills.Recorded("", "", "", true, null),
        )
        val absent = BackupRestoreSkills.absentSkills(listOf("here", "files-only"), recorded)
        assertEquals(listOf("bare" to "", "ghost" to "Ghost Skill"), absent)

        val report = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applyAbsentSkills(report, absent)
        assertEquals(listOf("absent", "absent"), report.items.map { it.outcome })
        assertEquals(listOf("bare", "ghost"), report.items.map { it.name })
        assertTrue(report.warnings.single().startsWith("2 skill(s) are listed in the backup but it holds no SKILL.md"))
        assertTrue(report.warnings.single().endsWith(": bare, Ghost Skill (ghost)"))
        // Nothing absent: nothing said.
        val clean = BackupImporter.CategoryReport(BackupCategory.SKILLS.key)
        BackupImporter.applyAbsentSkills(clean, BackupRestoreSkills.absentSkills(listOf("here"), recorded - "ghost" - "bare"))
        assertTrue(clean.items.isEmpty() && clean.warnings.isEmpty())
    }

    @Test
    fun `the export record takes the list's row, else what the file says, else the directory name`() {
        val row = SkillRepository.Skill(
            id = "notes", name = "My Notes", description = "kept in the list", version = "2.0.0", isEnabled = false,
            installedAt = 1_758_000_000_000, updatedAt = 1_758_000_060_000, sourceURL = "https://example.com/s",
        )
        fun JsonObject.text(key: String) = this[key]!!.jsonPrimitive.content
        val headless = BackupRestoreSkills.exportRecord("notes", row, "Just text.\nNo header.\n", 5)
        assertEquals("My Notes", headless.text("name"))
        assertEquals("kept in the list", headless.text("description"))
        assertEquals("2.0.0", headless.text("version"))
        assertEquals("false", headless.text("isEnabled"))
        assertEquals("2025-09-16T05:20:00Z", headless.text("installedAt"))
        assertEquals("Just text.\nNo header.", headless.text("body"))
        assertEquals("https://example.com/s", headless.text("sourceURL"))
        // What it reads back as.
        val back = BackupRestoreSkills.recorded(headless)!!
        assertEquals("notes", back.first)
        assertEquals(BackupRestoreSkills.Recorded("My Notes", "kept in the list", "2.0.0", false, "https://example.com/s"), back.second)

        val unlisted = BackupRestoreSkills.exportRecord("fm", null, "---\nname: From File\ndescription: dd\nversion: 3.1\n---\nbody text", 5)
        assertEquals(listOf("From File", "dd", "3.1", "true", "body text"),
            listOf("name", "description", "version", "isEnabled", "body").map { unlisted.text(it) })
        assertFalse(unlisted.containsKey("sourceURL"))
        assertEquals("plain-dir", BackupRestoreSkills.exportRecord("plain-dir", null, "text", 5).text("name"))
    }

    // MARK: - [FIX-261119-A2] the backup wins a skill it has a record for

    private fun row(name: String = "notes", description: String = "", version: String = "1.0.0", enabled: Boolean = true, url: String? = null) =
        BackupRestoreSkills.Row(name, description, version, enabled, url)

    @Test
    fun `a row listed under its directory name takes everything the record says`() {
        val record = BackupRestoreSkills.Recorded("My Notes", "what the phone knew", "2.0.0", false, "https://example.com/n")
        val (target, changed) = BackupRestoreSkills.overwritten(row(), null, null, null, record)
        assertEquals(row("My Notes", "what the phone knew", "2.0.0", false, "https://example.com/n"), target)
        assertEquals(listOf("name", "description", "version", "enabled state", "source URL"), changed)
        // The same again: nothing left to change.
        assertTrue(BackupRestoreSkills.overwritten(target, null, null, null, record).second.isEmpty())
    }

    @Test
    fun `no special case - a name the user gave this device is overwritten too`() {
        val record = BackupRestoreSkills.Recorded("From Backup", "d", "1.0.0", true, null)
        val (target, changed) = BackupRestoreSkills.overwritten(row("Renamed Here", "d"), null, null, null, record)
        assertEquals("From Backup", target.name)
        assertEquals(listOf("name"), changed)
        // A source URL only this device had goes with it: the record has none.
        assertEquals(listOf("source URL"), BackupRestoreSkills.overwritten(row("From Backup", "d", url = "https://x"), null, null, null, record).second)
    }

    @Test
    fun `the restored file's frontmatter names and describes it, the record gives the version`() {
        val record = BackupRestoreSkills.Recorded("Record Name", "record desc", "9.9", true, null)
        val (target, _) = BackupRestoreSkills.overwritten(row(), "File Name", "file desc", "3.0", record)
        assertEquals(Triple("File Name", "file desc", "9.9"), Triple(target.name, target.description, target.version))
        // Device case: a frontmatter without a version line parses as "1.0.0";
        // that default must not replace the version the backup recorded.
        val listed = row("Tool", "d", "2.3.0")
        val same = BackupRestoreSkills.Recorded("Tool", "d", "2.3.0", true, null)
        assertTrue(BackupRestoreSkills.overwritten(listed, "Tool", "d", "1.0.0", same).second.isEmpty())
    }

    @Test
    fun `what the record does not say stays as it is`() {
        val silent = BackupRestoreSkills.Recorded("", "", "", null, null)
        val current = row("Kept Name", "", "4.0", enabled = false)
        val (target, changed) = BackupRestoreSkills.overwritten(current, null, null, null, silent)
        assertEquals(current, target)
        assertTrue(changed.isEmpty())
        // iOS's placeholder is not a name to take.
        val placeholder = BackupRestoreSkills.Recorded(BackupRestoreSkills.IOS_PLACEHOLDER_NAME, "", "", true, null)
        assertEquals("Kept Name", BackupRestoreSkills.overwritten(current, null, null, null, placeholder).first.name)
    }
}
