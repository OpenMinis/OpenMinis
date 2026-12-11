package com.openminis.app.backup

import android.content.Context
import androidx.room.withTransaction
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.CompactMarkerEntity
import com.openminis.app.data.db.FolderEntity
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.backup.BackupRecordMapper.bool
import com.openminis.app.backup.BackupRecordMapper.int
import com.openminis.app.backup.BackupRecordMapper.millis
import com.openminis.app.backup.BackupRecordMapper.str
import com.openminis.app.backup.BackupRecordMapper.unwrapNested
import com.openminis.app.logging.AppLogger
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

/**
 * Restores a `.minisbak` package on Android (docs/backup-restore-design.md §8),
 * mirroring `src/ios/Agent/Backup/BackupImporter.swift`.
 *
 * Scope: **Merge mode** (§8.2's default) — match by id, newer `updatedAt` wins.
 * Replace / Skip-existing are stage 5.
 *
 * Flow (§8.1): read manifest → downgrade guard → unlock → integrity →
 * per-category import → report. A category that throws is reported as failed
 * and the rest continue, per §8.3's transaction boundary: a restore that got
 * five of six categories in is meaningfully different from one that got none.
 */
class BackupImporter(
    private val context: Context,
    private val db: AppDatabase,
) {

    data class Options(
        /** null = every category present in the package. */
        val categories: Set<BackupCategory>? = null,
        /**
         * Skip the integrity pass. Diagnostics only — a normal restore must
         * verify, or a truncated package is applied half-way before anything
         * notices.
         */
        val skipIntegrityCheck: Boolean = false,
        /** Required when the package declares `encryption`; ignored otherwise. */
        val passphrase: String? = null,
    )

    data class CategoryReport(
        val category: String,
        var imported: Int = 0,
        var updated: Int = 0,
        var skipped: Int = 0,
        var unreadable: Int = 0,
        var filesWritten: Int = 0,
        var bytesWritten: Long = 0,
        var sizeSkippedInPackage: Int = 0,
        var notDownloadedInPackage: Int = 0,
        var missingBlobs: Int = 0,
        var rejectedPaths: Int = 0,
        /**
         * Providers only: credentials actually WRITTEN to this device, and
         * credentials that were in the package but KEPT because a value already
         * existed locally. These drive the restore-complete credentials message
         * (iOS parity, fix 93cad55ae): restored>0 → "restored N"; else kept>0 →
         * "existing kept"; else → "no keys in package".
         */
        var credentialsRestored: Int = 0,
        var credentialsKept: Int = 0,
        var failed: String? = null,
        /**
         * [T-b01-restore-counts] How many of the manifest's declared items this
         * category accounted for, when that is not simply imported + updated:
         * providers counts every instance it decoded, including the ones
         * already up to date. null = use imported + updated.
         */
        var declaredAccounted: Int? = null,
        /**
         * Sentences for the restore report's notices (they join
         * [Report.warnings]), e.g. why a file did not decode.
         */
        val warnings: MutableList<String> = mutableListOf(),
    )

    /**
     * [T-android-restore-progress-counts] Which category is being written, and
     * how far into it we are.
     *
     * [done] counts records handled so far; [total] is what the manifest said
     * the category holds, or null when it did not say. Both are needed for an
     * honest "chats 1200/2350" — a bare running count on a long category tells
     * the user it is moving but not whether it is nearly finished.
     *
     * The category is passed as the raw key rather than a formatted sentence so
     * the UI can localise it; the importer has no business writing user-facing
     * English.
     */
    data class Progress(
        val categoryKey: String,
        val done: Int = 0,
        val total: Int? = null,
    )

    data class Report(
        val backupId: String,
        val createdAt: String?,
        val sourcePlatform: String?,
        val categories: MutableList<CategoryReport> = mutableListOf(),
        var integrityChecked: Int = 0,
        var integrityFailed: List<String> = emptyList(),
        var wasEncrypted: Boolean = false,
        val warnings: MutableList<String> = mutableListOf(),
        var durationMillis: Long = 0,
    ) {
        val totalImported: Int get() = categories.sumOf { it.imported }
        val totalUpdated: Int get() = categories.sumOf { it.updated }
        val totalSkipped: Int get() = categories.sumOf { it.skipped }
        val totalMissingBlobs: Int get() = categories.sumOf { it.missingBlobs }
    }

    /**
     * Restore from an already-extracted package directory.
     *
     * Serialised process-wide with export: two concurrent restores share
     * mutable destinations (the same session directories, the same provider
     * config), so overlapping them corrupts state no rollback can describe
     * (iOS review I3).
     */
    suspend fun import(
        packageRoot: File,
        options: Options = Options(),
        onProgress: ((String) -> Unit)? = null,
        onCount: ((Progress) -> Unit)? = null,
    ): Report = activityLock.withLock {
        importBody(packageRoot, options, onProgress, onCount)
    }

    private suspend fun importBody(
        extractedRoot: File,
        options: Options,
        onProgress: ((String) -> Unit)?,
        onCount: ((Progress) -> Unit)?,
    ): Report {
        val started = System.currentTimeMillis()
        // iOS zips through NSFileCoordinator, which wraps the tree in an outer
        // folder, so the real root may be one level down.
        val root = BackupZip.packageRoot(extractedRoot)
        val reader = BackupPackageReader(root)
        val manifest = reader.readManifest()

        val report = Report(
            backupId = manifest.backupId,
            createdAt = manifest.createdAt.takeIf { it.isNotEmpty() },
            sourcePlatform = manifest.app.platform,
        )

        // Downgrade guard before anything else: a manifest with its
        // `encryption` block stripped would otherwise make every category read
        // zero records and report success on an empty restore.
        reader.assertNoUndeclaredEncryption(manifest)

        var keys: BackupCrypto.Keys? = null
        if (manifest.encryption != null) {
            val passphrase = options.passphrase
            if (passphrase.isNullOrEmpty()) {
                throw BackupException("This backup is encrypted. Enter its passphrase to restore.")
            }
            onProgress?.invoke("Checking passphrase…")
            // unlock() verifies the verifier AND the manifest MAC before any
            // payload is touched.
            keys = reader.unlock(passphrase, manifest)
            report.wasEncrypted = true
        }

        try {
            if (!options.skipIntegrityCheck) {
                onProgress?.invoke(context.getString(com.openminis.app.R.string.restore_progress_verifying))
                val failures = reader.verifyIntegrity(manifest)
                report.integrityChecked = manifest.integrity.size
                report.integrityFailed = failures
                if (failures.isNotEmpty()) {
                    throw BackupException(
                        "Integrity check failed for ${failures.size} file(s): " +
                            failures.take(3).joinToString(", ")
                    )
                }
            }

            // Decrypt every member up front. Done as one pass rather than
            // lazily per category so a wrong-key failure surfaces before any
            // data has been written to the device.
            val work = if (keys != null) {
                onProgress?.invoke(context.getString(com.openminis.app.R.string.restore_progress_decrypting))
                decryptMembers(root, keys)
            } else {
                root
            }

            val fileIndex = readFileIndex(work)
            val wanted = options.categories
                ?: manifest.categories.keys.mapNotNull(BackupCategory::fromKey).toSet()

            // Order matters: chats writes sessions before the messages that
            // reference them.
            for (category in ORDER.filter { it in wanted }.sortedBy { if (it == BackupCategory.SCHEDULED_TASKS) 1 else 0 }) {
                // [T-restore-cancel-propagation] Stop between categories: most
                // importers below never check for cancellation themselves.
                coroutineContext.ensureActive()
                // [T-restore-progress-localized] The line is shown verbatim on the
                // restore button: the category's localized name, not its wire key
                // ("shared_files"), and no English literal (port of iOS f587513fc).
                onProgress?.invoke(
                    context.getString(
                        com.openminis.app.R.string.backup_restoring_category,
                        context.getString(com.openminis.app.ui.settings.backup.categoryNameRes(category)),
                    ),
                )
                // The manifest's own count for this category — what the button
                // needs for the "/ total" half. Absent on an older package, in
                // which case the UI shows a bare running count.
                val total = manifest.categories[category.key]?.entries?.takeIf { it > 0 }
                onCount?.invoke(Progress(category.key, 0, total))
                val report0: (Int) -> Unit = { done ->
                    onCount?.invoke(Progress(category.key, done, total))
                }
                val categoryReport = try {
                    when (category) {
                        BackupCategory.CHATS -> importChats(work, fileIndex, report0)
                        BackupCategory.MESSAGE_SUMMARY -> importMessageSummary(work, fileIndex)
                        BackupCategory.SHARED_FILES -> importSharedFiles(work, fileIndex)
                        BackupCategory.SKILLS -> importSkills(work, fileIndex)
                        BackupCategory.MEMORY -> importMemory(work)
                        BackupCategory.MCP_SERVERS -> importMcpServers(work)
                        BackupCategory.PROVIDERS -> importProviders(work)
                        BackupCategory.ENVIRONMENT_VARIABLES -> importEnvironmentVariables(work)
                        BackupCategory.SCHEDULED_TASKS -> importScheduledTasks(work)
                        else -> null
                    }
                } catch (e: kotlinx.coroutines.CancellationException) {
                    // [T-restore-cancel-propagation] CancellationException IS an
                    // Exception: the generic clause below swallowed the Stop thrown
                    // by importChats' ensureActive(), reported chats as "failed"
                    // and went on restoring every remaining category.
                    throw e
                } catch (e: Exception) {
                    AppLogger.error(TAG, "[Restore] category ${category.key} failed: ${e.message}")
                    CategoryReport(category.key, failed = e.message ?: e.toString())
                }
                categoryReport?.let {
                    report.categories.add(it)
                    report.warnings.addAll(it.warnings)
                    // [T-android-restore-logging] Per-category outcome, on
                    // disk. The summary below only reports totals, so a
                    // category that wrote 500 of 2350 records read exactly like
                    // one that wrote everything — and the numbers that say
                    // WHICH ("skipped", "unreadable") lived only on the
                    // completion screen, which is gone the moment it is
                    // dismissed. Diagnosing the real restore meant grepping a
                    // 2.65 GB package to infer what the importer had already
                    // counted.
                    val declared = total?.toString() ?: "?"
                    AppLogger.info(
                        TAG,
                        "[Restore] ${it.category}: imported=${it.imported} " +
                            "updated=${it.updated} skipped=${it.skipped} " +
                            "unreadable=${it.unreadable} declared=$declared " +
                            "files=${it.filesWritten} missingBlobs=${it.missingBlobs}" +
                            (it.failed?.let { f -> " FAILED=$f" } ?: "")
                    )
                    // A category that wrote materially less than the manifest
                    // promised is the signal that matters, and it is easy to
                    // miss inside a line of counters.
                    shortfallWarning(it, total)?.let { line -> AppLogger.warning(TAG, line) }
                }
            }

            if (BackupCategory.SCHEDULED_TASKS in wanted) {
                // Run only after provider-group rewrites and every record import;
                // enabled rows then arm against the final restored state.
                com.openminis.app.scheduled.ScheduledTaskManager(context).rescheduleAll()
            }

            if (report.totalMissingBlobs > 0) {
                // Surfaced rather than buried: the user must be told their
                // package was incomplete while they still have the source
                // device to re-export from.
                report.warnings.add(
                    "${report.totalMissingBlobs} file(s) were listed in the backup but their " +
                        "content was missing from the package."
                )
            }
            report.durationMillis = System.currentTimeMillis() - started
            AppLogger.info(
                TAG,
                "[Restore] done id=${manifest.backupId} imported=${report.totalImported} " +
                    "updated=${report.totalUpdated} skipped=${report.totalSkipped} " +
                    "in ${report.durationMillis}ms"
            )
            return report
        } finally {
            keys?.destroy()
        }
    }

    // MARK: - Chats

    private suspend fun importChats(
        root: File,
        fileIndex: List<BackupFileIndexEntry>,
        // Called as messages land. Chats is the only category long enough for
        // the count to matter — the rest finish before a number could be read.
        onCount: ((Int) -> Unit)? = null,
    ): CategoryReport {
        val report = CategoryReport(BackupCategory.CHATS.key)
        val dao = db.chatDao()
        val dataDir = File(root, "data")

        // Folders first: sessions carry a folderId, so applying folders
        // beforehand means the reference resolves immediately.
        readJsonl(dataDir, "folders") { rec ->
            val f = rec.obj ?: return@readJsonl
            val id = f.str("id") ?: return@readJsonl
            when (val d = BackupRecordMapper.folder(f, dao.getFolder(id))) {
                is BackupRecordMapper.Decoded.Apply -> {
                    dao.insertFolder(d.entity)
                    if (d.isNew) report.imported += 1 else report.updated += 1
                }
                is BackupRecordMapper.Decoded.Stale -> report.skipped += 1
                BackupRecordMapper.Decoded.Unreadable -> Unit
            }
        }

        // Sessions before messages — a message row needs its parent to exist,
        // and the schema enforces it with a foreign key.
        val restoredSessionIds = mutableSetOf<String>()
        // [T-android-restore-cancel-empty-sessions] Sessions THIS run newly
        // inserted (Decoded.Apply with isNew) — never ones that already
        // existed locally, which a cancel must not touch even if empty.
        val newlyInsertedSessionIds = mutableListOf<String>()
        // [XSessionDiag] Restore wall clock, sampled once rather than per row —
        // the comparison below only needs "roughly now", and calling
        // currentTimeMillis() inside a loop over thousands of records would be
        // needless work in the hot import path.
        val nowMs = System.currentTimeMillis()
        // [T-android-restore-logging] Raw record counts, independent of the
        // report's imported/updated split: a session can be counted "skipped"
        // (locally newer) and still be a legitimate parent, so the report alone
        // cannot answer "is every session in the package present in the DB?" —
        // which is exactly the question a message-loss investigation asks.
        var sessionsSeen = 0
        // [T-android-restore-perf] ONE transaction for the whole loop.
        //
        // Without it every insert is its own implicit transaction, so SQLite
        // fsyncs once per row. Measured on a Pixel 4a mid-restore: 119
        // messages/s, i.e. 8.4 ms per record, which is flash commit latency
        // rather than any work this code does — the app sat at ~135% CPU with
        // the four Room IO threads each burning ~1.0 s per 10 s wall clock.
        //
        // [T-android-restore-cancel-empty-sessions] Durability: the import
        // writes straight into the LIVE database (there is no staging DB) and
        // is not resumable mid-category. Sessions and messages are SEPARATE
        // transactions, so an interruption between them does not simply leave
        // "every committed batch" behind as a consistent state: a Stop during
        // the messages loop used to leave committed sessions with rolled-back
        // messages. The cancel path below removes those; a crash (no
        // CancellationException) can still leave them until the restore is
        // re-run, which re-inserts the messages by id.
        db.withTransaction {
        readJsonl(dataDir, "sessions") { rec ->
            sessionsSeen += 1
            // [T-android-restore-ui] Same cooperative check as the messages
            // loop; sessions are fewer but individually heavier.
            if (sessionsSeen % 100 == 0) coroutineContext.ensureActive()
            val envelope = rec.obj ?: return@readJsonl
            // [T-android-restore-ios-session-nesting] iOS nests the session
            // under a "session" key, with wrapper fields like memoryEnabled as
            // its SIBLINGS; Android writes those same fields flat. Reading only
            // the flat shape made every record from an iPhone backup look like
            // it had no id, so all 2350 sessions were counted "unreadable" and
            // skipped — and because a message row needs its parent session to
            // satisfy the foreign key, every message went with them. The
            // restore then reported success having written no chats at all.
            //
            // Merge the two levels rather than picking one: inner fields win
            // (that is the record proper), outer fields fill in the wrapper.
            val s = envelope.unwrapNested("session")
            val id = s.str("id")
            if (id == null) {
                report.unreadable += 1
                return@readJsonl
            }
            // [T-message-summary] A chats section must not carry the inbox —
            // an older Android package wrote it there, and a hand-edited one
            // could try to inject it. Its own category is the only source.
            if (com.openminis.app.delivery.MessageSummarySession.isSummary(id)) {
                return@readJsonl
            }
            // Merge (§8.2): newer updatedAt wins, so an older backup never
            // silently overwrites work the user did after it was taken. A
            // locally-newer session is still a valid parent for its messages.
            val restored = when (val d = BackupRecordMapper.session(envelope, dao.getSession(id))) {
                is BackupRecordMapper.Decoded.Apply -> {
                    dao.insertSession(d.entity)
                    if (d.isNew) report.imported += 1 else report.updated += 1
                    if (d.isNew) newlyInsertedSessionIds.add(id)
                    restoredSessionIds.add(id)
                    d.entity
                }
                is BackupRecordMapper.Decoded.Stale -> {
                    report.skipped += 1
                    restoredSessionIds.add(id)
                    return@readJsonl
                }
                BackupRecordMapper.Decoded.Unreadable -> {
                    report.unreadable += 1
                    return@readJsonl
                }
            }
            val incomingUpdated = restored.updatedAt
            // [XSessionDiag] Hypothesis 1: a restored session keeps the BACKUP's
            // own updatedAt (incomingUpdated above), not the restore wall clock.
            // A session the user was using on the source device shortly before
            // exporting therefore lands looking "recently active", and auto launch
            // mode resumes it as the landing chat — see the launch/auto line in
            // AppNavigation.
            //
            // Deliberately logged ONLY for rows that would still be inside the
            // 15-minute auto-resume window at restore time: a backup can hold
            // thousands of sessions, and logging every one would be exactly the
            // high-frequency noise this diagnostic is supposed to avoid. Those
            // are also the only rows that can produce the reported symptom.
            if (nowMs - incomingUpdated < XSESSION_DIAG_AUTO_WINDOW_MS) {
                AppLogger.info(
                    TAG,
                    "[XSessionDiag] restore/session: id=${id.take(8)} " +
                        "title=${restored.title?.take(24)} " +
                        "backupUpdatedAt=$incomingUpdated restoreNow=$nowMs " +
                        "ageAtRestoreMs=${nowMs - incomingUpdated} " +
                        "(inside 15min auto-resume window -> can be auto-resumed as 'new chat')",
                )
            }
        }

        AppLogger.info(
            TAG,
            "[Restore] chats: sessions.jsonl held $sessionsSeen record(s); " +
                "${restoredSessionIds.size} usable as message parents"
        )

        }

        // [T-android-restore-cancel-empty-sessions] From here on the sessions
        // transaction has committed. A Stop anywhere below (the messages loop's
        // ensureActive(), or a later withTransaction suspension) rolls back
        // the in-flight batch only, so the sessions this run created would
        // survive as empty "No messages yet" rows. The catch at the end of
        // this block removes those before the cancellation propagates.
        try {
        // The manifest counts MESSAGES for the chats category, so this is the
        // loop whose progress the button reports.
        var seen = 0
        // Messages dropped for want of a parent row, and the distinct sessions
        // they pointed at — the ratio tells a truncated-sessions story apart
        // from a few genuinely dangling rows.
        var orphanedMessages = 0
        val orphanSessionIds = mutableSetOf<String>()
        // [T-android-restore-perf] One transaction for all messages — the
        // hottest loop in the importer (202,705 records on the measured
        // package). See the sessions loop above for the measurement.
        //
        // The cost of batching this far is WAL growth: measured at 635 MB peak
        // for a 633 MB database, since nothing can checkpoint while the
        // transaction is open. It is reclaimed on commit (799 KB afterwards)
        // and the device had 10 GB free, but a package roughly 15x this one on
        // a nearly-full device could run the partition out of space — and a
        // restore is exactly when a user has least room to spare.
        //
        // Bounding it is not as simple as chunking the loop: splitting into N
        // transactions would let a failure land with some messages written and
        // others not, which is the one thing the single transaction guarantees
        // against. So the transaction stays whole and the WAL is capped by
        // truncating it on the way out, below.
        db.withTransaction {
        readJsonl(dataDir, "messages") { rec ->
            // Every 200 records, not every one: at ~50k messages a per-record
            // StateFlow emit would post more frames than the UI can draw and
            // the counter would blur rather than inform.
            if (++seen % 200 == 0) {
                onCount?.invoke(seen)
                // [T-android-restore-ui] Cooperative cancellation. Checked on
                // the same beat as the progress emit rather than per record:
                // this loop runs 200k+ times and ensureActive() is not free,
                // while 200 records is ~0.3 s at the measured rate — well
                // inside what reads as "stopped immediately".
                //
                // Throwing here unwinds out of the enclosing withTransaction,
                // so the batch in flight rolls back whole and the database is
                // left on a record boundary, never mid-message.
                coroutineContext.ensureActive()
            }
            val m = rec.obj ?: return@readJsonl
            val message = BackupRecordMapper.message(m)
            if (message == null) {
                report.unreadable += 1
                return@readJsonl
            }
            val sessionId = message.sessionId
            // [T-message-summary] Same rule for messages: the inbox category
            // owns them.
            if (com.openminis.app.delivery.MessageSummarySession.isSummary(sessionId)) {
                report.skipped += 1
                return@readJsonl
            }
            // A message whose session was skipped as locally-newer still
            // belongs to a session that exists; one whose session is absent
            // entirely would violate the foreign key.
            //
            // [T-android-restore-perf] A set lookup, not a DB round trip.
            // This ran `dao.getSession()` for EVERY message — 202,705 queries
            // on the measured package — to answer a yes/no question whose
            // answer is already in memory: restoredSessionIds holds every
            // session inserted or confirmed present in the loop above. The
            // query was `SELECT *`, so each call also deserialised an entire
            // session row only to compare it against null.
            if (sessionId !in restoredSessionIds) {
                // [T-android-restore-logging] The single most destructive skip
                // in the importer: it silently discards a message because its
                // parent session is absent. 356 of 500 sessions restored empty
                // on a real package and this branch was where every one of
                // those messages went — with nothing on disk to say so.
                orphanedMessages += 1
                orphanSessionIds.add(sessionId)
                report.skipped += 1
                return@readJsonl
            }
            dao.insertMessage(message)
            report.imported += 1
        }
        }

        if (orphanedMessages > 0) {
            AppLogger.warning(
                TAG,
                "[Restore] chats: dropped $orphanedMessages message(s) whose parent session " +
                    "was not in the database, across ${orphanSessionIds.size} distinct " +
                    "session(s). Sample: " +
                    orphanSessionIds.take(5).joinToString(", ") { it.take(8) }
            )
        }

        // [T-android-restore-perf] Same batching for compact markers.
        db.withTransaction {
        readJsonl(dataDir, "compact_markers") { rec ->
            val c = rec.obj ?: return@readJsonl
            val marker = BackupRecordMapper.compactMarker(c) ?: return@readJsonl
            val sessionId = marker.sessionId
            // [T-android-restore-perf] Same set lookup as the messages loop.
            if (sessionId !in restoredSessionIds) {
                report.skipped += 1
                return@readJsonl
            }
            // insertCompactMarker is ABORT-on-conflict, so a re-run would throw
            // on rows that already exist. Merge must be idempotent.
            runCatching {
                dao.insertCompactMarker(marker)
                report.imported += 1
            }.onFailure { report.skipped += 1 }
        }
        }

        // [T-android-restore-preview] Rebuild each restored session's
        // `last_message` from the messages just written.
        //
        // iOS does not carry the field: of 2350 session records in a real
        // iPhone package, ZERO had `lastMessage` — Android's exporter writes
        // it, iOS's does not. The importer only ever READ it, so every session
        // restored from an iPhone landed with a null preview and the home list
        // rendered "No messages yet" over a session holding a thousand
        // messages.
        //
        // Derived, not transported: the preview is a function of the newest
        // message, so recomputing it locally is both correct for any writer
        // and immune to the two disagreeing. Uses the same extractTextPreview
        // the live chat path uses, so a tool-only turn shows its tool summary
        // rather than falling through to the same empty string.
        // [T-android-restore-perf] Batched like the loops above: this is three
        // queries and a write PER restored session, so on a package with
        // thousands of sessions it is its own multi-minute stretch of
        // one-fsync-per-row.
        db.withTransaction {
            for (sid in restoredSessionIds) {
                val parts = dao.lastMessageParts(sid) ?: continue
                val preview = ChatRepository.extractTextPreview(parts) ?: continue
                val s = dao.getSession(sid) ?: continue
                dao.updateLastMessage(sid, preview, s.updatedAt)
            }
        }
        } catch (e: kotlinx.coroutines.CancellationException) {
            // NonCancellable: the job is already cancelled, so any suspending
            // DAO call would otherwise throw immediately and skip the cleanup.
            val removed = withContext(NonCancellable) {
                deleteEmptySessions(
                    newlyInsertedSessionIds,
                    messageCount = { dao.messageCountForSession(it) },
                    delete = { dao.deleteSession(it) },
                )
            }
            AppLogger.info(
                TAG,
                "[Restore] chats: cancelled — removed ${removed.size} of " +
                    "${newlyInsertedSessionIds.size} newly-inserted session(s) left without messages"
            )
            throw e
        }

        // The session file trees. Containment root is the sessions directory:
        // a path in the index that escapes it is refused outright.
        val sessionsRoot = File(context.filesDir, "minis-sessions")
        val files = BackupRestoreFiles.restore(
            packageRoot = root,
            fileIndex = fileIndex,
            category = BackupCategory.CHATS,
            containmentRoot = sessionsRoot,
        ) { path ->
            // "chats/<sid>/<rest…>"
            val parts = path.split('/')
            if (parts.size < 3 || parts[0] != "chats") null
            else File(sessionsRoot, parts.drop(1).joinToString("/"))
        }
        applyFileResult(report, files)

        // [T-android-restore-perf] Truncate the WAL now that the big
        // transactions have committed. Measured peak was 635 MB for a 633 MB
        // database; SQLite reclaims it on its own schedule, and the categories
        // that follow are small, so without this the file can sit at its high
        // water mark for the rest of the restore. Best-effort: a failed
        // checkpoint costs disk space, never data, so it must not fail the
        // import.
        runCatching {
            db.openHelper.writableDatabase.query("PRAGMA wal_checkpoint(TRUNCATE)").use { it.moveToFirst() }
        }.onFailure {
            AppLogger.warning(TAG, "[Restore] WAL checkpoint failed: ${it.message}")
        }
        return report
    }

    /**
     * [T-message-summary] Restore the read-only inbox.
     *
     * Only messages and their report files travel; the session row is the
     * fixed reserved id and is recreated by `ensure`. Messages are merged by
     * id like chats, then `sort_order` is rebuilt from `created_at` so the
     * inbox reads in arrival order even when the package has shards or the
     * local inbox already held reports.
     *
     * The whole database pass shares [SessionSummaryInbox]'s mutex with live
     * deliveries: an append that read `MAX(sort_order)` while the restore
     * rewrites orders would otherwise create a duplicate or a gap.
     */
    private suspend fun importMessageSummary(
        root: File,
        fileIndex: List<BackupFileIndexEntry>,
    ): CategoryReport {
        val report = CategoryReport(BackupCategory.MESSAGE_SUMMARY.key)
        val dao = db.chatDao()
        val summaryId = com.openminis.app.delivery.MessageSummarySession.ID
        val dataDir = File(root, "data/message_summary")

        com.openminis.app.delivery.SessionSummaryInbox.serialized {
            com.openminis.app.delivery.MessageSummarySession.ensure(dao)
            // The inbox has no workspace; drop any directory left by an older
            // build or restore before the imported messages land.
            com.openminis.app.delivery.MessageSummarySession.removeWorkspace(context.filesDir)
            readJsonl(dataDir, "messages") { rec ->
                val m = rec.obj
                if (m == null) {
                    report.unreadable += 1
                    return@readJsonl
                }
                val parsed = BackupRecordMapper.message(m)
                if (parsed == null || parsed.role != "user") {
                    report.unreadable += 1
                    return@readJsonl
                }
                val entity = parsed.copy(sessionId = summaryId)
                val existed = dao.hasMessage(summaryId, entity.id)
                dao.insertMessage(entity)
                if (existed) report.updated += 1 else report.imported += 1
            }

            val rows = dao.loadMessages(summaryId)
                .sortedWith(compareBy({ it.createdAt }, { it.id }))
            rows.forEachIndexed { index, message ->
                if (message.sortOrder != index) {
                    dao.updateMessageSortOrder(message.id, index)
                }
            }
            rows.lastOrNull()?.let { last ->
                dao.updateLastMessage(
                    summaryId,
                    com.openminis.app.data.repository.ChatRepository
                        .extractTextPreview(last.partsJson),
                    last.createdAt,
                )
            }
        }

        val summariesRoot = File(context.filesDir, "minis-global/shared/summaries")
        val files = BackupRestoreFiles.restore(
            packageRoot = root,
            fileIndex = fileIndex,
            category = BackupCategory.MESSAGE_SUMMARY,
            containmentRoot = summariesRoot,
        ) { path ->
            val prefix = "message_summary/summaries/"
            if (!path.startsWith(prefix)) null
            else File(summariesRoot, path.removePrefix(prefix))
        }
        applyFileResult(report, files)
        return report
    }

    // MARK: - Shared files / Skills / Memory / MCP

    private fun importSharedFiles(
        root: File,
        fileIndex: List<BackupFileIndexEntry>,
    ): CategoryReport {
        val report = CategoryReport(BackupCategory.SHARED_FILES.key)
        val dest = File(context.filesDir, "minis-global/shared")
        val files = BackupRestoreFiles.restore(
            root, fileIndex, BackupCategory.SHARED_FILES, dest
        ) { path ->
            if (!path.startsWith("shared/")) null
            else File(dest, path.removePrefix("shared/"))
        }
        applyFileResult(report, files)
        // Per §3.2 no meta.db equivalent is needed here: PRoot bind-mounts this
        // directory, so the guest sees the files on the next boot.
        return report
    }

    private fun importSkills(root: File, fileIndex: List<BackupFileIndexEntry>): CategoryReport {
        val report = CategoryReport(BackupCategory.SKILLS.key)
        val dest = File(context.filesDir, "minis-global/skills")
        val files = BackupRestoreFiles.restore(root, fileIndex, BackupCategory.SKILLS, dest) { path ->
            if (!path.startsWith("skills/")) null
            else File(dest, path.removePrefix("skills/"))
        }
        applyFileResult(report, files)
        // [T-android-skill-scan-parity] Register the restored skills now, as
        // iOS does with SkillStore.reload() after its skills category. Until
        // this change Android relied on the per-send rescan to notice them.
        runCatching {
            (context.applicationContext as? com.openminis.app.MinisApp)
                ?.skillRepository?.requestReload("backup_restore", force = true)
        }
        return report
    }

    private fun importMemory(root: File): CategoryReport {
        val report = CategoryReport(BackupCategory.MEMORY.key)
        val src = File(root, "data/memory")
        if (!src.isDirectory) return report
        val dest = File(context.filesDir, "minis-global/memory").apply { mkdirs() }
        val destRoot = dest.canonicalFile
        for (file in src.walkTopDown().filter { it.isFile }) {
            val rel = file.relativeTo(src).path.replace(File.separatorChar, '/')
            val out = File(dest, rel)
            // Same containment rule as the blob path: `data/memory` names come
            // from inside the package too.
            val parent = out.parentFile?.let { it.mkdirs(); it.canonicalFile }
            if (parent == null || !(parent.path == destRoot.path ||
                    parent.path.startsWith(destRoot.path + File.separator))
            ) {
                report.rejectedPaths += 1
                continue
            }
            file.copyTo(out, overwrite = true)
            report.filesWritten += 1
            report.bytesWritten += file.length()
        }
        return report
    }

    private fun importMcpServers(root: File): CategoryReport {
        val report = CategoryReport(BackupCategory.MCP_SERVERS.key)
        val src = File(root, "data/mcp_servers.json")
        if (!src.isFile) return report
        val dest = File(context.filesDir, "minis-global/mcp-servers/servers.json")
        dest.parentFile?.mkdirs()
        src.copyTo(dest, overwrite = true)
        report.filesWritten = 1
        report.bytesWritten = src.length()
        report.imported = 1
        return report
    }

    // MARK: - Providers / thinking rules / environment variables

    private val app: com.openminis.app.MinisApp?
        get() = context.applicationContext as? com.openminis.app.MinisApp

    /**
     * Restore `data/provider_config.json` via the restore-only merge
     * ([ProviderRepository.mergeBackupProviderConfig]; the backup wins items
     * on both sides, B01), then custom thinking rules from
     * `data/thinking_rules.jsonl`, then credentials from `secrets.json`.
     * Mirrors iOS `importProviders`.
     *
     * Counting ([T-b01-restore-counts], see [BackupProviderMerge.counts]): an
     * instance is imported when new, updated when the backup really changed its
     * content (fields, model entries or a credential), skipped when the backup
     * matched it exactly; restored groups add to imported, changed or
     * same-name-merged groups to updated. credentialsRestored/Kept come from
     * the secrets restore and drive the UI's credentials message.
     */
    private suspend fun importProviders(root: File): CategoryReport {
        val report = CategoryReport(BackupCategory.PROVIDERS.key)
        val repo = app?.providerRepositoryOrNull ?: run {
            report.failed = "provider repository unavailable"
            return report
        }
        val configFile = File(root, "data/provider_config.json")
        if (!configFile.isFile) return report

        val parsed = try {
            parseProviderConfigLeniently(configFile.readText())
        } catch (e: Exception) {
            report.unreadable += 1
            // [B01 cross-platform read] The reason goes to the report too, not
            // only the log: "unreadable 1" alone left the cause to be
            // reconstructed offline.
            AppLogger.error(TAG, "[Restore] provider_config.json unreadable: ${e::class.simpleName}: ${e.message}")
            report.warnings += providerConfigWarnings(null, e)
            return report
        }
        val config = parsed.config
        // Instances the package carried but this build could not decode at all.
        // Counted individually so the report says "1 of 8 unreadable" rather
        // than failing the whole category.
        report.unreadable += parsed.droppedInstances
        report.warnings += providerConfigWarnings(parsed, null)
        if (parsed.droppedInstances > 0) {
            AppLogger.warning(
                TAG,
                "[Restore] provider_config.json: dropped ${parsed.droppedInstances} " +
                    "undecodable instance(s), kept ${config.instances.size}",
            )
        }

        val merge = repo.mergeBackupProviderConfig(config)
        // [T-backup-restore-semantics / B01] A backup group merged into a local
        // one of the same name keeps the LOCAL id; anything outside the config
        // still naming the backup's id - the chats restored just before, a
        // scheduled task - would point at a group that no longer exists.
        val groupIdRewrites = merge.groupIdRewrites
        if (groupIdRewrites.isNotEmpty()) {
            rewriteSessionGroupBindings(groupIdRewrites)
            rewriteScheduledTaskGroupBindings(groupIdRewrites)
        }
        // Every instance the package carried is accounted for: new, changed or
        // already up to date. What does not decode is `unreadable`, above.
        report.declaredAccounted = config.instances.map { it.id }.distinct().size

        // Thinking rules AFTER the instance merge, so a rule's instance exists.
        val ruleRecords = readJsonlList(File(root, "data"), "thinking_rules").mapNotNull { env ->
            env.obj?.let {
                runCatching {
                    BackupFormat.json.decodeFromJsonElement(
                        BackupThinkingRuleRecord.serializer(), it
                    )
                }.getOrNull()
            }
        }
        if (ruleRecords.isNotEmpty()) {
            val (written, skipped) = repo.restoreBackupThinkingRules(ruleRecords)
            report.imported += written
            report.skipped += skipped
        }

        // [T-android-backup-subagents] Custom sub agents from
        // data/sub_agents.jsonl: the only place an iOS package carries them.
        // After the instance merge, like iOS, because a definition's
        // modelGroupId may point at a group that merge just restored. Absent
        // in older packages; that is not an error. An Android package carries
        // them in provider_config.json as well; those merged above, so the
        // same ids come back here as "not newer" and are skipped, not doubled.
        val agents = readJsonlList(File(root, "data"), BackupSubAgentMapping.FILE_BASE).mapNotNull { env ->
            env.obj?.let {
                runCatching {
                    BackupFormat.json.decodeFromJsonElement(BackupSubAgentRecord.serializer(), it)
                }.getOrNull()?.let { r -> BackupSubAgentMapping.fromRecord(r) }
            }
        }.let { BackupProviderMerge.rewriteSubAgents(it, groupIdRewrites) }
        if (agents.isNotEmpty()) {
            val (written, skipped) = repo.restoreBackupSubAgents(agents)
            report.imported += written
            report.skipped += skipped
            AppLogger.info(TAG, "[Restore] sub agents: $written applied, $skipped skipped (local newer, unchanged or same name)")
        }

        // Credentials (secrets.json lives at the work root, already decrypted).
        val secrets = readSecrets(root)
        val credentialsWritten = mutableSetOf<String>()
        if (secrets != null) {
            var restored = 0
            var kept = 0
            for (s in secrets.providers) {
                if (repo.restoreBackupProviderSecret(s)) {
                    restored++
                    credentialsWritten += s.instanceId
                } else kept++
            }
            report.credentialsRestored = restored
            report.credentialsKept = kept
        }

        // After the credentials: a key the backup wrote over a different one
        // changes its instance as much as a new base URL does.
        merge.merge?.let { m ->
            val c = BackupProviderMerge.counts(m, config.instances.map { it.id }, credentialsWritten)
            report.imported += c.imported
            report.updated += c.updated
            report.skipped += c.skipped
            AppLogger.info(
                TAG,
                "[Restore] providers counted: instances new=${m.instancesAdded.size} " +
                    "changed=${c.updated - m.groupsChanged} upToDate=${c.skipped} " +
                    "credentialsWritten=${credentialsWritten.size} groups new=${m.groupsAdded} " +
                    "changed=${m.groupsChanged} (mergedByName=${m.groupIdRewrites.size})",
            )
        }
        return report
    }

    /** [T-backup-restore-semantics / B01] Rewrite chat bindings to merged-away groups. */
    private suspend fun rewriteSessionGroupBindings(rewrites: Map<String, String>) {
        val dao = db.chatDao()
        var n = 0
        for (from in rewrites.keys) {
            for (s in dao.sessionsWithBindingLike(from)) {
                val next = BackupProviderMerge.rewriteBindingJson(s.modelBinding, rewrites)
                if (next != null && next != s.modelBinding) {
                    dao.updateSessionBindingOnly(s.id, next)
                    n++
                }
            }
        }
        AppLogger.info(TAG, "[Restore] session bindings rewritten to merged groups: $n")
    }

    /** [T-backup-restore-semantics / B01] Same for scheduled tasks (binding + legacy modelId). */
    private fun rewriteScheduledTaskGroupBindings(rewrites: Map<String, String>) {
        val store = com.openminis.app.scheduled.ScheduledTaskStore(context)
        var n = 0
        for (t in store.all()) {
            val binding = BackupProviderMerge.rewriteBindingJson(t.modelBinding, rewrites)
            val modelId = BackupProviderMerge.rewriteLegacyModelId(t.modelId, rewrites)
            if (binding == t.modelBinding && modelId == t.modelId) continue
            store.update(t.id) { cur ->
                cur.copy(
                    modelBinding = BackupProviderMerge.rewriteBindingJson(cur.modelBinding, rewrites),
                    modelId = BackupProviderMerge.rewriteLegacyModelId(cur.modelId, rewrites),
                )
            }
            n++
        }
        AppLogger.info(TAG, "[Restore] scheduled tasks rewritten to merged groups: $n")
    }

    /**
     * Restore env-var metadata (`data/env_vars.json`) + values (from
     * `secrets.json`).
     *
     * A variable whose value is already set is kept untouched — a restore must
     * not replace a live credential with an older one. A variable that exists
     * but has NO value gets the package's value, which is the case that used
     * to be skipped and left every restored key blank. Mirrors the iOS env-var
     * restore, which gates on the value rather than the key.
     */
    private fun importEnvironmentVariables(root: File): CategoryReport {
        val report = CategoryReport(BackupCategory.ENVIRONMENT_VARIABLES.key)
        val repo = app?.let { if (it.subsystemsReady()) it.envVarRepository else null } ?: run {
            report.failed = "env-var repository unavailable"
            return report
        }
        val metaFile = File(root, "data/env_vars.json")
        if (!metaFile.isFile) return report

        val metas = try {
            BackupFormat.json.decodeFromString(
                kotlinx.serialization.builtins.ListSerializer(BackupEnvVarMeta.serializer()),
                metaFile.readText(),
            )
        } catch (e: Exception) {
            report.unreadable += 1
            return report
        }

        // Value lookup by NAME from secrets.json (base64).
        val valuesByName = readSecrets(root)?.envVars?.associate { s ->
            s.name to runCatching {
                String(android.util.Base64.decode(s.value, android.util.Base64.NO_WRAP))
            }.getOrNull()
        } ?: emptyMap()

        for (meta in metas) {
            // [T-android-restore-envvar-empty-value] Gate on whether the VALUE
            // is missing, not on whether the KEY exists.
            //
            // This used to `continue` on `isDuplicateKey(meta.key)`, which
            // meant a key that already existed never had its value written —
            // not even when the value on record was empty. Restoring a package
            // onto a device that had already been restored (or whose metadata
            // came back before its secrets) therefore produced the reported
            // state: every key present, notes and timestamps intact, and the
            // values blank. Measured on a Pixel 6 after a real restore, 11 of
            // 12 sampled variables held a zero-length value while the entries
            // themselves looked perfectly healthy in Settings — which is why
            // it read as "restore worked" until a shell command needed one.
            //
            // iOS gates on the value (`BackupSecretsImporter.swift`: iterate
            // `secrets.envVars`, write when `loadValueSync(forKey:) == nil`),
            // so it repairs exactly this case. Match that.
            val restored = valuesByName[meta.key]
            val existing = repo.entries.value.firstOrNull { it.key.equals(meta.key, ignoreCase = true) }

            if (existing != null) {
                // Key already here. Fill in a missing value; never clobber one
                // the user already has — a restore must not silently replace a
                // live credential with an older one from the package.
                val current = repo.getValue(existing.key)
                when {
                    !current.isNullOrEmpty() -> report.skipped += 1
                    restored.isNullOrEmpty() -> report.skipped += 1
                    repo.update(existing.id, existing.key, restored, existing.note) -> report.imported += 1
                    else -> report.skipped += 1
                }
                continue
            }

            // New key. A package that carries metadata but no value for it
            // cannot restore anything useful, and writing "" would create an
            // entry that LOOKS restored while being unusable — the failure
            // this whole fix is about. Count it as skipped instead.
            if (restored.isNullOrEmpty()) {
                report.skipped += 1
                continue
            }
            // [T-envvar-disable] A NEW variable takes the package's enabled state
            // (absent in older / iOS-before-the-feature packages = enabled). An
            // existing one above keeps its own: like its value, a restore never
            // overwrites what the user has on this device.
            if (repo.add(meta.key, restored, meta.note, enabled = meta.enabled)) report.imported += 1
            else report.skipped += 1
        }
        return report
    }

    /**
     * Merge portable task records by id. Do not remove local tasks absent from a
     * backup. Session references are portable IDs; if a referenced session or
     * message is absent on this install, skip the task and report why rather than
     * changing its target semantics.
     */
    private suspend fun importScheduledTasks(root: File): CategoryReport {
        val report = CategoryReport(BackupCategory.SCHEDULED_TASKS.key)
        val source = File(root, "data/scheduled_tasks.json")
        if (!source.isFile) return report // old / cross-platform packages
        val store = com.openminis.app.scheduled.ScheduledTaskStore(context)
        val manager = com.openminis.app.scheduled.ScheduledTaskManager(context)
        val arr = runCatching { org.json.JSONArray(source.readText()) }.getOrElse {
            report.unreadable += 1
            return report
        }
        val chatDao = db.chatDao()
        val existingIds = chatDao.listSessions().mapTo(mutableSetOf()) { it.id }
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i)
            if (obj == null) { report.unreadable++; continue }
            val taskResult = runCatching { com.openminis.app.scheduled.ScheduledTask.fromJson(obj) }
            val task = taskResult.getOrNull()
            if (task == null) { report.unreadable++; continue }
            val target = task.targetMode
            val referencesExist = when (target) {
                is com.openminis.app.scheduled.ScheduledTargetMode.AppendToSession,
                is com.openminis.app.scheduled.ScheduledTargetMode.ChildOfCurrent ->
                    target.sessionIdOrNull in existingIds
                is com.openminis.app.scheduled.ScheduledTargetMode.RerunMessage ->
                    target.sessionId in existingIds && chatDao.hasMessage(target.sessionId, target.messageId)
                else -> true
            }
            if (!referencesExist) {
                report.skipped++
                report.warnings += "Scheduled task '${task.label}' was skipped because its target chat or message is not available on this device."
                continue
            }
            // Model bindings remain opaque portable identifiers. Provider restore
            // runs before this category and rewrites merged-away group IDs first.
            val normalized = task
            val current = store.get(normalized.id)
            if (current != null && current.toJson().toString() == normalized.toJson().toString()) {
                report.skipped++
                continue
            }
            manager.update(normalized)
            if (current == null) report.imported++ else report.updated++
        }
        report.declaredAccounted = report.imported + report.updated + report.skipped
        return report
    }

    /** Read + decode `secrets.json` from the work root; null if absent/unreadable. */
    private fun readSecrets(root: File): BackupSecrets? {
        val f = File(root, "secrets.json")
        if (!f.isFile) return null
        return runCatching {
            BackupFormat.json.decodeFromString(BackupSecrets.serializer(), f.readText())
        }.getOrNull()
    }

    private fun applyFileResult(report: CategoryReport, files: BackupRestoreFiles.Result) {
        report.filesWritten += files.written
        report.bytesWritten += files.bytes
        report.missingBlobs += files.missingBlobs
        report.sizeSkippedInPackage += files.sizeSkippedInPackage
        report.notDownloadedInPackage += files.notDownloadedInPackage
        report.rejectedPaths += files.rejectedPaths
    }

    // MARK: - Package plumbing

    /**
     * Decrypt every `.enc` member into a scratch tree, leaving the package
     * untouched.
     *
     * Decrypting in place would destroy the original on a failed run, and the
     * package may be a file the user still wants after a restore goes wrong.
     */
    private fun decryptMembers(root: File, keys: BackupCrypto.Keys): File {
        val work = File(context.cacheDir, "restore-work").apply {
            deleteRecursively(); mkdirs()
        }
        val base = root.canonicalFile
        for (file in base.walkTopDown().filter { it.isFile }) {
            val rel = file.relativeTo(base).path.replace(File.separatorChar, '/')
            val out = File(work, rel.removeSuffix(".enc")).apply { parentFile?.mkdirs() }
            if (rel.endsWith(".enc")) {
                val logical = rel.removeSuffix(".enc")
                val key = if (logical == "secrets.json") keys.secretsKey else keys.dataKey
                // AAD binds to the name the member ships under, `.enc` included.
                BackupCrypto.decryptFile(file, out, key, rel)
            } else {
                file.copyTo(out, overwrite = true)
            }
        }
        return work
    }

    private fun readFileIndex(root: File): List<BackupFileIndexEntry> {
        val file = File(root, "files.index.jsonl")
        if (!file.isFile) return emptyList()
        return file.readLines().mapNotNull { line ->
            if (line.isBlank()) null
            else runCatching {
                BackupFormat.json.decodeFromString(BackupFileIndexEntry.serializer(), line)
            }.getOrNull()
        }
    }

    /**
     * Read one JSONL family, including its rollover shards.
     *
     * §2.2 rule 3: a line that fails to parse is skipped, never fatal — it may
     * come from a newer writer. Shards are read in name order, which is why the
     * writer zero-pads them.
     */
    // `inline` so the callback can suspend: every caller writes each record to
    // the DAO as it arrives, which is the whole point of streaming.
    private inline fun readJsonl(dataDir: File, baseName: String, onRecord: (Envelope) -> Unit) {
        val shards = (dataDir.listFiles() ?: emptyArray())
            .filter { it.isFile && (it.name == "$baseName.jsonl" ||
                (it.name.startsWith("$baseName-") && it.name.endsWith(".jsonl"))) }
            .sortedBy { it.name }
        for (shard in shards) {
            // Plain reader loop rather than `forEachLine { runCatching { … } }`:
            // both of those take the callback as a non-inline lambda, which
            // would force `crossinline` here and forbid the `return@readJsonl`
            // the callers use in place of `continue`.
            shard.bufferedReader().use { reader ->
                while (true) {
                    val line = reader.readLine() ?: break
                    if (line.isBlank()) continue
                    // §2.2 rule 3: an unparseable line is skipped, never fatal.
                    val envelope = try {
                        Envelope(
                            BackupFormat.json.parseToJsonElement(line).jsonObject["d"]?.jsonObject
                        )
                    } catch (_: Exception) {
                        continue
                    }
                    onRecord(envelope)
                }
            }
        }
    }

    /**
     * List form, for the one family small enough to hold whole.
     *
     * [T-android-restore-jsonl-oom] Everything else streams. `messages.jsonl`
     * is one line per message across every session ever backed up, and
     * materialising it as `List<Envelope>` — a parsed `JsonObject` tree per
     * message, all live at once — is what exhausted a Pixel 6's 512MB heap
     * mid-restore:
     *
     *     OutOfMemoryError: Failed to allocate a 48 byte allocation with
     *     2470096 free bytes ... at BackupImporter.readJsonl(BackupImporter.kt:643)
     *
     * The heap climbed 324MB → 463MB over six seconds of back-to-back GCs
     * before giving up. Nothing needed the list: every caller was a `for` loop
     * that used each record once and dropped it, so the peak was pure waste.
     */
    private fun readJsonlList(dataDir: File, baseName: String): List<Envelope> =
        mutableListOf<Envelope>().also { out -> readJsonl(dataDir, baseName) { out.add(it) } }

    private class Envelope(val obj: JsonObject?)

    companion object {
        private const val TAG = "Restore"

        /**
         * The SHORT line for a category that accounted for materially less than
         * the manifest declared, or null. Providers no longer trips it for
         * instances that were already here and merged ([CategoryReport.declaredAccounted]):
         * "declared 27, wrote 0" was a false alarm on every restore onto the
         * device that made the package. An instance that did not decode still
         * leaves the count short, and so still warns.
         */
        internal fun shortfallWarning(r: CategoryReport, declared: Int?): String? {
            if (declared == null) return null
            val accounted = r.declaredAccounted ?: (r.imported + r.updated)
            if (accounted >= declared) return null
            val verb = if (r.declaredAccounted != null) "accounted for" else "wrote"
            return "[Restore] ${r.category}: SHORT — package declared $declared, " +
                "$verb $accounted (skipped=${r.skipped}, unreadable=${r.unreadable})"
        }

        /**
         * [T-android-restore-cancel-empty-sessions] Deletes each of [sessionIds]
         * whose [messageCount] is zero; returns the ids deleted. Callers pass
         * only sessions the current run newly inserted, so a pre-existing
         * (user-owned) empty session is never in scope. Best-effort per id: one
         * failing lookup or delete must not stop the rest of the cleanup.
         */
        internal suspend fun deleteEmptySessions(
            sessionIds: Collection<String>,
            messageCount: suspend (String) -> Int,
            delete: suspend (String) -> Unit,
        ): List<String> {
            val deleted = mutableListOf<String>()
            for (id in sessionIds) {
                val count = runCatching { messageCount(id) }.getOrNull() ?: continue
                if (count != 0) continue
                runCatching { delete(id) }.onSuccess { deleted += id }
            }
            return deleted
        }

        /**
         * [XSessionDiag] Mirror of the auto launch-mode freshness window in
         * `AppNavigation` (15 min). Diagnostic-only: it decides which restored
         * sessions are worth a log line, and is deliberately NOT wired into the
         * navigation decision — duplicating the value keeps this logging free of
         * any behavioural coupling. If the navigation threshold ever changes,
         * this one only affects how much we log.
         */
        private const val XSESSION_DIAG_AUTO_WINDOW_MS = 15L * 60 * 1000

        /**
         * [T-android-restore-provider-type-tolerance] Result of a lenient
         * provider_config.json parse: the config that survived, plus how many
         * instances had to be dropped because this build could not decode them.
         */
        internal data class LenientProviderConfig(
            val config: com.openminis.app.data.model.ProviderConfig,
            val droppedInstances: Int,
            /** Why each dropped instance could not be read, one line each. */
            val dropReasons: List<String> = emptyList(),
        )

        /**
         * The restore report's lines for a provider_config.json that did not
         * fully decode: [failure] when the whole file was unreadable, else one
         * line per instance [parsed] had to drop.
         */
        internal fun providerConfigWarnings(parsed: LenientProviderConfig?, failure: Throwable?): List<String> {
            if (failure != null) {
                // ProviderConfigDecodeException already reads "<type>: <message> (at <path>)".
                val detail = if (failure is ProviderConfigDecodeException) failure.message
                else "${failure::class.simpleName}: ${failure.message?.trim()}"
                return listOf("Providers: provider_config.json could not be read, so no provider was restored ($detail)")
            }
            return parsed?.dropReasons.orEmpty().map { reason ->
                "Providers: a provider in the backup could not be read and was skipped ($reason)"
            }
        }

        /**
         * [T-android-restore-provider-type-tolerance] Decode provider_config.json
         * so that ONE malformed instance cannot destroy the rest of the file.
         *
         * The failure this exists to prevent, observed in the field: an iOS package
         * contained a provider whose `providerType` was `openAIResponses`, a case
         * Android's enum did not have. kotlinx.serialization threw on that one
         * value, the single whole-document `decodeFromString` aborted, and all
         * EIGHT providers in the package were discarded — credentials included.
         * The user saw "no API keys in this backup", which was never true; nothing
         * had been read at all.
         *
         * Two independent layers, because the enum fix alone is not enough — the
         * next iOS-only type would reproduce it exactly:
         *
         *  1. `providerType` values this build doesn't know are rewritten to
         *     `unsupported` BEFORE decoding, so the instance survives as a visible
         *     (unusable) row rather than taking the file down. Mirrors iOS's
         *     `ProviderType.decoded`, which has always been forgiving here.
         *  2. Anything still undecodable — a genuinely malformed object, a missing
         *     required field — is dropped individually and counted, leaving every
         *     sibling instance intact.
         *
         * Top-level fields (modelEntries, groups, default pointers) are decoded
         * from the same object with the instances array replaced, so a bad instance
         * costs only that instance.
         */
        internal fun parseProviderConfigLeniently(text: String): LenientProviderConfig {
            val root = BackupFormat.json.parseToJsonElement(text).jsonObject
            val rawInstances = root["instances"] as? kotlinx.serialization.json.JsonArray

            // No instances array at all — nothing to be tolerant about; let the
            // ordinary decode handle (or reject) the document.
            if (rawInstances == null) {
                return LenientProviderConfig(decodeLocatingFailure(root), droppedInstances = 0)
            }

            val knownTypes = com.openminis.app.data.model.ProviderType.entries.map { it.name }.toSet()
            val kept = mutableListOf<kotlinx.serialization.json.JsonElement>()
            var dropped = 0
            val reasons = mutableListOf<String>()
            for (element in rawInstances) {
                val obj = element as? JsonObject ?: run {
                    dropped++
                    reasons.add("an entry of instances is not an object")
                    null
                } ?: continue
                val rawType = (obj["providerType"] as? kotlinx.serialization.json.JsonPrimitive)
                    ?.contentOrNull
                val normalized = if (rawType != null && rawType !in knownTypes) {
                    AppLogger.warning(
                        TAG,
                        "[Restore] provider instance ${obj["id"]?.jsonPrimitive?.contentOrNull}: " +
                            "unknown providerType '$rawType' — importing as unsupported",
                    )
                    JsonObject(
                        obj + ("providerType" to kotlinx.serialization.json.JsonPrimitive(
                            com.openminis.app.data.model.ProviderType.unsupported.name,
                        )),
                    )
                } else obj
                // Prove it decodes before keeping it, so a malformed sibling is
                // rejected here rather than at the whole-document decode below.
                val decodes = runCatching {
                    BackupFormat.json.decodeFromJsonElement(
                        com.openminis.app.data.model.ProviderInstance.serializer(), normalized,
                    )
                }
                if (decodes.isSuccess) {
                    kept.add(normalized)
                } else {
                    dropped++
                    val e = decodes.exceptionOrNull()
                    val id = obj["id"]?.jsonPrimitive?.contentOrNull ?: "?"
                    reasons.add("instance $id: ${e?.let { it::class.simpleName }}: ${e?.message?.trim()}")
                    AppLogger.warning(
                        TAG,
                        "[Restore] provider instance dropped (undecodable): ${reasons.last()}",
                    )
                }
            }

            val patched = JsonObject(root + ("instances" to kotlinx.serialization.json.JsonArray(kept)))
            return LenientProviderConfig(
                decodeLocatingFailure(patched),
                droppedInstances = dropped,
                dropReasons = reasons,
            )
        }

        /**
         * A provider_config.json that did not decode, with where: kotlinx's
         * errors from a JsonElement decode name the key but not the array
         * element it sits in.
         */
        internal class ProviderConfigDecodeException(val path: String?, cause: Throwable) : Exception(
            "${cause::class.simpleName}: ${cause.message?.trim()}" + (path?.let { " (at $it)" } ?: ""),
            cause,
        )

        /** Decodes [root]; on failure finds the first array element that fails. */
        private fun decodeLocatingFailure(root: JsonObject): com.openminis.app.data.model.ProviderConfig =
            try {
                BackupFormat.json.decodeFromJsonElement(com.openminis.app.data.model.ProviderConfig.serializer(), root)
            } catch (e: Exception) {
                throw ProviderConfigDecodeException(locateFailure(root), e)
            }

        private fun locateFailure(root: JsonObject): String? {
            val sections = listOf(
                "modelEntries" to com.openminis.app.data.model.ModelEntry.serializer(),
                "modelGroups" to com.openminis.app.data.model.ModelGroup.serializer(),
                "subAgents" to com.openminis.app.data.model.SubAgentDefinition.serializer(),
            )
            for ((key, serializer) in sections) {
                val items = root[key] as? kotlinx.serialization.json.JsonArray ?: continue
                items.forEachIndexed { index, item ->
                    if (runCatching { BackupFormat.json.decodeFromJsonElement(serializer, item) }.isFailure) {
                        return "$.$key[$index]"
                    }
                }
            }
            return null
        }

        /** Shared with the exporter: the two must never run at once. */
        private val activityLock = Mutex()

        /** Sessions must land before the messages that reference them. */
        private val ORDER = listOf(
            BackupCategory.CHATS,
            // [T-message-summary] The inbox is independent of user chats, but
            // restoring it after CHATS keeps the session table settled first.
            BackupCategory.MESSAGE_SUMMARY,
            BackupCategory.SHARED_FILES,
            BackupCategory.SKILLS,
            BackupCategory.MEMORY,
            BackupCategory.MCP_SERVERS,
            // Providers before env-vars: both pull VALUES from secrets.json, but
            // provider import is where credentials for BOTH are applied on iOS.
            // On Android env-var values are keyed by name and applied in
            // importEnvironmentVariables, so the two are independent; keep
            // providers first for parity with the iOS restore order.
            BackupCategory.PROVIDERS,
            BackupCategory.ENVIRONMENT_VARIABLES,
            BackupCategory.SCHEDULED_TASKS,
        )
    }
}
