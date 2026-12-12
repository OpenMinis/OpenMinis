package com.openminis.app.backup

import android.content.Context
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.CompactMarkerEntity
import com.openminis.app.data.db.FolderEntity
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/**
 * Builds a `.minisbak` package on Android (docs/backup-restore-design.md §2,
 * §9 stage 4), mirroring `src/ios/Agent/Backup/BackupExporter.swift`.
 *
 * Shape: stage everything into a scratch directory, then zip that directory
 * once. Staging rather than streaming straight into an archive means a failure
 * part-way leaves no half-written package at the destination — the same
 * approach ChatExporter already uses here, and BackupExporter uses on iOS.
 *
 * Record field names are the cross-platform contract. iOS writes its Swift
 * models with the synthesized Codable encoder, so they are camelCase with
 * ISO-8601 dates, and this reproduces that exactly — the manifest's snake_case
 * (§2.1) applies to the manifest alone, not to the JSONL records inside it.
 * Deviating in either direction makes packages mutually unreadable, which §5.4
 * explicitly forbids.
 */
class BackupExporter(
    private val context: Context,
    private val db: AppDatabase,
    /** [FIX-261116-B-Android] Null = the application's own store; see [BackupImporter]. */
    private val providerRepository: com.openminis.app.data.repository.ProviderRepository? = null,
    /** [FIX-261119-A] The skill store whose rows go into data/skills.jsonl. Null = the application's own. */
    private val skillRepository: com.openminis.app.data.repository.SkillRepository? = null,
) {

    data class Options(
        val categories: Set<BackupCategory> = BackupCategory.backupable.toSet(),
        /** §3.4 — null means unlimited, which is the DEFAULT. */
        val maxFileBytes: Long? = null,
        /**
         * §3.3: credentials ship WITH the Providers category by default, so a
         * restored provider actually works. False produces the "export copy
         * without credentials" share package.
         */
        val includeCredentials: Boolean = true,
        /** null/empty = unencrypted package. */
        val passphrase: String? = null,
        /**
         * Data cut-off for this export. Everything the package contains is the
         * state as of this instant; rows updated after it, and files modified
         * after it, are excluded. Without a cut-off the export is not a
         * snapshot — a session written between the index pass and the blob copy
         * lands in files.index while its content never gets stored, producing a
         * package that references content it does not contain.
         */
        val snapshotAtMillis: Long = System.currentTimeMillis(),
    )

    data class Summary(
        val packageFile: File,
        val backupId: String,
        val totalBytes: Long,
        val categories: Map<String, BackupManifest.CategoryStat>,
        val skippedFiles: Int,
        val skippedBytes: Long,
        val skippedPaths: List<BackupBlobStore.SkippedPath>,
        val durationMillis: Long,
        /**
         * [FIX-261116-B-Android] Lines for the run's history record, which is
         * kept whether or not the app log is on: whether SOUL.md went in, and
         * which sub agents. A problem line marks something that did NOT go in.
         */
        val notes: List<Note> = emptyList(),
    ) {
        data class Note(val line: String, val isProblem: Boolean = false)
    }

    /** One exporter per run (see [export]'s lock); filled by the category exporters. */
    private val runNotes = mutableListOf<Summary.Note>()

    private fun note(line: String, isProblem: Boolean = false) {
        runNotes += Summary.Note(line, isProblem)
        if (isProblem) AppLogger.warning(TAG, "[Backup] $line") else AppLogger.info(TAG, "[Backup] $line")
    }

    /**
     * Export a package.
     *
     * Serialised process-wide: a second export (or an export racing a restore)
     * would read the same stores while the other mutates them, so the two are
     * refused rather than interleaved — the same rule as iOS's
     * BackupActivityLock (review I3).
     */
    suspend fun export(
        options: Options = Options(),
        onProgress: ((String) -> Unit)? = null,
    ): Summary = activityLock.withLock { exportBody(options, onProgress) }

    private suspend fun exportBody(options: Options, onProgress: ((String) -> Unit)?): Summary {
        // [T-backup-credentials-without-encryption] There is deliberately NO
        // "refuse to export credentials without a passphrase" guard here.
        //
        // §3.3/§5.4 used to require encryption for any package carrying
        // secrets, and this threw otherwise. In practice that turned the
        // default export into one that silently restores a HALF-WORKING
        // device: a user moving from iOS landed with 19 providers holding no
        // key and 38 environment variables holding no value, with nothing in
        // the package or the UI saying so. A backup whose whole purpose is to
        // reconstitute a device must reconstitute it.
        //
        // The risk is now handled by TELLING the user rather than by quietly
        // dropping their data: the encryption toggle's footer states plainly
        // that an unencrypted package contains readable API keys, OAuth
        // tokens and env-var values (backup_encrypt_footer_off_creds).
        //
        // Matches iOS BackupExporter.swift, same tag — the two must agree or
        // packages stop being interchangeable, which is the thing this whole
        // format exists for.
        val started = System.currentTimeMillis()
        val backupId = UUID.randomUUID().toString()
        // Read once, so the filename and the manifest cannot disagree if the
        // user renames the device mid-run.
        val deviceName = com.openminis.app.data.DeviceIdentity.displayName(context)

        // Staging lives in filesDir, not cacheDir: the system may evict the
        // cache mid-export, and a multi-GB staging tree disappearing underneath
        // the writer is a failure mode worth designing out.
        val staging = File(context.filesDir, "backup-staging/$backupId")
        staging.mkdirs()
        try {
            val dataDir = File(staging, "data").apply { mkdirs() }
            val blobStore = BackupBlobStore(staging, options.maxFileBytes)
            val stats = mutableMapOf<String, BackupManifest.CategoryStat>()

            BackupFileIndexWriter(File(staging, "files.index.jsonl")).use { fileIndex ->
                // [T-android-backup-webdav-deadline] The tree walk is plain
                // blocking code: without this hook Stop waited for a whole
                // category (every session's files) to finish.
                val runJob = kotlin.coroutines.coroutineContext[kotlinx.coroutines.Job]
                val trees = BackupFileTreeExporter(
                    blobStore, fileIndex, options.snapshotAtMillis,
                    isCancelled = { runJob?.isActive == false },
                )

                if (BackupCategory.CHATS in options.categories) {
                    onProgress?.invoke("Exporting chats…")
                    stats[BackupCategory.CHATS.key] =
                        exportChats(dataDir, trees, options.snapshotAtMillis)
                }
                if (BackupCategory.SHARED_FILES in options.categories) {
                    onProgress?.invoke("Exporting shared files…")
                    stats[BackupCategory.SHARED_FILES.key] = exportSharedFiles(trees)
                }
                if (BackupCategory.SKILLS in options.categories) {
                    onProgress?.invoke("Exporting skills…")
                    stats[BackupCategory.SKILLS.key] = exportSkills(dataDir, trees)
                }
                if (BackupCategory.MEMORY in options.categories) {
                    onProgress?.invoke("Exporting memory…")
                    stats[BackupCategory.MEMORY.key] = exportMemory(dataDir)
                }
                if (BackupCategory.MCP_SERVERS in options.categories) {
                    onProgress?.invoke("Exporting MCP servers…")
                    exportMcpServers(dataDir)?.let { stats[BackupCategory.MCP_SERVERS.key] = it }
                }
                if (BackupCategory.PROVIDERS in options.categories) {
                    onProgress?.invoke("Exporting providers…")
                    stats[BackupCategory.PROVIDERS.key] =
                        exportProviders(dataDir, options.includeCredentials)
                }
                if (BackupCategory.ENVIRONMENT_VARIABLES in options.categories) {
                    onProgress?.invoke("Exporting environment variables…")
                    exportEnvironmentVariables(dataDir)?.let {
                        stats[BackupCategory.ENVIRONMENT_VARIABLES.key] = it
                    }
                }
            }

            // secrets.json aggregates credentials for BOTH providers and
            // env-vars into one member, staged next to `data/` (NOT inside it)
            // so the credential policy is a single-file concern. The
            // encryption pass routes it through `secretsKey`; a share copy
            // (includeCredentials=false) simply never writes it. Collected
            // once, AFTER the category exports, because it spans two
            // categories. Mirrors iOS exportProviders/BackupSecretsCollector.
            if (options.includeCredentials) {
                onProgress?.invoke("Collecting credentials…")
                exportSecrets(staging, options.categories)
            }

            // Blob index last — it is only complete once every category has
            // offered its files.
            writeBlobIndex(blobStore.blobIndex, staging)

            // Encryption happens BEFORE the manifest is built, because §5.3
            // says `integrity` records the CIPHERTEXT hash — that is what lets
            // a reader verify completeness without holding the passphrase.
            var encryption: BackupManifest.Encryption? = null
            var keys: BackupCrypto.Keys? = null
            if (!options.passphrase.isNullOrEmpty()) {
                onProgress?.invoke("Encrypting…")
                val salt = BackupCrypto.makeSalt()
                val kdf = BackupCrypto.currentKDF(salt)
                val derived = BackupCrypto.deriveKeys(options.passphrase, kdf)
                encryptStagedMembers(staging, derived)
                encryption = BackupManifest.Encryption(BackupCrypto.SCHEME, kdf, derived.verifier)
                keys = derived
                // Every category's bytes are now ciphertext, so the per-category
                // flag must say so rather than keeping the plaintext `false`.
                stats.replaceAll { _, v -> v.copy(encrypted = true) }
            }

            onProgress?.invoke("Writing manifest…")
            val manifest = buildManifest(backupId, stats, blobStore, staging, encryption, options, deviceName)
            val manifestFile = File(staging, "manifest.json")
            manifestFile.writeText(
                BackupFormat.json.encodeToString(BackupManifest.serializer(), manifest)
            )
            if (keys != null) {
                // Sidecar MAC over the file's exact bytes. Android does not
                // write the embedded `manifest_mac`: that field authenticates a
                // Swift re-encoding of the decoded struct, which cannot be
                // reproduced byte-exactly here, and a MAC that only one
                // platform can compute is worse than none. Both importers
                // prefer this sidecar.
                File(staging, "manifest.mac")
                    .writeText(BackupCrypto.manifestMac(manifestFile.readBytes(), keys.macKey))
                keys.destroy()
            }

            onProgress?.invoke("Packaging…")
            val packageFile = archive(staging, backupId, options.snapshotAtMillis, deviceName, encrypted = encryption != null)
            val duration = System.currentTimeMillis() - started
            AppLogger.info(
                TAG,
                "[Backup] done id=$backupId bytes=${packageFile.length()} " +
                    "skipped=${blobStore.skippedFiles} in ${duration}ms"
            )

            return Summary(
                packageFile = packageFile,
                backupId = backupId,
                totalBytes = packageFile.length(),
                categories = stats,
                skippedFiles = blobStore.skippedFiles,
                skippedBytes = blobStore.skippedBytes,
                skippedPaths = blobStore.skippedPaths.toList(),
                durationMillis = duration,
                notes = runNotes.toList(),
            )
        } finally {
            // The archive is the deliverable; the staging tree is scratch and
            // can be several GB. Always clear it, including on failure.
            staging.deleteRecursively()
            File(context.filesDir, "backup-staging").takeIf {
                it.listFiles()?.isEmpty() == true
            }?.delete()
        }
    }

    // MARK: - Chats

    private suspend fun exportChats(
        dataDir: File,
        trees: BackupFileTreeExporter,
        snapshotAtMillis: Long,
    ): BackupManifest.CategoryStat {
        val dao = db.chatDao()
        var messageCount = 0
        var fileCount = 0
        var fileBytes = 0L
        var jsonlBytes = 0L

        BackupJsonlWriter(dataDir, "sessions").use { sessions ->
            BackupJsonlWriter(dataDir, "messages").use { messages ->
                BackupJsonlWriter(dataDir, "compact_markers").use { markers ->
                    BackupJsonlWriter(dataDir, "folders").use { folders ->
                        for (session in dao.listSessions()) {
                            // Snapshot cut-off: a session updated after the user
                            // pressed Create Backup is not part of this backup's
                            // view. Excluding the WHOLE session rather than
                            // trimming its messages keeps the package internally
                            // consistent — a session row is never written without
                            // the messages that belong to it.
                            if (session.updatedAt > snapshotAtMillis) {
                                AppLogger.info(
                                    TAG, "[Backup] skip session newer than snapshot: ${session.id}"
                                )
                                continue
                            }
                            sessions.write("SessionV2", 1, sessionRecord(session))

                            for (msg in dao.loadMessages(session.id)) {
                                if (msg.createdAt > snapshotAtMillis) continue
                                messages.write("MessageV2", 1, messageRecord(msg))
                                messageCount += 1
                            }
                            for (marker in dao.listCompactMarkers(session.id)) {
                                markers.write("CompactMarkerV2", 1, markerRecord(marker))
                            }

                            // The session's whole on-disk tree: attachments /
                            // offloads / workspace / browser.
                            val dir = File(context.filesDir, "minis-sessions/${session.id}")
                            val r = trees.export(
                                dir, "chats/${session.id}", BackupCategory.CHATS, session.id
                            )
                            fileCount += r.filesIncluded
                            fileBytes += r.bytesIncluded
                        }

                        for (folder in dao.listFolders()) {
                            folders.write("FolderV2", 1, folderRecord(folder))
                        }
                        jsonlBytes = sessions.totalBytes + messages.totalBytes +
                            markers.totalBytes + folders.totalBytes
                    }
                }
            }
        }

        return BackupManifest.CategoryStat(
            entries = messageCount + fileCount,
            bytes = jsonlBytes + fileBytes,
            encrypted = false,
            messages = messageCount,
            files = fileCount,
        )
    }

    /**
     * The message row as iOS writes it.
     *
     * `parts` is spliced in as pre-parsed JSON rather than re-encoded: the
     * column already holds the exact `[ContentPart]` array iOS's ContentPart
     * encoder produces (`{"type":…,"value":…}`), so passing it through keeps
     * MediaRef paths and tool payloads byte-identical. Re-encoding through a
     * Kotlin model would risk reordering or dropping a field the Android model
     * doesn't know about.
     *
     * `errorInfo` is NOT written. §0.2 lists it with `part_flags` as a
     * device-local field the portable record excludes: an error sticker for a
     * failed turn on the old device is meaningless on the new one, and
     * restoring it would resurrect a red error badge against a message that
     * never failed for this install.
     */

    // MARK: - Shared files / Skills / Memory

    /**
     * §3.2 — the cross-session `/var/minis/shared` bucket. Host-side this is
     * `<filesDir>/minis-global/shared`, NOT anything inside the rootfs.
     */
    private fun exportSharedFiles(trees: BackupFileTreeExporter): BackupManifest.CategoryStat {
        val r = trees.export(
            File(context.filesDir, "minis-global/shared"), "shared", BackupCategory.SHARED_FILES
        )
        return BackupManifest.CategoryStat(r.filesIncluded, r.bytesIncluded, encrypted = false)
    }

    /**
     * Skills, counted in SKILLS — not files.
     *
     * `filesIncluded` is every file under every skill directory, which for a
     * skill carrying scripts and assets runs into the hundreds: a user with a
     * dozen skills was shown "569 items" and reasonably read it as corruption.
     * iOS has always reported `rows.count` here (BackupExporter.swift:625), so
     * this is Android matching the established semantics rather than a new
     * convention.
     *
     * The count comes from the on-disk layout (`skills/<skillId>/…`, one
     * directory per skill — the same layout SkillRepository writes and the
     * importer restores into) rather than from the repository, so it stays
     * correct when the export runs before subsystems are ready.
     */
    private fun exportSkills(dataDir: File, trees: BackupFileTreeExporter): BackupManifest.CategoryStat {
        val root = File(context.filesDir, "minis-global/skills")
        val r = trees.export(root, "skills", BackupCategory.SKILLS)
        val recordBytes = exportSkillRecords(dataDir, root)
        return BackupManifest.CategoryStat(
            entries = Companion.skillCount(root),
            bytes = r.bytesIncluded + recordBytes,
            encrypted = false,
            files = r.filesIncluded,
        )
    }

    /**
     * [FIX-261119-A] `data/skills.jsonl`: one record per skill, as iOS writes
     * it (BackupExporter.swift SkillRecord - same type tag, same field names).
     *
     * The files alone do not carry a skill whose SKILL.md has no frontmatter:
     * its name, whether it is enabled and where it was imported from live in
     * skills.db. Without this file a restore of such a skill - on Android or
     * on an iPhone - fell back to the directory name and "enabled".
     *
     * One record for every directory that has a SKILL.md (what the restore
     * registers), from the skill list's row when there is one, else from the
     * file itself. Returns the bytes written.
     */
    private fun exportSkillRecords(dataDir: File, root: File): Long {
        val ids = com.openminis.app.data.repository.SkillDiskSignature.skillIdsOnDiskOrNull(root).orEmpty().sorted()
        if (ids.isEmpty()) return 0
        val repository = skillRepository
            ?: (context.applicationContext as? com.openminis.app.MinisApp)?.skillRepository
        val rows = repository?.skills?.value.orEmpty().associateBy { it.id }
        if (repository == null) {
            note("Skills: the skill list was not available; names and enabled states come from the SKILL.md files alone")
        }
        var bytes = 0L
        BackupJsonlWriter(dataDir, BackupRestoreSkills.FILE_BASE).use { writer ->
            for (id in ids) {
                val file = File(root, "$id/SKILL.md")
                val text = runCatching { file.readText() }.getOrNull() ?: continue
                val record = BackupRestoreSkills.exportRecord(id, rows[id], text, file.lastModified())
                writer.write(BackupRestoreSkills.RECORD_TYPE, 1, record)
                bytes += record.toString().length
            }
        }
        return bytes
    }

    /** `GLOBAL.md` / `SOUL.md` / daily notes, copied verbatim into `data/memory/`. */
    private fun exportMemory(dataDir: File): BackupManifest.CategoryStat {
        val source = File(context.filesDir, "minis-global/memory")
        val dest = File(dataDir, "memory").apply { mkdirs() }
        var entries = 0
        var bytes = 0L
        if (source.isDirectory) {
            for (file in source.walkTopDown().filter { it.isFile }) {
                val rel = file.relativeTo(source).path.replace(File.separatorChar, '/')
                val out = File(dest, rel).apply { parentFile?.mkdirs() }
                file.copyTo(out, overwrite = true)
                entries += 1
                bytes += file.length()
            }
        }
        // [FIX-261116-B-Android] The Soul by name: "memory: 14 files" does not
        // say whether SOUL.md was one of them.
        val soul = File(source, "SOUL.md")
        if (soul.isFile) {
            val sidecars = listOf("SOUL.icon.png", "SOUL.user.icon.png").filter { File(source, it).isFile }
            note("Soul: SOUL.md included (${soul.length()} bytes)" +
                if (sidecars.isEmpty()) "" else ", with ${sidecars.joinToString(" and ")}")
        } else {
            note("Soul: no SOUL.md on this device, none in the backup", isProblem = true)
        }
        return BackupManifest.CategoryStat(entries, bytes, encrypted = false)
    }

    /**
     * `servers.json` verbatim. Returns null when there is nothing to write, so
     * an absent MCP config contributes no category rather than an empty one.
     */
    private fun exportMcpServers(dataDir: File): BackupManifest.CategoryStat? {
        val source = File(context.filesDir, "minis-global/mcp-servers/servers.json")
        if (!source.isFile) return null
        val dest = File(dataDir, "mcp_servers.json")
        source.copyTo(dest, overwrite = true)
        // Count SERVERS, not files. This used to report a hard-coded 1 — the
        // number of files copied — so a user with two MCP servers saw "1" and
        // concluded the backup had dropped one. The file is copied verbatim
        // either way; only the reported number changes.
        return BackupManifest.CategoryStat(mcpServerCount(source), source.length(), encrypted = false)
    }

    private fun mcpServerCount(source: File): Int = Companion.mcpServerCount(source)

    // MARK: - Providers / thinking rules / environment variables
    //
    // Credential VALUES are NOT written here — provider keys and env-var values
    // both go into secrets.json (see exportSecrets), staged under the credential
    // policy. These three write only the non-secret structure so a share copy
    // (includeCredentials=false) still carries the provider/model/rule layout.

    private val app: com.openminis.app.MinisApp?
        get() = context.applicationContext as? com.openminis.app.MinisApp

    /**
     * `data/provider_config.json` (the whole [ProviderConfig], array order = the
     * user's drag arrangement) plus custom thinking rules in
     * `data/thinking_rules.jsonl`. Mirrors iOS `exportProviders`. `entries`
     * counts instances + custom rules (matching iOS).
     */
    private suspend fun exportProviders(
        dataDir: File,
        includeCredentials: Boolean,
    ): BackupManifest.CategoryStat {
        val repo = providerRepository ?: app?.providerRepositoryOrNull
        // [FIX-261116-B-Android] An empty config is still written when the
        // repository is not there (the package keeps its shape), but no longer
        // without a word: it used to read as "0 providers" and nothing else,
        // and the sub agents were gone with it.
        if (repo == null) {
            note(
                "Providers: the provider store was not ready - this backup holds NO providers, " +
                    "model groups or sub agents. Run the backup again.",
                isProblem = true,
            )
        }
        val config = repo?.config?.value ?: com.openminis.app.data.model.ProviderConfig()
        val url = File(dataDir, "provider_config.json")
        url.writeText(BackupProviderWire.encode(config))
        var bytes = url.length()

        val ruleCount = exportThinkingRules(dataDir)
        if (ruleCount > 0) {
            bytes += File(dataDir, "thinking_rules.jsonl").length()
        }
        // [T-android-backup-subagents] Custom sub agents ALSO go to
        // data/sub_agents.jsonl, the only place iOS reads them from (they left
        // its ProviderConfig). They stay in provider_config.json too, which is
        // what older Android builds restore from.
        if (exportSubAgents(dataDir, config.subAgents) > 0) {
            bytes += File(dataDir, "${BackupSubAgentMapping.FILE_BASE}.jsonl").length()
        }
        // `entries` is PROVIDERS only. Custom thinking rules ride in this
        // category (they have no category of their own, and giving them one
        // would change the cross-platform category set), but adding them to
        // `entries` made 8 providers + 1 rule read as "9 providers". They are
        // reported separately instead; the exported DATA is unchanged.
        return BackupManifest.CategoryStat(
            entries = config.instances.size,
            bytes = bytes,
            encrypted = false,
            includesCredentials = includeCredentials,
            thinkingRules = ruleCount.takeIf { it > 0 },
        )
    }

    /**
     * Every persisted (== custom) thinking rule → `data/thinking_rules.jsonl`,
     * one `{t:"ThinkingRuleV1",…,d:record}` line each. Android only stores
     * custom rules (built-ins are compile-time constants), so the whole table
     * is the export set — the analog of iOS's `WHERE is_builtin = 0`. Times are
     * carried as ISO-8601 strings for round-trip; Android's table has no time
     * columns so they are synthesized as epoch-0 on export and ignored on
     * import. Returns the count written.
     */
    /** [T-android-backup-subagents] Custom sub agents -> `data/sub_agents.jsonl`. */
    private fun exportSubAgents(
        dataDir: File,
        roster: List<com.openminis.app.data.model.SubAgentDefinition>,
    ): Int {
        val custom = BackupSubAgentMapping.exportable(roster)
        // [FIX-261116-B-Android] Named in the run's history record.
        note(
            if (custom.isEmpty()) "Sub agents: no custom sub agents to back up"
            else "Sub agents: ${custom.size} included - ${custom.joinToString(", ") { it.name }}",
        )
        if (custom.isEmpty()) return 0
        BackupJsonlWriter(dataDir, BackupSubAgentMapping.FILE_BASE).use { writer ->
            for (def in custom) {
                writer.write(
                    BackupSubAgentMapping.RECORD_TYPE, 1,
                    BackupFormat.json.encodeToJsonElement(
                        BackupSubAgentRecord.serializer(), BackupSubAgentMapping.toRecord(def),
                    ),
                )
            }
        }
        AppLogger.info(TAG, "[Backup] exported ${custom.size} custom sub agent(s)")
        return custom.size
    }

    private suspend fun exportThinkingRules(dataDir: File): Int {
        val dao = com.openminis.app.data.db.ProviderDatabase
            .getInstance(context).providerConfigDao()
        val rows = dao.loadAllThinkingRules()
        if (rows.isEmpty()) return 0
        BackupJsonlWriter(dataDir, "thinking_rules").use { writer ->
            for (row in rows) {
                val record = BackupThinkingRuleRecord(
                    id = row.id,
                    instanceId = row.providerInstanceId,
                    sortOrder = row.sortOrder,
                    scopeKind = row.scopeKind,
                    scopePattern = row.scopePattern,
                    wireFormatJson = row.wireFormatJson ?: "{}",
                    echoField = null,
                    echoTiming = null,
                    label = row.label,
                    createdAt = null,
                    updatedAt = null,
                )
                writer.write(
                    "ThinkingRuleV1", 1,
                    BackupFormat.json.encodeToJsonElement(
                        BackupThinkingRuleRecord.serializer(), record
                    ),
                )
            }
            AppLogger.info(TAG, "[Backup] exported ${rows.size} custom thinking rule(s)")
            return rows.size
        }
    }

    /**
     * Env-var METADATA only → `data/env_vars.json` (a JSON array of
     * id/key/note/createdAt, plus enabled=false for a disabled one). VALUES ride in secrets.json under the credential
     * policy. Returns null when there are no variables, so an empty list adds
     * no category. Mirrors iOS `exportEnvironmentVariables`.
     */
    private fun exportEnvironmentVariables(dataDir: File): BackupManifest.CategoryStat? {
        val repo = app?.let { if (it.subsystemsReady()) it.envVarRepository else null }
        val entries = repo?.entries?.value ?: emptyList()
        if (entries.isEmpty()) return null
        val meta = entries.map {
            BackupEnvVarMeta(id = it.id, key = it.key, note = it.note, createdAt = it.createdAt, enabled = it.enabled)
        }
        val url = File(dataDir, "env_vars.json")
        url.writeText(
            BackupFormat.json.encodeToString(
                kotlinx.serialization.builtins.ListSerializer(BackupEnvVarMeta.serializer()), meta
            )
        )
        return BackupManifest.CategoryStat(entries.size, url.length(), encrypted = false)
    }

    /**
     * Collect provider credentials + env-var values into `staging/secrets.json`
     * (NOT `data/`), base64 per value. The encryption pass seals it with
     * `secretsKey`. Only the selected categories contribute: PROVIDERS →
     * provider keys, ENVIRONMENT_VARIABLES → env-var values. Writes nothing
     * when neither yields a secret, so a share copy carries no secrets member.
     * Mirrors iOS `BackupSecretsCollector.collect`.
     */
    private fun exportSecrets(staging: File, categories: Set<BackupCategory>) {
        val providerSecrets =
            if (BackupCategory.PROVIDERS in categories) {
                val repo = app?.providerRepositoryOrNull
                repo?.config?.value?.instances.orEmpty()
                    .mapNotNull { repo?.collectBackupProviderSecret(it) }
            } else emptyList()

        val envSecrets =
            if (BackupCategory.ENVIRONMENT_VARIABLES in categories) {
                val repo = app?.let { if (it.subsystemsReady()) it.envVarRepository else null }
                repo?.entries?.value.orEmpty().mapNotNull { entry ->
                    val value = repo?.getValue(entry.key)
                    if (value.isNullOrEmpty()) null
                    else BackupSecrets.EnvVarSecret(
                        name = entry.key,
                        value = android.util.Base64.encodeToString(
                            value.toByteArray(), android.util.Base64.NO_WRAP
                        ),
                    )
                }
            } else emptyList()

        if (providerSecrets.isEmpty() && envSecrets.isEmpty()) return

        val secrets = BackupSecrets(providers = providerSecrets, envVars = envSecrets)
        // [T-port-backup-secrets-defaults] Written with defaults, so older
        // iOS builds that require every section can read it (see encodeSecrets).
        File(staging, "secrets.json").writeText(BackupFormat.encodeSecrets(secrets))
        AppLogger.warning(
            TAG,
            "[Backup] package contains UNENCRYPTED credentials (stage 3a): " +
                "providers=${providerSecrets.size} envVars=${envSecrets.size}"
        )
    }

    // MARK: - Package assembly

    /**
     * Encrypt every staged member in place, appending `.enc` to its name (§5.3).
     *
     * `manifest.json` is excluded — §2.1 requires it plaintext so the user can
     * see what a package holds before being asked for a passphrase.
     * `secrets.json` gets `K_secrets` rather than `K_data`; that separate
     * subkey is what makes "strip the credentials" a file deletion instead of a
     * re-encrypt of everything else (§5.4).
     */
    private fun encryptStagedMembers(staging: File, keys: BackupCrypto.Keys) {
        val base = staging.canonicalFile
        val members = base.walkTopDown()
            .filter { it.isFile && it.name != "manifest.json" }
            .toList()
        for (file in members) {
            val rel = file.relativeTo(base).path.replace(File.separatorChar, '/')
            val key = if (rel == "secrets.json") keys.secretsKey else keys.dataKey
            val dest = File(file.parentFile, "${file.name}.enc")
            // The AAD is the member's path INCLUDING the .enc suffix, i.e. the
            // name it actually ships under, so the importer binds to exactly
            // what it reads off disk.
            BackupCrypto.encryptFile(file, dest, key, "$rel.enc")
            file.delete()
        }
        AppLogger.info(TAG, "[Backup] encrypted ${members.size} member(s)")
    }

    private fun writeBlobIndex(entries: List<BackupBlobIndexEntry>, staging: File) {
        File(staging, "blobs.index.jsonl").outputStream().buffered().use { out ->
            for (e in entries) {
                val line = BackupFormat.json
                    .encodeToString(BackupBlobIndexEntry.serializer(), e) + "\n"
                out.write(line.toByteArray(Charsets.UTF_8))
            }
        }
    }

    private fun buildManifest(
        backupId: String,
        categories: Map<String, BackupManifest.CategoryStat>,
        blobStore: BackupBlobStore,
        staging: File,
        encryption: BackupManifest.Encryption?,
        options: Options,
        deviceName: String,
    ): BackupManifest {
        // Integrity covers every packaged file, hashed over whatever bytes
        // actually ship — ciphertext once encryption has run (§5.3).
        val base = staging.canonicalFile
        val integrity = base.walkTopDown()
            .filter { it.isFile && it.name != "manifest.json" } // can't hash itself
            .associate { file ->
                file.relativeTo(base).path.replace(File.separatorChar, '/') to
                    BackupBlobStore.sha256OfFile(file)
            }

        return BackupManifest(
            createdAt = iso8601(System.currentTimeMillis()),
            snapshotAt = iso8601(options.snapshotAtMillis),
            app = BackupManifest.AppInfo(
                platform = "android",
                version = appVersion(),
                build = appBuild(),
            ),
            // The same name the filename leads with, so what the restore
            // screen shows under "From" matches the file the user picked.
            deviceName = deviceName,
            backupId = backupId,
            categories = categories,
            limits = BackupManifest.Limits(
                maxFileBytes = blobStore.maxFileBytesForManifest,
                skippedFiles = blobStore.skippedFiles,
                skippedBytes = blobStore.skippedBytes,
            ),
            encryption = encryption,
            integrity = integrity,
            // Deliberately null — see the sidecar note in exportBody.
            manifestMac = null,
        )
    }

    private fun archive(
        staging: File,
        backupId: String,
        snapshotAtMillis: Long,
        deviceName: String,
        encrypted: Boolean,
    ): File {
        // [T-android-backup-package-name-parity] iOS's naming scheme; the id
        // part is millisecond-sortable plus a hash of the backup id, so two
        // exports in the same minute no longer collide either.
        val name = BackupPackageName.packageFileName(backupId, snapshotAtMillis, deviceName, encrypted)
        val out = File(backupsDirectory(context), name)
        out.parentFile?.mkdirs()
        out.delete()

        // Write to a `.partial` sibling and rename on success. A kill or a full
        // disk mid-write would otherwise leave a TRUNCATED file carrying a
        // perfectly valid `.minisbak` name, which then shows up in the restore
        // picker with a plausible size and date — discovered only when the
        // restore fails, plausibly on a new device after wiping the old one.
        val partial = File(out.parentFile, ".${out.name}.partial")
        partial.delete()
        try {
            BackupZip.archive(staging, partial)
            if (!partial.renameTo(out)) {
                throw BackupException("Could not finalise the backup package.")
            }
        } catch (e: Exception) {
            partial.delete()
            throw e
        }
        return out
    }

    // MARK: - Helpers

    private fun appVersion(): String = runCatching {
        context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "?"
    }.getOrDefault("?")

    private fun appBuild(): String = runCatching {
        @Suppress("DEPRECATION")
        context.packageManager.getPackageInfo(context.packageName, 0).versionCode.toString()
    }.getOrDefault("?")

    companion object {
        private const val TAG = "Backup"

        /**
         * Process-wide export/restore lock. Both read the same stores, and a
         * restore mutates them, so they must never overlap (iOS review I3).
         */
        private val activityLock = Mutex()

        /**
         * Where finished packages live. A sibling of the agent-visible
         * directories, NOT inside `minis-global/shared` — that path is
         * bind-mounted into the guest at `/var/minis/shared`, so a package
         * (possibly holding API keys) would be readable and deletable by the
         * agent from a shell, and the next backup would sweep the previous one
         * in as user data, nesting packages without bound (§6.2.4).
         */
        fun backupsDirectory(context: Context): File =
            File(context.filesDir, BackupFileTreeExporter.BACKUPS_DIR_NAME).apply { mkdirs() }

        /**
         * Skills under a skills root: one directory per skill
         * (`skills/<skillId>/…`), which is the layout SkillRepository writes
         * and the importer restores into. Loose files at the root are not
         * skills and are not counted.
         */
        fun skillCount(skillsRoot: File): Int =
            skillsRoot.listFiles()?.count { it.isDirectory } ?: 0

        /**
         * Servers declared in `servers.json`, which is
         * `{ "mcpServers": { "<id>": … } }` (see MCPRepository).
         *
         * Returns 1 on unreadable/unexpected JSON rather than 0: the file
         * exists and is being backed up, so "0 servers" would be a worse lie
         * than the fixed 1 this replaces.
         */
        fun mcpServerCount(source: File): Int = runCatching {
            org.json.JSONObject(source.readText()).optJSONObject("mcpServers")?.length() ?: 1
        }.getOrDefault(1)

        internal fun messageRecord(m: MessageEntity): JsonElement = buildJsonObject {
            put("id", JsonPrimitive(m.id))
            put("sessionId", JsonPrimitive(m.sessionId))
            put("role", JsonPrimitive(m.role))
            put("parts", parseParts(m.partsJson))
            put("createdAt", JsonPrimitive(iso8601(m.createdAt)))
            // [FIX-261105-09] createdAt is whole seconds; iOS orders same-second
            // rows by id on open, which reversed restored tool turns. Same key
            // as iOS BackupMessageRecord and Windows MessageJson.
            put("createdAtMs", JsonPrimitive(m.createdAt))
            put("tokenUsage", m.tokenUsage?.let { parseJsonOrNull(it) } ?: JsonNull)
            put("reasoningContent", m.reasoningContent?.let(::JsonPrimitive) ?: JsonNull)
            put("streamInterruptCount", JsonPrimitive(m.streamInterruptCount))
            put("sortOrder", JsonPrimitive(m.sortOrder))
            // [T-token-attribution-snapshot] Per-message model attribution. Emitted
            // only when present, so a package from a device with no snapshots keeps
            // its previous shape and older importers see nothing new.
            //
            // camelCase, NOT snake_case: iOS serializes `RawMessage` straight
            // through Codable with no CodingKeys, so its wire keys are the Swift
            // property names — the rest of this record already matches that
            // (`tokenUsage`, `streamInterruptCount`, `sortOrder`). A snake_case key
            // here would simply not decode on iOS, which is the same silent
            // cross-platform drop we hit with the env-var `createdAt` format.
            m.modelId?.let { put("modelId", JsonPrimitive(it)) }
            m.modelDisplayName?.let { put("modelDisplayName", JsonPrimitive(it)) }
            m.providerType?.let { put("providerType", JsonPrimitive(it)) }
            m.providerInstanceId?.let { put("providerInstanceId", JsonPrimitive(it)) }
            // [FIX-261029-09] The prompt's send time, same key as iOS RawMessage.
            m.sentTime?.let { put("sentTime", JsonPrimitive(it)) }
        }

        internal fun markerRecord(c: CompactMarkerEntity): JsonElement = buildJsonObject {
            put("id", JsonPrimitive(c.id))
            put("sessionId", JsonPrimitive(c.sessionId))
            put("summary", JsonPrimitive(c.summary))
            put("firstKeptSortOrder", JsonPrimitive(c.firstKeptSortOrder))
            put("compactedCount", JsonPrimitive(c.compactedCount))
            put("createdAt", JsonPrimitive(iso8601(c.createdAt)))
            put("uiBoundarySortOrder", c.uiBoundarySortOrder?.let(::JsonPrimitive) ?: JsonNull)
            put("boundaryMessageId", c.boundaryMessageId?.let(::JsonPrimitive) ?: JsonNull)
            put("firstKeptMessageId", c.firstKeptMessageId?.let(::JsonPrimitive) ?: JsonNull)
            put("lastCompactedMessageId", c.lastCompactedMessageId?.let(::JsonPrimitive) ?: JsonNull)
            // [T-backup-marker-version] iOS CompactMarker.version is a non-optional
            // stored property, so its synthesized Decodable REQUIRES the key: without
            // it every Android marker line failed decode on iPhone and was dropped.
            put("version", JsonPrimitive(c.version))
        }

        private fun parseParts(partsJson: String): JsonElement =
            parseJsonOrNull(partsJson) ?: BackupFormat.json.parseToJsonElement("[]")

        private fun parseJsonOrNull(raw: String): JsonElement? =
            runCatching { BackupFormat.json.parseToJsonElement(raw) }.getOrNull()

        /**
         * The session row in iOS's exact wire shape (GH: Android -> iOS restore).
         *
         * iOS writes, and DECODES, a session as its `SessionRecord` wrapper:
         * `{"session": {<ChatSession>}, "memoryEnabled": …, "modelBinding": …}`
         * (BackupExporter.swift / BackupImporter+Categories.swift). Its reader
         * is a synthesized `Codable`, so the `session` key is required. This
         * used to write every field flat at the top level: iOS failed to decode
         * every line, `readJSONL` dropped each one silently (`try?`), messages
         * went with their missing parents, and an Android backup restored on an
         * iPhone brought back empty groups and no chats while reporting success.
         *
         * Inner object = iOS `ChatSession` fields only (camelCase, ISO-8601).
         * Outer object = the wrapper's fields, plus the Android-only columns
         * (`editCount`, `thinkingOverride`): §2.2 rule 4 keeps platform data,
         * and iOS ignores unknown keys at either level.
         *
         * Android's own importer reads both this shape and the old flat one
         * (BackupImporter `unwrapNested("session")`, since a1509b43c / 1.13),
         * so Android -> Android restores of new AND old packages are unaffected.
         *
         * Device-local fields are deliberately absent — see [messageRecord].
         */
        internal fun sessionRecord(s: ChatSessionEntity): JsonElement = buildJsonObject {
            put("session", buildJsonObject {
                put("id", JsonPrimitive(s.id))
                put("title", s.title?.let(::JsonPrimitive) ?: JsonNull)
                put("category", s.category?.let(::JsonPrimitive) ?: JsonNull)
                put("modelId", JsonPrimitive(s.modelId))
                put("createdAt", JsonPrimitive(iso8601(s.createdAt)))
                put("updatedAt", JsonPrimitive(iso8601(s.updatedAt)))
                put("lastMessage", s.lastMessage?.let(::JsonPrimitive) ?: JsonNull)
                put("source", s.source?.let(::JsonPrimitive) ?: JsonNull)
                put("pinnedAt", s.pinnedAt?.let { JsonPrimitive(iso8601(it)) } ?: JsonNull)
                put("folderId", s.folderId?.let(::JsonPrimitive) ?: JsonNull)
                // [T-p1-delegate-task] iOS wire names verbatim (design §3.1).
                put("parentSessionId", s.parentSessionId?.let(::JsonPrimitive) ?: JsonNull)
                put("parentToolUseId", s.parentToolUseId?.let(::JsonPrimitive) ?: JsonNull)
                // [FEAT-261104-02] "manual" | "auto" | null; same name on every platform.
                put("folderSource", s.folderSource?.let(::JsonPrimitive) ?: JsonNull)
                // [FEAT-261113-06] "manual" | "auto" | "rule" | null; the iOS name.
                put("categorySource", s.categorySource?.let(::JsonPrimitive) ?: JsonNull)
                // [FIX-261105-10] A JSON object on the wire (keep_both.md §3);
                // omitted when absent or not an object.
                s.lineage?.let(::parseJsonOrNull)?.let { it as? JsonObject }?.let { put("lineage", it) }
            })
            // iOS's SessionRecord wrapper fields, siblings of `session`.
            put("memoryEnabled", JsonPrimitive(s.memoryEnabled != 0))
            put("modelBinding", s.modelBinding?.let(::JsonPrimitive) ?: JsonNull)
            // Android-only, preserved per §2.2 rule 4.
            put("editCount", JsonPrimitive(s.editCount))
            put("thinkingOverride", s.thinkingOverride?.let(::JsonPrimitive) ?: JsonNull)
        }

        /**
         * A group record. iOS's `ChatFolder` names the one-line description
         * `desc`; this used to write only `description`, so a group restored on
         * an iPhone lost it. Both names are written: `desc` for iOS, and
         * `description` so an Android build older than the importer's
         * `description ?: desc` fallback still reads it. Both importers ignore
         * the name they do not use.
         */
        internal fun folderRecord(f: FolderEntity): JsonElement = buildJsonObject {
            put("id", JsonPrimitive(f.id))
            put("name", JsonPrimitive(f.name))
            put("icon", f.icon?.let(::JsonPrimitive) ?: JsonNull)
            put("color", f.color?.let(::JsonPrimitive) ?: JsonNull)
            put("origin", JsonPrimitive(f.origin))
            put("sortIndex", JsonPrimitive(f.sortIndex))
            put("pinnedAt", f.pinnedAt?.let { JsonPrimitive(iso8601(it)) } ?: JsonNull)
            put("desc", f.description?.let(::JsonPrimitive) ?: JsonNull)
            put("description", f.description?.let(::JsonPrimitive) ?: JsonNull)
            put("createdAt", JsonPrimitive(iso8601(f.createdAt)))
            // Record edits only (rename / pin / icon) — a session moving in or out
            // of the group must not touch it, so this is a stable merge key.
            put("updatedAt", JsonPrimitive(iso8601(f.updatedAt)))
            // [FEAT-261104-02] Always a bool on the wire; a NULL column is off.
            put("autoAssign", JsonPrimitive(f.isAutoAssign))
        }

        /** ISO-8601 in UTC, matching Swift's `.iso8601` date encoding strategy. */
        fun iso8601(millis: Long): String = SimpleDateFormat(
            "yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US
        ).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(millis)
    }
}
