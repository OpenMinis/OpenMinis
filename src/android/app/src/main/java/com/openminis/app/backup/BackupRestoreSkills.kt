package com.openminis.app.backup

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * [FIX-261117-05] The rules a restore uses to put a package's skills in the
 * skill list, and to merge its MCP servers.
 *
 * Pure, so they are tested without a device.
 *
 * Why skills need rules of their own: the list comes from skills.db, and a
 * directory scan only adds a skill whose SKILL.md opens with a frontmatter
 * block naming it. iOS holds the name in its own database and lists a skill
 * whose SKILL.md has no frontmatter at all; its restores also wrote such files
 * for a while. A package from such a phone restored here as "files written,
 * skill missing": 61 of 65 skills in the reproduction. The package does carry
 * each skill's name (`data/skills.jsonl`), so the restore registers from that.
 */
internal object BackupRestoreSkills {

    /** The name iOS gives a skill it could not read a name for. Never shown here. */
    const val IOS_PLACEHOLDER_NAME = "Untitled Skill"

    /** One `data/skills.jsonl` record (iOS writes it; an Android package has none). */
    data class Recorded(
        val name: String,
        val description: String,
        val version: String,
        val isEnabled: Boolean?,
        val sourceURL: String?,
    )

    /** `data/skills.jsonl`: its base name and the record type iOS writes. */
    const val FILE_BASE = "skills"
    const val RECORD_TYPE = "SkillV2"

    /**
     * [FIX-261119-A] One skill's `data/skills.jsonl` record, field for field
     * what iOS writes and reads (BackupExporter.swift / BackupImporter+Categories.swift
     * `SkillRecord`): id, name, description, version, isEnabled, installedAt,
     * updatedAt, body, sourceURL. iOS decodes every field but sourceURL as
     * required and the dates as ISO-8601, so none of them may be left out.
     *
     * [row] is the skill list's row; without one (the list was not loaded, or
     * the directory is not registered yet) the file speaks for itself, as the
     * directory scan would read it. `body` is the text after the frontmatter,
     * or the whole file when it has none.
     */
    fun exportRecord(
        id: String,
        row: com.openminis.app.data.repository.SkillRepository.Skill?,
        skillMd: String,
        fileModifiedAt: Long,
    ): JsonObject {
        val parsed = com.openminis.app.data.repository.SkillRepository.parseSkillMd(skillMd)
        val body = parsed?.body
            ?: com.openminis.app.data.repository.SkillRepository.headlessBody(skillMd)
            ?: skillMd
        return kotlinx.serialization.json.buildJsonObject {
            put("id", kotlinx.serialization.json.JsonPrimitive(id))
            put("name", kotlinx.serialization.json.JsonPrimitive(row?.name?.takeIf { it.isNotBlank() } ?: parsed?.name?.takeIf { it.isNotBlank() } ?: id))
            put("description", kotlinx.serialization.json.JsonPrimitive(row?.description ?: parsed?.description.orEmpty()))
            put("version", kotlinx.serialization.json.JsonPrimitive((row?.version ?: parsed?.version).orEmpty().ifBlank { "1.0.0" }))
            put("isEnabled", kotlinx.serialization.json.JsonPrimitive(row?.isEnabled ?: true))
            put("installedAt", kotlinx.serialization.json.JsonPrimitive(BackupExporter.iso8601(row?.installedAt ?: fileModifiedAt)))
            put("updatedAt", kotlinx.serialization.json.JsonPrimitive(BackupExporter.iso8601(row?.updatedAt ?: fileModifiedAt)))
            put("body", kotlinx.serialization.json.JsonPrimitive(body))
            // Left out when there is none, as iOS's encoder does.
            row?.sourceURL?.takeIf { it.isNotBlank() }?.let { put("sourceURL", kotlinx.serialization.json.JsonPrimitive(it)) }
        }
    }

    /**
     * [FIX-261119-A] Skills the package's records list that it holds no
     * SKILL.md for: (id, recorded name), by id.
     */
    fun absentSkills(packageIds: Collection<String>, recorded: Map<String, Recorded>): List<Pair<String, String>> {
        val held = packageIds.toHashSet()
        return recorded.filterKeys { it !in held }.toSortedMap().map { (id, record) -> id to record.name.trim() }
    }

    /** What a restored skill is registered as. */
    data class Identity(val name: String, val description: String, val version: String)

    /**
     * The skill ids a package holds: every `skills/<id>/SKILL.md` that has
     * content. A tombstone (the export left the file out) is not a skill the
     * restore can register.
     */
    fun packageSkillIds(fileIndex: List<BackupFileIndexEntry>): List<String> =
        fileIndex.asSequence()
            .filter { it.category == BackupCategory.SKILLS.key && it.skipped == null && it.isDirectory != true }
            .mapNotNull { entry ->
                val parts = entry.path.split('/')
                val id = parts.getOrNull(1).orEmpty()
                // "." and ".." are not skill directories; the file writer refuses them too.
                if (parts.size == 3 && parts[0] == "skills" && parts[2] == "SKILL.md" &&
                    id.isNotBlank() && id != "." && id != ".."
                ) id else null
            }
            .distinct()
            .sorted()
            .toList()

    /** A `data/skills.jsonl` record, or null when it names no skill. */
    fun recorded(record: JsonObject): Pair<String, Recorded>? {
        val id = record.string("id")?.takeIf { it.isNotBlank() } ?: return null
        return id to Recorded(
            name = record.string("name").orEmpty(),
            description = record.string("description").orEmpty(),
            version = record.string("version").orEmpty(),
            isEnabled = runCatching { record["isEnabled"]?.jsonPrimitive?.booleanOrNull }.getOrNull(),
            sourceURL = record.string("sourceURL")?.takeIf { it.isNotBlank() },
        )
    }

    /**
     * The file's own frontmatter first, then what the package recorded, then
     * the directory name - a skill is never left out for want of a name.
     */
    fun identity(
        id: String,
        parsedName: String?,
        parsedDescription: String?,
        parsedVersion: String?,
        recorded: Recorded?,
    ): Identity {
        val recordedName = recorded?.name?.trim()?.takeIf { it.isNotEmpty() && it != IOS_PLACEHOLDER_NAME }
        return Identity(
            name = parsedName?.trim()?.takeIf { it.isNotEmpty() } ?: recordedName ?: id,
            description = parsedDescription?.takeIf { it.isNotBlank() } ?: recorded?.description.orEmpty(),
            version = (if (parsedName != null) parsedVersion else null)?.takeIf { it.isNotBlank() }
                ?: recorded?.version?.takeIf { it.isNotBlank() }
                ?: "1.0.0",
        )
    }

    /** [FIX-261119-A2] The fields of a skill's row that a backup's record speaks for. */
    data class Row(
        val name: String,
        val description: String,
        val version: String,
        val isEnabled: Boolean,
        val sourceURL: String?,
    )

    /**
     * [FIX-261119-A2] A skill that is already in skills.db, restored from a
     * package that has a record for it: the backup wins, with no exception.
     *
     * Why: a restore on an older build left skill files on disk without a
     * row; the directory scan now lists such a skill under its directory
     * name, and "a listed skill keeps its row" then made that name permanent -
     * restoring the same backup again could not put the real one back.
     *
     * Name and description in the same order as for a new skill
     * ([identity]): the restored file's own frontmatter, then the record -
     * the list reads those two from the file on every load anyway. The
     * version is the record's first: the parser answers "1.0.0" for a
     * frontmatter without a version line, which is not something the backup
     * said (on the first device run it replaced the real version of two
     * skills). A field the backup says nothing usable about (no name at all,
     * iOS's placeholder, no version, no enabled flag) stays as it is; the
     * source URL is the record's, present or not.
     * Returns the row to store and the fields that differ from [current].
     */
    fun overwritten(
        current: Row,
        parsedName: String?,
        parsedDescription: String?,
        parsedVersion: String?,
        recorded: Recorded,
    ): Pair<Row, List<String>> {
        val recordedName = recorded.name.trim().takeIf { it.isNotEmpty() && it != IOS_PLACEHOLDER_NAME }
        val fileName = parsedName?.trim()?.takeIf { it.isNotEmpty() }
        val target = Row(
            name = fileName ?: recordedName ?: current.name,
            description = parsedDescription?.takeIf { it.isNotBlank() } ?: recorded.description,
            version = recorded.version.takeIf { it.isNotBlank() } ?: current.version,
            isEnabled = recorded.isEnabled ?: current.isEnabled,
            sourceURL = recorded.sourceURL,
        )
        val changed = buildList {
            if (target.name != current.name) add("name")
            if (target.description != current.description) add("description")
            if (target.version != current.version) add("version")
            if (target.isEnabled != current.isEnabled) add("enabled state")
            if (target.sourceURL != current.sourceURL) add("source URL")
        }
        return target to changed
    }

    /** The merged servers file and what the package changed in it. */
    data class McpMerge(val merged: JsonObject, val added: Int, val updated: Int, val unchanged: Int)

    /**
     * Merge a package's `mcp_servers.json` into this device's, by server id
     * (iOS BackupRestoreRules.mergedMCPServers). The package wins a server both
     * sides have; a server only this device has stays. Copying the package's
     * file over the local one removed those.
     */
    fun mergedMcpServers(local: JsonObject?, backup: JsonObject): McpMerge {
        val root = LinkedHashMap<String, JsonElement>(local ?: emptyMap())
        for ((key, value) in backup) if (key != "mcpServers" && key !in root) root[key] = value
        val servers = LinkedHashMap<String, JsonElement>((root["mcpServers"] as? JsonObject) ?: emptyMap())
        var added = 0
        var updated = 0
        var unchanged = 0
        for ((id, definition) in (backup["mcpServers"] as? JsonObject) ?: emptyMap()) {
            when (servers[id]) {
                null -> added += 1
                definition -> unchanged += 1
                else -> updated += 1
            }
            servers[id] = definition
        }
        root["mcpServers"] = JsonObject(servers)
        return McpMerge(JsonObject(root), added, updated, unchanged)
    }

    private fun JsonObject.string(key: String): String? =
        runCatching { this[key]?.jsonPrimitive?.contentOrNull }.getOrNull()
}
