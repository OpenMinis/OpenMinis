package com.openminis.app.fileguard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261121-06] The delete guard's decision table, ported from iOS
 * FileGuardTests.swift (FEAT-261116-11): which paths are protected, which
 * are never asked about, how a delete is matched to a command, when a chat
 * stops being asked, and the note the model gets.
 */
class FileGuardRulesTest {
    private val base = "/data/app/files/minis-sessions"
    private val shared = FileGuardRoot(FileGuardRootID.Shared, "/data/app/files/minis-global/shared", true, "/var/minis/shared")
    private val memory = FileGuardRoot(FileGuardRootID.Memory, "/data/app/files/minis-global/memory", false, "/var/minis/memory")
    private val mount = FileGuardRoot(FileGuardRootID.Mount("m1"), "/storage/emulated/0/Docs", true, "/var/minis/mounts/Docs", "Docs")

    private fun config(workspace: Boolean = false, roots: List<FileGuardRoot> = listOf(shared, memory, mount)) =
        FileGuardConfiguration(roots = roots, sessionsBase = base, workspaceProtected = workspace)

    private fun place(path: String, config: FileGuardConfiguration = config(), canonical: String? = path) =
        FileGuardClassifier.place(canonical, path, config)

    // MARK: Paths

    @Test fun `inside means the folder itself or below it, not a name that only starts the same`() {
        assertTrue(FileGuardPaths.isInside("/a/b", "/a/b"))
        assertTrue(FileGuardPaths.isInside("/a/b/c", "/a/b"))
        assertFalse(FileGuardPaths.isInside("/a/bc", "/a/b"))
        assertFalse(FileGuardPaths.isInside("/a/b", ""))
    }

    @Test fun `tidy drops dots, doubled and trailing slashes but keeps dot-dot`() {
        assertEquals("/a/b", FileGuardPaths.tidy("/a//./b/"))
        assertEquals("/a/../b", FileGuardPaths.tidy("/a/../b"))
        assertEquals("/", FileGuardPaths.tidy("/"))
        assertEquals("rel/x", FileGuardPaths.tidy("rel/x"))
    }

    @Test fun `canonical resolves the parent and keeps the last component as written`() {
        val resolve: (String) -> String? = { if (it == "/link") "/real" else if (it == "/") "/" else null }
        assertEquals("/real/file", FileGuardPaths.canonical("/link/file", resolve))
        assertEquals("/top", FileGuardPaths.canonical("/top", resolve))
        assertNull(FileGuardPaths.canonical("/missing/file", resolve))
        assertNull(FileGuardPaths.canonical("relative", resolve))
    }

    @Test fun `a folder that does not exist yet is resolved from its deepest existing ancestor`() {
        val resolve: (String) -> String? = { if (it == "/data/user/0/app") "/data/data/app" else null }
        assertEquals("/data/data/app/files/x", FileGuardPaths.resolvedAllowingMissing("/data/user/0/app/files/x", resolve))
        assertEquals("/nowhere/x", FileGuardPaths.resolvedAllowingMissing("/nowhere/x") { null })
    }

    @Test fun `a workspace is told by the shape of the path`() {
        assertEquals("s1", FileGuardPaths.workspaceSession("$base/s1/workspace/a/b", base))
        assertEquals("s1", FileGuardPaths.workspaceSession("$base/s1/workspace", base))
        assertNull(FileGuardPaths.workspaceSession("$base/s1/attachments/a", base))
        assertNull(FileGuardPaths.workspaceSession("$base/s1", base))
        assertNull(FileGuardPaths.workspaceSession(base, base))
        assertNull(FileGuardPaths.workspaceSession("$base/s1/workspaceX/a", base))
    }

    // MARK: Classification

    @Test fun `a path in a protected folder is filed under it`() {
        val p = place("/data/app/files/minis-global/shared/notes/a.md")
        assertTrue(p.isProtected)
        assertEquals(FileGuardRootID.Shared, p.keyRoot?.id)
        assertEquals("notes/a.md", p.relativePath)
    }

    @Test fun `a path in an unprotected folder, or in none, is not protected`() {
        assertFalse(place("/data/app/files/minis-global/memory/a.md").isProtected)
        assertEquals(1, place("/data/app/files/minis-global/memory/a.md").roots.size)
        assertFalse(place("/data/app/files/alpine-rootfs/tmp/x").isProtected)
        assertTrue(place("/data/app/files/alpine-rootfs/tmp/x").roots.isEmpty())
    }

    @Test fun `a workspace is protected only when its switch is on, and never another bucket of the chat`() {
        assertFalse(place("$base/s1/workspace/a.txt").isProtected)
        val on = place("$base/s1/workspace/src/a.txt", config(workspace = true))
        assertTrue(on.isProtected)
        assertEquals(FileGuardRootID.Workspace("s1"), on.keyRoot?.id)
        assertEquals("src/a.txt", on.relativePath)
        assertFalse(place("$base/s1/attachments/a.txt", config(workspace = true)).isProtected)
    }

    @Test fun `a path reached through a link is caught by its canonical spelling`() {
        val p = FileGuardClassifier.place("/data/app/files/minis-global/shared/a", "/somewhere/else/a", config())
        assertTrue(p.isProtected)
        assertEquals("a", p.relativePath)
    }

    @Test fun `the spelling proot bound a folder with is the same folder`() {
        val aliased = shared.copy(aliases = listOf("/data/user/0/app/files/minis-global/shared"))
        val p = FileGuardClassifier.place(null, "/data/user/0/app/files/minis-global/shared/x/y", config(roots = listOf(aliased)))
        assertTrue(p.isProtected)
        assertEquals("x/y", p.relativePath)
    }

    @Test fun `reachable through two folders - protected if either is, filed under the innermost protected one`() {
        val outer = FileGuardRoot(FileGuardRootID.Mount("outer"), "/storage/emulated/0", false, "/var/minis/mounts/All", "All")
        val p = place("/storage/emulated/0/Docs/a.txt", config(roots = listOf(outer, mount)))
        assertTrue(p.isProtected)
        assertEquals(FileGuardRootID.Mount("m1"), p.keyRoot?.id)
        assertEquals(2, p.roots.size)
        // The other way round: the unprotected inner name is no way around the outer question.
        val outerOn = outer.copy(isProtected = true)
        val innerOff = mount.copy(isProtected = false)
        val q = place("/storage/emulated/0/Docs/a.txt", config(roots = listOf(outerOn, innerOff)))
        assertTrue(q.isProtected)
        assertEquals(FileGuardRootID.Mount("outer"), q.keyRoot?.id)
        assertEquals("Docs/a.txt", q.relativePath)
    }

    // MARK: Exclusions

    @Test fun `build directories and editor leftovers of a workspace are excluded`() {
        for (path in listOf(
            "node_modules/a/b.js", "app/__pycache__/x.pyc", ".gradle/8/x", "pkg/.build/y", ".cache/z",
            ".pytest_cache/v", ".mypy_cache/3", "DerivedData/a", "a.swp", "b.swo", "c.tmp", "d.pyc", "e.o", "f.txt~",
            ".git/objects/ab/cdef", ".git/logs/HEAD", ".git/rr-cache/x", ".git/lfs/y",
        )) assertTrue(path, FileGuardExclusions.isExcluded(path))
    }

    @Test fun `ordinary files are not excluded, nor a name that is only the suffix`() {
        for (path in listOf("src/main.kt", "notes.md", ".tmp", "~", ".o", "node_modules_backup/a", ".git/config", ".git/refs/heads/main", ""))
            assertFalse(path, FileGuardExclusions.isExcluded(path))
    }

    @Test fun `the excluded directory prefix ends at the first build directory`() {
        assertEquals("a/node_modules", FileGuardExclusions.excludedDirectoryPrefix("a/node_modules/x/y.js"))
        assertEquals(".gradle", FileGuardExclusions.excludedDirectoryPrefix(".gradle/8/x"))
        assertNull(FileGuardExclusions.excludedDirectoryPrefix("a/b.swp"))
        assertNull(FileGuardExclusions.excludedDirectoryPrefix(".git/objects/ab"))
    }

    @Test fun `git's own bookkeeping is exempt everywhere`() {
        val unlink = FileGuardOperation.UNLINK
        assertTrue(FileGuardExclusions.isGitInternal("repo/.git/index.lock", unlink))
        assertTrue(FileGuardExclusions.isGitInternal(".git/objects/pack/tmp_pack_abc", unlink))
        assertTrue(FileGuardExclusions.isGitInternal(".git/tAb12Cd", unlink))
        assertTrue(FileGuardExclusions.isGitInternal(".git/COMMIT_EDITMSG", unlink))
        assertTrue(FileGuardExclusions.isGitInternal(".git/index", unlink))
        // A rename over anything inside .git is git replacing its own file.
        assertTrue(FileGuardExclusions.isGitInternal(".git/refs/heads/main", FileGuardOperation.REPLACE))
        assertTrue(FileGuardExclusions.isGitInternal(".git/config", FileGuardOperation.REPLACE))
    }

    @Test fun `deleting git's objects, refs or config, or the work tree, is still asked about`() {
        val unlink = FileGuardOperation.UNLINK
        assertFalse(FileGuardExclusions.isGitInternal(".git/config", unlink))
        assertFalse(FileGuardExclusions.isGitInternal(".git/refs/heads/main", unlink))
        assertFalse(FileGuardExclusions.isGitInternal(".git/objects/ab/cdef", unlink))
        // "index" only directly under .git: refs/heads/index is a branch.
        assertFalse(FileGuardExclusions.isGitInternal(".git/refs/heads/index", unlink))
        assertFalse(FileGuardExclusions.isGitInternal(".git/tAb12Cd9", unlink))
        assertFalse(FileGuardExclusions.isGitInternal(".git/sub/tAb12Cd", unlink))
        assertFalse(FileGuardExclusions.isGitInternal("src/main.kt", FileGuardOperation.REPLACE))
        assertFalse(FileGuardExclusions.isGitInternal(".git", unlink))
    }

    // MARK: Who and which command

    @Test fun `no session id is the terminal`() {
        assertEquals(FileGuardInitiator.Terminal, FileGuardInitiator.resolve(null))
        assertEquals(FileGuardInitiator.Terminal, FileGuardInitiator.resolve(" "))
        assertEquals(FileGuardInitiator.Session("s1"), FileGuardInitiator.resolve("s1"))
        assertEquals("s1", FileGuardInitiator.resolve("s1").sessionId)
    }

    @Test fun `a delete belongs to the command whose process is among its ancestors`() {
        val a = FileGuardRunningCommand("a", 100, 0.0)
        val b = FileGuardRunningCommand("b", 200, 0.0)
        assertEquals(b, FileGuardCommandMatcher.match(listOf(7, 200, 1), listOf(a, b)))
        assertNull(FileGuardCommandMatcher.match(listOf(7, 300), listOf(a, b)))
    }

    @Test fun `with no pid match a single command without a pid is the one, two are not guessed between`() {
        val known = FileGuardRunningCommand("a", 100, 0.0)
        val one = FileGuardRunningCommand("b", 0, 0.0)
        val two = FileGuardRunningCommand("c", 0, 0.0)
        assertEquals(one, FileGuardCommandMatcher.match(listOf(7), listOf(known, one)))
        assertNull(FileGuardCommandMatcher.match(listOf(7), listOf(one, two)))
        assertNull(FileGuardCommandMatcher.match(listOf(7), emptyList()))
    }

    // MARK: Denials

    @Test fun `three denials within five minutes stop the asking, for that chat and folder only`() {
        val ledger = FileGuardDenialLedger()
        val who = FileGuardInitiator.Session("s1")
        ledger.recordDenial(who, FileGuardRootID.Shared, 0.0)
        ledger.recordDenial(who, FileGuardRootID.Shared, 10.0)
        assertFalse(ledger.refusesWithoutAsking(who, FileGuardRootID.Shared, 11.0))
        ledger.recordDenial(who, FileGuardRootID.Shared, 20.0)
        assertTrue(ledger.refusesWithoutAsking(who, FileGuardRootID.Shared, 21.0))
        assertFalse(ledger.refusesWithoutAsking(who, FileGuardRootID.Memory, 21.0))
        assertFalse(ledger.refusesWithoutAsking(FileGuardInitiator.Session("s2"), FileGuardRootID.Shared, 21.0))
        // The first denial has aged out: two are left.
        assertFalse(ledger.refusesWithoutAsking(who, FileGuardRootID.Shared, 301.0))
        ledger.forget(who)
        assertFalse(ledger.refusesWithoutAsking(who, FileGuardRootID.Shared, 21.0))
    }

    // MARK: The note

    @Test fun `nothing refused, no note`() {
        assertNull(FileGuardTally().note())
    }

    @Test fun `a refusal reads as the user's decision, with iOS's wording`() {
        val tally = FileGuardTally()
        repeat(3) { tally.recordRefusal("/var/minis/shared", FileGuardRefusal.DENIED) }
        val note = tally.note()!!
        assertTrue(note.startsWith("[minis] DELETION REFUSED BY THE USER. Minis showed the user a confirmation dialog for this deletion and the user tapped \"Don't Allow\" (/var/minis/shared: 3 items were kept, nothing was deleted)."))
        assertTrue(note.endsWith("Do not retry with another command, tool or path. Tell the user what happened in those terms, say what you wanted to delete and why, and wait for their answer."))
        assertTrue(note.contains("it is NOT a file-permission, read-only or system error"))
    }

    @Test fun `each kind of refusal has its own line and one item is singular`() {
        val expected = mapOf(
            FileGuardRefusal.STOPPED to "[minis] COMMAND STOPPED BY THE USER.",
            FileGuardRefusal.INTERRUPTED to "[minis] DELETION NOT CONFIRMED BY THE USER. The command ended",
            FileGuardRefusal.TIMED_OUT to "[minis] DELETION CANCELLED: NO ANSWER FROM THE USER.",
            FileGuardRefusal.REPEATED_DENIALS to "[minis] DELETION REFUSED BY THE USER. The user has declined several deletions",
            FileGuardRefusal.FAILED to "[minis] DELETION NOT CONFIRMED BY THE USER. Minis could not show the confirmation dialog",
        )
        for ((refusal, opening) in expected) {
            val tally = FileGuardTally()
            tally.recordRefusal("/var/minis/memory", refusal)
            val note = tally.note()!!
            assertTrue("$refusal: $note", note.startsWith(opening))
            assertTrue(note.contains("(/var/minis/memory: 1 item was kept, nothing was deleted)"))
        }
    }

    @Test fun `folders are tallied apart`() {
        val tally = FileGuardTally()
        tally.recordRefusal("/var/minis/shared", FileGuardRefusal.DENIED)
        tally.recordRefusal("/var/minis/skills", FileGuardRefusal.DENIED)
        tally.recordRefusal("/var/minis/shared", FileGuardRefusal.DENIED)
        assertEquals(2, tally.entries.size)
        assertEquals(2, tally.entries[0].kept)
        assertEquals(3, tally.note()!!.lines().size)
    }

    // MARK: Timing constants are iOS's

    @Test fun `the limits are the ones iOS uses`() {
        assertEquals(120.0, FileGuardTiming.ANSWER_SECONDS, 0.0)
        assertEquals(300.0, FileGuardTiming.QUEUED_SECONDS, 0.0)
        assertEquals(300.0, FileGuardTiming.DENIAL_WINDOW_SECONDS, 0.0)
        assertEquals(3, FileGuardTiming.DENIAL_LIMIT)
        assertEquals(10.0, FileGuardTiming.WINDOW_IDLE_SECONDS, 0.0)
        assertEquals(2.0, FileGuardTiming.WINDOW_REFUSAL_IDLE_SECONDS, 0.0)
    }
}
