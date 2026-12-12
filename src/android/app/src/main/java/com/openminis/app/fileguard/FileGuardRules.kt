package com.openminis.app.fileguard

import java.nio.file.Paths

// [FEAT-261121-06] Delete confirmation for protected folders: the rules.
// A port of iOS FileGuardRules.swift (FEAT-261116-11), kept in the same order
// so the two can be read side by side.
//
// Everything here is pure - no proot, no UI, no shared state - so the whole
// decision table is tested as shipped (FileGuardRulesTest). The runtime that
// waits for the user is FileGuardCenter.
//
// What is decided from: the HOST path proot is about to act on, made
// canonical (the parent directory resolved, the last component kept as it
// is - a delete removes the link, not what it points at). A guest path is
// not enough: one guest path leads to a different directory per chat, and one
// host directory can be reached through two guest paths.
//
// [FEAT-261121-07] With the Trash (phase 2): the trash item and its outcomes
// are iOS's; the commit verdict is not needed (see FileGuardCenter: here the
// app moves the file itself before it answers proot, in one exchange).

// MARK: - Roots

/** The folders a delete can be protected in. */
sealed class FileGuardRootID {
    object Shared : FileGuardRootID()
    object Memory : FileGuardRootID()
    object Skills : FileGuardRootID()
    object McpServers : FileGuardRootID()

    /** A chat's workspace, by session id. */
    data class Workspace(val sessionId: String) : FileGuardRootID()

    /** An external folder, by its mount id (not its name: a mount can be
     *  removed and another added under the same name). */
    data class Mount(val id: String) : FileGuardRootID()

    val isWorkspace: Boolean get() = this is Workspace

    // final: a data class would otherwise generate its own.
    final override fun toString(): String = when (this) {
        Shared -> "shared"
        Memory -> "memory"
        Skills -> "skills"
        McpServers -> "mcp-servers"
        is Workspace -> "workspace:$sessionId"
        is Mount -> "mount:$id"
    }
}

/** One folder of the table: where it is on the host and whether deletes in
 *  it are asked about. */
data class FileGuardRoot(
    val id: FileGuardRootID,
    /** Canonical host path, no trailing slash. */
    val hostPath: String,
    val isProtected: Boolean,
    /** The guest path it is mounted at, for display ("/var/minis/shared"). */
    val guestPath: String,
    /** A name for the dialog (the mount's name); null for the built-in folders. */
    val displayName: String? = null,
    /** Android only: the other spellings proot may hand over for this folder
     *  (the path as bound, when it differs from the canonical one). Used to
     *  write proot's root list and to name a prefix proot may stop asking about. */
    val aliases: List<String> = emptyList(),
    /** On another volume than the Trash (an external folder on shared
     *  storage): a file from here is copied into the Trash - which takes
     *  time and space on this device - not moved. */
    val crossVolume: Boolean = false,
) {
    /** Every spelling, the canonical one first. */
    val spellings: List<String> get() = (listOf(hostPath) + aliases).distinct()
}

/** The whole configuration at one moment. Replaced as a whole when a setting
 *  or a mount changes; readers hold one value for the length of a decision. */
data class FileGuardConfiguration(
    /** shared, memory, skills, mcp-servers and every external folder that is
     *  mounted writable. */
    val roots: List<FileGuardRoot> = emptyList(),
    /** Canonical host path of the directory that holds one folder per chat
     *  (`<base>/<sid>/workspace`). */
    val sessionsBase: String = "",
    /** Android only: the base as bound, when that differs. */
    val sessionsBaseAliases: List<String> = emptyList(),
    val workspaceProtected: Boolean = false,
    /** The Trash: an allowed delete in a protected folder is moved there
     *  instead of being deleted. */
    val trashEnabled: Boolean = false,
    val trashRetentionDays: Int = 7,
    /** Whether the dialog may offer to turn the Trash on (the user has not
     *  tapped "Don't Suggest Trash Again"). */
    val suggestTrash: Boolean = true,
) {
    val anyStaticProtected: Boolean get() = roots.any { it.isProtected }

    /** Nothing is asked about at all. */
    val nothingProtected: Boolean get() = !anyStaticProtected && !workspaceProtected

    val sessionsBaseSpellings: List<String>
        get() = (listOf(sessionsBase) + sessionsBaseAliases).filter { it.isNotEmpty() }.distinct()

    companion object {
        val EMPTY = FileGuardConfiguration()
    }
}

// MARK: - Paths

object FileGuardPaths {
    /** `path` is `root` itself or below it. Both without trailing slashes. */
    fun isInside(path: String, root: String): Boolean {
        if (root.isEmpty()) return false
        if (path == root) return true
        return path.startsWith(if (root.endsWith("/")) root else "$root/")
    }

    /** The path with no trailing slash, "." components and doubled slashes
     *  removed. ".." is NOT folded here (that needs the file system). */
    fun tidy(path: String): String {
        if (!path.startsWith("/")) return path
        val parts = path.split("/").filter { it.isNotEmpty() && it != "." }
        return "/" + parts.joinToString("/")
    }

    /**
     * The host path a delete really acts on: the parent directory with every
     * symbolic link and ".." resolved, plus the last component as written.
     * null when the parent cannot be resolved (it does not exist, or cannot
     * be read) - the caller then falls back on the path as written.
     */
    fun canonical(hostPath: String, resolve: (String) -> String? = ::realpath): String? {
        val tidy = tidy(hostPath)
        if (!tidy.startsWith("/")) return null
        if (tidy == "/") return "/"
        val slash = tidy.lastIndexOf('/')
        val last = tidy.substring(slash + 1)
        // A last component of ".." cannot be kept as written.
        if (last == "..") return resolve(tidy)
        val parent = if (slash == 0) "/" else tidy.substring(0, slash)
        val real = resolve(parent) ?: return null
        return if (real == "/") "/$last" else "$real/$last"
    }

    /** A directory's own canonical path (every component resolved); null when
     *  it does not exist. */
    fun realpath(path: String): String? =
        try { Paths.get(path).toRealPath().toString() } catch (_: Exception) { null }

    /**
     * A folder's canonical path even when it - or its last few components -
     * does not exist yet: the deepest ancestor that exists is resolved and
     * the rest appended as written. (A folder registered before it is
     * created must still be compared in the spelling proot will use.)
     */
    fun resolvedAllowingMissing(path: String, resolve: (String) -> String? = ::realpath): String {
        val tidy = tidy(path)
        if (!tidy.startsWith("/")) return tidy
        var head = tidy
        val tail = ArrayList<String>()
        while (true) {
            val real = resolve(head)
            if (real != null) {
                val rest = tail.asReversed().joinToString("/")
                if (rest.isEmpty()) return real
                return if (real == "/") "/$rest" else "$real/$rest"
            }
            if (head == "/") return tidy
            val slash = head.lastIndexOf('/')
            tail.add(head.substring(slash + 1))
            head = if (slash == 0) "/" else head.substring(0, slash)
        }
    }

    /** `<base>/<sid>/workspace[/...]` -> the session id. null for any other
     *  shape, the base itself, or another bucket of the chat. */
    fun workspaceSession(path: String, sessionsBase: String): String? {
        if (sessionsBase.isEmpty() || !path.startsWith("$sessionsBase/")) return null
        val rest = path.substring(sessionsBase.length + 1)
        val parts = rest.split("/", limit = 3)
        if (parts.size < 2 || parts[0].isEmpty() || parts[1] != "workspace") return null
        return parts[0]
    }
}

// MARK: - Classification

/** Where a host path lies in the table. */
data class FileGuardPlacement(
    /** Every folder that contains the path, innermost first. */
    val roots: List<FileGuardRoot>,
    /** True when ANY of them is protected: a path that can be reached through
     *  two folders is protected if either is, so the unprotected name is no
     *  way around the question. */
    val isProtected: Boolean,
    /** The innermost protected folder: what the question is filed under, so
     *  one batch of deletes is not asked about twice because of an alias. */
    val keyRoot: FileGuardRoot?,
    /** The path below `keyRoot` ("" for the folder itself). */
    val relativePath: String,
)

object FileGuardClassifier {
    /** `canonical` is the path from FileGuardPaths.canonical, `written` the
     *  path proot has (used as well: a folder can itself sit behind a link,
     *  and the two spellings must both be caught). */
    fun place(canonical: String?, written: String, config: FileGuardConfiguration): FileGuardPlacement {
        val hits = ArrayList<FileGuardRoot>()
        val spellings = listOfNotNull(canonical, FileGuardPaths.tidy(written))
        fun consider(root: FileGuardRoot) {
            if (hits.any { it.id == root.id }) return
            if (spellings.any { s -> root.spellings.any { FileGuardPaths.isInside(s, it) } }) hits.add(root)
        }
        for (root in config.roots) consider(root)
        // A workspace is told by the shape of the path, whichever way proot
        // translated it.
        for (spelling in spellings) {
            for (base in config.sessionsBaseSpellings) {
                val sid = FileGuardPaths.workspaceSession(spelling, base) ?: continue
                consider(
                    FileGuardRoot(
                        id = FileGuardRootID.Workspace(sid),
                        hostPath = config.sessionsBase + "/" + sid + "/workspace",
                        isProtected = config.workspaceProtected,
                        guestPath = "/var/minis/workspace",
                        aliases = config.sessionsBaseAliases.map { "$it/$sid/workspace" },
                    ),
                )
            }
        }
        // Innermost first: the longest host path.
        hits.sortByDescending { it.hostPath.length }
        val key = hits.firstOrNull { it.isProtected }
        var relative = ""
        if (key != null) {
            search@ for (spelling in spellings) {
                for (rootSpelling in key.spellings) {
                    if (FileGuardPaths.isInside(spelling, rootSpelling)) {
                        relative = if (spelling == rootSpelling) "" else spelling.substring(rootSpelling.length + 1)
                        break@search
                    }
                }
            }
        }
        return FileGuardPlacement(roots = hits, isProtected = key != null, keyRoot = key, relativePath = relative)
    }
}

// MARK: - What is being removed

enum class FileGuardOperation(val wire: Int) {
    UNLINK(1),
    RMDIR(2),

    /** A rename onto an existing destination. */
    REPLACE(3);

    companion object {
        fun fromWire(value: Int): FileGuardOperation? = values().firstOrNull { it.wire == value }
    }
}

/**
 * Paths the question is never asked about.
 *
 * `isExcluded`, in a WORKSPACE only: what build tools and editors delete by
 * the thousand and can re-create. Not applied to the user's own folders
 * (shared, memory, skills, external folders): there a directory called
 * node_modules is as much the user's as any other.
 *
 * `isGitInternal`, everywhere: git's own bookkeeping inside a `.git`
 * directory. Every git command creates and removes lock and scratch files
 * there and renames a new index, HEAD, ref or config over the old one, so a
 * repository in a protected folder would otherwise ask on `git init` and on
 * every commit. Covered: lock and temporary files, the per-command scratch
 * files, and a RENAME over anything inside `.git`. Not covered, so still
 * asked about in the user's folders: deleting objects, packs, refs or config
 * (`rm -rf .git`, `git gc`), and everything in the work tree (`git clean`,
 * `git checkout`, `git reset --hard`).
 */
object FileGuardExclusions {
    val directoryNames: Set<String> = setOf(
        "node_modules", "__pycache__", ".pytest_cache", ".mypy_cache",
        ".gradle", ".build", "DerivedData", ".cache",
    )
    val suffixes: List<String> = listOf(".swp", ".swo", ".tmp", ".pyc", ".o", "~")
    private val gitStoreNames = setOf("objects", "logs", "rr-cache", "lfs")

    fun isExcluded(relativePath: String): Boolean {
        val parts = relativePath.split("/").filter { it.isNotEmpty() }
        val last = parts.lastOrNull() ?: return false
        if (parts.any { it in directoryNames }) return true
        // In a workspace git's object store and logs are exempt as well.
        val git = parts.indexOf(".git")
        if (git >= 0 && git < parts.size - 1 && parts[git + 1] in gitStoreNames) return true
        if (isGitInternal(relativePath, FileGuardOperation.UNLINK)) return true
        return suffixes.any { last.endsWith(it) && last.length > it.length }
    }

    /**
     * Android only: the path up to and including the first excluded directory
     * name ("a/node_modules/x/y" -> "a/node_modules"), or null when the path
     * is excluded for another reason. Everything below it is excluded too, so
     * proot may stop asking about it for a while.
     */
    fun excludedDirectoryPrefix(relativePath: String): String? {
        val parts = relativePath.split("/").filter { it.isNotEmpty() }
        val at = parts.indexOfFirst { it in directoryNames }
        if (at < 0) return null
        return parts.subList(0, at + 1).joinToString("/")
    }

    /** Names git writes at the top of `.git` as scratch state of one command. */
    val gitScratchNames: Set<String> = setOf(
        "ORIG_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "MERGE_MSG", "MERGE_HEAD",
        "MERGE_MODE", "FETCH_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
        "SQUASH_MSG", "index",
    )

    fun isGitInternal(relativePath: String, operation: FileGuardOperation): Boolean {
        val parts = relativePath.split("/").filter { it.isNotEmpty() }
        val last = parts.lastOrNull() ?: return false
        val git = parts.indexOf(".git")
        if (git < 0 || git >= parts.size - 1) return false
        val inside = parts.subList(git + 1, parts.size)
        // git replacing one of its own files with the new version of it.
        if (operation == FileGuardOperation.REPLACE) return true
        if (last.endsWith(".lock") || last.startsWith("tmp_")) return true
        // git's probe files, made and removed at once directly under .git
        // (mkstemp of "tXXXXXX": `git init` tests the file system with one).
        if (inside.size == 1 && last.length == 7 && last.startsWith("t") &&
            last.drop(1).all { it.code < 128 && it.isLetterOrDigit() }
        ) return true
        // "index" and the scratch names only directly under .git, never a
        // file of that name deeper in (refs/heads/index is a branch).
        return inside.size == 1 && last in gitScratchNames
    }
}

// MARK: - Who asks, and for which command

/** Who is deleting: the chat whose command it is (a sub-agent runs in its
 *  parent's chat and cannot be told from it), or the terminal (no chat). */
sealed class FileGuardInitiator {
    data class Session(val id: String) : FileGuardInitiator()
    object Terminal : FileGuardInitiator() {
        override fun toString(): String = "terminal"
    }

    val sessionId: String? get() = (this as? Session)?.id

    companion object {
        /** `sessionId` is the chat the deleting shell belongs to; blank for a
         *  shell that belongs to none. */
        fun resolve(sessionId: String?): FileGuardInitiator =
            if (sessionId.isNullOrBlank()) Terminal else Session(sessionId)
    }
}

/** Which run of a command a delete belongs to: one question per command and
 *  folder. A delete that cannot be matched to a running command (the
 *  terminal, a process that outlived its command) falls into a window that
 *  stays open while deletes keep coming. */
sealed class FileGuardCommand {
    data class Exec(val id: String) : FileGuardCommand()
    data class Window(val index: Int) : FileGuardCommand()
}

data class FileGuardRequestKey(
    val initiator: FileGuardInitiator,
    val command: FileGuardCommand,
    val root: FileGuardRootID,
    val stage: Stage = Stage.DELETE,
) {
    /** DELETE: "may this be deleted?". WITHOUT_TRASH: "it cannot be put in
     *  the Trash - delete it for good?" - a question of its own, which an
     *  answer to the first does not settle. */
    enum class Stage { DELETE, WITHOUT_TRASH }
}

/** One allowed delete, handed to the Trash. */
class FileGuardTrashItem(
    /** The same for every delete of one command in one folder: one batch. */
    val token: String,
    val operation: FileGuardOperation,
    val guestPath: String,
    val hostPath: String,
    val root: FileGuardRootID,
    val relativePath: String,
    /** An (empty) directory: recorded, not moved. */
    val isDirectory: Boolean,
    val initiator: FileGuardInitiator,
    val command: String?,
    /** The command is over or its proot is gone: a copy in hand is given up. */
    val shouldAbort: () -> Boolean = { false },
)

sealed class FileGuardTrashOutcome {
    /** In the Trash, in this batch: the file is no longer where it was. */
    data class Moved(val batch: String) : FileGuardTrashOutcome()

    /** A directory: noted for a later restore. */
    object Recorded : FileGuardTrashOutcome()

    /** It was no longer there. */
    object Gone : FileGuardTrashOutcome()

    /** It could not be kept (no room, over a limit, a copy that failed or
     *  stalled, a file link2symlink keeps): the user is asked whether to
     *  delete for good. */
    object Failed : FileGuardTrashOutcome()

    /** Copied in from another volume: the original is still there and the
     *  kernel now deletes it. */
    data class Copied(val batch: String) : FileGuardTrashOutcome()

    /** The user cancelled the copy: this delete and the command's later
     *  ones in that folder are refused. */
    object Cancelled : FileGuardTrashOutcome()

    /** The deleting command is being stopped. */
    object Interrupted : FileGuardTrashOutcome()
}

/** One running command of a chat, as the shell coordinator knows it. */
data class FileGuardRunningCommand(
    val id: String,
    /** The pid of the proot process that runs it; 0 when not known. */
    val pid: Int,
    /** Seconds since 1970. */
    val startTime: Double,
)

object FileGuardCommandMatcher {
    /** The command a delete belongs to: the one whose process is among the
     *  deleting process's ancestors. When none is and exactly one of the
     *  chat's commands has no pid, it is that one. */
    fun match(ancestry: List<Int>, running: List<FileGuardRunningCommand>): FileGuardRunningCommand? {
        val pids = ancestry.toSet()
        running.firstOrNull { it.pid > 0 && it.pid in pids }?.let { return it }
        // Every command with a pid has just been ruled out, so a single one
        // without a pid is the only candidate left - whatever else the chat
        // is running. (Two without a pid cannot be told apart: no guess.)
        val unspawned = running.filter { it.pid <= 0 }
        return if (unspawned.size == 1) unspawned[0] else null
    }
}

// MARK: - Decisions

enum class FileGuardAnswer {
    ALLOW_ONCE,
    ALLOW_FOR_SESSION,
    DENY,

    /** Refuse, and end the command that asked (the dialog's own Stop: the
     *  chat's Stop button is under the dialog and cannot be reached). */
    STOP_COMMAND,

    /** Turn the Trash on, and allow: this delete already goes to the Trash. */
    ENABLE_TRASH_AND_ALLOW,
}

/** Why a delete was refused; chooses the wording of the note for the model. */
enum class FileGuardRefusal {
    DENIED,           // the user said no
    STOPPED,          // the user stopped the command from the dialog
    COPY_CANCELLED,   // the user cancelled the copy into the Trash
    INTERRUPTED,      // the command ended while the question was still up
    TIMED_OUT,        // nobody answered
    REPEATED_DENIALS, // refused without asking: three denials in five minutes
    FAILED,           // the question could not be asked
}

enum class FileGuardVerdict(val wire: Int) {
    PROCEED(0),

    /** Allowed after the thread waited. */
    PROCEED_AFTER_WAIT(0),

    /** Allowed, and the app has already moved the file to the Trash: proot
     *  cancels the unlink and reports success (DG_REMOVED). Only ever the
     *  answer to an unlink from a proot that knows it (wire version 2). */
    REMOVED(1),
    DENY(-1),
    INTERRUPTED(-2);

    val isProceed: Boolean get() = this == PROCEED || this == PROCEED_AFTER_WAIT
}

object FileGuardTiming {
    /** How long a question stays up once it is the one shown. */
    const val ANSWER_SECONDS = 120.0

    /** How long a question may wait in all, shown or queued behind others. */
    const val QUEUED_SECONDS = 300.0

    /** How often a waiting thread wakes to see whether its command was stopped. */
    const val POLL_SECONDS = 0.25

    /** A window-keyed decision lives this long after the last delete it covered... */
    const val WINDOW_IDLE_SECONDS = 10.0

    /** ...but a REFUSAL only this long: long enough to cover the rest of the
     *  `rm -rf` that was refused (its deletes follow within milliseconds),
     *  short enough that the user's next attempt is asked about again
     *  instead of failing with no dialog and no explanation. */
    const val WINDOW_REFUSAL_IDLE_SECONDS = 2.0

    /** ...and never longer than this. */
    const val WINDOW_MAX_SECONDS = 600.0

    /** Three denials of one chat for one folder within this time... */
    const val DENIAL_WINDOW_SECONDS = 300.0
    const val DENIAL_LIMIT = 3
}

/**
 * The record of denials that makes a chat stop being asked: after
 * `DENIAL_LIMIT` explicit denials for one folder within
 * `DENIAL_WINDOW_SECONDS` the next requests are refused without a question
 * until the window has passed. Timeouts do not count - nobody was there to be
 * annoyed.
 */
class FileGuardDenialLedger {
    private val times = HashMap<Pair<FileGuardInitiator, FileGuardRootID>, List<Double>>()

    fun recordDenial(initiator: FileGuardInitiator, root: FileGuardRootID, now: Double) {
        val key = initiator to root
        val list = (times[key] ?: emptyList()).filter { now - it < FileGuardTiming.DENIAL_WINDOW_SECONDS }
        times[key] = list + now
    }

    fun refusesWithoutAsking(initiator: FileGuardInitiator, root: FileGuardRootID, now: Double): Boolean {
        val recent = (times[initiator to root] ?: emptyList()).filter { now - it < FileGuardTiming.DENIAL_WINDOW_SECONDS }
        return recent.size >= FileGuardTiming.DENIAL_LIMIT
    }

    fun forget(initiator: FileGuardInitiator) {
        times.keys.filter { it.first == initiator }.forEach { times.remove(it) }
    }
}

// MARK: - The note for the model

/**
 * What a command's deletes ran into, per folder: appended to the command's
 * output by the app (not by the model), so a refusal reads as the user's
 * decision and not as a permission problem to work around.
 */
class FileGuardTally {
    data class Entry(val folder: String, val refusal: FileGuardRefusal, var kept: Int)

    val entries = ArrayList<Entry>()

    /** What went to the Trash instead: folder, batch, how many. */
    data class Trashed(val folder: String, val batch: String, var count: Int)

    val trashed = ArrayList<Trashed>()

    fun recordTrashed(folder: String, batch: String) {
        val hit = trashed.firstOrNull { it.folder == folder && it.batch == batch }
        if (hit != null) hit.count += 1 else trashed.add(Trashed(folder, batch, 1))
    }

    fun recordRefusal(folder: String, refusal: FileGuardRefusal) {
        val hit = entries.firstOrNull { it.folder == folder && it.refusal == refusal }
        if (hit != null) hit.kept += 1 else entries.add(Entry(folder, refusal, 1))
    }

    val isEmpty: Boolean get() = entries.isEmpty() && trashed.isEmpty()

    /** English on purpose: it is tool output for the model, like the other
     *  "[minis]" trailers of a command. The wording is iOS's. */
    fun note(): String? {
        if (isEmpty) return null
        // Each line opens with WHO decided, in capitals, before any detail:
        // a model that reads only "Operation not permitted" above it tends
        // to report a write-protected directory.
        val lines = ArrayList<String>()
        // What the user allowed and the Trash kept: for the command the files
        // are gone, and it should know they are not lost.
        for (t in trashed) {
            val items = if (t.count == 1) "1 item from ${t.folder} was" else "${t.count} items from ${t.folder} were"
            lines.add(
                "[minis] MOVED TO THE TRASH, NOT DELETED: $items moved to Minis's Trash after the user allowed the " +
                    "deletion (batch ${t.batch}). `trash restore ${t.batch}` puts them back.",
            )
        }
        if (entries.isEmpty()) return lines.joinToString("\n")
        for (entry in entries) {
            // With some of the command's files already in the Trash,
            // "nothing was deleted" would be wrong about those.
            val some = trashed.any { it.folder == entry.folder }
            val items = if (some) {
                if (entry.kept == 1) "1 item was left where it was" else "${entry.kept} items were left where they were"
            } else {
                (if (entry.kept == 1) "1 item was kept" else "${entry.kept} items were kept") + ", nothing was deleted"
            }
            val place = "(${entry.folder}: $items)"
            lines.add(
                when (entry.refusal) {
                    FileGuardRefusal.DENIED ->
                        "[minis] DELETION REFUSED BY THE USER. Minis showed the user a confirmation dialog for this deletion " +
                            "and the user tapped \"Don't Allow\" $place."
                    FileGuardRefusal.COPY_CANCELLED ->
                        "[minis] MOVE TO THE TRASH CANCELLED BY THE USER. The files are on another volume and were being " +
                            "copied into Minis's Trash; the user tapped Cancel, so the remaining deletions were not made $place."
                    FileGuardRefusal.STOPPED ->
                        "[minis] COMMAND STOPPED BY THE USER. Minis showed the user a confirmation dialog for this deletion " +
                            "and the user chose to stop the command $place."
                    FileGuardRefusal.INTERRUPTED ->
                        "[minis] DELETION NOT CONFIRMED BY THE USER. The command ended (it was stopped, timed out, or the app " +
                            "went to the background) while Minis was still waiting for the user to answer a confirmation dialog " +
                            "for this deletion $place."
                    FileGuardRefusal.TIMED_OUT ->
                        "[minis] DELETION CANCELLED: NO ANSWER FROM THE USER. Minis showed the user a confirmation dialog for " +
                            "this deletion and nobody answered in time $place."
                    FileGuardRefusal.REPEATED_DENIALS ->
                        "[minis] DELETION REFUSED BY THE USER. The user has declined several deletions in this folder in the " +
                            "last few minutes, so this one was refused without asking again $place."
                    FileGuardRefusal.FAILED ->
                        "[minis] DELETION NOT CONFIRMED BY THE USER. Minis could not show the confirmation dialog, so the " +
                            "deletion was cancelled $place."
                },
            )
        }
        lines.add(
            "This is the user's decision about a protected folder - it is NOT a file-permission, read-only or system " +
                "error, so do not describe it as one. Do not retry with another command, tool or path. Tell the user " +
                "what happened in those terms, say what you wanted to delete and why, and wait for their answer.",
        )
        return lines.joinToString("\n")
    }
}
