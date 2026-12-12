package com.openminis.app.backup

import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.CompactMarkerEntity
import com.openminis.app.data.db.FolderEntity
import com.openminis.app.data.db.MessageEntity
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Backup record -> Room entity, and the merge rule that decides whether a
 * restored row may replace the local one.
 *
 * Moved out of [BackupImporter]'s DAO loops unchanged so the rules can be
 * tested directly. They are the error-prone part of a restore — a wrong
 * default or merge comparison silently drops or overwrites user data and a
 * restore still reports success — and while they lived inline next to Room
 * the only available tests pinned source text or kept their own copies.
 * The importer keeps everything that needs the database: looking up the
 * existing row, the parent-session check, transactions and the report.
 */
internal object BackupRecordMapper {

    // -- Merge ----------------------------------------------------------------

    /**
     * §8.2: newer `updatedAt` wins. An equal stamp keeps the local row, so
     * re-running the same restore is a no-op and an older backup never undoes
     * work the user did after taking it.
     */
    fun incomingWins(existingUpdatedAt: Long?, incomingUpdatedAt: Long): Boolean =
        existingUpdatedAt == null || incomingUpdatedAt > existingUpdatedAt

    /**
     * [FIX-261105-08] Whether a restored message replaces the local row with
     * the same id. The package carries no message `updatedAt`, so the record's
     * time is its `createdAt` (iOS `BackupImporter+Categories.swift` and
     * Windows `chats.rs` do the same). [localStamp] is the local row's
     * `updated_at`, or its `created_at` when that is null; null means no local
     * row. Equal times keep the local row, which also makes a second restore
     * of the same package a no-op.
     */
    fun messageIncomingWins(localStamp: Long?, incoming: MessageEntity): Boolean =
        localStamp == null || (incoming.updatedAt ?: incoming.createdAt) > localStamp

    // -- Sessions -------------------------------------------------------------

    sealed class Decoded<out T> {
        /** No id: the record cannot be placed at all. */
        object Unreadable : Decoded<Nothing>()
        /** Readable, but the local row is as new or newer; keep it. */
        data class Stale(val id: String) : Decoded<Nothing>()
        data class Apply<T>(val id: String, val entity: T, val isNew: Boolean) : Decoded<T>()
    }

    /**
     * A `SessionV2` payload, in either shape: iOS nests the session under
     * `"session"` with wrapper fields beside it; Android wrote it flat before
     * 1.14 and nested since. The two levels are merged, inner winning.
     */
    fun session(payload: JsonObject, existing: ChatSessionEntity?): Decoded<ChatSessionEntity> {
        val s = payload.unwrapNested("session")
        val id = s.str("id") ?: return Decoded.Unreadable
        val incomingUpdated = s.millis("updatedAt") ?: 0
        if (!incomingWins(existing?.updatedAt, incomingUpdated)) return Decoded.Stale(id)
        return Decoded.Apply(
            id,
            ChatSessionEntity(
                id = id,
                title = s.str("title"),
                modelId = s.str("modelId") ?: existing?.modelId ?: "",
                createdAt = s.millis("createdAt") ?: incomingUpdated,
                updatedAt = incomingUpdated,
                category = s.str("category"),
                lastMessage = s.str("lastMessage"),
                modelBinding = s.str("modelBinding"),
                source = s.str("source"),
                memoryEnabled = if (s.bool("memoryEnabled") != false) 1 else 0,
                pinnedAt = s.millis("pinnedAt"),
                editCount = s.int("editCount") ?: 0,
                thinkingOverride = s.str("thinkingOverride"),
                folderId = s.str("folderId"),
                parentSessionId = s.str("parentSessionId"),
                parentToolUseId = s.str("parentToolUseId"),
                // [FEAT-261104-02] How the chat got into its group. A record
                // from a build without the field says nothing about it, so
                // keep what this device recorded for the same filing rather
                // than erase it (the schema rules); absent and unknown read as
                // manual.
                folderSource = s.str("folderSource")
                    ?: existing?.folderSource?.takeIf { existing.folderId != null && existing.folderId == s.str("folderId") },
                // [FIX-261105-10] COALESCE(incoming, local): a package from a
                // build without lineage must not erase this device's.
                lineage = lineageText(s) ?: existing?.lineage,
                // [FEAT-261113-06] Who chose the icon. A package from a build
                // without the field keeps this device's record for the same
                // icon (the schema rules); no icon has no source.
                categorySource = com.openminis.app.data.CategorySource.afterRestore(
                    incomingCategory = s.str("category"),
                    incomingSource = s.str("categorySource"),
                    existingCategory = existing?.category,
                    existingSource = existing?.categorySource,
                ),
            ),
            isNew = existing == null,
        )
    }

    /**
     * [FIX-261105-10] The session record's `lineage` object as JSON text, or
     * null when absent or not an object (keep_both.md §3: a reader that
     * cannot parse it drops it). Unknown keys are kept.
     */
    fun lineageText(session: JsonObject): String? = (session["lineage"] as? JsonObject)?.toString()

    /** [FIX-261105-10] The lineage a keep_both copy records (keep_both.md §3). */
    fun keepBothLineage(sourceSessionId: String): String = kotlinx.serialization.json.buildJsonObject {
        put("kind", kotlinx.serialization.json.JsonPrimitive("keep_both"))
        put("sourceSessionId", kotlinx.serialization.json.JsonPrimitive(sourceSessionId))
    }.toString()

    /**
     * [FIX-261105-10] keep_both.md §2.3: every `relativePath` in [partsJson]
     * (a mediaRef's, a tool result's, its snapshot's) that starts with
     * "<from>/" now starts with "<to>/". Other paths, including Android's
     * dated `yyyy/MM/dd/<sid>/` media layout, stay. Text that does not parse
     * is returned unchanged.
     */
    fun rebaseMediaPaths(partsJson: String, from: String, to: String): String {
        val root = runCatching { BackupFormat.json.parseToJsonElement(partsJson) }.getOrNull() ?: return partsJson
        val prefix = "$from/"
        var changed = false
        fun walk(e: JsonElement): JsonElement = when (e) {
            is JsonObject -> JsonObject(e.mapValues { (k, v) ->
                val path = (v as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
                if (k == "relativePath" && path != null && path.startsWith(prefix)) {
                    changed = true
                    kotlinx.serialization.json.JsonPrimitive(to + "/" + path.removePrefix(prefix))
                } else walk(v)
            })
            is kotlinx.serialization.json.JsonArray -> kotlinx.serialization.json.JsonArray(e.map(::walk))
            else -> e
        }
        val out = walk(root)
        return if (changed) out.toString() else partsJson
    }

    // -- Folders --------------------------------------------------------------

    fun folder(f: JsonObject, existing: FolderEntity?): Decoded<FolderEntity> {
        val id = f.str("id") ?: return Decoded.Unreadable
        val incomingUpdated = f.millis("updatedAt") ?: 0
        // Merge by the same rule as sessions: an older backup must not undo a
        // rename the user made after taking it.
        if (!incomingWins(existing?.updatedAt, incomingUpdated)) return Decoded.Stale(id)
        return Decoded.Apply(
            id,
            FolderEntity(
                id = id,
                name = f.str("name") ?: "",
                icon = f.str("icon"),
                color = f.str("color"),
                origin = f.str("origin") ?: FolderEntity.ORIGIN_MANUAL,
                sortIndex = f.int("sortIndex") ?: 0,
                pinnedAt = f.millis("pinnedAt"),
                // iOS names this field `desc` (ChatStore.Folder.desc); Android
                // wrote `description` (and since 1.14 writes both). Accept
                // either, or a folder restored from an iPhone silently loses
                // its one-line description.
                description = f.str("description") ?: f.str("desc"),
                createdAt = f.millis("createdAt") ?: incomingUpdated,
                updatedAt = incomingUpdated,
                // [FEAT-261104-02] Absent (an older build, or iOS before the
                // field) reads as off, which is what that build did.
                autoAssign = f.bool("autoAssign"),
            ),
            isNew = existing == null,
        )
    }

    // -- Messages ---------------------------------------------------------------

    /** Null when id or sessionId is missing. The parent check is the caller's. */
    fun message(m: JsonObject): MessageEntity? {
        val id = m.str("id") ?: return null
        val sessionId = m.str("sessionId") ?: return null
        // [FIX-261105-09] createdAtMs keeps the sub-second time createdAt
        // drops; absent in packages written before it existed.
        val createdAt = m.long("createdAtMs") ?: m.millis("createdAt") ?: 0
        return MessageEntity(
            id = id,
            sessionId = sessionId,
            role = m.str("role") ?: "user",
            // Re-serialised from the parsed element, so any part type this
            // build doesn't model is preserved verbatim.
            partsJson = (m["parts"]?.toString()) ?: "[]",
            createdAt = createdAt,
            tokenUsage = m["tokenUsage"]?.takeIf { it.toString() != "null" }?.toString(),
            sortOrder = m.int("sortOrder") ?: 0,
            reasoningContent = m.str("reasoningContent"),
            streamInterruptCount = m.int("streamInterruptCount") ?: 0,
            updatedAt = createdAt,
            // errorInfo is device-local (§0.2) and is never restored.
            errorInfo = null,
            // [T-token-attribution-snapshot] Absent in packages written before
            // this existed (and in any category the other platform hasn't
            // updated yet) — null then, which is exactly the "estimated" state
            // the Usage page renders.
            modelId = m.str("modelId"),
            modelDisplayName = m.str("modelDisplayName"),
            providerType = m.str("providerType"),
            providerInstanceId = m.str("providerInstanceId"),
            // [FIX-261029-09] Absent in older packages: no time was sent.
            sentTime = m.str("sentTime"),
        )
    }

    // -- Compact markers --------------------------------------------------------

    /** Null when id or sessionId is missing. The parent check is the caller's. */
    fun compactMarker(c: JsonObject): CompactMarkerEntity? {
        val id = c.str("id") ?: return null
        val sessionId = c.str("sessionId") ?: return null
        return CompactMarkerEntity(
            id = id,
            sessionId = sessionId,
            summary = c.str("summary") ?: "",
            firstKeptSortOrder = c.int("firstKeptSortOrder") ?: 0,
            compactedCount = c.int("compactedCount") ?: 0,
            createdAt = c.millis("createdAt") ?: 0,
            uiBoundarySortOrder = c.int("uiBoundarySortOrder"),
            boundaryMessageId = c.str("boundaryMessageId"),
            firstKeptMessageId = c.str("firstKeptMessageId"),
            lastCompactedMessageId = c.str("lastCompactedMessageId"),
            // [T-backup-marker-version] Without this a v2 marker restored as v1 and
            // resolved through the legacy firstKeptSortOrder chain (v2 writes
            // Int.MAX_VALUE there). Older packages carry no key: they are v1.
            version = c.int("version") ?: 1,
        )
    }

    // -- JSON helpers -------------------------------------------------------------

    /**
     * [T-android-restore-ios-session-nesting] Flatten `{outer…, key:{inner…}}`
     * into one object, inner winning.
     *
     * iOS wraps some records — a session arrives as
     * `{"memoryEnabled":true,"session":{"id":…,"title":…}}`. Merging instead
     * of choosing means one reader handles both shapes, and the wrapper's own
     * fields (`memoryEnabled`) stay reachable by their plain names.
     *
     * Returns `this` unchanged when [key] is absent or is not an object, so a
     * flat record costs nothing.
     */
    fun JsonObject.unwrapNested(key: String): JsonObject {
        val inner = (this[key] as? JsonObject) ?: return this
        return JsonObject(this.filterKeys { it != key } + inner)
    }

    fun JsonObject.str(key: String): String? =
        this[key]?.takeIf { it.toString() != "null" }?.runCatching { jsonPrimitive.content }
            ?.getOrNull()

    fun JsonObject.int(key: String): Int? =
        this[key]?.runCatching { jsonPrimitive.content.toInt() }?.getOrNull()

    fun JsonObject.long(key: String): Long? =
        this[key]?.runCatching { jsonPrimitive.content.toLong() }?.getOrNull()

    fun JsonObject.bool(key: String): Boolean? =
        this[key]?.runCatching { jsonPrimitive.content.toBooleanStrict() }?.getOrNull()

    /**
     * Parse an ISO-8601 instant into epoch millis.
     *
     * iOS writes dates as ISO-8601 strings, but a package written by a future
     * build (or by a tool) could carry a numeric epoch, so both are accepted —
     * §2.2's tolerance rule applied to a value, not just a key.
     */
    fun JsonObject.millis(key: String): Long? {
        val raw = str(key) ?: return null
        raw.toLongOrNull()?.let { return it }
        for (pattern in ISO_PATTERNS) {
            runCatching {
                val f = SimpleDateFormat(pattern, Locale.US)
                    .apply { timeZone = TimeZone.getTimeZone("UTC") }
                return f.parse(raw)?.time
            }
        }
        return null
    }

    private val ISO_PATTERNS = listOf(
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd'T'HH:mm:ssXXX",
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXX",
    )
}
