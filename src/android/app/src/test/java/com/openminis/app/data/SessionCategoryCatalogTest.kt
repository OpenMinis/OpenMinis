package com.openminis.app.data

import androidx.room.Room
import com.openminis.app.ProductionSources
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.sandbox.offload.SessionsUpdateRules
import com.openminis.app.ui.sessions.IconAutoOutcome
import com.openminis.app.ui.sessions.SessionIconReclassifier
import com.openminis.app.ui.sessions.parseTitleAndCategory
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/**
 * [FEAT-261113-06] The session icon catalog, who chose an icon
 * (`sessions.category_source`) and the three writers, on a real Room
 * database. The catalog text is compared with the iOS source it was ported
 * from, so the two title prompts cannot drift apart unnoticed.
 */
@RunWith(RobolectricTestRunner::class)
class SessionCategoryCatalogTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
    }

    @After
    fun tearDown() = db.close()

    private fun session(parent: String? = null, title: String? = "T") =
        runBlocking { repo.createSession(modelId = "m", title = title, parentSessionId = parent).id }

    private fun row(id: String) = runBlocking { repo.getSession(id)!! }

    // ── Catalog ─────────────────────────────────────────────────────────

    @Test
    fun `21 keys - the 16 old ones kept, five added after code`() {
        assertEquals(
            listOf(
                "code", "bug", "review", "devops", "device", "agent",
                "writing", "research", "analysis", "creative", "chat",
                "math", "translation", "health", "finance", "travel", "education",
                "design", "productivity", "support", "other",
            ),
            SessionCategoryCatalog.keys,
        )
        assertEquals("the CLI accepts exactly the catalog", SessionCategoryCatalog.keys, SessionsUpdateRules.ICON_NAMES)
    }

    /** The iOS file the catalog was ported from, or null outside the repository. */
    private fun iosCatalog(): String? {
        var dir: File? = File("").absoluteFile
        while (dir != null) {
            val f = File(dir, "src/ios/Agent/Chat/ChatStoreModels.swift")
            if (f.isFile) return f.readText().substringAfter("enum SessionCategoryCatalog {").substringBefore("// END SessionCategoryCatalog")
            dir = dir.parentFile
        }
        return null
    }

    @Test
    fun `keys, labels, definitions and distinctions are the iOS ones word for word`() {
        val ios = iosCatalog() ?: error("src/ios/Agent/Chat/ChatStoreModels.swift not found")
        val entries = Regex("""\.init\(key: "([^"]+)", label: "([^"]+)", definition: "([^"]+)"\)""").findAll(ios)
            .map { SessionCategoryCatalog.Entry(it.groupValues[1], it.groupValues[2], it.groupValues[3]) }.toList()
        assertEquals(entries, SessionCategoryCatalog.entries)
        val distinctions = ios.substringAfter("static let distinctions: [String] = [").substringBefore("\n    ]")
            .lines().map { it.trim() }.filter { it.startsWith("\"") }
            .map { it.removeSuffix(",").removeSurrounding("\"").replace("\\\"", "\"") }
        assertEquals(7, distinctions.size)
        assertEquals(distinctions, SessionCategoryCatalog.distinctions)
    }

    @Test
    fun `the prompt section has one line per category, then the distinctions`() {
        val p = SessionCategoryCatalog.promptSection
        val lines = p.lines()
        assertEquals("Categories (answer with the key before the colon):", lines.first())
        assertEquals(1 + 21 + 1 + 7, lines.size)
        assertTrue(p.contains("- productivity: Email, calendar, reminders, to-dos, notes, account setup"))
        assertTrue(p.contains("- support: An end user asking for help with their own device or account"))
        assertTrue(p.contains("- other: Fits none of the above."))
        assertTrue(p.contains("\nTelling them apart:\n- Fixing a crash or a bug is bug, not code"))
        assertTrue(p.contains("- Email is productivity."))
    }

    @Test
    fun `an answer outside the list is no icon`() {
        assertEquals("bug", SessionCategoryCatalog.normalized(" Bug \n"))
        assertEquals("devops", SessionCategoryCatalog.normalized("DEVOPS"))
        assertNull(SessionCategoryCatalog.normalized("coding"))
        assertNull(SessionCategoryCatalog.normalized("email"))
        assertNull(SessionCategoryCatalog.normalized(""))
        assertNull(SessionCategoryCatalog.normalized(null))
    }

    @Test
    fun `the group line is added only for a filed session`() {
        assertEquals("Group: Minis Issues\n\n", SessionCategoryCatalog.groupLine("  Minis Issues "))
        assertEquals("", SessionCategoryCatalog.groupLine(null))
        assertEquals("", SessionCategoryCatalog.groupLine("   "))
        assertEquals("Group: " + "x".repeat(60) + "\n\n", SessionCategoryCatalog.groupLine("x".repeat(90)))
        assertEquals("one line only", "Group: a b\n\n", SessionCategoryCatalog.groupLine("a\nb"))
    }

    @Test
    fun `recent icons - most used first, ties by recency, unknown skipped, at most 8`() {
        assertTrue(SessionCategoryCatalog.usesRecentTier)
        val recent = listOf("code", "bug", null, "bug", "", "coding", "chat", "code", "bug")
        assertEquals(listOf("bug", "code", "chat"), SessionCategoryCatalog.recentKeys(recent))
        assertEquals(listOf("code", "bug"), SessionCategoryCatalog.recentKeys(listOf("code", "bug")))
        assertEquals(8, SessionCategoryCatalog.recentKeys(SessionCategoryCatalog.keys).size)
        assertEquals(emptyList<String>(), SessionCategoryCatalog.recentKeys(emptyList()))
    }

    // ── Source rules ────────────────────────────────────────────────────

    @Test
    fun `only a change of icon makes it manual, the default icon hands it back`() {
        assertEquals("manual", CategorySource.afterUserSave("code", "bug", "auto"))
        assertEquals("manual", CategorySource.afterUserSave(null, "bug", null))
        assertEquals("title only: untouched", "auto", CategorySource.afterUserSave("code", "code", "auto"))
        assertNull("title only on an old row", CategorySource.afterUserSave("code", "code", null))
        assertNull("back to the default", CategorySource.afterUserSave("code", null, "manual"))
        assertNull(CategorySource.afterUserSave("code", "", "manual"))
        assertNull("nothing to nothing", CategorySource.afterUserSave(null, "", null))
        assertNull("an unknown stored value reads as none", CategorySource.afterUserSave("code", "code", "weird"))
    }

    @Test
    fun `automatic passes may replace auto and unknown, never manual or rule`() {
        assertTrue(CategorySource.automaticMayReplace(null))
        assertTrue(CategorySource.automaticMayReplace("auto"))
        assertFalse(CategorySource.automaticMayReplace("manual"))
        assertFalse(CategorySource.automaticMayReplace("rule"))
    }

    @Test
    fun `a restored record without the field keeps what this device knows about the same icon`() {
        assertEquals("auto", CategorySource.afterRestore("code", "auto", "code", "manual"))
        assertEquals("old package, same icon", "manual", CategorySource.afterRestore("code", null, "code", "manual"))
        assertNull("old package, another icon", CategorySource.afterRestore("bug", null, "code", "manual"))
        assertNull("no icon, no source", CategorySource.afterRestore(null, "manual", "code", "manual"))
        assertNull(CategorySource.afterRestore("", "manual", null, null))
        assertNull("an unknown value is dropped", CategorySource.afterRestore("code", "weird", null, null))
    }

    // ── Writers ─────────────────────────────────────────────────────────

    @Test
    fun `a sub agent session is agent by rule when it is created, a normal one has no icon`() {
        val parent = session()
        val child = session(parent = parent)
        assertEquals("agent", row(child).category)
        assertEquals("rule", row(child).categorySource)
        assertNull(row(parent).category)
        assertNull(row(parent).categorySource)
    }

    @Test
    fun `the user's save - icon changed is manual, title only is not, default hands back`() = runBlocking {
        val id = session()
        repo.updateSessionTitleAndCategory(id, "Auto", "code")
        assertEquals("auto", row(id).categorySource)

        repo.saveSessionTitleAndIcon(id, "Renamed", "code")
        assertEquals("Renamed", row(id).title)
        assertEquals("a new title is not a choice of icon", "auto", row(id).categorySource)

        repo.saveSessionTitleAndIcon(id, "Renamed", "bug")
        assertEquals("bug", row(id).category)
        assertEquals("manual", row(id).categorySource)

        repo.saveSessionTitleAndIcon(id, "Renamed", null)
        assertNull("the sheet can go back to the default icon", row(id).category)
        assertNull(row(id).categorySource)

        repo.saveSessionIcon(id, "review")
        assertEquals("review", row(id).category)
        assertEquals("manual", row(id).categorySource)
        assertEquals("Renamed", row(id).title)
        repo.saveSessionIcon(id, null)
        assertNull(row(id).category)
        assertNull(row(id).categorySource)
    }

    @Test
    fun `the automatic title never replaces a manual or rule icon, and marks its own`() = runBlocking {
        val manual = session()
        repo.saveSessionIcon(manual, "bug")
        repo.updateSessionTitleAndCategory(manual, "New title", "code")
        assertEquals("New title", row(manual).title)
        assertEquals("bug", row(manual).category)
        assertEquals("manual", row(manual).categorySource)

        val child = session(parent = manual)
        repo.updateSessionTitleAndCategory(child, "Child title", "code")
        assertEquals("agent", row(child).category)
        assertEquals("rule", row(child).categorySource)

        val plain = session()
        repo.updateSessionTitleAndCategory(plain, "A", "code")
        assertEquals("code", row(plain).category)
        assertEquals("auto", row(plain).categorySource)
        repo.updateSessionTitleAndCategory(plain, "B", null)
        assertEquals("no answer keeps the icon", "code", row(plain).category)
        assertEquals("auto", row(plain).categorySource)
    }

    @Test
    fun `re-classification changes the icon alone and moves updated_at by one millisecond`() = runBlocking {
        val id = session()
        repo.updateSessionTitleAndCategory(id, "A", "code")
        val before = row(id)
        assertTrue(repo.updateSessionCategoryAuto(id, "bug"))
        val after = row(id)
        assertEquals("bug", after.category)
        assertEquals("auto", after.categorySource)
        assertEquals("A", after.title)
        assertEquals(before.updatedAt + 1, after.updatedAt)
        assertFalse("the same answer writes nothing", repo.updateSessionCategoryAuto(id, "bug"))
        assertEquals(after.updatedAt, row(id).updatedAt)

        repo.saveSessionIcon(id, "review")
        assertFalse("a manual icon is refused", repo.updateSessionCategoryAuto(id, "code"))
        assertEquals("review", row(id).category)
    }

    @Test
    fun `the backfill marks old sub agent sessions without an icon, nothing else, and can run again`() = runBlocking {
        val parent = session()
        val dao = db.chatDao()
        val oldChild = session(parent = parent)
        val pickedChild = session(parent = parent)
        // As rows written before the rule existed.
        dao.insertSession(row(oldChild).copy(category = null, categorySource = null))
        dao.insertSession(row(pickedChild).copy(category = "code", categorySource = null))
        val sql = db.openHelper.writableDatabase
        sql.execSQL(CategorySource.BACKFILL_AGENT_SQL)
        sql.execSQL(CategorySource.BACKFILL_AGENT_SQL)
        assertEquals("agent", row(oldChild).category)
        assertEquals("rule", row(oldChild).categorySource)
        assertEquals("code", row(pickedChild).category)
        assertNull(row(pickedChild).categorySource)
        assertNull(row(parent).category)
    }

    @Test
    fun `the latest home-list icons feed the Recent tier`() = runBlocking {
        val a = session(); val b = session(); val c = session()
        repo.saveSessionIcon(a, "bug")
        repo.saveSessionIcon(b, "bug")
        repo.saveSessionIcon(c, "code")
        session(parent = a) // hidden: its "agent" is not something the user picked from
        assertEquals(listOf("bug", "code"), SessionCategoryCatalog.recentKeys(repo.recentSessionCategories()))
    }

    // ── Icon-only re-classification ─────────────────────────────────────

    @Test
    fun `icon auto - a manual or rule icon is kept without asking the model`() = runBlocking {
        var calls = 0
        val reclassifier = SessionIconReclassifier(repo) { calls++; "code" }
        val manual = session()
        repo.saveSessionIcon(manual, "bug")
        assertEquals(IconAutoOutcome.KEPT, reclassifier.run(manual))
        assertEquals(IconAutoOutcome.KEPT, reclassifier.run(session(parent = manual)))
        assertEquals(0, calls)
        assertEquals("bug", row(manual).category)
    }

    @Test
    fun `icon auto - changed, unchanged, an answer outside the list, no session`() = runBlocking {
        var answer: String? = "Bug"
        val reclassifier = SessionIconReclassifier(repo) { answer }
        val id = session(title = "Keep me")
        assertEquals(IconAutoOutcome.CHANGED, reclassifier.run(id))
        assertEquals("bug", row(id).category)
        assertEquals("auto", row(id).categorySource)
        assertEquals("Keep me", row(id).title)
        assertEquals(IconAutoOutcome.UNCHANGED, reclassifier.run(id))
        answer = "coding"
        assertEquals(IconAutoOutcome.NO_ANSWER, reclassifier.run(id))
        assertEquals("bug", row(id).category)
        answer = null
        assertEquals(IconAutoOutcome.NO_ANSWER, reclassifier.run(id))
        assertEquals(IconAutoOutcome.NO_ANSWER, reclassifier.run("missing"))
        assertEquals(
            listOf("changed", "unchanged", "kept_manual", "no_answer"),
            listOf(IconAutoOutcome.CHANGED, IconAutoOutcome.UNCHANGED, IconAutoOutcome.KEPT, IconAutoOutcome.NO_ANSWER).map { it.wire },
        )
    }

    // ── The model's answer and the prompt ───────────────────────────────

    @Test
    fun `a category outside the list is parsed as none`() {
        assertEquals("T" to "bug", parseTitleAndCategory("""{"title": "T", "category": "Bug"}"""))
        assertEquals("T" to null, parseTitleAndCategory("""{"title": "T", "category": "coding"}"""))
        assertEquals("T" to null, parseTitleAndCategory("""```json
{"title": "T"}
```"""))
        assertEquals("regex fallback", "T" to null, parseTitleAndCategory("""Sure: "title": "T", "category": "email" """))
        assertEquals("T" to "devops", parseTitleAndCategory("""Sure: "title": "T", "category": "devops" """))
    }

    @Test
    fun `both title prompts carry the catalog and the group line, and neither stores an unknown category`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val regen = ProductionSources.read("ui/sessions/SessionTitleRegenerator.kt")
        for (src in listOf(vm, regen)) {
            assertTrue(src.contains("append(TitlePrompt.HEAD)"))
            assertTrue(src.contains("append(SessionCategoryCatalog.groupLine("))
            assertFalse("the old 16-key list is gone", src.contains("Also pick a task category from: code, writing"))
        }
        val head = com.openminis.app.ui.chat.TitlePrompt.HEAD
        assertTrue(head.startsWith("Based on the following conversation, generate a short title (max 6 words)"))
        assertTrue(head.contains(SessionCategoryCatalog.promptSection))
        // ChatViewModel's own parser (three exits) normalizes too.
        val parser = vm.substringAfter("private fun parseTitleResponse(text: String): TitleGenResult {").substringBefore("private data class TitleGenResult(")
        assertEquals(2, Regex("""SessionCategoryCatalog\.normalized\(""").findAll(parser).count())
    }

    @Test
    fun `the user's edits go through the save that records the choice`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val list = ProductionSources.read("ui/sessions/SessionListViewModel.kt")
        val cli = ProductionSources.read("sandbox/offload/SessionsOffloadHandler.kt")
        assertTrue(vm.contains("chatRepository.saveSessionTitleAndIcon(sid, title, category)"))
        assertTrue(list.contains("chatRepository.saveSessionTitleAndIcon(id, title, category)"))
        assertFalse("the CLI's --title / --icon are the user's edits", cli.contains("repo.updateSessionTitleAndCategory("))
        // The sheet's tiles and its two tiers come from the catalog.
        val sheet = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(sheet.contains("SessionCategoryCatalog.usesRecentTier"))
        assertTrue(sheet.contains("SessionCategoryCatalog.entries"))
        assertFalse(sheet.contains("private val allCategories = listOf("))
    }
}
