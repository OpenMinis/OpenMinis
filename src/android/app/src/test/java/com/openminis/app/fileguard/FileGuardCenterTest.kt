package com.openminis.app.fileguard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261121-06] The delete guard's runtime against a simulated clock and a
 * fake shell (ported from the runtime half of iOS FileGuardTests.swift): one
 * question per command and folder, the answers, the time limits, a command
 * that is stopped while it waits, the exemptions.
 *
 * Single-threaded: `evaluate` blocks in slices, and each slice advances the
 * clock and runs whatever the test scheduled for that moment (the user's tap,
 * the command ending).
 */
class FileGuardCenterTest {
    private val sharedPath = "/host/minis-global/shared"
    private val base = "/host/minis-sessions"
    private lateinit var center: FileGuardCenter
    private var clock = 1000.0
    private var slices = 0
    private val missing = HashSet<String>()
    private val running = HashMap<String, MutableList<FileGuardRunningCommand>>()
    private val over = HashSet<String>()
    private val stopped = ArrayList<String>()
    private val prompts = ArrayList<FileGuardPrompt?>()
    private var onSlice: (() -> Unit)? = null

    @Before fun setUp() {
        center = FileGuardCenter()
        center.setEnvironment(
            FileGuardEnvironment(
                runningCommands = { running[it] ?: emptyList() },
                commandOver = { it in over },
                uptime = { clock },
                sleepSlice = {
                    clock += FileGuardTiming.POLL_SECONDS
                    slices += 1
                    check(slices < 5000) { "evaluate never returned" }
                    onSlice?.invoke()
                },
                canonical = { it },
                stopCommand = { stopped.add(it) },
                exists = { it !in missing },
            ),
        )
        center.onPromptChange = { prompts.add(it) }
        configure()
        running["s1"] = mutableListOf(FileGuardRunningCommand("c1", 0, 5000.0))
    }

    private fun configure(shared: Boolean = true, workspace: Boolean = false) {
        center.setConfiguration(
            FileGuardConfiguration(
                roots = listOf(
                    FileGuardRoot(FileGuardRootID.Shared, sharedPath, shared, "/var/minis/shared"),
                    FileGuardRoot(FileGuardRootID.Memory, "/host/minis-global/memory", true, "/var/minis/memory"),
                ),
                sessionsBase = base,
                workspaceProtected = workspace,
            ),
        )
    }

    private fun request(
        path: String = "$sharedPath/a.txt",
        op: FileGuardOperation = FileGuardOperation.UNLINK,
        session: String? = "s1",
        isDirectory: Boolean = false,
        birth: Double? = null,
        abort: () -> Boolean = { false },
    ) = FileGuardRequest(op, path, isDirectory, session, session, 0, birth, abort)

    /** Answers the question that is up, at the next slice. */
    private fun answerNext(answer: FileGuardAnswer) {
        onSlice = {
            center.currentPrompt?.let {
                onSlice = null
                center.answer(it.id, answer)
            }
        }
    }

    // MARK: What is not asked about

    @Test fun `a delete outside every protected folder just happens`() {
        val result = center.evaluate(request("/host/alpine-rootfs/tmp/x"))
        assertEquals(FileGuardVerdict.PROCEED, result.verdict)
        assertEquals(FileGuardPass.UNPROTECTED, result.pass)
        assertEquals(0, slices)
        assertTrue(prompts.isEmpty())
    }

    @Test fun `a workspace is not asked about until its switch is on`() {
        assertEquals(FileGuardPass.UNPROTECTED, center.evaluate(request("$base/s1/workspace/a.txt")).pass)
        configure(workspace = true)
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request("$base/s1/workspace/a.txt"))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertEquals("/var/minis/workspace/a.txt", prompts.first()!!.samplePaths.single())
    }

    @Test fun `exempt - nothing there, git's own files, a build directory of a workspace`() {
        missing.add("$sharedPath/gone.txt")
        assertEquals(FileGuardPass.EXEMPT, center.evaluate(request("$sharedPath/gone.txt")).pass)
        assertEquals(FileGuardPass.EXEMPT, center.evaluate(request("$sharedPath/repo/.git/index.lock")).pass)
        configure(workspace = true)
        assertEquals(FileGuardPass.EXEMPT, center.evaluate(request("$base/s1/workspace/node_modules/a/b.js")).pass)
        assertEquals(0, slices)
    }

    @Test fun `node_modules in the user's own folder is asked about like anything else`() {
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/node_modules/a.js")).verdict)
    }

    @Test fun `a file the command made itself is its own to remove - an older or undated one is not`() {
        assertEquals(FileGuardPass.EXEMPT, center.evaluate(request(birth = 5001.0)).pass)
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/old.txt", birth = 4000.0)).verdict)
        center.commandDidEnd("c1")
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/undated.txt", birth = null)).verdict)
    }

    @Test fun `an empty directory is not a question of its own`() {
        val result = center.evaluate(request("$sharedPath/dir", FileGuardOperation.RMDIR, isDirectory = true))
        assertEquals(FileGuardVerdict.PROCEED, result.verdict)
        assertEquals(FileGuardPass.EXEMPT, result.pass)
        assertTrue(prompts.isEmpty())
    }

    // MARK: One question per command and folder

    @Test fun `allow once covers the rest of the command in that folder, and only that`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val first = center.evaluate(request("$sharedPath/dir/a"))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, first.verdict)
        assertEquals(FileGuardPass.ALLOWED, first.pass)
        val asked = prompts.count { it != null }
        // The rest of the rm -rf: no further question, no waiting.
        val before = slices
        for (name in listOf("b", "c", "d")) assertEquals(FileGuardVerdict.PROCEED, center.evaluate(request("$sharedPath/dir/$name")).verdict)
        assertEquals(FileGuardVerdict.PROCEED, center.evaluate(request("$sharedPath/dir", FileGuardOperation.RMDIR, isDirectory = true)).verdict)
        assertEquals(before, slices)
        assertEquals(asked, prompts.count { it != null })
        // Another folder is another question.
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("/host/minis-global/memory/m.md")).verdict)
        // The next command asks again.
        center.commandDidEnd("c1")
        running["s1"] = mutableListOf(FileGuardRunningCommand("c2", 0, 6000.0))
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/dir/e")).verdict)
    }

    @Test fun `a refusal covers the rest of the command too, and the note counts what was kept`() {
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/a")).verdict)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/b")).verdict)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/c")).verdict)
        val note = center.takeNote("c1")!!
        assertTrue(note, note.startsWith("[minis] DELETION REFUSED BY THE USER."))
        assertTrue(note, note.contains("(/var/minis/shared: 3 items were kept, nothing was deleted)"))
        // Taken once.
        assertNull(center.takeNote("c1"))
    }

    @Test fun `an allowed delete says which command it was filed under`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals("c1", center.evaluate(request()).commandId)
        assertEquals("c1", center.evaluate(request("$sharedPath/b")).commandId)
        // The terminal's deletes belong to no command.
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertNull(center.evaluate(request(session = null)).commandId)
    }

    @Test fun `the question names the folder, the first paths and whether the command can be stopped`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        center.evaluate(request("$sharedPath/notes/a.md"))
        val prompt = prompts.first()!!
        assertEquals("/var/minis/shared", prompt.folderGuestPath)
        assertEquals(listOf("/var/minis/shared/notes/a.md"), prompt.samplePaths)
        assertEquals(FileGuardInitiator.Session("s1"), prompt.initiator)
        assertTrue(prompt.canStopCommand)
        assertEquals(0, prompt.othersWaiting)
        // Taken down once answered.
        assertNull(prompts.last())
    }

    // MARK: Allow for this chat

    @Test fun `allow for this chat lasts across commands, for that folder and that chat only`() {
        answerNext(FileGuardAnswer.ALLOW_FOR_SESSION)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request()).verdict)
        center.commandDidEnd("c1")
        running["s1"] = mutableListOf(FileGuardRunningCommand("c2", 0, 6000.0))
        val later = center.evaluate(request("$sharedPath/other.txt"))
        assertEquals(FileGuardVerdict.PROCEED, later.verdict)
        assertTrue(later.bySessionAllowance)
        // Another chat is asked.
        running["s2"] = mutableListOf(FileGuardRunningCommand("x1", 0, 6000.0))
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request(session = "s2")).verdict)
        // Forgotten with the chat.
        center.sessionDidEnd("s1")
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/again.txt")).verdict)
    }

    // MARK: Repeated denials

    @Test fun `after three denials the chat is refused without being asked`() {
        for (i in 1..3) {
            running["s1"] = mutableListOf(FileGuardRunningCommand("d$i", 0, 5000.0))
            answerNext(FileGuardAnswer.DENY)
            assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/f$i")).verdict)
            center.commandDidEnd("d$i")
        }
        running["s1"] = mutableListOf(FileGuardRunningCommand("d4", 0, 5000.0))
        val asked = prompts.count { it != null }
        val before = slices
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/f4")).verdict)
        assertEquals(before, slices)
        assertEquals(asked, prompts.count { it != null })
        assertTrue(center.takeNote("d4")!!.contains("refused without asking again"))
        // Five minutes on, it is asked again.
        center.commandDidEnd("d4")
        clock += 301
        running["s1"] = mutableListOf(FileGuardRunningCommand("d5", 0, 5000.0))
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/f5")).verdict)
    }

    @Test fun `stopping the command from the dialog is not a denial of the folder`() {
        for (i in 1..3) {
            running["s1"] = mutableListOf(FileGuardRunningCommand("k$i", 0, 5000.0))
            answerNext(FileGuardAnswer.STOP_COMMAND)
            assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/f$i")).verdict)
            assertTrue(center.takeNote("k$i")!!.startsWith("[minis] COMMAND STOPPED BY THE USER."))
            center.commandDidEnd("k$i")
        }
        assertEquals(listOf("k1", "k2", "k3"), stopped)
        running["s1"] = mutableListOf(FileGuardRunningCommand("k4", 0, 5000.0))
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/f4")).verdict)
    }

    // MARK: Time limits

    @Test fun `nobody answers - refused after 120 seconds, not counted as a denial`() {
        val start = clock
        val result = center.evaluate(request())
        assertEquals(FileGuardVerdict.DENY, result.verdict)
        assertEquals(120.0, clock - start, 1.0)
        assertTrue(center.takeNote("c1")!!.startsWith("[minis] DELETION CANCELLED: NO ANSWER FROM THE USER."))
        assertNull(center.currentPrompt)
        // The rest of that command is refused at once.
        val before = slices
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/b")).verdict)
        assertEquals(before, slices)
    }

    @Test fun `time the app was frozen is not counted against the user`() {
        var jumped = false
        onSlice = {
            if (!jumped) {
                jumped = true
                clock += 3600
            }
        }
        val start = clock
        center.evaluate(request())
        // One hour away, then the full two minutes.
        assertEquals(3600.0 + 120.0, clock - start, 2.0)
    }

    // MARK: A command that stops while it waits

    @Test fun `the command ends while the question is up - interrupted, said in its note, question withdrawn`() {
        var note: String? = null
        onSlice = {
            if (slices == 4) {
                // What ExecutionCoordinator does when the command returns.
                note = center.takeNote("c1")
                over.add("c1")
            }
        }
        val result = center.evaluate(request())
        assertEquals(FileGuardVerdict.INTERRUPTED, result.verdict)
        assertTrue(note!!, note!!.startsWith("[minis] DELETION NOT CONFIRMED BY THE USER. The command ended"))
        assertNull(center.currentPrompt)
        assertNull(prompts.last())
        assertTrue(slices < 10)
    }

    @Test fun `the asking proot is gone - interrupted and withdrawn`() {
        var gone = false
        onSlice = { if (slices == 3) gone = true }
        assertEquals(FileGuardVerdict.INTERRUPTED, center.evaluate(request(abort = { gone })).verdict)
        assertNull(center.currentPrompt)
    }

    @Test fun `a question that cannot be shown is a refusal`() {
        onSlice = { center.currentPrompt?.let { onSlice = null; center.failCurrentQuestion(it.id) } }
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request()).verdict)
        assertTrue(center.takeNote("c1")!!.contains("could not show the confirmation dialog"))
    }

    // MARK: Settings change while a question is up

    @Test fun `switching the folder's protection off answers the open question with yes`() {
        onSlice = { if (slices == 2) configure(shared = false) }
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request()).verdict)
        assertNull(center.currentPrompt)
    }

    // MARK: The terminal and unmatched deletes

    @Test fun `the terminal is asked once per burst of deletes and cannot be stopped from the dialog`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request(session = null)).verdict)
        val prompt = prompts.first()!!
        assertEquals(FileGuardInitiator.Terminal, prompt.initiator)
        assertFalse(prompt.canStopCommand)
        // The rest of the burst.
        assertEquals(FileGuardVerdict.PROCEED, center.evaluate(request("$sharedPath/b", session = null)).verdict)
        // Ten idle seconds later it is a new question.
        clock += 11
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/c", session = null)).verdict)
        // A refusal is kept only for the tail of the batch it refused.
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/d", session = null)).verdict)
        clock += 3
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/e", session = null)).verdict)
    }

    @Test fun `two commands of one chat cannot be told apart - still asked, as a window`() {
        running["s1"] = mutableListOf(FileGuardRunningCommand("c1", 0, 5000.0), FileGuardRunningCommand("c2", 0, 5000.0))
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request()).verdict)
        assertFalse(prompts.first()!!.canStopCommand)
        // No command to file the note under.
        assertNull(center.takeNote("c1"))
    }

    @Test fun `two commands at once - the question is withdrawn when both have returned, not before`() {
        running["s1"] = mutableListOf(FileGuardRunningCommand("c1", 0, 5000.0), FileGuardRunningCommand("c2", 0, 5000.0))
        var firstOverAt = -1
        onSlice = {
            if (slices == 4) { over.add("c1"); firstOverAt = slices }
            if (slices == 12) over.add("c2")
        }
        val result = center.evaluate(request())
        assertEquals(FileGuardVerdict.INTERRUPTED, result.verdict)
        assertEquals(4, firstOverAt)
        // Still up after the first command returned: the delete may be the other one's.
        assertTrue("left at slice $slices", slices >= 12 && slices < 16)
        assertNull(center.currentPrompt)
        assertNull(prompts.last())
    }

    @Test fun `the terminal's question is not tied to any chat command`() {
        running["s1"] = mutableListOf(FileGuardRunningCommand("c1", 0, 5000.0))
        onSlice = {
            if (slices == 3) over.add("c1")
            if (slices == 8) center.currentPrompt?.let { center.answer(it.id, FileGuardAnswer.ALLOW_ONCE) }
        }
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request(session = null)).verdict)
    }

    @Test fun `a rename over a file is asked about as a replacement`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        center.evaluate(request("$sharedPath/b.txt", FileGuardOperation.REPLACE))
        assertEquals(FileGuardOperation.REPLACE, prompts.first()!!.operation)
        assertNotNull(prompts.first())
    }
}
