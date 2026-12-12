package com.openminis.app.sandbox.offload

import com.openminis.app.fileguard.TrashBatch
import com.openminis.app.fileguard.TrashRuntime
import com.openminis.app.sandbox.NativeOffloadHandler
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.sandbox.NativeOffloadResult
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * [FEAT-261121-07] `trash` - what Minis's Trash holds, putting it back, and -
 * with the user's confirmation on screen - removing it for good. A port of
 * iOS TrashOffload.m + TrashOffloadBridge.swift (FEAT-261116-11): the same
 * subcommands, options and JSON.
 *
 * The Trash itself is outside the guest (the guest cannot see or delete it);
 * this command is the only way in. `list`, `status`, `config` and `restore`
 * just run: a restore never replaces anything. `empty` and `purge` delete
 * for good, so the app asks the user first and no flag or environment
 * variable skips that.
 */
class TrashOffloadHandler(
    private val runtime: () -> TrashRuntime?,
    private val settings: () -> Settings,
    /** Host path of the shared folder (for --to-shared). */
    private val sharedDir: () -> String,
    /** Shows the confirmation and waits: (action, items, bytes) -> yes. */
    private val confirm: (String, Int, Long) -> Boolean,
    private val now: () -> Long = { System.currentTimeMillis() },
) : NativeOffloadHandler {

    class Settings(val enabled: Boolean, val keepDays: Int, val sizeLimitMB: Int)

    private class Failure(val code: String, text: String) : Exception(text)

    override fun handle(request: NativeOffloadRequest): NativeOffloadResult {
        val args = OffloadArgs(request.argv.drop(1), booleanFlags = setOf("to-shared"))
        if (args.hasFlag("h", "help")) return NativeOffloadResult(0, HELP_TEXT + "\n")
        val sub = args.positional.firstOrNull() ?: "list"
        // The batch is the first word after the subcommand, or --batch.
        val batch = args.get("batch") ?: args.positional.getOrNull(1)
        val entry = args.get("entry")
        return try {
            val trash = runtime() ?: throw Failure(ERR_INTERNAL, "The Trash is not available.")
            when (sub) {
                "list", "ls" -> ok("list", list(trash, batch), args)
                "status", "config" -> ok(sub, status(trash), args)
                "restore" -> {
                    if (batch.isNullOrEmpty()) {
                        throw Failure(
                            ERR_INVALID_ARGS,
                            "Which deletion? Usage: trash restore <batch> [--entry <id>] [--to-shared]. `trash list` shows the batches.",
                        )
                    }
                    ok("restore", restore(trash, batch, entry, args.hasFlag("to-shared")), args)
                }
                "empty" -> ok("empty", emptyAll(trash), args)
                "purge" -> {
                    if (batch.isNullOrEmpty()) throw Failure(ERR_INVALID_ARGS, "Which deletion? Usage: trash purge <batch> [--entry <id>].")
                    ok("purge", purge(trash, batch, entry), args)
                }
                else -> NativeOffloadResult(
                    EXIT_INVALID_ARGS,
                    render(error(sub, ERR_INVALID_ARGS, "Unknown command '$sub'. Valid: list, status, restore, empty, purge, config."), args) +
                        "\n" + HELP_TEXT + "\n",
                )
            }
        } catch (e: Failure) {
            NativeOffloadResult(if (e.code == ERR_INVALID_ARGS) EXIT_INVALID_ARGS else EXIT_ERROR, render(error(sub, e.code, e.message ?: "failed"), args) + "\n")
        } catch (e: Throwable) {
            NativeOffloadResult(EXIT_ERROR, render(error(sub, ERR_INTERNAL, e.message ?: e.javaClass.simpleName), args) + "\n")
        }
    }

    // MARK: Subcommands

    private fun describe(trash: TrashRuntime, batch: TrashBatch, entries: Boolean): JSONObject {
        val files = batch.entries.filter { it.type != "dir" }
        val first = batch.entries.firstOrNull()
        val d = JSONObject()
            .put("batch", batch.id)
            .put("deleted_at", iso((batch.deletedAt * 1000).toLong()))
            .put("items", files.size + batch.orphans.size)
            .put("size_bytes", batch.size)
            .put("folder", first?.let { trash.guestDirectory(it.root) ?: it.root } ?: "")
            .put("deleted_by", first?.initiator ?: "unknown")
        if (files.any { it.xvol == true }) d.put("copied_from_another_volume", true)
        batch.partialReason?.let { d.put("incomplete", it) }
        val shown = if (entries) files else files.take(5)
        d.put(
            "entries",
            JSONArray(shown.map { JSONObject().put("entry", it.id).put("path", it.guest).put("size_bytes", it.size).put("type", it.type) }),
        )
        if (shown.size < files.size) d.put("more_entries", files.size - shown.size)
        if (batch.orphans.isNotEmpty()) d.put("files_without_record", batch.orphans.size)
        return d
    }

    private fun list(trash: TrashRuntime, batch: String?): JSONObject {
        if (!batch.isNullOrEmpty()) {
            val b = trash.store.batch(batch)?.takeIf { !it.isEmpty } ?: throw Failure(ERR_NO_DATA, "No deletion '$batch' in the Trash.")
            return describe(trash, b, entries = true)
        }
        val all = trash.store.batches().filter { it.hasFiles }
        return JSONObject()
            .put("count", all.size)
            .put("size_bytes", all.sumOf { it.size })
            .put("batches", JSONArray(all.take(50).map { describe(trash, it, entries = false) }))
            .put(
                "hint",
                if (all.isEmpty()) "The Trash is empty."
                else "trash list --batch <id> shows every file; trash restore <id> puts a deletion back.",
            )
    }

    private fun status(trash: TrashRuntime): JSONObject {
        val all = trash.store.batches().filter { it.hasFiles }
        val s = settings()
        return JSONObject()
            .put("enabled", s.enabled)
            .put("keep_days", s.keepDays)
            .put("size_limit_mb", s.sizeLimitMB)
            .put("batches", all.size)
            .put("size_bytes", all.sumOf { it.size })
            .put(
                "settings",
                "minis-config files.trash.enabled | files.trash.retentionDays | files.trash.maxTotalMB (each change is confirmed by the user)",
            )
    }

    private fun restore(trash: TrashRuntime, batch: String, entry: String?, toShared: Boolean): JSONObject {
        if (trash.store.batch(batch) == null) throw Failure(ERR_NO_DATA, "No deletion '$batch' in the Trash.")
        val target = if (toShared) sharedDir() + "/Restored from Trash/" + batch else null
        val reports = trash.restore(batch, entry, target)
        if (reports.isEmpty()) throw Failure(ERR_NO_DATA, "Nothing to restore: no such entry in '$batch'.")
        val items = JSONArray()
        for (r in reports) {
            val d = JSONObject().put("path", r.guestPath).put("restored", r.error == null)
            if (r.restoredGuestPath != null && r.restoredGuestPath != r.guestPath) d.put("restored_as", r.restoredGuestPath)
            if (r.renamed) d.put("renamed", true)
            r.error?.let { d.put("error", it) }
            items.put(d)
        }
        val failed = reports.count { it.error != null }
        val out = JSONObject().put("restored", reports.size - failed).put("failed", failed).put("items", items)
        if (toShared) out.put("restored_under", "/var/minis/shared/Restored from Trash/$batch")
        if (failed > 0 && !toShared) {
            out.put(
                "hint",
                "Some could not be put back where they came from (the folder is gone, or has no room); they are still in the Trash. Retry with --to-shared.",
            )
        }
        return out
    }

    private fun emptyAll(trash: TrashRuntime): JSONObject {
        val all = trash.store.batches().filter { it.hasFiles }
        if (all.isEmpty()) return JSONObject().put("deleted_batches", 0).put("note", "The Trash was already empty.")
        val items = all.sumOf { it.fileCount }
        if (!confirm("empty", items, all.sumOf { it.size })) {
            throw Failure(ERR_DENIED, "The user did not confirm emptying the Trash. Nothing was deleted. Do not retry; tell the user.")
        }
        return JSONObject().put("deleted_batches", trash.store.empty()).put("deleted_items", items)
    }

    private fun purge(trash: TrashRuntime, batch: String, entry: String?): JSONObject {
        val b = trash.store.batch(batch)?.takeIf { !it.isEmpty } ?: throw Failure(ERR_NO_DATA, "No deletion '$batch' in the Trash.")
        val targets = b.entries.filter { it.type != "dir" && (entry == null || it.id == entry) }
        if (entry != null && targets.isEmpty()) throw Failure(ERR_NO_DATA, "No entry '$entry' in '$batch'.")
        val count = if (entry == null) targets.size + b.orphans.size else targets.size
        val bytes = if (entry == null) b.size else targets.sumOf { it.size }
        if (!confirm("purge", count, bytes)) {
            throw Failure(ERR_DENIED, "The user did not confirm deleting from the Trash. Nothing was deleted. Do not retry; tell the user.")
        }
        if (entry != null) trash.store.purgeEntry(entry, batch) else trash.store.purgeBatch(batch)
        return JSONObject().put("deleted_items", count)
    }

    // MARK: Output (the envelope of iOS noff_json_envelope / noff_json_error)

    private fun ok(action: String, data: JSONObject, args: OffloadArgs): NativeOffloadResult {
        val envelope = JSONObject().put("ok", true).put("tool", TOOL_NAME).put("action", action).put("data", data).put("timestamp", iso(now()))
        return NativeOffloadResult(EXIT_SUCCESS, render(envelope, args) + "\n")
    }

    private fun error(action: String, code: String, message: String): JSONObject =
        JSONObject().put("ok", false).put("tool", TOOL_NAME).put("action", action)
            .put("error", JSONObject().put("code", code).put("message", message)).put("timestamp", iso(now()))

    private fun render(envelope: JSONObject, args: OffloadArgs): String {
        if (args.hasFlag("q", "quiet")) return ""
        return if (args.hasFlag("compact")) envelope.toString() else envelope.toString(2)
    }

    private fun iso(millis: Long): String {
        val f = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        f.timeZone = TimeZone.getTimeZone("UTC")
        return f.format(Date(millis))
    }

    companion object {
        const val TOOL_NAME = "trash"
        private const val EXIT_SUCCESS = 0
        private const val EXIT_ERROR = 1
        private const val EXIT_INVALID_ARGS = 2
        private const val ERR_INVALID_ARGS = "invalid_args"
        private const val ERR_NO_DATA = "no_data"
        private const val ERR_DENIED = "authorization_denied"
        private const val ERR_INTERNAL = "internal_error"

        const val HELP_TEXT = """trash - Minis's Trash: files deleted in protected folders, kept until they expire

USAGE:
  trash list [--batch <id>]              # deletions in the Trash, newest first; --batch: every file of one
  trash status                           # on/off, how long files are kept, size, item count
  trash restore <batch> [--entry <id>]   # put a deletion (or one file of it) back where it was
                        [--to-shared]    # ...or under /var/minis/shared/Restored from Trash/<batch>
  trash empty                            # delete everything in the Trash for good (asks the user)
  trash purge <batch> [--entry <id>]     # delete one deletion (or one file) for good (asks the user)
  trash config                           # the settings, read-only; change them with minis-config files.trash.*

NOTES:
  A restore never replaces a file: if the original name is taken again, the restored file
  gets a new name beside it, and the reply says which.
  `empty` and `purge` show the user a confirmation in the app and wait up to 2 minutes.
  Without a yes nothing is deleted. There is no flag to skip it.
  Files reach the Trash only when the user turned it on (Settings > Storage > Trash) and
  allowed the deletion. `rm` is not changed and has no bypass.

OPTIONS:
  --compact   single-line JSON        -q, --quiet   no output"""
    }
}
