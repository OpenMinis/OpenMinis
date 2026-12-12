package com.openminis.app.fileguard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261121-07] The delete guard with the Trash on, against a simulated
 * clock and a fake Trash (the Trash half of iOS FileGuardTests.swift): what
 * is handed over and when, what proot is then told, the second question for
 * a file the Trash cannot take, and that nothing changes while it is off.
 */
class FileGuardTrashTest {
    private val sharedPath = "/host/minis-global/shared"
    private val mountPath = "/storage/emulated/0/Download/work"
    private lateinit var center: FileGuardCenter
    private var clock = 1000.0
    private var slices = 0
    private val over = HashSet<String>()
    private val prompts = ArrayList<FileGuardPrompt?>()
    private var onSlice: (() -> Unit)? = null
    private val running = HashMap<String, MutableList<FileGuardRunningCommand>>()

    private var enabledBySheet = 0
    private val committed = ArrayList<FileGuardTrashItem>()
    private var outcome: (FileGuardTrashItem) -> FileGuardTrashOutcome = { FileGuardTrashOutcome.Moved("B1") }
    private var canTake: (FileGuardTrashItem) -> Boolean = { true }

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
                exists = { true },
                trashCommit = { committed.add(it); outcome(it) },
                trashCanTake = { canTake(it) },
                enableTrash = { enabledBySheet += 1 },
            ),
        )
        center.onPromptChange = { prompts.add(it) }
        configure(trash = true)
        running["s1"] = mutableListOf(FileGuardRunningCommand("c1", 0, 5000.0))
    }

    private fun configure(trash: Boolean, retention: Int = 7, suggest: Boolean = true) {
        center.setConfiguration(
            FileGuardConfiguration(
                roots = listOf(
                    FileGuardRoot(FileGuardRootID.Shared, sharedPath, true, "/var/minis/shared"),
                    FileGuardRoot(FileGuardRootID.Mount("M1"), mountPath, true, "/var/minis/mounts/work", "work", crossVolume = true),
                ),
                sessionsBase = "/host/minis-sessions",
                trashEnabled = trash,
                trashRetentionDays = retention,
                suggestTrash = suggest,
            ),
        )
    }

    private fun request(
        path: String = "$sharedPath/a.txt",
        op: FileGuardOperation = FileGuardOperation.UNLINK,
        session: String? = "s1",
        isDirectory: Boolean = false,
        v2: Boolean = true,
        deadline: Double = Double.MAX_VALUE,
    ) = FileGuardRequest(op, path, isDirectory, session, session, 0, null, { false }, canFakeRemoval = v2, copyDeadline = deadline)

    private fun answerNext(answer: FileGuardAnswer) {
        onSlice = {
            center.currentPrompt?.let {
                onSlice = null
                center.answer(it.id, answer)
            }
        }
    }

    private val shownPrompts get() = prompts.filterNotNull().map { it.id }.distinct()

    // MARK: Off: exactly phase 1

    @Test fun `with the Trash off an allowed delete is just allowed and nothing is handed over`() {
        configure(trash = false)
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request())
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertFalse(result.viaTrash)
        assertTrue(committed.isEmpty())
        assertFalse(prompts.first()!!.trashEnabled)
        assertNull(center.takeNote("c1"))
    }

    @Test fun `a proot from before the Trash is answered as before, even with the Trash on`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request(v2 = false))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertFalse(result.viaTrash)
        assertTrue(committed.isEmpty())
    }

    // MARK: On: an allowed delete goes to the Trash

    @Test fun `an allowed unlink is moved to the Trash and proot is told not to run it`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request("$sharedPath/docs/plan.md"))
        assertEquals(FileGuardVerdict.REMOVED, result.verdict)
        assertEquals(1, FileGuardVerdict.REMOVED.wire)
        assertTrue(result.viaTrash)
        val item = committed.single()
        assertEquals("/var/minis/shared/docs/plan.md", item.guestPath)
        assertEquals("$sharedPath/docs/plan.md", item.hostPath)
        assertEquals(FileGuardRootID.Shared, item.root)
        assertEquals("docs/plan.md", item.relativePath)
        assertEquals("c1", item.command)
        assertFalse(item.isDirectory)
        // The dialog said where the file goes.
        assertTrue(prompts.first()!!.trashEnabled)
        assertEquals(7, prompts.first()!!.trashRetentionDays)
        assertEquals(FileGuardRequestKey.Stage.DELETE, prompts.first()!!.stage)
        // The command is told the file is not lost, and how to get it back.
        val note = center.takeNote("c1")!!
        assertTrue(note, note.startsWith("[minis] MOVED TO THE TRASH, NOT DELETED: 1 item from /var/minis/shared was moved"))
        assertTrue(note, "`trash restore B1` puts them back." in note)
        assertFalse(note, "REFUSED" in note)
    }

    @Test fun `nothing is handed over when the user refuses`() {
        answerNext(FileGuardAnswer.DENY)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request()).verdict)
        assertTrue(committed.isEmpty())
    }

    @Test fun `rm -rf is one question and one batch, its directories only noted`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/d/1")).verdict)
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/d/2")).verdict)
        outcome = { if (it.isDirectory) FileGuardTrashOutcome.Recorded else FileGuardTrashOutcome.Moved("B1") }
        // The directory itself: the kernel removes it, the Trash notes it.
        val dir = center.evaluate(request("$sharedPath/d", FileGuardOperation.RMDIR, isDirectory = true))
        assertEquals(FileGuardVerdict.PROCEED, dir.verdict)
        assertEquals(1, shownPrompts.size)
        assertEquals(3, committed.size)
        assertEquals(1, committed.map { it.token }.toSet().size)
        assertTrue(committed.last().isDirectory)
        assertTrue(center.takeNote("c1")!!.contains("2 items from /var/minis/shared were moved"))
    }

    @Test fun `every file of an allowed command comes to the app - proot is told nothing it may skip`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val config = center.currentConfiguration
        val first = center.evaluate(request("$sharedPath/d/1"))
        assertNull(FileGuardHints.hint(first, "$sharedPath/d/1", config))
        val second = center.evaluate(request("$sharedPath/d/2"))
        assertEquals(FileGuardVerdict.REMOVED, second.verdict)
        assertNull(FileGuardHints.hint(second, "$sharedPath/d/2", config))
        // A folder that is not protected is still skipped as before.
        val outside = center.evaluate(request("/host/alpine-rootfs/tmp/x"))
        assertEquals(FileGuardPass.UNPROTECTED, outside.pass)
    }

    @Test fun `a folder allowed for the chat is not asked about and still goes to the Trash`() {
        answerNext(FileGuardAnswer.ALLOW_FOR_SESSION)
        center.evaluate(request("$sharedPath/1"))
        prompts.clear()
        over.add("c1")
        running["s1"] = mutableListOf(FileGuardRunningCommand("c2", 0, 5000.0))
        val result = center.evaluate(request("$sharedPath/2"))
        assertEquals(FileGuardVerdict.REMOVED, result.verdict)
        assertTrue(result.bySessionAllowance)
        assertTrue(prompts.isEmpty())
        assertEquals(2, committed.size)
        // Another command: another batch.
        assertEquals(2, committed.map { it.token }.toSet().size)
        assertNull(FileGuardHints.hint(result, "$sharedPath/2", center.currentConfiguration))
    }

    @Test fun `a rename onto a file moves the old one away and then goes ahead`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request("$sharedPath/b.txt", FileGuardOperation.REPLACE))
        // Never "removed": proot must still run the rename.
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertEquals(FileGuardOperation.REPLACE, committed.single().operation)
        assertTrue(center.takeNote("c1")!!.contains("MOVED TO THE TRASH"))
    }

    @Test fun `a file copied in from another volume is deleted by the kernel afterwards`() {
        outcome = { FileGuardTrashOutcome.Copied("B7") }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val result = center.evaluate(request("$mountPath/report.pdf"))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertTrue(prompts.first()!!.crossVolume)
        assertEquals("work", prompts.first()!!.folderName)
        assertTrue(center.takeNote("c1")!!.contains("(batch B7)"))
    }

    @Test fun `a file that is already gone, and a command stopped during a copy`() {
        outcome = { FileGuardTrashOutcome.Gone }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$sharedPath/1")).verdict)
        outcome = { FileGuardTrashOutcome.Interrupted }
        assertEquals(FileGuardVerdict.INTERRUPTED, center.evaluate(request("$sharedPath/2")).verdict)
        assertNull(center.takeNote("c1"))
    }

    @Test fun `what is never asked about is never handed over either`() {
        val result = center.evaluate(request("$sharedPath/repo/.git/index.lock"))
        assertEquals(FileGuardPass.EXEMPT, result.pass)
        assertEquals(FileGuardVerdict.PROCEED, result.verdict)
        assertTrue(committed.isEmpty())
    }

    @Test fun `a copy is given up when its command is over or proot stops waiting`() {
        var seen: FileGuardTrashItem? = null
        outcome = { seen = it; FileGuardTrashOutcome.Copied("B1") }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        center.evaluate(request("$mountPath/a", deadline = 2000.0))
        assertFalse(seen!!.shouldAbort())
        clock = 2000.5
        assertTrue(seen!!.shouldAbort())
        clock = 1500.0
        assertFalse(seen!!.shouldAbort())
        over.add("c1")
        assertTrue(seen!!.shouldAbort())
    }

    // MARK: A file the Trash cannot take

    @Test fun `a file the Trash cannot keep is asked about again - delete it for good`() {
        outcome = { FileGuardTrashOutcome.Failed }
        var answers = 0
        onSlice = {
            center.currentPrompt?.let {
                answers += 1
                center.answer(it.id, FileGuardAnswer.ALLOW_ONCE)
            }
        }
        val result = center.evaluate(request("$sharedPath/huge.bin"))
        // Allowed twice: the kernel deletes it; it was not moved.
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertEquals(2, answers)
        val second = prompts.filterNotNull().last()
        assertEquals(FileGuardRequestKey.Stage.WITHOUT_TRASH, second.stage)
        // "Allow for this chat" would allow deleting for good from now on: not offered.
        assertFalse(second.canAllowForSession)
        assertTrue(prompts.filterNotNull().first().canAllowForSession)
        assertNull(center.takeNote("c1"))
    }

    @Test fun `refusing the second question keeps the file and says so`() {
        outcome = { FileGuardTrashOutcome.Failed }
        var n = 0
        onSlice = {
            center.currentPrompt?.let {
                n += 1
                center.answer(it.id, if (n == 1) FileGuardAnswer.ALLOW_ONCE else FileGuardAnswer.DENY)
            }
        }
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/huge.bin")).verdict)
        // The rest of the command: no third dialog.
        onSlice = null
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/huge2.bin")).verdict)
        assertEquals(2, shownPrompts.size)
        assertTrue(center.takeNote("c1")!!.contains("DELETION REFUSED BY THE USER"))
    }

    @Test fun `known beforehand that it cannot be kept - one dialog instead of two`() {
        canTake = { !it.hostPath.endsWith("huge.bin") }
        outcome = { if (it.hostPath.endsWith("huge.bin")) FileGuardTrashOutcome.Failed else FileGuardTrashOutcome.Moved("B1") }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        val first = center.evaluate(request("$sharedPath/huge.bin"))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, first.verdict)
        assertEquals(1, shownPrompts.size)
        assertEquals(FileGuardRequestKey.Stage.WITHOUT_TRASH, prompts.first()!!.stage)
        assertTrue(committed.isEmpty())
        // The yes stands for the command's later files: those that fit go to the Trash...
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/small.txt")).verdict)
        // ...and another that does not is deleted without a second dialog.
        assertEquals(FileGuardVerdict.PROCEED, center.evaluate(request("$sharedPath/also/huge.bin")).verdict)
        assertEquals(1, shownPrompts.size)
    }

    @Test fun `some in the Trash and some refused - the note says both`() {
        outcome = { if (it.hostPath.endsWith("big")) FileGuardTrashOutcome.Failed else FileGuardTrashOutcome.Moved("B1") }
        var n = 0
        onSlice = {
            center.currentPrompt?.let {
                n += 1
                center.answer(it.id, if (n == 1) FileGuardAnswer.ALLOW_ONCE else FileGuardAnswer.DENY)
            }
        }
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/1")).verdict)
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$sharedPath/big")).verdict)
        val note = center.takeNote("c1")!!
        assertTrue(note, "MOVED TO THE TRASH, NOT DELETED: 1 item" in note)
        // Not "nothing was deleted": one file did leave.
        assertTrue(note, "1 item was left where it was" in note)
        assertFalse(note, "nothing was deleted" in note)
    }

    // MARK: The offer to turn the Trash on  [FEAT-261121-08]

    @Test fun `with the Trash off the dialog offers to turn it on - until the user says not to, or it is on`() {
        configure(trash = false)
        var seen: FileGuardPrompt? = null
        onSlice = {
            center.currentPrompt?.let {
                if (seen == null) {
                    seen = it
                    // "Don't Suggest Trash Again": the question stays, the offer goes.
                    configure(trash = false, suggest = false)
                } else {
                    onSlice = null
                    center.answer(it.id, FileGuardAnswer.ALLOW_ONCE)
                }
            }
        }
        val result = center.evaluate(request())
        assertTrue(seen!!.suggestTrash)
        assertFalse(seen!!.trashEnabled)
        // The dialog that was up was redrawn without the offer, the same question.
        val redrawn = prompts.filterNotNull().last()
        assertEquals(seen!!.id, redrawn.id)
        assertFalse(redrawn.suggestTrash)
        // Allowed without the Trash: a plain delete, nothing handed over, nothing switched on.
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, result.verdict)
        assertTrue(committed.isEmpty())
        assertEquals(0, enabledBySheet)
        // On: there is nothing to offer.
        configure(trash = true)
        answerNext(FileGuardAnswer.DENY)
        center.evaluate(request("$sharedPath/2"))
        assertFalse(prompts.filterNotNull().last().suggestTrash)
    }

    @Test fun `turn on Trash and allow - this very delete already goes to the Trash`() {
        configure(trash = false)
        answerNext(FileGuardAnswer.ENABLE_TRASH_AND_ALLOW)
        val result = center.evaluate(request("$sharedPath/first.txt"))
        assertEquals(FileGuardVerdict.REMOVED, result.verdict)
        assertEquals("$sharedPath/first.txt", committed.single().hostPath)
        // The setting is written once, and the table says on from that moment.
        assertEquals(1, enabledBySheet)
        assertTrue(center.currentConfiguration.trashEnabled)
        // The rest of the command follows without another question.
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/second.txt")).verdict)
        assertEquals(1, shownPrompts.size)
        assertTrue(center.takeNote("c1")!!.contains("2 items from /var/minis/shared were moved"))
    }

    @Test fun `the offer is not made on the second question, and not to a proot that cannot be told`() {
        // "Cannot be kept - delete for good?" is not the place to sell the Trash.
        outcome = { FileGuardTrashOutcome.Failed }
        onSlice = { center.currentPrompt?.let { center.answer(it.id, FileGuardAnswer.ALLOW_ONCE) } }
        center.evaluate(request("$sharedPath/huge.bin"))
        assertTrue(prompts.filterNotNull().none { it.suggestTrash })
        // An old proot that is offered the Trash and accepts: the delete is
        // allowed and happens for real, since that proot cannot be told
        // "removed" - never a file moved away and then deleted again.
        configure(trash = false)
        committed.clear()
        over.add("c1")
        running["s1"] = mutableListOf(FileGuardRunningCommand("c2", 0, 5000.0))
        onSlice = null
        answerNext(FileGuardAnswer.ENABLE_TRASH_AND_ALLOW)
        val old = center.evaluate(request("$sharedPath/old.txt", v2 = false))
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, old.verdict)
        assertTrue(committed.isEmpty())
    }

    // MARK: Cancelling a copy  [FEAT-261121-08]

    @Test fun `a copy the user cancels refuses that delete and the command's later ones in the folder`() {
        var copies = 0
        outcome = { copies += 1; if (copies == 1) FileGuardTrashOutcome.Copied("B9") else FileGuardTrashOutcome.Cancelled }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.PROCEED_AFTER_WAIT, center.evaluate(request("$mountPath/1")).verdict)
        // Cancelled while the second file was being copied: it stays.
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$mountPath/2")).verdict)
        // The third is not even handed over, and there is no new dialog.
        assertEquals(FileGuardVerdict.DENY, center.evaluate(request("$mountPath/3")).verdict)
        assertEquals(2, committed.size)
        assertEquals(1, shownPrompts.size)
        val note = center.takeNote("c1")!!
        assertTrue(note, "MOVED TO THE TRASH, NOT DELETED: 1 item from /var/minis/mounts/work" in note)
        assertTrue(note, "[minis] MOVE TO THE TRASH CANCELLED BY THE USER." in note)
        assertTrue(note, "the user tapped Cancel, so the remaining deletions were not made (/var/minis/mounts/work: 2 items were left where they were)" in note)
        // Another folder of the same command is not affected.
        outcome = { FileGuardTrashOutcome.Moved("B1") }
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/x")).verdict)
    }

    @Test fun `the terminal's deletes go to the Trash too, in one batch per burst`() {
        answerNext(FileGuardAnswer.ALLOW_ONCE)
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/1", session = null)).verdict)
        assertEquals(FileGuardVerdict.REMOVED, center.evaluate(request("$sharedPath/2", session = null)).verdict)
        assertEquals(1, committed.map { it.token }.toSet().size)
        assertNull(committed.first().command)
        assertEquals(FileGuardInitiator.Terminal, committed.first().initiator)
        assertNotNull(prompts.first())
    }
}
