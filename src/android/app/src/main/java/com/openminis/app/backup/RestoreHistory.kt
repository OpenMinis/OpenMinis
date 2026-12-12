package com.openminis.app.backup

import android.content.Context
import com.openminis.app.logging.AppLogger
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import java.io.File

/**
 * [FIX-261116-B-Android] What each restore did, kept on disk whether or not
 * the app's log capture is on.
 *
 * A restore's outcome used to live on the completion screen and in the app
 * log only. The screen is gone once dismissed and the log is off by default,
 * so "the Soul and my sub agents did not come back" could not be answered
 * afterwards. Each run leaves one record here: every category's counts, the
 * categories the package had but the user left out, and one line per item
 * that matters by name - SOUL.md and every sub agent, with the reason when
 * one was not applied.
 *
 * Its own file beside the export history (`backup-history/restores.json`),
 * not rows in [BackupHistory]: that list is what the Backup page draws as
 * backup runs with destinations.
 */
object RestoreHistory {

    /** One named item of a restore and what happened to it. */
    @Serializable
    data class Item(
        /** `SOUL.md`, `sub agent "Reviewer"`, `data/provider_config.json` ... */
        val name: String,
        /** restored / updated / kept / skipped / unreadable / absent / failed. */
        val outcome: String,
        val reason: String? = null,
    )

    @Serializable
    data class Category(
        val key: String,
        val imported: Int = 0,
        val updated: Int = 0,
        val skipped: Int = 0,
        val unreadable: Int = 0,
        val filesWritten: Int = 0,
        val missingBlobs: Int = 0,
        val rejectedPaths: Int = 0,
        val writeFailures: Int = 0,
        val failed: String? = null,
        val items: List<Item> = emptyList(),
        val warnings: List<String> = emptyList(),
    )

    @Serializable
    data class Record(
        val at: Long,
        val backupId: String,
        val backupCreatedAt: String? = null,
        val sourcePlatform: String? = null,
        val durationMillis: Long = 0,
        val categories: List<Category> = emptyList(),
        /** In the package, not restored because the user (or caller) left them out. */
        val notSelected: List<String> = emptyList(),
        /** Set when the run ended in an error before finishing. */
        val error: String? = null,
    )

    /** Enough to look back over a device move and a few retries. */
    const val MAX_RECORDS = 20
    private const val TAG = "Restore"
    private const val DIR = "backup-history"
    private const val FILE = "restores.json"
    private val lock = Any()

    fun file(context: Context): File = File(File(context.filesDir, DIR), FILE)

    /** Newest first. An unreadable file reads as no history. */
    fun records(context: Context): List<Record> = synchronized(lock) { read(file(context)) }

    /** Adds [record] at the front. Never throws: a restore must not fail on its own bookkeeping. */
    fun append(context: Context, record: Record) {
        synchronized(lock) {
            runCatching {
                val target = file(context)
                target.parentFile?.mkdirs()
                val next = merged(read(target), record)
                val tmp = File(target.parentFile, "$FILE.tmp")
                tmp.writeText(BackupFormat.json.encodeToString(ListSerializer(Record.serializer()), next))
                if (!tmp.renameTo(target)) {
                    target.writeText(tmp.readText())
                    tmp.delete()
                }
            }.onFailure { AppLogger.warning(TAG, "[Restore] could not write the restore record: ${it.message}") }
        }
    }

    /** [record] first, then the older ones, cut at [MAX_RECORDS]. */
    internal fun merged(existing: List<Record>, record: Record): List<Record> =
        (listOf(record) + existing).take(MAX_RECORDS)

    private fun read(file: File): List<Record> {
        if (!file.isFile) return emptyList()
        return runCatching {
            BackupFormat.json.decodeFromString(ListSerializer(Record.serializer()), file.readText())
        }.getOrElse { emptyList() }
    }

    /** The record of a finished (or failed) run. Pure. */
    internal fun recordOf(
        report: BackupImporter.Report,
        packageCategories: Collection<String>,
        selected: Collection<String>,
        at: Long,
        error: String? = null,
    ): Record = Record(
        at = at,
        backupId = report.backupId,
        backupCreatedAt = report.createdAt,
        sourcePlatform = report.sourcePlatform,
        durationMillis = report.durationMillis,
        categories = report.categories.map { c ->
            Category(
                key = c.category,
                imported = c.imported,
                updated = c.updated,
                skipped = c.skipped,
                unreadable = c.unreadable,
                filesWritten = c.filesWritten,
                missingBlobs = c.missingBlobs,
                rejectedPaths = c.rejectedPaths,
                writeFailures = c.writeFailures,
                failed = c.failed,
                items = c.items.toList(),
                warnings = c.warnings.toList(),
            )
        },
        notSelected = packageCategories.filter { it !in selected }.sorted(),
        error = error,
    )

    /** One line per item, for the app log (when it is on) and logcat. */
    internal fun lines(record: Record): List<String> = buildList {
        if (record.notSelected.isNotEmpty()) {
            add("[Restore] in the package but not selected: ${record.notSelected.joinToString(", ")}")
        }
        for (c in record.categories) for (i in c.items) {
            add("[Restore] ${c.key}: ${i.name} - ${i.outcome}" + (i.reason?.let { " ($it)" } ?: ""))
        }
    }
}
