package com.openminis.app.fileguard

import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Paths
import java.nio.file.attribute.BasicFileAttributes
import java.util.UUID

// [FEAT-261121-06] Delete confirmation for protected folders: the runtime.
// A port of iOS FileGuardCenter.swift (FEAT-261116-11); the Trash's half
// came with FEAT-261121-07.
//
// `evaluate` is called for proot's delete guard (deps/proot, delete_guard) on
// the thread that serves that proot's connection, before anything has been
// removed. Most calls end in the first few lines; a delete in a protected
// folder that has no answer yet joins - or opens - a question and BLOCKS that
// thread (and with it the proot that asked) until the user answers, the
// question times out, or the command is stopped.
//
// Rules this file keeps:
//   - It never touches the file system beyond reading, and never changes the
//     path proot will act on. (The Trash does move a file the user allowed
//     to be deleted - through `trashCommit`, which this file only calls.)
//   - A thread waits holding no lock, in slices, and leaves as soon as its
//     command is over or its proot is gone (`shouldAbort`).
//   - One question at a time is shown; the others queue. A question is per
//     (who asks, which command, which folder): `rm -rf` asks once.
//   - Every failure to get an answer is a refusal - never a silent delete,
//     never a hang.
//   - Once the user has allowed a command, its later deletes in that folder
//     pass without another question.
//
// The dialog is elsewhere (FileGuardPromptHost); this file knows only that
// something observes `onPromptChange`.
//
// The Trash. On iOS the kernel asks twice: `evaluate` before the delete and
// `commit` right where it would delete, on the same thread. proot asks once
// and then runs the syscall itself, so here the second half happens inside
// `evaluate`: once the delete is allowed and the Trash is on, the app moves
// the file away BEFORE it answers, and the answer tells proot not to run
// the unlink at all (REMOVED). A file from another volume is copied in and
// proot then deletes the original as usual (PROCEED).

/** What the app supplies; lambdas so the center can be driven by a test. */
class FileGuardEnvironment(
    /** The commands a shell session is running now. */
    val runningCommands: (String) -> List<FileGuardRunningCommand> = { emptyList() },
    /** The command has returned (finished, stopped or timed out). */
    val commandOver: (String) -> Boolean = { false },
    /** Seconds on a clock that only moves forward. */
    val uptime: () -> Double = { System.nanoTime() / 1e9 },
    /** Sleep one poll slice (FileGuardTiming.POLL_SECONDS). */
    val sleepSlice: () -> Unit = { Thread.sleep((FileGuardTiming.POLL_SECONDS * 1000).toLong()) },
    val canonical: (String) -> String? = { FileGuardPaths.canonical(it) },
    /** Ends a running command (the dialog's Stop). */
    val stopCommand: (String) -> Unit = {},
    /** Whether anything is at the path (a link counts, whatever it points at). */
    val exists: (String) -> Boolean = FileGuardCenter::exists,
    val log: (String) -> Unit = {},
    /** Hands one allowed delete to the Trash. `token` is the same for every
     *  delete of one command in one folder (one batch). May block (a copy
     *  from another volume). */
    val trashCommit: (FileGuardTrashItem) -> FileGuardTrashOutcome = { FileGuardTrashOutcome.Failed },
    /** Whether the Trash could take this file (room, limits) - asked before
     *  the FIRST question of a command, so that "may I delete" and "it
     *  cannot be kept, delete for good?" are one dialog instead of two. */
    val trashCanTake: (FileGuardTrashItem) -> Boolean = { true },
    /** Persists "the Trash is on" (the dialog's "Turn On Trash and Allow"). */
    val enableTrash: () -> Unit = {},
)

/** One delete, as proot reports it. */
class FileGuardRequest(
    val operation: FileGuardOperation,
    val hostPath: String,
    val isDirectory: Boolean,
    /** The chat the question belongs to (a helper's parent); blank = none. */
    val sessionId: String?,
    /** The session id the deleting shell runs under: what its commands are
     *  registered with. Differs from [sessionId] for a helper. */
    val shellSessionId: String? = sessionId,
    /** The proot process the delete came through. */
    val prootPid: Int = 0,
    /** When the file was created, seconds since 1970; null if unknown. */
    val birthTime: Double? = null,
    /** The asking proot is gone: nobody is left to act on an answer. */
    val shouldAbort: () -> Boolean = { false },
    /** The asking proot can be told "the app removed it" (wire version 2).
     *  Without it the Trash is not used for this delete at all. */
    val canFakeRemoval: Boolean = false,
    /** Uptime after which a copy into the Trash is given up: proot stops
     *  waiting for the answer soon after. */
    val copyDeadline: Double = Double.MAX_VALUE,
)

/** Why a delete went through without a question of its own, for the part
 *  that tells proot what it may stop asking about. */
enum class FileGuardPass {
    /** Not in any protected folder. */
    UNPROTECTED,

    /** Never asked about: nothing there, git's own files, a build
     *  directory, a file the command made itself, an empty directory. */
    EXEMPT,

    /** An answer that already stood, or the one the user just gave. */
    ALLOWED,
}

class FileGuardResult(
    val verdict: FileGuardVerdict,
    val pass: FileGuardPass? = null,
    /** Where the path lies; null when nothing was looked up. */
    val placement: FileGuardPlacement? = null,
    /** ALLOWED by "allow this folder for this chat". */
    val bySessionAllowance: Boolean = false,
    /** The running command the delete was filed under; null for a delete
     *  that matched none (the terminal, two commands at once). */
    val commandId: String? = null,
    /** The Trash is on for this delete: every file has to come to the app,
     *  so proot is not told that it may stop asking. */
    val viaTrash: Boolean = false,
)

/** The question on screen (or first in line). */
data class FileGuardPrompt(
    val id: String,
    val initiator: FileGuardInitiator,
    val rootID: FileGuardRootID,
    /** "/var/minis/shared" or the mount's guest path. */
    val folderGuestPath: String,
    val folderName: String?,
    val operation: FileGuardOperation,
    /** The first paths that are waiting, as the guest names them. */
    val samplePaths: List<String>,
    /** How many deletes are waiting on this answer so far. */
    val waitingCount: Int,
    /** How many other questions are queued behind this one. */
    val othersWaiting: Int,
    /** The dialog can stop the command that asked (it is a command the app
     *  started and can end). */
    val canStopCommand: Boolean,
    /** "Allow for this chat" is offered: not for the second question. */
    val canAllowForSession: Boolean = true,
    /** WITHOUT_TRASH: the file cannot be put in the Trash; the question is
     *  whether to delete it for good. */
    val stage: FileGuardRequestKey.Stage = FileGuardRequestKey.Stage.DELETE,
    /** The Trash is on: an allowed delete goes there. */
    val trashEnabled: Boolean = false,
    val trashRetentionDays: Int = 7,
    /** The folder is on another volume: allowed files are copied to this
     *  device, which can take a while. */
    val crossVolume: Boolean = false,
    /** The Trash is off and the dialog may offer to turn it on. */
    val suggestTrash: Boolean = false,
)

class FileGuardCenter {
    // MARK: State (all under `lock`)

    private val lock = Any()
    private var configuration = FileGuardConfiguration.EMPTY
    private var environment = FileGuardEnvironment()

    private class Group(
        val key: FileGuardRequestKey,
        val root: FileGuardRoot,
        val operation: FileGuardOperation,
        /** Uptime of the last slice any waiter accounted for. */
        var lastTick: Double,
    ) {
        val id: String = UUID.randomUUID().toString()
        val samplePaths = ArrayList<String>()
        var waiting = 0
        var total = 0
        var outcome: Outcome? = null
        var queuedFor = 0.0
        var shownFor = 0.0

        /** The command's note has already said this question was left open. */
        var notedAsInterrupted = false
    }

    private sealed class Outcome {
        object Allowed : Outcome()
        data class Refused(val why: FileGuardRefusal) : Outcome()
    }

    private class Decision(val outcome: Outcome, val madeAt: Double, var touchedAt: Double)
    private data class SessionAllowance(val initiator: FileGuardInitiator, val root: FileGuardRootID)
    private class Window(val index: Int, var openedAt: Double, var touchedAt: Double)

    /** Questions without an answer, the first one being shown. */
    private val queue = ArrayList<Group>()

    /** Answers already given, per command and folder. */
    private val decisions = HashMap<FileGuardRequestKey, Decision>()

    /** "Allow for this chat": who, and for which folder. Memory only. */
    private val sessionAllowances = HashSet<SessionAllowance>()
    private var denials = FileGuardDenialLedger()
    private val tallies = HashMap<String, FileGuardTally>()

    /** The window a command-less delete of (who, folder) falls into. */
    private val windows = HashMap<SessionAllowance, Window>()
    private var nextWindow = 1

    /** Called (on any thread, outside the lock) whenever the question to show
     *  changes; null = nothing to show. */
    @Volatile
    var onPromptChange: ((FileGuardPrompt?) -> Unit)? = null

    // MARK: Configuration

    fun setEnvironment(environment: FileGuardEnvironment) {
        synchronized(lock) { this.environment = environment }
    }

    /** Replaces the table. Questions about a folder that is no longer
     *  protected are answered "allowed": the user has just said, in Settings,
     *  that deletes there need no question. */
    fun setConfiguration(new: FileGuardConfiguration) {
        var changed = false
        var prompt: FileGuardPrompt? = null
        synchronized(lock) {
            val old = configuration
            configuration = new
            if (old != new) {
                for (group in queue.toList()) {
                    if (group.outcome != null) continue
                    val stillProtected = if (group.key.root is FileGuardRootID.Workspace) {
                        new.workspaceProtected
                    } else {
                        new.roots.any { it.id == group.key.root && it.isProtected }
                    }
                    if (!stillProtected) {
                        finish(group, Outcome.Allowed)
                        changed = true
                    }
                }
            }
            // The question that is up also shows the Trash's state (its
            // first button, the offer to turn it on): it follows a change.
            if (!changed && old != new && queue.isNotEmpty()) changed = true
            if (changed) prompt = currentPromptLocked()
        }
        if (changed) onPromptChange?.invoke(prompt)
    }

    val currentConfiguration: FileGuardConfiguration
        get() = synchronized(lock) { configuration }

    // MARK: proot's question

    /** A delete that has to be decided: where it is, who asks, for which command. */
    private class Subject(
        val root: FileGuardRoot,
        val placement: FileGuardPlacement,
        val initiator: FileGuardInitiator,
        val running: FileGuardRunningCommand?,
        val emptyDirectory: Boolean,
        /** No single command could be matched (two run at once in the chat):
         *  the commands the deleting shell session was running when it
         *  asked. The delete belongs to one of them. */
        val candidates: List<String> = emptyList(),
    )

    /** The verdict for one delete. Blocks while the user is asked. */
    fun evaluate(request: FileGuardRequest): FileGuardResult {
        val config: FileGuardConfiguration
        val env: FileGuardEnvironment
        synchronized(lock) {
            config = configuration
            env = environment
        }
        // 1. Is it in a protected folder at all?
        val canonical = env.canonical(request.hostPath)
        val placement = FileGuardClassifier.place(canonical, request.hostPath, config)
        val root = placement.keyRoot
        if (!placement.isProtected || root == null) {
            return FileGuardResult(FileGuardVerdict.PROCEED, FileGuardPass.UNPROTECTED, placement)
        }
        val subject = subject(request, placement, root, canonical, env)
            ?: return FileGuardResult(FileGuardVerdict.PROCEED, FileGuardPass.EXEMPT, placement)
        val stageDelete = FileGuardRequestKey.Stage.DELETE
        val stageWithout = FileGuardRequestKey.Stage.WITHOUT_TRASH
        // The Trash is on but cannot take this file, and nothing has been
        // asked or answered for this command yet: ask the one question that
        // matters - delete it for good? A yes also stands for the command's
        // later files (those that fit still go to the Trash).
        if (config.trashEnabled && request.canFakeRemoval && !subject.emptyDirectory) {
            val command: FileGuardCommand
            val settled: Boolean
            synchronized(lock) {
                command = commandLocked(subject.initiator, root.id, subject.running, env.uptime(), open = false)
                val key = FileGuardRequestKey(subject.initiator, command, root.id)
                settled = SessionAllowance(subject.initiator, root.id) in sessionAllowances ||
                    decisions[key] != null || queue.any { it.key == key && it.outcome == null }
            }
            if (!settled && !env.trashCanTake(trashItem(request, subject, command, env))) {
                val result = decide(request, subject, stageWithout, env)
                if (result.verdict.isProceed) {
                    synchronized(lock) {
                        val now = env.uptime()
                        val again = commandLocked(subject.initiator, root.id, subject.running, now, open = true)
                        decisions[FileGuardRequestKey(subject.initiator, again, root.id)] = Decision(Outcome.Allowed, now, now)
                    }
                }
                return result
            }
        }
        val result = decide(request, subject, stageDelete, env)
        // Allowed, and the Trash is on (read NOW: it may have been switched
        // since the question went up): the file is handed over instead of
        // being deleted.
        val trash = synchronized(lock) { configuration.trashEnabled } && request.canFakeRemoval
        if (!trash || !result.verdict.isProceed) return result
        return commit(request, subject, result, env)
    }

    /** The command a waiter belongs to has returned, or its proot is gone. */
    private fun aborted(request: FileGuardRequest, subject: Subject, env: FileGuardEnvironment): Boolean =
        request.shouldAbort() ||
            (subject.running != null && env.commandOver(subject.running.id)) ||
            (subject.candidates.isNotEmpty() && subject.candidates.all { env.commandOver(it) })

    /** null: nothing to decide - the delete just happens. */
    private fun subject(
        request: FileGuardRequest,
        placement: FileGuardPlacement,
        root: FileGuardRoot,
        canonical: String?,
        env: FileGuardEnvironment,
    ): Subject? {
        // 2. Things that are never asked about.
        // Nothing is there: nothing can be lost, and the kernel will answer
        // "no such file" itself. (git, for one, unlinks files that may not
        // exist as a matter of routine.)
        if (!env.exists(canonical ?: request.hostPath)) return null
        if (FileGuardExclusions.isGitInternal(placement.relativePath, request.operation) ||
            (root.id.isWorkspace && FileGuardExclusions.isExcluded(placement.relativePath))
        ) {
            return null
        }
        val initiator = FileGuardInitiator.resolve(request.sessionId)
        var running: FileGuardRunningCommand? = null
        val shellSession = request.shellSessionId
        if (initiator.sessionId != null && !shellSession.isNullOrBlank()) {
            running = FileGuardCommandMatcher.match(listOf(request.prootPid), env.runningCommands(shellSession))
        }
        // What the command itself created since it started is its own to
        // remove or replace. (A file that was moved keeps the age of what the
        // user had, and an unknown age counts as old.)
        val born = request.birthTime
        if (running != null && born != null && born > running.startTime) return null
        // An empty directory holds nothing: it follows whatever was decided
        // for the files of the same command, and is not a question of its own.
        val emptyDirectory = request.operation == FileGuardOperation.RMDIR ||
            (request.operation == FileGuardOperation.REPLACE && request.isDirectory)
        val candidates = if (running == null && !shellSession.isNullOrBlank()) {
            env.runningCommands(shellSession).map { it.id }
        } else {
            emptyList()
        }
        return Subject(root, placement, initiator, running, emptyDirectory, candidates)
    }

    /** The answer for a subject: one that already exists, or the one the user
     *  gives. `stage` WITHOUT_TRASH is the second question - "it cannot go
     *  to the Trash; delete it for good?" - which no earlier "allow" answers. */
    private fun decide(
        request: FileGuardRequest,
        subject: Subject,
        stage: FileGuardRequestKey.Stage,
        env: FileGuardEnvironment,
    ): FileGuardResult {
        val root = subject.root
        val initiator = subject.initiator
        val running = subject.running
        val emptyDirectory = subject.emptyDirectory
        fun allowed(verdict: FileGuardVerdict, bySession: Boolean = false) =
            FileGuardResult(verdict, FileGuardPass.ALLOWED, subject.placement, bySession, running?.id)
        fun exempt() = FileGuardResult(FileGuardVerdict.PROCEED, FileGuardPass.EXEMPT, subject.placement)
        fun refused(verdict: FileGuardVerdict) = FileGuardResult(verdict, null, subject.placement)

        // 3. An answer that already exists, or a question to join / open.
        val group: Group
        val key: FileGuardRequestKey
        val prompt: FileGuardPrompt?
        synchronized(lock) {
            val now = env.uptime()
            key = FileGuardRequestKey(
                initiator,
                commandLocked(initiator, root.id, running, now, open = !emptyDirectory),
                root.id,
                stage,
            )
            if (stage == FileGuardRequestKey.Stage.DELETE && SessionAllowance(initiator, root.id) in sessionAllowances) {
                return allowed(FileGuardVerdict.PROCEED, bySession = true)
            }
            val decision = decisions[key]
            if (decision != null) {
                decision.touchedAt = now
                touchWindowLocked(initiator, root.id, now)
                return when (val outcome = decision.outcome) {
                    Outcome.Allowed -> allowed(FileGuardVerdict.PROCEED)
                    is Outcome.Refused -> {
                        recordRefusalLocked(key, root, outcome.why)
                        refused(FileGuardVerdict.DENY)
                    }
                }
            }
            var found = queue.firstOrNull { it.key == key && it.outcome == null }
            if (found == null) {
                if (emptyDirectory) return exempt()
                if (denials.refusesWithoutAsking(initiator, root.id, now)) {
                    decisions[key] = Decision(Outcome.Refused(FileGuardRefusal.REPEATED_DENIALS), now, now)
                    recordRefusalLocked(key, root, FileGuardRefusal.REPEATED_DENIALS)
                    env.log("refused without asking (repeated denials) root=${root.id}")
                    return refused(FileGuardVerdict.DENY)
                }
                found = Group(key, root, request.operation, now)
                queue.add(found)
                env.log("question opened id=${found.id} root=${root.id} queue=${queue.size}")
            }
            group = found
            group.waiting += 1
            group.total += 1
            val guestPath = guestPath(root, subject.placement.relativePath)
            if (group.samplePaths.size < 5 && guestPath !in group.samplePaths) group.samplePaths.add(guestPath)
            prompt = currentPromptLocked()
        }
        onPromptChange?.invoke(prompt)

        // 4. Wait - no lock held - until answered, timed out, or stopped.
        while (true) {
            // The command has returned (finished, stopped, or out of time). A
            // stop kills the guest's processes but not proot, which is the
            // one blocked here: nothing takes this question down unless the
            // waiter leaves. For a delete that matched no single command,
            // that is when every command it could belong to has returned.
            if (aborted(request, subject, env)) {
                val next: FileGuardPrompt?
                synchronized(lock) {
                    // An answer that is already in counts, even though the
                    // command is being stopped: "Stop This Command" answers
                    // and stops in one go, and the stop usually gets here
                    // before this thread has looked at the answer.
                    val outcome = group.outcome
                    if (outcome != null) {
                        group.waiting -= 1
                        if (outcome is Outcome.Refused) recordRefusalLocked(key, root, outcome.why)
                        return refused(FileGuardVerdict.INTERRUPTED)
                    }
                    group.waiting -= 1
                    // The command ends without an answer: said in its note,
                    // unless the note was already written (takeNote counted
                    // this waiter).
                    if (!group.notedAsInterrupted) recordRefusalLocked(key, root, FileGuardRefusal.INTERRUPTED)
                    if (group.waiting == 0) {
                        // Nobody is left to act on the answer: take the question down.
                        env.log("question withdrawn (its command was stopped) id=${group.id}")
                        queue.removeAll { it === group }
                        queue.firstOrNull()?.lastTick = env.uptime()
                    }
                    next = currentPromptLocked()
                }
                onPromptChange?.invoke(next)
                return refused(FileGuardVerdict.INTERRUPTED)
            }
            var timedOutPrompt: FileGuardPrompt? = null
            var timedOut = false
            synchronized(lock) {
                val outcome = group.outcome
                if (outcome != null) {
                    group.waiting -= 1
                    if (outcome is Outcome.Refused) recordRefusalLocked(key, root, outcome.why)
                    return if (outcome == Outcome.Allowed) allowed(FileGuardVerdict.PROCEED_AFTER_WAIT)
                    else refused(FileGuardVerdict.DENY)
                }
                // Account the time since the last slice of ANY waiter of this
                // question, capped: while the app is frozen no thread runs,
                // and the time away is not counted against the user.
                val tick = env.uptime()
                val delta = minOf(maxOf(0.0, tick - group.lastTick), FileGuardTiming.POLL_SECONDS * 2)
                group.lastTick = tick
                group.queuedFor += delta
                val shown = queue.firstOrNull() === group
                if (shown) group.shownFor += delta
                if (group.shownFor >= FileGuardTiming.ANSWER_SECONDS || group.queuedFor >= FileGuardTiming.QUEUED_SECONDS) {
                    finish(group, Outcome.Refused(FileGuardRefusal.TIMED_OUT))
                    timedOutPrompt = currentPromptLocked()
                    timedOut = true
                }
            }
            if (timedOut) {
                env.log("question timed out id=${group.id}")
                onPromptChange?.invoke(timedOutPrompt)
                continue
            }
            env.sleepSlice()
        }
    }

    // MARK: The Trash

    /**
     * The second half of an allowed delete while the Trash is on. Moves the
     * file to the Trash - proot is then told not to run the unlink - or,
     * when it cannot be kept, asks the user whether to delete it for good.
     */
    private fun commit(
        request: FileGuardRequest,
        subject: Subject,
        allowed: FileGuardResult,
        env: FileGuardEnvironment,
    ): FileGuardResult {
        fun result(verdict: FileGuardVerdict) = FileGuardResult(
            verdict, if (verdict == FileGuardVerdict.DENY || verdict == FileGuardVerdict.INTERRUPTED) null else FileGuardPass.ALLOWED,
            subject.placement, allowed.bySessionAllowance, subject.running?.id, viaTrash = true,
        )
        val command = synchronized(lock) {
            commandLocked(subject.initiator, subject.root.id, subject.running, env.uptime(), open = false)
        }
        val item = trashItem(request, subject, command, env)
        fun recordTrashed(batch: String) {
            val exec = command as? FileGuardCommand.Exec ?: return
            synchronized(lock) { tallies.getOrPut(exec.id) { FileGuardTally() }.recordTrashed(subject.root.guestPath, batch) }
        }
        return when (val outcome = env.trashCommit(item)) {
            is FileGuardTrashOutcome.Moved -> {
                recordTrashed(outcome.batch)
                // An unlink has nothing left to do. A rename onto the file
                // goes ahead: its destination is free now.
                result(if (request.operation == FileGuardOperation.UNLINK) FileGuardVerdict.REMOVED else allowed.verdict)
            }
            is FileGuardTrashOutcome.Copied -> {
                // A complete, verified copy is in the Trash: proot lets the
                // kernel delete the original now.
                recordTrashed(outcome.batch)
                result(allowed.verdict)
            }
            // A directory (only noted), or a file that is already gone: the
            // syscall carries on and finds what it finds.
            FileGuardTrashOutcome.Recorded, FileGuardTrashOutcome.Gone -> result(allowed.verdict)
            FileGuardTrashOutcome.Cancelled -> {
                // The user cancelled the copy: nothing more of this command
                // is deleted in this folder.
                synchronized(lock) {
                    val key = FileGuardRequestKey(subject.initiator, command, subject.root.id)
                    val now = env.uptime()
                    decisions[key] = Decision(Outcome.Refused(FileGuardRefusal.COPY_CANCELLED), now, now)
                    recordRefusalLocked(key, subject.root, FileGuardRefusal.COPY_CANCELLED)
                }
                env.log("copy into the Trash cancelled by the user: ${item.guestPath}")
                result(FileGuardVerdict.DENY)
            }
            FileGuardTrashOutcome.Interrupted -> result(FileGuardVerdict.INTERRUPTED)
            FileGuardTrashOutcome.Failed -> {
                env.log("cannot put in the Trash: ${item.guestPath}")
                // Not kept, so not deleted either - unless the user says so.
                val second = decide(request, subject, FileGuardRequestKey.Stage.WITHOUT_TRASH, env)
                FileGuardResult(second.verdict, second.pass, second.placement, false, second.commandId, viaTrash = true)
            }
        }
    }

    private fun trashItem(
        request: FileGuardRequest,
        subject: Subject,
        command: FileGuardCommand,
        env: FileGuardEnvironment,
    ): FileGuardTrashItem = FileGuardTrashItem(
        token = "${subject.initiator}|$command|${subject.root.id}",
        operation = request.operation,
        guestPath = guestPath(subject.root, subject.placement.relativePath),
        hostPath = request.hostPath,
        root = subject.root.id,
        relativePath = subject.placement.relativePath,
        isDirectory = subject.emptyDirectory,
        initiator = subject.initiator,
        command = (command as? FileGuardCommand.Exec)?.id,
        shouldAbort = { aborted(request, subject, env) || env.uptime() > request.copyDeadline },
    )

    // MARK: The user's answer

    /** The answer to the question with this id. Unknown ids (already timed
     *  out, already answered) are ignored. */
    fun answer(id: String, answer: FileGuardAnswer) {
        var commandToStop: String? = null
        var enableTrash = false
        val prompt: FileGuardPrompt?
        val env: FileGuardEnvironment
        synchronized(lock) {
            val group = queue.firstOrNull { it.id == id && it.outcome == null } ?: return
            env = environment
            val now = env.uptime()
            when (answer) {
                FileGuardAnswer.ALLOW_ONCE -> finish(group, Outcome.Allowed)
                FileGuardAnswer.ALLOW_FOR_SESSION -> {
                    sessionAllowances.add(SessionAllowance(group.key.initiator, group.key.root))
                    finish(group, Outcome.Allowed)
                    // Other questions of the same chat about the same folder are answered too.
                    for (other in queue.toList()) {
                        if (other.outcome == null && other.key.initiator == group.key.initiator &&
                            other.key.root == group.key.root
                        ) finish(other, Outcome.Allowed)
                    }
                }
                FileGuardAnswer.DENY -> {
                    denials.recordDenial(group.key.initiator, group.key.root, now)
                    finish(group, Outcome.Refused(FileGuardRefusal.DENIED))
                }
                // Not counted as a denial: the user ended the command, they
                // did not say "never" to the folder.
                FileGuardAnswer.STOP_COMMAND -> finish(group, Outcome.Refused(FileGuardRefusal.STOPPED))
                FileGuardAnswer.ENABLE_TRASH_AND_ALLOW -> {
                    // On from this very delete: the waiter reads the switch
                    // when it wakes. (The setting itself is written below,
                    // outside the lock.)
                    configuration = configuration.copy(trashEnabled = true)
                    enableTrash = true
                    finish(group, Outcome.Allowed)
                }
            }
            val command = group.key.command
            if (answer == FileGuardAnswer.STOP_COMMAND && command is FileGuardCommand.Exec) commandToStop = command.id
            prompt = currentPromptLocked()
        }
        env.log("question answered id=$id answer=$answer")
        onPromptChange?.invoke(prompt)
        // After the answer is recorded: the waiters leave with "refused"
        // before the stop reaches them, so the note says who stopped it.
        commandToStop?.let { env.stopCommand(it) }
        if (enableTrash) env.enableTrash()
    }

    /** The question could not be put to the user at all: refuse it. */
    fun failCurrentQuestion(id: String) {
        val prompt: FileGuardPrompt?
        synchronized(lock) {
            val group = queue.firstOrNull { it.id == id && it.outcome == null } ?: return
            finish(group, Outcome.Refused(FileGuardRefusal.FAILED))
            prompt = currentPromptLocked()
        }
        onPromptChange?.invoke(prompt)
    }

    val currentPrompt: FileGuardPrompt?
        get() = synchronized(lock) { currentPromptLocked() }

    // MARK: Commands and chats ending

    /** What the command's deletes ran into, as a note for its output; null
     *  when nothing was refused. Removes it. */
    fun takeNote(commandId: String): String? = synchronized(lock) {
        val tally = tallies.remove(commandId) ?: FileGuardTally()
        // The command is returning while a question of its own is still up
        // (it hit its time limit, or was stopped, and its blocked proot has
        // not been answered yet): those deletes did not happen either.
        for (group in queue) {
            if (group.outcome == null && group.key.command == FileGuardCommand.Exec(commandId) &&
                group.waiting > 0 && !group.notedAsInterrupted
            ) {
                group.notedAsInterrupted = true
                repeat(group.waiting) { tally.recordRefusal(group.root.guestPath, FileGuardRefusal.INTERRUPTED) }
            }
        }
        tally.note()
    }

    /** The command is over: its answers are of no further use. */
    fun commandDidEnd(commandId: String) {
        synchronized(lock) {
            decisions.keys.filter { it.command == FileGuardCommand.Exec(commandId) }.forEach { decisions.remove(it) }
            tallies.remove(commandId)
        }
    }

    /** The chat is gone (deleted): what it was allowed is forgotten. */
    fun sessionDidEnd(sessionId: String) {
        synchronized(lock) {
            val who = FileGuardInitiator.Session(sessionId)
            sessionAllowances.removeAll { it.initiator == who }
            decisions.keys.filter { it.initiator == who }.forEach { decisions.remove(it) }
            windows.keys.filter { it.initiator == who }.forEach { windows.remove(it) }
            denials.forget(who)
        }
    }

    // MARK: Internals (lock held)

    /** Marks a question answered and takes it out of the line. Its waiters
     *  read `outcome` on their next slice. */
    private fun finish(group: Group, outcome: Outcome) {
        if (group.outcome != null) return
        group.outcome = outcome
        val now = environment.uptime()
        decisions[group.key] = Decision(outcome, now, now)
        // A command-less batch starts counting its idle time at the answer,
        // not at the delete that asked: the user may take two minutes, and
        // the rest of the batch arrives right after.
        if (group.key.command is FileGuardCommand.Window) {
            windows[SessionAllowance(group.key.initiator, group.key.root)]?.let {
                it.openedAt = now
                it.touchedAt = now
            }
        }
        queue.removeAll { it === group }
        // The next question's 120 seconds start when it becomes the one shown.
        queue.firstOrNull()?.lastTick = now
    }

    private fun currentPromptLocked(): FileGuardPrompt? {
        val group = queue.firstOrNull() ?: return null
        return FileGuardPrompt(
            id = group.id,
            initiator = group.key.initiator,
            rootID = group.key.root,
            folderGuestPath = group.root.guestPath,
            folderName = group.root.displayName,
            operation = group.operation,
            samplePaths = group.samplePaths.toList(),
            waitingCount = group.total,
            othersWaiting = queue.size - 1,
            canStopCommand = group.key.command is FileGuardCommand.Exec,
            canAllowForSession = group.key.stage == FileGuardRequestKey.Stage.DELETE,
            stage = group.key.stage,
            trashEnabled = configuration.trashEnabled,
            trashRetentionDays = configuration.trashRetentionDays,
            crossVolume = group.root.crossVolume,
            suggestTrash = !configuration.trashEnabled && configuration.suggestTrash &&
                group.key.stage == FileGuardRequestKey.Stage.DELETE,
        )
    }

    /** The command a delete is filed under. `open = false` (an empty
     *  directory) only looks an existing window up and never starts one. */
    private fun commandLocked(
        initiator: FileGuardInitiator,
        root: FileGuardRootID,
        running: FileGuardRunningCommand?,
        now: Double,
        open: Boolean,
    ): FileGuardCommand {
        if (running != null) return FileGuardCommand.Exec(running.id)
        val slot = SessionAllowance(initiator, root)
        val window = windows[slot]
        if (window != null) {
            val windowKey = FileGuardRequestKey(initiator, FileGuardCommand.Window(window.index), root)
            // Either question of the window keeps it open.
            val questionPending = queue.any {
                it.outcome == null && it.key.initiator == initiator && it.key.root == root && it.key.command == windowKey.command
            }
            // A refusal is kept only for the tail of the batch it refused.
            val idleLimit = if (decisions[windowKey]?.outcome is Outcome.Refused) {
                FileGuardTiming.WINDOW_REFUSAL_IDLE_SECONDS
            } else {
                FileGuardTiming.WINDOW_IDLE_SECONDS
            }
            val alive = questionPending ||
                (now - window.touchedAt < idleLimit && now - window.openedAt < FileGuardTiming.WINDOW_MAX_SECONDS)
            if (alive) {
                if (open) window.touchedAt = now
                return FileGuardCommand.Window(window.index)
            }
            decisions.remove(windowKey)
            windows.remove(slot)
        }
        val index = nextWindow
        nextWindow += 1
        if (open) windows[slot] = Window(index, now, now)
        return FileGuardCommand.Window(index)
    }

    private fun touchWindowLocked(initiator: FileGuardInitiator, root: FileGuardRootID, now: Double) {
        windows[SessionAllowance(initiator, root)]?.touchedAt = now
    }

    private fun recordRefusalLocked(key: FileGuardRequestKey, root: FileGuardRoot, refusal: FileGuardRefusal) {
        val command = key.command as? FileGuardCommand.Exec ?: return
        tallies.getOrPut(command.id) { FileGuardTally() }.recordRefusal(root.guestPath, refusal)
    }

    /** For tests: everything back to the state of a fresh launch. */
    internal fun resetForTesting() {
        synchronized(lock) {
            queue.clear(); decisions.clear(); sessionAllowances.clear()
            denials = FileGuardDenialLedger()
            tallies.clear(); windows.clear(); nextWindow = 1
            configuration = FileGuardConfiguration.EMPTY
        }
    }

    companion object {
        val shared = FileGuardCenter()

        /** The path as the guest names it: the folder's mount point plus the
         *  path below it. */
        fun guestPath(root: FileGuardRoot, relativePath: String): String =
            if (relativePath.isEmpty()) root.guestPath else root.guestPath + "/" + relativePath

        fun exists(path: String): Boolean = try {
            Files.readAttributes(Paths.get(path), BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            true
        } catch (_: NoSuchFileException) {
            false
        } catch (e: java.nio.file.FileSystemException) {
            // Only "not there" lets a delete through unasked; any other
            // failure (no permission, a loop) is still a question.
            e.reason?.contains("Not a directory") != true
        } catch (_: Exception) {
            true
        }
    }
}
