package com.openminis.app.sandbox.offload

import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.file.AccessDeniedException
import java.nio.file.FileAlreadyExistsException
import java.nio.file.FileSystemException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.PosixFileAttributes
import java.nio.file.attribute.PosixFilePermission
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/**
 * [FEAT-261124-05] `minis-sessions-cli files`: read another chat's per-session
 * folders (workspace / attachments / offloads / browser) and copy files out of
 * them into the caller's own writable areas. Android port of iOS
 * `SessionFilesAccess.swift` (FEAT-261124-01): same arguments, JSON fields,
 * error codes and hint wording, so an agent uses one vocabulary everywhere.
 *
 * Everything here is plain Kotlin + java.nio - no Room, no Context, no PRoot -
 * so the whole command (path rules, error codes, hints, copying) is run by
 * SessionsCliFilesTest against temporary directories. [SessionsOffloadHandler]
 * supplies the environment (the target session's directory, the shell's
 * working directory, where the caller's writable folders are on the host).
 *
 * Rules:
 *  - The target session is only read. Paths are LOGICAL ("workspace/a/b.txt");
 *    "..", ".", empty segments and absolute paths are refused, and every path
 *    is resolved to its real path and must stay inside its root, so a symbolic
 *    link cannot lead out of it (into the app's private files, /proc, a
 *    sibling root, another session).
 *  - No host path ever reaches the output: entries, errors and hints carry
 *    logical paths (target session) or guest paths (caller). Exception text
 *    from the file system is reduced to its reason for the same purpose.
 *  - The caller is an LLM agent, so every failure carries a stable error_code,
 *    a message that echoes what was passed, and a hint with a command that can
 *    be run as is.
 */
internal object SessionFilesAccess {

    val roots = listOf("workspace", "attachments", "offloads", "browser")
    val actions = listOf("ls", "cat", "cp", "stat")
    const val catDefaultLimit = 50_000
    const val catMaxLimit = 200_000

    /** Larger files are not decoded for `cat` (they are read whole to count characters); `cp` has no limit. */
    const val catMaxFileBytes = 16 * 1024 * 1024
    const val lsRecursiveCap = 2_000

    /** Entries shown inside an error (parent folder listing, folder preview). */
    const val sampleCap = 20
    const val suggestionCap = 5

    const val usage = "minis-sessions-cli files --id <session_id> <action> ...  actions: " +
        "ls [<path>] [--recursive] | cat <path> [--offset N] [--limit N] | " +
        "cp <path> [<dest>] [--recursive] [--force] | stat <path>   " +
        "(<path> starts with workspace/ attachments/ offloads/ or browser/)"

    enum class Code(val wire: String, val isUsage: Boolean) {
        SESSION_NOT_FOUND("SESSION_NOT_FOUND", false),
        ROOT_NOT_ALLOWED("ROOT_NOT_ALLOWED", true),
        PATH_NOT_FOUND("PATH_NOT_FOUND", false),
        PATH_ESCAPES_ROOT("PATH_ESCAPES_ROOT", true),
        NOT_A_FILE("NOT_A_FILE", false),
        IS_A_DIRECTORY("IS_A_DIRECTORY", false),
        BINARY_FILE("BINARY_FILE", false),
        DEST_EXISTS("DEST_EXISTS", false),
        DEST_NOT_WRITABLE("DEST_NOT_WRITABLE", false),
        LIMIT_EXCEEDED("LIMIT_EXCEEDED", true),
        MISSING_ARGUMENT("MISSING_ARGUMENT", true),
        UNKNOWN_ACTION("UNKNOWN_ACTION", true),
        IO_ERROR("IO_ERROR", false),
    }

    class Failure(
        val code: Code,
        override val message: String,
        val hint: String,
        val extra: Map<String, Any?> = emptyMap(),
    ) : Exception(message) {
        /**
         * The `error` object of the JSON envelope. `code` keeps the shape of
         * every other minis CLI error; `error_code` is the same value under
         * the name the files contract documents.
         */
        val errorObject: Map<String, Any?>
            get() = LinkedHashMap(extra).apply {
                put("code", code.wire)
                put("error_code", code.wire)
                put("message", message)
                put("hint", hint)
            }
    }

    /** A folder the caller may write into: its guest path and where it is on the host. */
    data class DestRoot(val guest: String, val host: String)

    data class Request(
        val sessionId: String,
        val action: String? = null,
        val path: String? = null,
        /** Guest form (absolute or relative to the shell's cwd); null = the cwd. */
        val dest: String? = null,
        val recursive: Boolean = false,
        val force: Boolean = false,
        val offsetRaw: String? = null,
        val limitRaw: String? = null,
        /** Extra positionals the action does not take. */
        val extraArgs: List<String> = emptyList(),
    )

    data class Environment(
        /** The target session's directory (holding workspace/ attachments/ ...); null when there is no such session. */
        val sessionDir: File? = null,
        /** Every known session id - only used to suggest ids when not found. */
        val knownSessionIds: List<String> = emptyList(),
        /** The guest working directory of the shell that ran the command. */
        val guestCwd: String? = null,
        /** Where `cp` may write. */
        val destRoots: List<DestRoot> = emptyList(),
    )

    sealed class Outcome {
        data class Ok(val data: Map<String, Any?>) : Outcome()
        data class Err(val failure: Failure) : Outcome()
    }

    // ── Entry point ───────────────────────────────────────────────────────

    fun run(req: Request, env: Environment): Outcome = try {
        Outcome.Ok(perform(req, env))
    } catch (f: Failure) {
        Outcome.Err(f)
    } catch (_: Exception) {
        // The exception text may name a host path; it is not passed on.
        Outcome.Err(
            Failure(
                Code.IO_ERROR, "files failed unexpectedly.",
                "Retry once; if it fails again, check the path with: " + command(req.sessionId, "ls"),
            ),
        )
    }

    private class Ctx(val sid: String, val sessionDir: File)

    private fun perform(req: Request, env: Environment): Map<String, Any?> {
        val sid = req.sessionId
        if (sid.isEmpty()) {
            throw Failure(
                Code.MISSING_ARGUMENT,
                "files needs --id <session_id>: the session whose files to read.",
                "Find the id with `minis-sessions-cli list` (or `search --keywords <words>`), then run: " +
                    "minis-sessions-cli files --id <session_id> ls   Usage: $usage",
                mapOf("usage" to usage),
            )
        }
        val action = req.action
        if (action.isNullOrEmpty()) {
            throw Failure(
                Code.MISSING_ARGUMENT,
                "files needs an action after --id $sid: one of ls, cat, cp, stat.",
                "Start with: ${command(sid, "ls")}   Usage: $usage",
                mapOf("usage" to usage, "actions" to actions),
            )
        }
        if (action !in actions) {
            throw Failure(
                Code.UNKNOWN_ACTION,
                "Unknown files action '$action'. Valid actions: ls, cat, cp, stat.",
                "Usage: $usage   Example: ${command(sid, "ls workspace")}",
                mapOf("usage" to usage, "actions" to actions),
            )
        }
        val sessionDir = env.sessionDir ?: throw sessionNotFound(sid, env.knownSessionIds)
        val ctx = Ctx(sid, sessionDir)
        req.extraArgs.firstOrNull()?.let { extra ->
            val example = req.path?.let {
                ", e.g. " + command(sid, "$action ${quote((listOf(it) + req.extraArgs).joinToString(" "))}")
            }.orEmpty()
            throw Failure(
                Code.MISSING_ARGUMENT,
                "files $action got an unexpected extra argument '$extra'.",
                "Quote paths that contain spaces$example. Usage: $usage",
                mapOf("usage" to usage),
            )
        }
        return when (action) {
            "ls" -> ls(ctx, req.path, req.recursive)
            "stat" -> stat(ctx, required(req.path, "stat", sid))
            "cat" -> cat(ctx, required(req.path, "cat", sid), req.offsetRaw, req.limitRaw)
            else -> cp(ctx, required(req.path, "cp", sid), req.dest, req.recursive, req.force, env)
        }
    }

    private fun required(path: String?, action: String, sid: String): String {
        if (!path.isNullOrEmpty()) return path
        throw Failure(
            Code.MISSING_ARGUMENT,
            "files $action needs a path, e.g. workspace/notes.txt.",
            "List what the session has first: ${command(sid, "ls workspace --recursive")}   Usage: $usage",
            mapOf("usage" to usage),
        )
    }

    // ── Session id ────────────────────────────────────────────────────────

    fun sessionNotFound(sid: String, known: List<String>): Failure {
        val needle = sid.lowercase()
        val matches = if (needle.isEmpty()) emptyList()
        else known.filter { it.lowercase().startsWith(needle) }.sorted().take(suggestionCap)
        var hint = "Find the id with `minis-sessions-cli list` or `minis-sessions-cli search --keywords <words>`, then run: " +
            "minis-sessions-cli files --id <session_id> ls"
        matches.firstOrNull()?.let { first ->
            hint = "'$sid' looks like the start of an id. Did you mean: ${matches.joinToString(", ")}? Run: " +
                command(first, "ls")
        }
        return Failure(
            Code.SESSION_NOT_FOUND, "No session with id '$sid'.", hint,
            mapOf("session_id" to sid, "matching_ids" to matches),
        )
    }

    // ── Logical paths ─────────────────────────────────────────────────────

    data class Logical(val root: String, /** Segments under the root (empty = the root itself). */ val segments: List<String>) {
        val path: String get() = if (segments.isEmpty()) root else root + "/" + segments.joinToString("/")
    }

    /** Parses a logical path, refusing anything that is not `<root>[/<segment>...]` with plain segments. */
    fun parseLogical(raw: String, sid: String, action: String): Logical {
        val allowed = roots.joinToString(" ") { "$it/" }
        if (raw.startsWith("/")) {
            val suggestion = suggestLogical(raw)
            throw Failure(
                Code.PATH_ESCAPES_ROOT,
                "'$raw' is an absolute path; files takes paths relative to the other session's folders ($allowed).",
                suggestion?.let { "Write it as a logical path: ${command(sid, "$action ${quote(it)}")}" }
                    ?: "Start the path with one of $allowed, e.g. ${command(sid, "ls workspace")}",
                if (suggestion != null) mapOf("suggested_path" to suggestion, "allowed_roots" to roots)
                else mapOf("allowed_roots" to roots),
            )
        }
        val trimmed = raw.removeSuffix("/")
        val parts = trimmed.split("/")
        if (parts.any { it.isEmpty() || it == "." || it == ".." }) {
            val suggestion = lexicalNormalize(parts)?.takeIf { it.first() in roots }?.joinToString("/")
            throw Failure(
                Code.PATH_ESCAPES_ROOT,
                "'$raw' contains '..', '.' or an empty segment; files only takes plain paths inside $allowed.",
                suggestion?.let { "Use the plain form: ${command(sid, "$action ${quote(it)}")}" }
                    ?: "Paths cannot leave the session's folders. Browse them with: ${command(sid, "ls workspace")}",
                if (suggestion != null) mapOf("suggested_path" to suggestion, "allowed_roots" to roots)
                else mapOf("allowed_roots" to roots),
            )
        }
        val root = parts.first()
        if (root !in roots) {
            val guess = "workspace/$trimmed"
            throw Failure(
                Code.ROOT_NOT_ALLOWED,
                "'$root' is not a folder files can read. Allowed roots: $allowed.",
                "Start the path with one of $allowed; if the file is in the workspace: " +
                    command(sid, "$action ${quote(guess)}") + "   To see what exists: " + command(sid, "ls"),
                mapOf("allowed_roots" to roots, "suggested_path" to guess),
            )
        }
        return Logical(root, parts.drop(1))
    }

    /** Lexically resolves "." / ".." / empty segments; null when ".." climbs above the first segment. */
    fun lexicalNormalize(parts: List<String>): List<String>? {
        val out = ArrayList<String>()
        for (p in parts) {
            if (p.isEmpty() || p == ".") continue
            if (p == "..") {
                if (out.size <= 1) return null
                out.removeAt(out.size - 1)
            } else {
                out.add(p)
            }
        }
        return out.takeIf { it.isNotEmpty() }
    }

    /** "/var/minis/workspace/a" or "/workspace/a" -> "workspace/a". */
    fun suggestLogical(raw: String): String? {
        val s = raw.removePrefix("/var/minis/").trimStart('/')
        val n = lexicalNormalize(s.split("/")) ?: return null
        return if (n.first() in roots) n.joinToString("/") else null
    }

    // ── Resolution inside the target session ──────────────────────────────

    class Resolved(
        val logical: Logical,
        /** The real path of the item - only used for I/O, never printed. */
        val real: Path,
        val isDirectory: Boolean,
        val isRegular: Boolean,
        /** The last component itself is a symbolic link (inside the root). */
        val isSymlink: Boolean,
        val attrs: BasicFileAttributes,
    )

    private fun rootFile(ctx: Ctx, root: String) = File(ctx.sessionDir, root)

    private fun existingRoots(ctx: Ctx): List<String> = roots.filter { rootFile(ctx, it).isDirectory }

    internal fun resolve(logical: Logical, sid: String, sessionDir: File, action: String): Resolved =
        resolve(logical, Ctx(sid, sessionDir), action)

    private fun resolve(logical: Logical, ctx: Ctx, action: String): Resolved {
        val rootPath = rootFile(ctx, logical.root).toPath()
        val rootReal = realPath(rootPath)?.takeIf { Files.isDirectory(it) } ?: run {
            val present = existingRoots(ctx)
            throw Failure(
                Code.PATH_NOT_FOUND,
                "Session ${ctx.sid} has no ${logical.root}/ folder (nothing was saved there).",
                if (present.isEmpty()) "This session has no files in any of ${roots.joinToString(" ") { "$it/" }}."
                else "Folders it does have: ${present.joinToString(" ") { "$it/" }}. Try: ${command(ctx.sid, "ls ${present[0]} --recursive")}",
                mapOf("path" to logical.path, "existing_roots" to present),
            )
        }
        val candidate = childPath(rootPath, logical.segments)
        if (!Files.exists(candidate, LinkOption.NOFOLLOW_LINKS)) throw notFound(logical, ctx, rootPath, rootReal, action)
        val leafIsLink = Files.isSymbolicLink(candidate)
        val real = realPath(candidate) ?: throw Failure(
            Code.PATH_NOT_FOUND,
            "'${logical.path}' is a symbolic link whose target does not exist.",
            "List the folder to pick another file: ${command(ctx.sid, "ls ${quote(parentLogical(logical))}")}",
            mapOf("path" to logical.path),
        )
        if (!isInside(real, rootReal)) {
            // [FIX-261125-01] List the folder that holds the first link going
            // out, not the path's parent: when the link is higher up (e.g.
            // workspace/out_link/file) the parent goes through it too, and the
            // hint was refused again with the same error.
            val outAt = (1..logical.segments.size).firstOrNull { k ->
                realPath(childPath(rootPath, logical.segments.take(k)))?.let { !isInside(it, rootReal) } == true
            } ?: logical.segments.size
            val listable = Logical(logical.root, logical.segments.take(maxOf(outAt - 1, 0))).path
            throw Failure(
                Code.PATH_ESCAPES_ROOT,
                "'${logical.path}' leads outside ${logical.root}/ through a symbolic link; only files inside the session's ${logical.root}/ folder can be read.",
                "Pick a regular file instead; links that leave the folder are refused. List the folder: " +
                    command(ctx.sid, "ls ${quote(listable)}"),
                mapOf("path" to logical.path, "allowed_roots" to roots),
            )
        }
        val attrs = attributes(real, follow = true) ?: throw notFound(logical, ctx, rootPath, rootReal, action)
        return Resolved(logical, real, attrs.isDirectory, attrs.isRegularFile, leafIsLink, attrs)
    }

    private fun parentLogical(l: Logical): String =
        if (l.segments.isEmpty()) l.root else Logical(l.root, l.segments.dropLast(1)).path

    /** PATH_NOT_FOUND with the entries of the deepest folder that does exist and the names closest to the missing one. */
    private fun notFound(logical: Logical, ctx: Ctx, rootPath: Path, rootReal: Path, action: String): Failure {
        var depth = logical.segments.size - 1
        var parentReal: Path? = null
        while (depth >= 0) {
            val r = realPath(childPath(rootPath, logical.segments.take(depth)))
            if (r != null && isInside(r, rootReal) && Files.isDirectory(r)) { parentReal = r; break }
            depth--
        }
        val parent = Logical(logical.root, logical.segments.take(maxOf(depth, 0)))
        val missing = if (depth >= 0 && depth < logical.segments.size) logical.segments[depth] else logical.segments.lastOrNull().orEmpty()
        val names = parentReal?.let { names(it) }.orEmpty()
        val close = closest(missing, names).map { Logical(parent.root, parent.segments + it).path }
        val sample = names.take(sampleCap).map { Logical(parent.root, parent.segments + it).path }
        var hint = "Check what exists with: ${command(ctx.sid, "ls ${quote(parent.path)}")}"
        close.firstOrNull()?.let { best ->
            hint = "Did you mean ${close.joinToString(", ")}? Try: ${command(ctx.sid, "$action ${quote(best)}")}   or list the folder: ${command(ctx.sid, "ls ${quote(parent.path)}")}"
        }
        return Failure(
            Code.PATH_NOT_FOUND,
            "'${logical.path}' does not exist in session ${ctx.sid}.",
            hint,
            mapOf(
                "path" to logical.path, "parent" to parent.path, "parent_entries" to sample,
                "parent_entry_count" to names.size, "closest" to close,
            ),
        )
    }

    /** Up to [suggestionCap] names close to [name]: same prefix either way, containment, or a small edit distance (case-insensitive). */
    fun closest(name: String, names: List<String>): List<String> {
        val n = name.lowercase()
        if (n.isEmpty()) return emptyList()
        val budget = maxOf(2, n.length / 4)
        val scored = ArrayList<Pair<String, Int>>()
        for (candidate in names) {
            val c = candidate.lowercase()
            if (c == n) { scored.add(candidate to 0); continue }
            if (c.startsWith(n) || n.startsWith(c) || (n.length >= 3 && c.contains(n))) { scored.add(candidate to 1); continue }
            val d = editDistance(n, c, budget)
            if (d <= budget) scored.add(candidate to 1 + d)
        }
        return scored.sortedWith(compareBy({ it.second }, { it.first })).take(suggestionCap).map { it.first }
    }

    fun editDistance(a: String, b: String, cap: Int): Int {
        if (kotlin.math.abs(a.length - b.length) > cap) return cap + 1
        if (a.isEmpty()) return b.length
        var prev = IntArray(b.length + 1) { it }
        for (i in 1..a.length) {
            val cur = IntArray(b.length + 1)
            cur[0] = i
            for (j in 1..b.length) {
                cur[j] = minOf(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1)
            }
            prev = cur
        }
        return prev[b.length]
    }

    // ── ls ────────────────────────────────────────────────────────────────

    private fun ls(ctx: Ctx, path: String?, recursive: Boolean): Map<String, Any?> {
        if (path.isNullOrEmpty()) {
            val present = existingRoots(ctx)
            val entries = roots.map { mapOf("name" to "$it/", "path" to it, "type" to "directory", "exists" to (it in present)) }
            val next = if (present.isEmpty()) listOf("This session has no files yet.") else present.map { command(ctx.sid, "ls $it") }
            return linkedMapOf(
                "session_id" to ctx.sid, "path" to "", "entries" to entries, "count" to entries.size,
                "truncated" to false, "next" to next,
            )
        }
        val logical = parseLogical(path, ctx.sid, "ls")
        val r = resolve(logical, ctx, "ls")
        val rootReal = realPath(rootFile(ctx, logical.root).toPath()) ?: r.real
        if (!r.isDirectory) {
            val entry = describe(logical.segments.lastOrNull() ?: logical.root, logical.path, r.real, rootReal, logical.root)
            return linkedMapOf(
                "session_id" to ctx.sid, "path" to logical.path, "entries" to listOf(entry), "count" to 1,
                "truncated" to false, "next" to nextForFile(ctx, logical.path),
            )
        }
        val entries = ArrayList<Map<String, Any?>>()
        var truncated = false
        fun walk(dirReal: Path, dirLogical: Logical) {
            for (name in names(dirReal)) {
                if (recursive && entries.size >= lsRecursiveCap) { truncated = true; return }
                val childLogical = Logical(dirLogical.root, dirLogical.segments + name)
                val childReal = dirReal.resolve(name)
                val e = describe(name, childLogical.path, childReal, rootReal, logical.root)
                entries.add(e)
                // A symbolic link is listed, never entered.
                if (recursive && e["type"] == "directory") walk(childReal, childLogical)
                if (truncated) return
            }
        }
        walk(r.real, logical)
        val next = ArrayList<String>()
        val firstFile = entries.firstOrNull { it["type"] == "file" }
        val firstDir = entries.firstOrNull { it["type"] == "directory" }
        when {
            firstFile != null -> next.addAll(nextForFile(ctx, firstFile["path"] as String))
            firstDir != null -> next.add(command(ctx.sid, "ls ${quote(firstDir["path"] as String)}"))
            entries.isEmpty() -> next.add("The folder is empty.")
        }
        if (truncated) {
            next.add(
                0,
                "Listing stopped at $lsRecursiveCap entries; list a subfolder instead, e.g. " +
                    command(ctx.sid, "ls ${quote(logical.path)}/<subfolder> --recursive"),
            )
        }
        return linkedMapOf(
            "session_id" to ctx.sid, "path" to logical.path, "recursive" to recursive, "entries" to entries,
            "count" to entries.size, "truncated" to truncated, "next" to next,
        )
    }

    /**
     * [FIX-261126-08] What to run to copy a file out, with its destination.
     * A bare `cp <path>` copies into the shell's working directory, and the
     * agent's shell starts in /root (PersistentShell / FreshProcessShell
     * `-w /root`), which is not a destination: the printed command failed with
     * DEST_NOT_WRITABLE unless the agent had cd'd somewhere writable first.
     */
    private fun copyHint(ctx: Ctx, logicalPath: String): String =
        command(ctx.sid, "cp ${quote(logicalPath)} $COPY_HINT_DEST")

    private fun nextForFile(ctx: Ctx, logicalPath: String): List<String> = listOf(
        command(ctx.sid, "cat ${quote(logicalPath)}"), copyHint(ctx, logicalPath),
        command(ctx.sid, "stat ${quote(logicalPath)}"),
    )

    /**
     * One entry of `ls`. A symbolic link is not followed for its type; its
     * target is shown only as a logical path inside the same root.
     */
    private fun describe(name: String, logical: String, real: Path, rootReal: Path, root: String): Map<String, Any?> {
        val e = linkedMapOf<String, Any?>("name" to name, "path" to logical)
        val lst = attributes(real, follow = false) ?: run { e["type"] = "unknown"; return e }
        when {
            lst.isSymbolicLink -> {
                e["type"] = "symlink"
                val target = realPath(real)
                if (target == null) {
                    e["broken"] = true
                } else if (isInside(target, rootReal)) {
                    val rel = rootReal.relativize(target).joinToString("/") { it.toString() }
                    e["target"] = if (rel.isEmpty()) root else "$root/$rel"
                    attributes(target, follow = true)?.let { e["target_type"] = if (it.isDirectory) "directory" else "file" }
                } else {
                    e["escapes_root"] = true
                }
            }
            lst.isDirectory -> e["type"] = "directory"
            lst.isRegularFile -> { e["type"] = "file"; e["size"] = lst.size() }
            else -> e["type"] = "other"
        }
        e["modified"] = isoDate(lst.lastModifiedTime().toMillis())
        return e
    }

    // ── stat ──────────────────────────────────────────────────────────────

    private fun stat(ctx: Ctx, path: String): Map<String, Any?> {
        val logical = parseLogical(path, ctx.sid, "stat")
        val r = resolve(logical, ctx, "stat")
        val d = linkedMapOf<String, Any?>(
            "session_id" to ctx.sid, "path" to logical.path,
            "type" to if (r.isDirectory) "directory" else if (r.isRegular) "file" else "other",
            "size" to r.attrs.size(),
            "modified" to isoDate(r.attrs.lastModifiedTime().toMillis()),
            "created" to isoDate(r.attrs.creationTime().toMillis()),
            "mode" to mode(r.real),
            "is_symlink" to r.isSymlink,
        )
        if (r.isDirectory) {
            d["entry_count"] = names(r.real).size
            d["next"] = listOf(command(ctx.sid, "ls ${quote(logical.path)}"))
        } else if (!r.isRegular) {
            // [FIX-261125-01] A device, socket or pipe: cat and cp refuse it
            // (NOT_A_FILE), so it is neither called text nor offered to them.
            d["next"] = listOf(command(ctx.sid, "ls ${quote(parentLogical(logical))}"))
        } else {
            val kind = binaryKind(r.real)
            if (kind != null) {
                d["content"] = "binary"
                d["content_type"] = kind
                d["next"] = listOf(copyHint(ctx, logical.path))
            } else {
                d["content"] = "text"
                d["next"] = nextForFile(ctx, logical.path)
            }
        }
        return d
    }

    // ── cat ───────────────────────────────────────────────────────────────

    private fun cat(ctx: Ctx, path: String, offsetRaw: String?, limitRaw: String?): Map<String, Any?> {
        val logical = parseLogical(path, ctx.sid, "cat")
        val offset = number(offsetRaw, "--offset", 0, Long.MAX_VALUE, 0, ctx, logical.path)
        val limit = number(limitRaw, "--limit", 1, catMaxLimit.toLong(), catDefaultLimit.toLong(), ctx, logical.path).toInt()
        val r = resolve(logical, ctx, "cat")
        if (r.isDirectory) {
            val names = names(r.real)
            val sample = names.take(sampleCap).map { Logical(logical.root, logical.segments + it).path }
            throw Failure(
                Code.IS_A_DIRECTORY,
                "'${logical.path}' is a folder, not a file.",
                "List it instead: ${command(ctx.sid, "ls ${quote(logical.path)}")}" +
                    (sample.firstOrNull()?.let { "   then read a file, e.g. ${command(ctx.sid, "cat ${quote(it)}")}" }.orEmpty()),
                mapOf("path" to logical.path, "entries" to sample, "entry_count" to names.size),
            )
        }
        if (!r.isRegular) {
            throw Failure(
                Code.NOT_A_FILE,
                "'${logical.path}' is not a regular file (a device, socket or pipe).",
                "Pick a regular file: ${command(ctx.sid, "ls ${quote(parentLogical(logical))}")}",
                mapOf("path" to logical.path),
            )
        }
        val size = r.attrs.size()
        binaryKind(r.real)?.let { throw binaryFailure(ctx, logical, size, it) }
        if (size > catMaxFileBytes) {
            throw Failure(
                Code.LIMIT_EXCEEDED,
                "'${logical.path}' is $size bytes; cat reads files up to $catMaxFileBytes bytes.",
                "Copy it into your own workspace and read parts with head/tail/sed: " +
                    command(ctx.sid, "cp ${quote(logical.path)} /var/minis/workspace/"),
                mapOf("path" to logical.path, "size" to size, "max_bytes" to catMaxFileBytes),
            )
        }
        val data = try {
            // One byte past the cap, so a file that grew after the size check is still refused.
            Files.newInputStream(r.real).use { readUpTo(it, catMaxFileBytes + 1) }
        } catch (_: IOException) {
            throw Failure(
                Code.IO_ERROR, "'${logical.path}' could not be read.",
                "Check it with: ${command(ctx.sid, "stat ${quote(logical.path)}")}",
                mapOf("path" to logical.path),
            )
        }
        if (data.size > catMaxFileBytes) {
            throw Failure(
                Code.LIMIT_EXCEEDED,
                "'${logical.path}' is more than $catMaxFileBytes bytes; cat reads files up to $catMaxFileBytes bytes.",
                "Copy it into your own workspace and read parts with head/tail/sed: " +
                    command(ctx.sid, "cp ${quote(logical.path)} /var/minis/workspace/"),
                mapOf("path" to logical.path, "max_bytes" to catMaxFileBytes),
            )
        }
        val text = (if (data.contains(0)) null else decodeUtf8(data))
            ?: throw binaryFailure(ctx, logical, size, sniff(data.copyOf(minOf(64, data.size))) ?: "binary (not UTF-8 text)")
        // Characters are Unicode code points, so a cut never splits a surrogate pair.
        val total = text.codePointCount(0, text.length)
        if (offset > 0 && offset >= total) {
            throw Failure(
                Code.LIMIT_EXCEEDED,
                "--offset $offset is past the end of '${logical.path}' ($total characters).",
                "Read from the start: ${command(ctx.sid, "cat ${quote(logical.path)}")}",
                mapOf("path" to logical.path, "total_chars" to total),
            )
        }
        val start = text.offsetByCodePoints(0, offset.toInt())
        val returned = minOf(limit, total - offset.toInt())
        val end = text.offsetByCodePoints(start, returned)
        val nextOffset = offset.toInt() + returned
        val truncated = nextOffset < total
        val d = linkedMapOf<String, Any?>(
            "session_id" to ctx.sid, "path" to logical.path, "content" to text.substring(start, end),
            "offset" to offset.toInt(), "returned_chars" to returned, "total_chars" to total,
            "size_bytes" to size, "truncated" to truncated,
        )
        if (truncated) {
            d["next_offset"] = nextOffset
            // [FIX-261125-01] Only the command: an agent runs data.next as it
            // is, and a leading sentence made the shell fail ("Returned: not
            // found"). returned_chars / total_chars already say how much is left.
            d["next"] = listOf(
                command(
                    ctx.sid,
                    "cat ${quote(logical.path)} --offset $nextOffset" + (if (limit != catDefaultLimit) " --limit $limit" else ""),
                ),
            )
        } else {
            d["next"] = listOf(copyHint(ctx, logical.path))
        }
        return d
    }

    private fun binaryFailure(ctx: Ctx, logical: Logical, size: Long, kind: String) = Failure(
        Code.BINARY_FILE,
        "'${logical.path}' is binary ($kind, $size bytes); cat only prints UTF-8 text.",
        "Copy it to your workspace instead: ${copyHint(ctx, logical.path)}",
        mapOf("path" to logical.path, "size" to size, "content_type" to kind),
    )

    private fun number(raw: String?, name: String, lo: Long, hi: Long, fallback: Long, ctx: Ctx, path: String): Long {
        if (raw == null) return fallback
        val v = raw.trim().toLongOrNull() ?: throw Failure(
            Code.MISSING_ARGUMENT,
            "$name needs a whole number, got '$raw'.",
            "Example: ${command(ctx.sid, "cat ${quote(path)} $name ${if (name == "--limit") catDefaultLimit else 0}")}",
            mapOf("usage" to usage),
        )
        if (v < lo || v > hi) {
            val fixed = if (v < lo) lo else hi
            throw Failure(
                Code.LIMIT_EXCEEDED,
                "$name $v is out of range ($lo…${if (hi == Long.MAX_VALUE) "end of file" else hi.toString()}).",
                "Use: ${command(ctx.sid, "cat ${quote(path)} $name $fixed")}" +
                    (if (name == "--limit") "; read further parts with --offset." else ""),
                mapOf("min" to lo, "max" to if (hi == Long.MAX_VALUE) null else hi),
            )
        }
        return v
    }

    /**
     * null when the file looks like text; otherwise a short description.
     * Reads at most the first 8 KB (NUL check + magic numbers); the full
     * UTF-8 check is done by `cat` itself.
     */
    fun binaryKind(path: Path): String? {
        val head = try {
            Files.newInputStream(path).use { readUpTo(it, 8192) }
        } catch (_: IOException) {
            return null
        }
        sniff(head.copyOf(minOf(64, head.size)))?.let { return it }
        if (head.contains(0)) return "binary (contains NUL bytes)"
        if (decodeUtf8(head) == null) {
            // A split multi-byte sequence at the 8 KB cut is still text.
            for (drop in 1..3) {
                if (drop > head.size) break
                if (decodeUtf8(head.copyOf(head.size - drop)) != null) return null
            }
            return "binary (not UTF-8 text)"
        }
        return null
    }

    fun sniff(head: ByteArray): String? {
        fun starts(sig: ByteArray, at: Int = 0): Boolean =
            head.size >= at + sig.size && sig.indices.all { head[at + it] == sig[it] }
        fun b(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }
        fun s(text: String) = text.toByteArray(Charsets.US_ASCII)
        return when {
            starts(b(0x89, 0x50, 0x4E, 0x47)) -> "image/png"
            starts(b(0xFF, 0xD8, 0xFF)) -> "image/jpeg"
            starts(s("GIF8")) -> "image/gif"
            starts(s("%PDF")) -> "application/pdf"
            starts(b(0x50, 0x4B, 0x03, 0x04)) -> "application/zip"
            starts(s("SQLite format 3")) -> "application/x-sqlite3"
            starts(s("ftyp"), 4) -> "video/mp4 or image/heic (ISO media)"
            starts(s("RIFF")) -> "audio/wav or image/webp (RIFF)"
            starts(s("ID3")) -> "audio/mpeg"
            starts(b(0x1F, 0x8B)) -> "application/gzip"
            starts(b(0x7F, 0x45, 0x4C, 0x46)) -> "application/x-elf"
            starts(b(0xCF, 0xFA, 0xED, 0xFE)) || starts(b(0xCA, 0xFE, 0xBA, 0xBE)) -> "application/x-mach-binary"
            starts(s("bplist00")) -> "application/x-bplist"
            else -> null
        }
    }

    // ── cp ────────────────────────────────────────────────────────────────

    private fun cp(ctx: Ctx, path: String, dest: String?, recursive: Boolean, force: Boolean, env: Environment): Map<String, Any?> {
        val logical = parseLogical(path, ctx.sid, "cp")
        val src = resolve(logical, ctx, "cp")
        val srcName = logical.segments.lastOrNull() ?: logical.root
        if (src.isDirectory && !recursive) {
            throw Failure(
                Code.IS_A_DIRECTORY,
                "'${logical.path}' is a folder; copying a folder needs --recursive.",
                "Run: ${command(ctx.sid, "cp ${quote(logical.path)}${dest?.let { " " + quote(it) }.orEmpty()} --recursive")}",
                mapOf("path" to logical.path),
            )
        }
        if (!src.isDirectory && !src.isRegular) {
            throw Failure(
                Code.NOT_A_FILE,
                "'${logical.path}' is not a regular file (a device, socket or pipe) and cannot be copied.",
                "Pick a regular file: ${command(ctx.sid, "ls ${quote(parentLogical(logical))}")}",
                mapOf("path" to logical.path),
            )
        }

        // Where to: the guest path the caller means, then the host folder it is in.
        val writable = env.destRoots.map { it.guest }
        val fallbackDest = (env.destRoots.firstOrNull { it.guest == "/var/minis/workspace" } ?: env.destRoots.firstOrNull())
            ?.let { it.guest + "/" + srcName }
        val recursiveSuffix = if (src.isDirectory) " --recursive" else ""
        fun notWritable(message: String, extra: Map<String, Any?> = emptyMap()) = Failure(
            Code.DEST_NOT_WRITABLE, message,
            "Copy into one of: ${writable.joinToString(" ")}. " +
                (fallbackDest?.let { "For example: " + command(ctx.sid, "cp ${quote(logical.path)} ${quote(it)}$recursiveSuffix") }.orEmpty()),
            LinkedHashMap(extra).apply { put("writable_areas", writable) },
        )
        val given = dest?.takeIf { it.isNotEmpty() }
        val rawGuestDest = if (given != null && given.startsWith("/")) {
            given
        } else {
            val cwd = env.guestCwd?.takeIf { it.startsWith("/") }
                ?: throw notWritable("The shell's working directory is unknown, so a destination is needed.")
            if (given == null) cwd else if (cwd == "/") "/$given" else "$cwd/$given"
        }
        val wantsDir = given?.endsWith("/") ?: true
        val guestDest = normalizeGuest(rawGuestDest) ?: throw notWritable("'${given ?: rawGuestDest}' climbs above /.")
        val root = env.destRoots.filter { guestDest == it.guest || guestDest.startsWith(it.guest + "/") }
            .maxByOrNull { it.guest.length }
            ?: throw notWritable("'$guestDest' is not in a folder you can write to.", mapOf("destination" to guestDest))
        var hostDest = root.host + guestDest.substring(root.guest.length)
        var guestFinal = guestDest
        val destFile = File(hostDest)
        if (destFile.isDirectory) {
            hostDest += "/$srcName"
            guestFinal = (if (guestDest == "/") "" else guestDest) + "/" + srcName
        } else if (!destFile.exists() && wantsDir) {
            throw notWritable(
                "The folder '$guestDest' does not exist.",
                mapOf("destination" to guestDest, "create_with" to "mkdir -p ${quote(guestDest)}"),
            )
        }
        val parentGuest = guestFinal.substringBeforeLast('/').ifEmpty { "/" }
        val rootReal = realPath(Paths.get(root.host))
            ?: throw notWritable("'${root.guest}' is not available right now.", mapOf("destination" to guestFinal))
        val parentReal = File(hostDest).parentFile?.toPath()?.let { realPath(it) }?.takeIf { Files.isDirectory(it) }
            ?: throw notWritable(
                "The folder '$parentGuest' does not exist.",
                mapOf("destination" to guestFinal, "create_with" to "mkdir -p ${quote(parentGuest)}"),
            )
        if (!isInside(parentReal, rootReal)) {
            throw notWritable("'$guestFinal' leads outside ${root.guest} through a symbolic link.", mapOf("destination" to guestFinal))
        }
        val finalHost = parentReal.resolve(File(hostDest).name)
        if (finalHost == src.real || isInside(finalHost, src.real)) {
            throw notWritable("'$guestFinal' is the source itself or inside it.", mapOf("destination" to guestFinal))
        }

        val finalAttrs = attributes(finalHost, follow = false)
        val finalExists = finalAttrs != null
        val finalIsDir = finalAttrs?.isDirectory == true
        if (finalExists) {
            val kindMismatch = src.isDirectory != finalIsDir
            if (!force || kindMismatch) {
                val alt = altName(guestFinal)
                throw Failure(
                    Code.DEST_EXISTS,
                    "'$guestFinal' already exists" +
                        (if (kindMismatch) " and is a ${if (finalIsDir) "folder" else "file"}, so --force cannot replace it."
                        else "; files never overwrites without --force."),
                    (if (kindMismatch) "" else "Overwrite with: " + command(ctx.sid, "cp ${quote(logical.path)} ${quote(guestDest)}$recursiveSuffix --force") + "   or ") +
                        "copy under another name: " + command(ctx.sid, "cp ${quote(logical.path)} ${quote(alt)}$recursiveSuffix"),
                    mapOf("destination" to guestFinal),
                )
            }
        }

        val stats = CopyStats()
        if (src.isDirectory) {
            copyTree(src.real, finalHost, force, stats, guestFinal, ctx, logical.path)
        } else {
            copyFile(src.real, finalHost, force, guestFinal, ctx, logical.path)
            stats.files = 1
            stats.bytes = src.attrs.size()
        }
        val d = linkedMapOf<String, Any?>(
            "session_id" to ctx.sid, "source" to logical.path, "destination" to guestFinal,
            "type" to if (src.isDirectory) "directory" else "file",
            "files_copied" to stats.files, "bytes" to stats.bytes, "overwritten" to finalExists,
        )
        if (src.isDirectory) {
            d["directories_created"] = stats.dirs
            d["skipped_symlinks"] = stats.skippedLinks
            d["skipped_other"] = stats.skippedOther
            d["next"] = listOf("ls ${quote(guestFinal)}")
        } else {
            d["next"] = listOf("cat ${quote(guestFinal)}")
        }
        return d
    }

    class CopyStats {
        var files = 0
        var dirs = 0
        var bytes = 0L
        var skippedLinks = 0
        var skippedOther = 0
    }

    /**
     * A streamed copy - never the whole file in memory (java.nio has no
     * reflink; Files.copy transfers in the kernel or in blocks). Without
     * [force] the destination is created exclusively (fails if it appeared
     * meanwhile); with it, the copy goes to a temporary name beside the
     * destination and is renamed over it.
     */
    private fun copyFile(src: Path, dst: Path, force: Boolean, guestFinal: String, ctx: Ctx, srcLogical: String) {
        if (!force) {
            try {
                Files.copy(src, dst)
            } catch (_: FileAlreadyExistsException) {
                throw Failure(
                    Code.DEST_EXISTS, "'$guestFinal' already exists.",
                    "Add --force to overwrite, or pass another destination.",
                    mapOf("destination" to guestFinal),
                )
            } catch (e: IOException) {
                throw ioFailure(e, guestFinal, ctx, src, srcLogical)
            }
            return
        }
        val tmp = dst.resolveSibling(".minis-cp-" + UUID.randomUUID())
        try {
            Files.copy(src, tmp)
            try {
                Files.move(tmp, dst, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                Files.move(tmp, dst, StandardCopyOption.REPLACE_EXISTING)
            }
        } catch (e: IOException) {
            runCatching { Files.deleteIfExists(tmp) }
            throw ioFailure(e, guestFinal, ctx, src, srcLogical)
        }
    }

    /**
     * Copies a folder without following symbolic links (they are skipped: a
     * link copied as is could point into another session or out of the
     * sandbox). With [force], existing folders are merged into and existing
     * files replaced; nothing at the destination is deleted.
     */
    private fun copyTree(src: Path, dst: Path, force: Boolean, stats: CopyStats, guestFinal: String, ctx: Ctx, srcLogical: String) {
        val existing = attributes(dst, follow = false)
        if (existing != null) {
            if (!existing.isDirectory || !force) {
                throw Failure(
                    Code.DEST_EXISTS, "'$guestFinal' already exists.",
                    "Add --force to merge into it, or pass another destination.",
                    mapOf("destination" to guestFinal),
                )
            }
        } else {
            try {
                Files.createDirectory(dst)
            } catch (e: IOException) {
                throw ioFailure(e, guestFinal, ctx, src, srcLogical)
            }
            stats.dirs++
        }
        val names = src.toFile().list()?.sorted()
            ?: throw ioFailure(AccessDeniedException(src.toString()), guestFinal, ctx, src, srcLogical)
        for (name in names) {
            val s = src.resolve(name)
            val d = dst.resolve(name)
            val g = "$guestFinal/$name"
            val st = attributes(s, follow = false) ?: continue
            when {
                st.isSymbolicLink -> stats.skippedLinks++
                st.isDirectory -> copyTree(s, d, force, stats, g, ctx, "$srcLogical/$name")
                st.isRegularFile -> {
                    if (attributes(d, follow = false)?.isDirectory == true) {
                        stats.skippedOther++
                    } else {
                        copyFile(s, d, force, g, ctx, "$srcLogical/$name")
                        stats.files++
                        stats.bytes += st.size()
                    }
                }
                else -> stats.skippedOther++
            }
        }
    }

    /**
     * Only the reason of a file-system error is passed on: its message names the host path.
     * [FIX-261125-01] A failure on the SOURCE (an unreadable file in the other
     * session) is IO_ERROR naming that logical path; it used to come out as
     * DEST_NOT_WRITABLE for a destination that was fine, with a hint to copy
     * into the very folder that had been given.
     */
    private fun ioFailure(e: IOException, guestFinal: String, ctx: Ctx, src: Path, srcLogical: String): Failure {
        val reason = (e as? FileSystemException)?.reason?.takeIf { it.isNotBlank() }
            ?: if (e is AccessDeniedException) "Permission denied" else "I/O error"
        val onSource = (e as? FileSystemException)?.file == src.toString() || !Files.isReadable(src)
        if (onSource) {
            return Failure(
                Code.IO_ERROR, "'$srcLogical' could not be read: $reason.",
                "Check it with: ${command(ctx.sid, "stat ${quote(srcLogical)}")}",
                mapOf("path" to srcLogical, "destination" to guestFinal),
            )
        }
        val denied = e is AccessDeniedException || reason.contains("Permission denied", true) ||
            reason.contains("Read-only file system", true) || reason.contains("Operation not permitted", true)
        if (denied) {
            return Failure(
                Code.DEST_NOT_WRITABLE, "Cannot write '$guestFinal': $reason.",
                "Copy into your own workspace instead, e.g. /var/minis/workspace/.",
                mapOf("destination" to guestFinal),
            )
        }
        return Failure(
            Code.IO_ERROR, "Copying to '$guestFinal' failed: $reason.",
            if (reason.contains("No space left", true)) "The device is out of space; free some and retry."
            else "Retry once; if it fails again, copy a smaller part.",
            mapOf("destination" to guestFinal),
        )
    }

    /** "/a/b/report.txt" -> "/a/b/report-copy.txt". */
    private fun altName(guest: String): String {
        val dir = guest.substringBeforeLast('/')
        val last = guest.substringAfterLast('/')
        val dot = last.lastIndexOf('.')
        val name = if (dot <= 0) "$last-copy" else last.substring(0, dot) + "-copy" + last.substring(dot)
        return "$dir/$name"
    }

    // ── Helpers ───────────────────────────────────────────────────────────

    /** "/a/./b/../c" -> "/a/c"; null when ".." climbs above "/". */
    fun normalizeGuest(p: String): String? {
        val out = ArrayList<String>()
        for (part in p.split("/")) {
            if (part.isEmpty() || part == ".") continue
            if (part == "..") {
                if (out.isEmpty()) return null
                out.removeAt(out.size - 1)
            } else {
                out.add(part)
            }
        }
        return "/" + out.joinToString("/")
    }

    /** [FIX-261126-08] Where a printed copy command puts the file. */
    const val COPY_HINT_DEST = "/var/minis/workspace/"

    fun command(sid: String, rest: String): String = "minis-sessions-cli files --id ${quote(sid)} $rest"

    private const val PLAIN = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@+,="

    /** Shell-quotes [s] unless it is made of plain characters only. */
    fun quote(s: String): String {
        if (s.isNotEmpty() && s.all { it in PLAIN }) return s
        return "'" + s.replace("'", "'\\''") + "'"
    }

    /** The path with every symbolic link resolved; null when it does not exist (or a link in it is broken). */
    internal fun realPath(p: Path): Path? = try {
        p.toRealPath()
    } catch (_: IOException) {
        null
    } catch (_: SecurityException) {
        null
    }

    internal fun isInside(path: Path, root: Path): Boolean = path == root || path.startsWith(root)

    /** [root] plus plain segments, joined as text so no segment is ever interpreted. */
    private fun childPath(root: Path, segments: List<String>): Path =
        if (segments.isEmpty()) root else Paths.get(root.toString(), *segments.toTypedArray())

    private fun attributes(p: Path, follow: Boolean): BasicFileAttributes? = try {
        if (follow) Files.readAttributes(p, BasicFileAttributes::class.java)
        else Files.readAttributes(p, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
    } catch (_: IOException) {
        null
    } catch (_: SecurityException) {
        null
    }

    private fun names(dir: Path): List<String> = dir.toFile().list()?.sorted().orEmpty()

    /** Permission bits as four octal digits ("0644"); "" where the file system has none. */
    private fun mode(p: Path): String = try {
        val perms = Files.readAttributes(p, PosixFileAttributes::class.java).permissions()
        var bits = 0
        for (perm in perms) {
            bits = bits or when (perm) {
                PosixFilePermission.OWNER_READ -> 0x100
                PosixFilePermission.OWNER_WRITE -> 0x80
                PosixFilePermission.OWNER_EXECUTE -> 0x40
                PosixFilePermission.GROUP_READ -> 0x20
                PosixFilePermission.GROUP_WRITE -> 0x10
                PosixFilePermission.GROUP_EXECUTE -> 0x8
                PosixFilePermission.OTHERS_READ -> 0x4
                PosixFilePermission.OTHERS_WRITE -> 0x2
                PosixFilePermission.OTHERS_EXECUTE -> 0x1
                else -> 0
            }
        }
        String.format(Locale.US, "%04o", bits)
    } catch (_: Exception) {
        ""
    }

    private fun readUpTo(input: java.io.InputStream, max: Int): ByteArray {
        val buf = java.io.ByteArrayOutputStream()
        val chunk = ByteArray(8192)
        var left = max
        while (left > 0) {
            val n = input.read(chunk, 0, minOf(chunk.size, left))
            if (n < 0) break
            buf.write(chunk, 0, n)
            left -= n
        }
        return buf.toByteArray()
    }

    private fun ByteArray.contains(value: Int): Boolean = any { it == value.toByte() }

    private fun decodeUtf8(bytes: ByteArray): String? = try {
        Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes)).toString()
    } catch (_: CharacterCodingException) {
        null
    }

    private fun isoDate(millis: Long): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date(millis))
}
