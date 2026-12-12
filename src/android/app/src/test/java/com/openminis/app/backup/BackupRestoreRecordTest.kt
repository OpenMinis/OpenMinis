package com.openminis.app.backup

import androidx.room.Room
import com.openminis.app.agent.SoulStore
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.model.SubAgentDefinition
import com.openminis.app.data.model.SubAgentRoster
import com.openminis.app.data.repository.ProviderRepository
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261116-B-Android] A user restored a backup onto another device and the
 * Soul and the sub agents were gone, with nothing to say why (INV-261116-01).
 *
 * - Sub agents come back from data/sub_agents.jsonl whether or not
 *   data/provider_config.json is there or readable.
 * - Nothing is dropped silently: an unreadable line is counted and warned
 *   about, an export without the provider store says so.
 * - Every restore leaves a record on disk, with the app log off: counts per
 *   category, what was left out, and SOUL.md and each sub agent by name.
 */
@RunWith(RobolectricTestRunner::class)
class BackupRestoreRecordTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var db: AppDatabase
    private lateinit var repo: ProviderRepository

    private fun agent(id: String, name: String, updatedAt: Long = 1_000_000L) = SubAgentDefinition(
        id = id, name = name, description = "d-$name", instructions = "do $name", sortOrder = 0, updatedAt = updatedAt,
    )

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        repo = ProviderRepository(context)
        customAgents().forEach { repo.deleteSubAgent(it.id) }
        File(context.filesDir, "minis-global/memory").deleteRecursively()
        RestoreHistory.file(context).delete()
    }

    @After
    fun tearDown() = db.close()

    private fun customAgents() = repo.config.value.subAgents.filterNot { it.isBuiltIn }
    private fun names() = customAgents().map { it.name }.sorted()

    /** A package from a device with a Soul and two sub agents, extracted. */
    private fun sourcePackage(): Pair<File, BackupExporter.Summary> = runBlocking {
        File(context.filesDir, "minis-global/memory").mkdirs()
        File(context.filesDir, "minis-global/memory/SOUL.md").writeText("---\nname: \"Pika\"\nstyle: \"\"\nlang: \"auto\"\n---\n\nBe Pika.\n")
        repo.upsertSubAgent(agent("a1", "Reviewer"))
        repo.upsertSubAgent(agent("a2", "Researcher"))
        val summary = BackupExporter(context, db, repo).export(
            BackupExporter.Options(
                categories = setOf(BackupCategory.MEMORY, BackupCategory.PROVIDERS, BackupCategory.SKILLS),
                includeCredentials = false,
            ),
        )
        val out = File(context.cacheDir, "extract-${System.nanoTime()}").apply { mkdirs() }
        BackupZip.extract(summary.packageFile, out)
        BackupZip.packageRoot(out) to summary
    }

    /** The other device: a new install, default Soul, no custom sub agents. */
    private fun becomeNewDevice() {
        customAgents().forEach { repo.deleteSubAgent(it.id) }
        File(context.filesDir, "minis-global/memory").deleteRecursively()
        SoulStore.ensureExists(context)
        assertTrue(names().isEmpty())
    }

    private fun restore(pkg: File, categories: Set<BackupCategory>? = null) = runBlocking {
        // The tests below change files of the package by hand, as a package
        // from another platform or build differs from what this one writes;
        // the integrity pass (which a real such package passes) is left out.
        BackupImporter(context, db, repo).import(pkg, BackupImporter.Options(categories = categories, skipIntegrityCheck = true))
    }

    private fun items(key: String) = RestoreHistory.records(context).first().categories.first { it.key == key }.items

    // Export

    @Test
    fun `the export names the Soul and each sub agent in the run's notes`() {
        val (pkg, summary) = sourcePackage()
        val lines = summary.notes.map { it.line }
        assertTrue(lines.toString(), lines.any { it.startsWith("Soul: SOUL.md included (") })
        assertTrue(lines.toString(), lines.contains("Sub agents: 2 included - Reviewer, Researcher") ||
            lines.contains("Sub agents: 2 included - Researcher, Reviewer"))
        assertTrue(summary.notes.none { it.isProblem })
        assertTrue(File(pkg, "data/sub_agents.jsonl").isFile)
        // The run controller copies them into the history record, kept with logging off.
        val controller = File("src/main/java/com/openminis/app/backup/BackupRunController.kt").readText()
        assertTrue(controller.contains("done.notes.forEach { note(it.line, problem = it.isProblem) }"))
    }

    @Test
    fun `an export without the provider store says the backup holds no sub agents`() = runBlocking {
        // A test's Application is not MinisApp, so no store is found - the
        // case of an export that ran before the app's stores were ready.
        File(context.filesDir, "minis-global/memory").mkdirs()
        val summary = BackupExporter(context, db).export(
            BackupExporter.Options(categories = setOf(BackupCategory.PROVIDERS, BackupCategory.MEMORY), includeCredentials = false),
        )
        val problems = summary.notes.filter { it.isProblem }.map { it.line }
        assertTrue(problems.toString(), problems.any { it.contains("holds NO providers, model groups or sub agents") })
        assertTrue("and no Soul on the device is said too", problems.any { it.startsWith("Soul: no SOUL.md on this device") })
    }

    // Restore: sub agents do not hang on provider_config.json

    @Test
    fun `a whole package restores the Soul and both sub agents, and the record names them`() {
        val (pkg, _) = sourcePackage()
        becomeNewDevice()
        val report = restore(pkg)
        assertEquals(listOf("Researcher", "Reviewer"), names())
        assertTrue(File(context.filesDir, "minis-global/memory/SOUL.md").readText().contains("Pika"))
        assertTrue(report.warnings.toString(), report.warnings.none { it.contains("sub agent") })

        val record = RestoreHistory.records(context).single()
        assertEquals(report.backupId, record.backupId)
        assertNull(record.error)
        assertTrue(record.notSelected.isEmpty())
        val soul = items("memory").single { it.name == "SOUL.md" }
        assertEquals("restored", soul.outcome)
        assertTrue(soul.reason!!.contains("replaced the copy on this device"))
        assertEquals(
            setOf("sub agent \"Reviewer\"" to "restored", "sub agent \"Researcher\"" to "restored"),
            items("providers").filter { it.name.startsWith("sub agent") }.map { it.name to it.outcome }.toSet(),
        )
    }

    @Test
    fun `without provider_config json the sub agents still come back`() {
        val (pkg, _) = sourcePackage()
        assertTrue(File(pkg, "data/provider_config.json").delete())
        becomeNewDevice()
        val report = restore(pkg)
        assertEquals(listOf("Researcher", "Reviewer"), names())
        assertEquals(2, report.categories.first { it.category == "providers" }.imported)
        val providers = items("providers")
        assertEquals("absent", providers.single { it.name == "data/provider_config.json" }.outcome)
        assertEquals(2, providers.count { it.name.startsWith("sub agent \"") && it.outcome == "restored" })
    }

    @Test
    fun `with an unreadable provider_config json the sub agents still come back`() {
        val (pkg, _) = sourcePackage()
        File(pkg, "data/provider_config.json").writeText("{ this is not json")
        becomeNewDevice()
        val report = restore(pkg)
        assertEquals(listOf("Researcher", "Reviewer"), names())
        val category = report.categories.first { it.category == "providers" }
        assertEquals(1, category.unreadable)
        assertEquals(2, category.imported)
        assertEquals("unreadable", items("providers").single { it.name == "data/provider_config.json" }.outcome)
    }

    // Restore: nothing silent

    @Test
    fun `a sub agent line that does not decode is counted, warned about and recorded`() {
        val (pkg, _) = sourcePackage()
        File(pkg, "data/sub_agents.jsonl").appendText("{\"t\":\"SubAgentV1\",\"v\":1,\"d\":{\"id\":\"broken\"}}\n")
        becomeNewDevice()
        val report = restore(pkg)
        assertEquals("the good ones are not held back", listOf("Researcher", "Reviewer"), names())
        val category = report.categories.first { it.category == "providers" }
        assertEquals(1, category.unreadable)
        assertTrue(report.warnings.toString(), report.warnings.any { it.startsWith("1 sub agent record(s) in data/sub_agents.jsonl could not be read") })
        assertEquals("unreadable", items("providers").single { it.name == "data/sub_agents.jsonl" }.outcome)
    }

    @Test
    fun `an agent kept or skipped on this device is recorded with the reason`() {
        val (pkg, _) = sourcePackage()
        becomeNewDevice()
        // Here: the same agent, changed later; and another agent with the second one's name.
        repo.upsertSubAgent(agent("a1", "Reviewer", updatedAt = 9_000_000_000_000L))
        repo.upsertSubAgent(agent("zz", "researcher"))
        restore(pkg)
        val byName = items("providers").filter { it.name.startsWith("sub agent") }.associateBy { it.name }
        assertEquals("kept", byName.getValue("sub agent \"Reviewer\"").outcome)
        assertTrue(byName.getValue("sub agent \"Reviewer\"").reason!!.contains("same or newer"))
        assertEquals("skipped", byName.getValue("sub agent \"Researcher\"").outcome)
        assertTrue(byName.getValue("sub agent \"Researcher\"").reason!!.contains("already has that name"))
    }

    @Test
    fun `a category left out and a package without a Soul are both in the record`() {
        val (pkg, _) = sourcePackage()
        becomeNewDevice()
        restore(pkg, categories = setOf(BackupCategory.MEMORY))
        assertTrue("providers left out: no sub agents", names().isEmpty())
        val first = RestoreHistory.records(context).first()
        assertTrue(first.notSelected.toString(), first.notSelected.contains("providers"))
        assertTrue(RestoreHistory.lines(first).any { it.contains("in the package but not selected") && it.contains("providers") })

        // The same package without its SOUL.md: the default Soul stays, and the record says why.
        assertTrue(File(pkg, "data/memory/SOUL.md").delete())
        becomeNewDevice()
        restore(pkg, categories = setOf(BackupCategory.MEMORY))
        val soul = items("memory").single { it.name == "SOUL.md" }
        assertEquals("absent", soul.outcome)
        assertEquals(2, RestoreHistory.records(context).size)
        assertEquals("newest first", "absent", RestoreHistory.records(context).first().categories.first().items.single { it.name == "SOUL.md" }.outcome)
    }

    // The record itself

    @Test
    fun `the record is a file of its own, written without the app log, and capped`() {
        assertFalse("the app log is off by default in this test", com.openminis.app.logging.AppLogger.isEnabled(context))
        val (pkg, _) = sourcePackage()
        becomeNewDevice()
        restore(pkg)
        val file = RestoreHistory.file(context)
        assertEquals("restores.json", file.name)
        assertEquals("backup-history", file.parentFile!!.name)
        assertTrue(file.length() > 0)
        // Not the export history: that list is drawn as backup runs.
        assertFalse(file.name == "records.json")

        val one = RestoreHistory.Record(at = 1, backupId = "x")
        var list = emptyList<RestoreHistory.Record>()
        repeat(RestoreHistory.MAX_RECORDS + 5) { i -> list = RestoreHistory.merged(list, one.copy(at = i.toLong())) }
        assertEquals(RestoreHistory.MAX_RECORDS, list.size)
        assertEquals((RestoreHistory.MAX_RECORDS + 4).toLong(), list.first().at)
    }

    @Test
    fun `the roster merge reports every incoming agent once`() {
        val local = listOf(SubAgentDefinition.makeBuiltIn(), agent("a", "alpha", updatedAt = 2_000))
        val outcomes = mutableListOf<SubAgentRoster.BackupOutcome>()
        SubAgentRoster.mergeBackup(
            local,
            listOf(agent("a", "alpha", 1_000), agent("b", "beta"), agent("c", "ALPHA"), agent("a", "alpha2", 3_000).copy(id = "d")),
            outcomes = outcomes,
        )
        assertEquals(4, outcomes.size)
        assertEquals("kept", outcomes.first { it.name == "alpha" }.outcome)
        assertEquals("restored", outcomes.first { it.name == "beta" }.outcome)
        assertEquals("skipped", outcomes.first { it.name == "ALPHA" }.outcome)
        assertNotNull(outcomes.first { it.name == "alpha2" })
    }
}
