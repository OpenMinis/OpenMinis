package com.openminis.app.backup

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.SkillRepository
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261119-A] What was left after skills from an iPhone backup reached the
 * skill list (FIX-261117-05), run as a real export and a real restore:
 *
 * - an Android package carries `data/skills.jsonl`, so a skill whose SKILL.md
 *   has no frontmatter comes back with its name, description, version,
 *   enabled state and source;
 * - the restore record has a line for every skill;
 * - a skill the package lists without a SKILL.md is named as absent;
 * - the directory scan lists a SKILL.md that has no frontmatter.
 */
@RunWith(RobolectricTestRunner::class)
class BackupSkillsRoundTripTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private val skillsDir get() = File(context.filesDir, "minis-global/skills")
    private lateinit var db: AppDatabase

    @Before
    fun setUp() {
        File(context.filesDir, "minis-global").deleteRecursively()
        context.deleteDatabase("skills.db")
        RestoreHistory.file(context).delete()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
    }

    @After
    fun tearDown() = db.close()

    private fun write(id: String, text: String) {
        File(skillsDir, id).mkdirs()
        File(skillsDir, "$id/SKILL.md").writeText(text)
    }

    private fun SkillRepository.custom() = skills.value.filter { it.importSource != SkillRepository.ImportSource.BUNDLED }
    private fun SkillRepository.skill(id: String) = custom().single { it.id == id }

    /**
     * A device after a restore from an iPhone: "notes" has no frontmatter and
     * its name, state and source live in skills.db only; "tool" is an ordinary
     * skill. Returns the extracted package of that device's own backup.
     */
    private fun sourcePackage(): File = runBlocking {
        val repo = SkillRepository(context)
        // As the restore from the iPhone did it: files, then the registration.
        repo.restoreInProgress = true
        write("notes", "Use these notes.\nNo header here.\n")
        write("tool", "---\nname: Tool\ndescription: does things\nversion: 1.2.0\n---\nrun it\n")
        File(skillsDir, "tool/run.sh").writeText("#!/bin/sh\n")
        repo.registerRestoredSkills(
            listOf("notes", "tool"),
            mapOf("notes" to BackupRestoreSkills.Recorded("My Notes", "what the phone knew", "2.0.0", false, "https://example.com/notes")),
        )
        repo.restoreInProgress = false
        assertEquals("My Notes", repo.skill("notes").name)
        val summary = BackupExporter(context, db, skillRepository = repo).export(
            BackupExporter.Options(categories = setOf(BackupCategory.SKILLS), includeCredentials = false),
        )
        val out = File(context.cacheDir, "extract-${System.nanoTime()}").apply { mkdirs() }
        BackupZip.extract(summary.packageFile, out)
        BackupZip.packageRoot(out)
    }

    private fun newDevice(): SkillRepository {
        File(context.filesDir, "minis-global").deleteRecursively()
        context.deleteDatabase("skills.db")
        return SkillRepository(context).also { assertTrue(it.custom().isEmpty()) }
    }

    private fun restore(pkg: File, repo: SkillRepository) = runBlocking {
        BackupImporter(context, db, skillRepository = repo)
            .import(pkg, BackupImporter.Options(categories = setOf(BackupCategory.SKILLS), skipIntegrityCheck = true))
    }

    /** The record's lines for the skills of this test (the app's own bundled skill travels too). */
    private fun items() = RestoreHistory.records(context).first().categories.first { it.key == BackupCategory.SKILLS.key }.items
        .filter { it.name in setOf("notes", "tool", "ghost") }

    private fun records(pkg: File) = File(pkg, "data/skills.jsonl").readLines().filter { it.isNotBlank() }
        .map { BackupFormat.json.parseToJsonElement(it).jsonObject }

    @Test
    fun `the package has one iOS-shaped record per skill`() {
        val pkg = sourcePackage()
        val lines = records(pkg)
        assertTrue(lines.all { it["t"]!!.jsonPrimitive.content == "SkillV2" })
        val byId = lines.map { it["d"]!!.jsonObject }.associateBy { it["id"]!!.jsonPrimitive.content }
        assertTrue(byId.keys.containsAll(setOf("notes", "tool")))
        // One record for each skill directory the package holds, no more.
        assertEquals(skillsDir.listFiles()!!.filter { File(it, "SKILL.md").isFile }.map { it.name }.toSet(), byId.keys)
        val notes = byId.getValue("notes")
        assertEquals("My Notes", notes["name"]!!.jsonPrimitive.content)
        assertEquals("false", notes["isEnabled"]!!.jsonPrimitive.content)
        assertEquals("https://example.com/notes", notes["sourceURL"]!!.jsonPrimitive.content)
        assertEquals("Use these notes.\nNo header here.", notes["body"]!!.jsonPrimitive.content)
        assertEquals("Tool", byId.getValue("tool")["name"]!!.jsonPrimitive.content)
        assertEquals("run it", byId.getValue("tool")["body"]!!.jsonPrimitive.content)
    }

    @Test
    fun `a skill without frontmatter comes back as it was, and every skill has its line in the record`() {
        val pkg = sourcePackage()
        val repo = newDevice()
        val report = restore(pkg, repo)

        val notes = repo.skill("notes")
        assertEquals("My Notes", notes.name)
        assertEquals("what the phone knew", notes.description)
        assertEquals("2.0.0", notes.version)
        assertFalse(notes.isEnabled)
        assertEquals("https://example.com/notes", notes.sourceURL)
        assertEquals("Use these notes.\nNo header here.", notes.body)
        assertEquals("Tool", repo.skill("tool").name)
        assertTrue(repo.skill("tool").isEnabled)
        assertTrue(File(skillsDir, "tool/run.sh").isFile)
        assertFalse("the pause ends with the category", repo.restoreInProgress)

        val skills = report.categories.first { it.category == BackupCategory.SKILLS.key }
        assertEquals(skills.imported + skills.updated + skills.skipped, records(pkg).size)
        assertEquals(2, skills.imported)
        assertEquals(0, skills.unreadable)
        assertTrue(skills.warnings.toString(), skills.warnings.isEmpty())
        val lines = items().associateBy { it.name }
        assertEquals(setOf("notes", "tool"), lines.keys)
        assertEquals("restored" to "name from the backup's record", lines.getValue("notes").let { it.outcome to it.reason })
        assertEquals("restored" to "name from its SKILL.md frontmatter", lines.getValue("tool").let { it.outcome to it.reason })

        // A second restore over it: both are here already, and say so.
        restore(pkg, repo)
        // [FIX-261119-A2] ...and that nothing of them changed.
        assertEquals(listOf("unchanged", "unchanged"), items().map { it.outcome })
        assertEquals("My Notes", repo.skill("notes").name)
        assertFalse(repo.skill("notes").isEnabled)
    }

    @Test
    fun `a skill the package lists without its SKILL_md is named as absent`() {
        val pkg = sourcePackage()
        File(pkg, "data/skills.jsonl").appendText(
            """{"t":"SkillV2","v":1,"d":{"id":"ghost","name":"Ghost Skill","description":"","version":"1.0.0","isEnabled":true,"installedAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-01T00:00:00Z","body":""}}""" + "\n",
        )
        val repo = newDevice()
        val report = restore(pkg, repo)

        assertEquals(setOf("notes", "tool"), repo.custom().map { it.id }.toSet())
        val skills = report.categories.first { it.category == BackupCategory.SKILLS.key }
        assertTrue(skills.warnings.toString(), skills.warnings.single().endsWith("were not restored: Ghost Skill (ghost)"))
        val ghost = items().single { it.name == "ghost" }
        assertEquals("absent", ghost.outcome)
        assertEquals(3, items().size)
    }

    @Test
    fun `the scan lists a SKILL_md without frontmatter under its directory name`() {
        write("plain", "\uFEFFJust instructions.\nSecond line.\n")
        write("tool", "---\nname: Tool\ndescription: d\n---\nrun it\n")
        write("blank", "  \n\n")
        write("half", "---\nname: Half Written\n")
        File(skillsDir, "no-file").mkdirs()
        File(skillsDir, "nested/inner").mkdirs()
        File(skillsDir, "nested/inner/SKILL.md").writeText("inner text")

        val repo = SkillRepository(context)

        assertEquals(setOf("plain", "tool"), repo.custom().map { it.id }.toSet())
        val plain = repo.skill("plain")
        assertEquals("plain", plain.name)
        assertEquals("Just instructions.\nSecond line.", plain.body)
        assertEquals(SkillRepository.ImportSource.SESSION, plain.importSource)
        assertTrue(plain.isEnabled)

        // The half-written one is listed once its frontmatter closes, under its own name.
        write("half", "---\nname: Half Written\ndescription: d\n---\nbody\n")
        repo.reloadBlocking()
        assertEquals("Half Written", repo.skill("half").name)
        // A header added to the plain one later wins over the directory name.
        write("plain", "---\nname: Plain Renamed\ndescription: d\n---\nJust instructions.\n")
        repo.reloadBlocking()
        assertEquals("Plain Renamed", repo.skill("plain").name)
        // After a restart both are still there, once.
        assertEquals(setOf("plain", "tool", "half"), SkillRepository(context).custom().map { it.id }.toSet())
    }

    @Test
    fun `while a restore is writing, the scan leaves a SKILL_md without frontmatter to the restore`() {
        val repo = newDevice()
        repo.restoreInProgress = true
        write("notes", "Use these notes.\n")
        write("tool", "---\nname: Tool\ndescription: d\n---\nrun it\n")
        repo.reloadBlocking()
        assertEquals(setOf("tool"), repo.custom().map { it.id }.toSet())
        // The restore then registers it with what the package recorded.
        val done = repo.registerRestoredSkills(listOf("notes", "tool"), mapOf("notes" to BackupRestoreSkills.Recorded("My Notes", "", "", false, null)))
        repo.restoreInProgress = false
        assertEquals(listOf("notes"), done.added)
        assertEquals(SkillRepository.NameSource.BACKUP_RECORD, done.nameSources["notes"])
        assertNull(done.nameSources["tool"])
        assertEquals("My Notes", repo.skill("notes").name)
        assertFalse(repo.skill("notes").isEnabled)
        repo.reloadBlocking()
        assertEquals("My Notes", repo.skill("notes").name)
    }

    @Test
    fun `discoveredSkill - a header that parses, plain text, and what is neither`() {
        val plain = SkillRepository.discoveredSkill("dir", "text only")!!
        assertEquals(Triple("dir", "", "text only"), Triple(plain.name, plain.description, plain.body))
        assertEquals("Named", SkillRepository.discoveredSkill("dir", "---\nname: Named\ndescription: d\n---\nb")!!.name)
        assertNull(SkillRepository.discoveredSkill("dir", ""))
        assertNull(SkillRepository.discoveredSkill("dir", " \n\t\n"))
        assertNull(SkillRepository.discoveredSkill("dir", "---\nname: Not Closed\n"))
        assertNull(SkillRepository.discoveredSkill("dir", "---\ndescription: no name\n---\nbody"))
    }

    // MARK: - [FIX-261119-A2] the backup wins a skill that is here already

    private fun SkillRepository.rowCount(id: String) = skills.value.count { it.id == id }

    @Test
    fun `a skill the scan listed under its directory name gets the backup's name back`() {
        val pkg = sourcePackage()
        // A device that restored on an older build: the files are on disk and
        // were never registered. The scan then lists "notes" by its directory.
        val repo = newDevice()
        write("notes", "Use these notes.\nNo header here.\n")
        repo.reloadBlocking()
        assertEquals("notes", repo.skill("notes").name)
        assertTrue(repo.skill("notes").isEnabled)

        val report = restore(pkg, repo)

        val notes = repo.skill("notes")
        assertEquals("My Notes", notes.name)
        assertEquals("what the phone knew", notes.description)
        assertEquals("2.0.0", notes.version)
        assertFalse(notes.isEnabled)
        assertEquals("https://example.com/notes", notes.sourceURL)
        assertEquals("no second entry for it", 1, repo.rowCount("notes"))
        assertEquals(repo.custom().map { it.id }.toSet().size, repo.custom().size)

        val line = items().single { it.name == "notes" }
        assertEquals("updated", line.outcome)
        assertEquals("overwritten from backup: name, description, version, enabled state, source URL", line.reason)
        assertEquals("restored", items().single { it.name == "tool" }.outcome)
        val skills = report.categories.first { it.category == BackupCategory.SKILLS.key }
        assertEquals(1, skills.updated)
        // It survives the next scan and a restart.
        repo.reloadBlocking()
        assertEquals("My Notes", repo.skill("notes").name)
        assertEquals("My Notes", SkillRepository(context).skill("notes").name)
    }

    @Test
    fun `a package without skills_jsonl leaves a listed skill's row as it is`() {
        val pkg = sourcePackage()
        File(pkg, "data/skills.jsonl").delete()
        val repo = newDevice()
        write("notes", "Use these notes.\nNo header here.\n")
        repo.reloadBlocking()
        repo.setEnabled("notes", false)

        restore(pkg, repo)

        assertEquals("notes", repo.skill("notes").name)
        assertFalse(repo.skill("notes").isEnabled)
        assertEquals("kept", items().single { it.name == "notes" }.outcome)
        // Not listed before: registered from its frontmatter, as before.
        assertEquals("Tool", repo.skill("tool").name)
        assertEquals("restored" to "name from its SKILL.md frontmatter", items().single { it.name == "tool" }.let { it.outcome to it.reason })
    }

    @Test
    fun `the rows kept for skills whose files are gone are not touched by the overwrite`() {
        val pkg = sourcePackage()
        val repo = newDevice()
        // Five skills, four of them removed from the shell: too many at once,
        // so their rows are kept and hidden (the circuit breaker).
        val gone = listOf("g1", "g2", "g3", "g4")
        (gone + "notes").forEach { write(it, "---\nname: Name of $it\ndescription: d\n---\nbody\n") }
        repo.reloadBlocking()
        gone.forEach { File(skillsDir, it).deleteRecursively() }
        File(skillsDir, "notes").deleteRecursively()
        repo.reloadBlocking()
        assertTrue("hidden, not listed", repo.custom().none { it.id in gone || it.id == "notes" })
        fun keptRows(): Set<String> {
            val db = android.database.sqlite.SQLiteDatabase.openDatabase(context.getDatabasePath("skills.db").path, null, android.database.sqlite.SQLiteDatabase.OPEN_READONLY)
            return db.use { d -> d.rawQuery("SELECT id FROM skills", null).use { c -> buildSet { while (c.moveToNext()) add(c.getString(0)) } } }
        }
        assertTrue(keptRows().containsAll(gone + "notes"))

        restore(pkg, repo)

        // The four kept rows are still there; "notes" came back with its files
        // and the backup's name over the kept row's.
        assertTrue(keptRows().containsAll(gone))
        assertEquals("My Notes", repo.skill("notes").name)
        assertFalse(repo.skill("notes").isEnabled)
        assertEquals(1, repo.rowCount("notes"))
        assertTrue(items().single { it.name == "notes" }.reason!!.startsWith("overwritten from backup: name"))
        assertTrue(repo.custom().none { it.id in gone })
    }
}
