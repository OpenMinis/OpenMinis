package com.openminis.app.config.collections

import com.openminis.app.config.ConfigCollection
import com.openminis.app.config.ConfigError
import com.openminis.app.config.ConfigField
import com.openminis.app.config.ConfigRisk
import com.openminis.app.config.ConfigSchema
import com.openminis.app.config.ConfigValue
import com.openminis.app.config.fields.ClosureField
import com.openminis.app.config.fields.ReadOnlyField
import com.openminis.app.config.readable.ConfigReadable
import com.openminis.app.config.readable.ConfigValueFormatter
import com.openminis.app.config.readable.NumberUnit
import com.openminis.app.config.readable.ReadableArg
import com.openminis.app.config.readable.ReadableLine
import com.openminis.app.config.readable.RedactedConfigValue
import com.openminis.app.data.repository.MCPRepository
import com.openminis.app.data.repository.MCPRepository.MCPServerConfig
import com.openminis.app.mcp.oauth.MCPOAuthConfig
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/**
 * [FEAT-261129-01] (OpenMinis#629) `mcp.<id>.*` - Settings > MCP Integrations,
 * the servers in /var/minis/mcp-servers/servers.json. Same contract as the iOS
 * and Windows `mcp` topic:
 *
 *  - `get mcp` lists every server (an empty array when none - the agent used
 *    to read "no mcp topic" as "Minis has no MCP"), `get mcp.<id>` one entry,
 *    `get mcp.<id>.<field>` one field. An unknown id is `not_found`.
 *  - `add mcp '<json>'`, `set mcp.<id>.<field> <v>`, `set mcp.remove '"<id>"'`
 *    go through the confirmation sheet and the revertable audit log.
 *  - Header and env VALUES are secrets: every read, the sheet and the audit
 *    log show a pure `$$VAR` reference verbatim and anything else as `***`.
 *
 * Undo needs the real values the log must not hold, so before a header / env
 * write or a removal the full prior server is saved to [vault] (app-private,
 * outside the guest) and the audit row records only a restore reference.
 * Audit-revert hands that reference back ([RESTORE_KEY] on a field,
 * [RESTORE_TOKEN] on add), and the collection restores the saved server -
 * headers, env, OAuth settings and createdAt included.
 *
 * A removal here does not purge the server's OAuth client secret / tokens
 * (the Settings screen's delete does), so a revert finds them again.
 */
class McpCollection(
    private val repo: MCPRepository,
    private val vault: RevertVault,
) : ConfigCollection {

    override val basePath: String get() = BASE
    override val displayName: String get() = "MCP Servers"
    override val description: String get() = SUMMARY_DESCRIPTION
    override val risk: ConfigRisk get() = ConfigRisk.SENSITIVE
    override val addPayloadSchema: ConfigSchema get() = ConfigSchema.Json

    override fun childIds(): List<String> = servers().map { it.id }

    override fun fields(forId: String): List<ConfigField> {
        if (server(forId) == null) return emptyList()
        val id = forId
        return listOf(
            ClosureField(
                path = "$BASE.$id.enabled",
                displayName = "Enabled",
                description = "Whether the server is offered to the agent (listed in the system prompt and callable via minis-mcp-cli).",
                valueSchema = ConfigSchema.Bool,
                risk = ConfigRisk.NORMAL,
                readable = ConfigReadable(ConfigValueFormatter.Bool()),
                reader = { server(id)?.let { ConfigValue.Bool(it.enabled) } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { it.copy(enabled = (v as ConfigValue.Bool).value) } },
            ),
            ClosureField(
                path = "$BASE.$id.note",
                displayName = "Note",
                description = "What the server is for; shown to the agent next to its name. null or \"\" clears it.",
                valueSchema = ConfigSchema.Optional(ConfigSchema.Str(maxLength = 2000)),
                risk = ConfigRisk.NORMAL,
                readable = ConfigReadable(ConfigValueFormatter.Text(empty = "(empty)")),
                reader = { server(id)?.let { s -> s.note?.let { ConfigValue.Str(it) } ?: ConfigValue.Null } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { it.copy(note = optString(v)) } },
            ),
            ClosureField(
                path = "$BASE.$id.url",
                displayName = "URL",
                description = "HTTP / SSE endpoint (http:// or https://). null clears it; one of url / command must remain. " +
                    "When command is set the server runs over STDIO and url is ignored.",
                valueSchema = ConfigSchema.Optional(ConfigSchema.Str(maxLength = 2000)),
                risk = ConfigRisk.SENSITIVE,
                readable = ConfigReadable(ConfigValueFormatter.Url(empty = "(empty)")),
                reader = { server(id)?.let { s -> s.url?.let { ConfigValue.Str(it) } ?: ConfigValue.Null } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { checkTransport(it.copy(url = optString(v))) } },
                validator = { v -> optString(v)?.let { validateUrl(it) } },
            ),
            ClosureField(
                path = "$BASE.$id.command",
                displayName = "Command",
                description = "STDIO launch command, e.g. npx or uvx. null clears it; one of url / command must remain.",
                valueSchema = ConfigSchema.Optional(ConfigSchema.Str(maxLength = 2000)),
                risk = ConfigRisk.SENSITIVE,
                readable = ConfigReadable(ConfigValueFormatter.Text(empty = "(empty)")),
                reader = { server(id)?.let { s -> s.command?.let { ConfigValue.Str(it) } ?: ConfigValue.Null } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { checkTransport(it.copy(command = optString(v))) } },
            ),
            ClosureField(
                path = "$BASE.$id.args",
                displayName = "Arguments",
                description = "STDIO command arguments, a JSON array of strings.",
                valueSchema = ConfigSchema.Array(ConfigSchema.Str(maxLength = 4000)),
                risk = ConfigRisk.SENSITIVE,
                readable = ConfigReadable(ConfigValueFormatter.StringList(ordered = true)),
                reader = { server(id)?.let { s -> ConfigValue.Arr(s.args.map { ConfigValue.Str(it) }) } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { it.copy(args = stringList(v, "args")) } },
            ),
            secretMapField(id, "headers", "Headers",
                "HTTP headers sent to the server, a JSON object of strings. Values read back as \"***\" unless they are " +
                    "a pure \$\$VAR reference; in a write, \"***\" keeps that header's stored value.",
                { it.headers }) { s, m -> s.copy(headers = m) },
            secretMapField(id, "env", "Environment",
                "Environment variables for a STDIO server, a JSON object of strings. Values read back as \"***\" unless " +
                    "they are a pure \$\$VAR reference; in a write, \"***\" keeps that variable's stored value.",
                { it.env }) { s, m -> s.copy(env = m) },
            ClosureField(
                path = "$BASE.$id.startupTimeoutSeconds",
                displayName = "Startup Timeout",
                description = "Seconds a STDIO server may take to finish its MCP initialize, $MIN_TIMEOUT-$MAX_TIMEOUT. " +
                    "null resets to the default ($DEFAULT_TIMEOUT s).",
                valueSchema = ConfigSchema.Optional(ConfigSchema.Int(min = MIN_TIMEOUT, max = MAX_TIMEOUT)),
                risk = ConfigRisk.NORMAL,
                readable = ConfigReadable(ConfigValueFormatter.Number(NumberUnit.SECONDS)),
                reader = { server(id)?.startupTimeoutSeconds?.let { ConfigValue.Int(it) } ?: ConfigValue.Null },
                writer = { v -> mutate(id) { it.copy(startupTimeoutSeconds = (v as? ConfigValue.Int)?.value) } },
            ),
        )
    }

    override fun add(payload: ConfigValue): String {
        val d = (payload as? ConfigValue.Obj)?.value
            ?: throw ConfigError.TypeMismatch("object, e.g. {\"id\":\"github\",\"url\":\"https://example.com/mcp\"}")
        repo.reloadFromDisk()
        // Audit-revert of a removal: put the saved server back verbatim.
        (d[RESTORE_TOKEN] as? ConfigValue.Str)?.value?.let { token ->
            val saved = vault.load(token)
                ?: throw ConfigError.InvalidValue("the saved MCP server for this revert is no longer available")
            if (server(saved.id) != null) throw ConfigError.AlreadyExists("MCP server '${saved.id}' already exists")
            repo.add(saved)
            return saved.id
        }
        val s = serverFromPayload(payload)
        if (server(s.id) != null) throw ConfigError.AlreadyExists("MCP server '${s.id}' already exists")
        repo.add(s)
        return s.id
    }

    override fun remove(id: String) {
        repo.reloadFromDisk()
        if (server(id) == null) throw ConfigError.UnknownPath("$BASE.$id")
        repo.delete(id)
    }

    // -- Hooks used by the bridge --

    override fun redactAddPayload(payload: ConfigValue): ConfigValue {
        val d = (payload as? ConfigValue.Obj)?.value ?: return payload.redactingSecrets()
        val out = LinkedHashMap<String, ConfigValue>(d.size)
        for ((k, v) in d) out[k] = if (k == "headers" || k == "env") redactMapValue(v) else v
        return ConfigValue.Obj(out).redactingSecrets()
    }

    override fun removalSnapshot(id: String): ConfigValue? {
        val s = server(id) ?: return null
        val out = LinkedHashMap<String, ConfigValue>()
        out["entry_id"] = ConfigValue.Str(id)
        out.putAll((entryValue(s) as ConfigValue.Obj).value)
        out[RESTORE_TOKEN] = ConfigValue.Str(vault.save(s))
        return ConfigValue.Obj(out)
    }

    override fun revertPayloadForRemoval(snapshot: Map<String, ConfigValue>): ConfigValue? {
        val token = snapshot[RESTORE_TOKEN] ?: return null
        return ConfigValue.Obj(linkedMapOf(RESTORE_TOKEN to token))
    }

    override fun entryField(id: String): ConfigField? {
        if (server(id) == null) return null
        return ReadOnlyField(
            path = "$BASE.$id",
            displayName = "MCP server",
            description = "One MCP server. Header / env values are \"***\" unless they are a pure \$\$VAR reference.",
            valueSchema = ConfigSchema.Json,
            reader = { server(id)?.let { entryValue(it) } ?: throw ConfigError.UnknownPath("$BASE.$id") },
        )
    }

    override fun missingEntryReason(rest: String): String? {
        val id = rest.substringBefore('.')
        if (id.isEmpty() || server(id) != null) return null
        return "No MCP server '$id'. Run `minis-config get mcp` to list the configured servers."
    }

    // -- Readable descriptions --

    override val readableSubjectFormat: String get() = "MCP server “%1\$@” – %2\$@"

    override fun entityLabel(id: String): String? = server(id)?.id

    override fun readableForAdd(payload: RedactedConfigValue): List<ReadableLine> {
        val d = (payload.value as? ConfigValue.Obj)?.value ?: return emptyList()
        if (d.containsKey(RESTORE_TOKEN)) return listOf(ReadableLine("Restore a removed MCP server"))
        fun text(key: String) = (d[key] as? ConfigValue.Str)?.value?.trim()?.takeIf { it.isNotEmpty() }
        val name = text("id") ?: text("name") ?: "?"
        val target = text("command")?.let { "STDIO: $it" } ?: text("url") ?: "?"
        return listOf(ReadableLine("Add MCP server “%1\$@” (%2\$@)", listOf(ReadableArg.Text(name), ReadableArg.Text(target))))
    }

    override fun readableForRemove(id: String): List<ReadableLine> {
        if (server(id) == null) return emptyList()
        return listOf(ReadableLine("Delete MCP server “%@”", listOf(ReadableArg.Text(id))))
    }

    // -- Helpers --

    private fun servers(): List<MCPServerConfig> = repo.servers.value

    private fun server(id: String): MCPServerConfig? = servers().firstOrNull { it.id == id }

    /** Re-reads servers.json (the CLI and file browser edit it too), then saves [change]. */
    private fun mutate(id: String, change: (MCPServerConfig) -> MCPServerConfig) {
        repo.reloadFromDisk()
        val s = server(id) ?: throw ConfigError.UnknownPath("$BASE.$id")
        // oauth and createdAt ride along untouched in the copy.
        repo.update(change(s))
    }

    private fun secretMapField(
        id: String,
        leaf: String,
        displayName: String,
        description: String,
        get: (MCPServerConfig) -> Map<String, String>,
        set: (MCPServerConfig, Map<String, String>) -> MCPServerConfig,
    ): ConfigField = ClosureField(
        path = "$BASE.$id.$leaf",
        displayName = displayName,
        description = description,
        valueSchema = ConfigSchema.Json,
        risk = ConfigRisk.SENSITIVE,
        readable = ConfigReadable(ConfigValueFormatter.Custom { v -> ReadableArg.Text(mapSummary(v)) }),
        reader = { server(id)?.let { redactedMap(get(it)) } ?: ConfigValue.Null },
        writer = { v -> mutate(id) { s -> set(s, stringMap(v, leaf)) } },
        normalizer = { v ->
            // A restore reference (audit-revert) becomes the saved map; "***"
            // keeps the stored value of that key. Runs before the sheet, so
            // the user approves - and the log records - the resolved write.
            val restore = (v as? ConfigValue.Obj)?.value?.takeIf { it.size == 1 }?.get(RESTORE_KEY)
            if (restore is ConfigValue.Str) {
                val saved = vault.load(restore.value)?.takeIf { it.id == id }
                    ?: throw ConfigError.InvalidValue("the saved value for this revert is no longer available")
                mapValue(get(saved))
            } else {
                val current = server(id)?.let(get).orEmpty()
                val m = stringMap(v, leaf)
                ConfigValue.Obj(
                    m.mapValues { (k, value) ->
                        if (value == MASK) {
                            ConfigValue.Str(current[k] ?: throw ConfigError.InvalidValue("$leaf.$k is \"***\" but has no stored value to keep"))
                        } else {
                            ConfigValue.Str(value)
                        }
                    },
                )
            }
        },
        validator = { v -> stringMap(v, leaf) },
        displayRedactor = ::redactMapValue,
        auditOldCapture = { readValue ->
            val s = server(id)
            if (s == null) readValue else ConfigValue.Obj(linkedMapOf(RESTORE_KEY to ConfigValue.Str(vault.save(s))))
        },
    )

    /** What `get mcp.<id>` returns. */
    private fun entryValue(s: MCPServerConfig): ConfigValue {
        val o = LinkedHashMap<String, ConfigValue>()
        o["id"] = ConfigValue.Str(s.id)
        o["transport"] = ConfigValue.Str(transportOf(s))
        o["enabled"] = ConfigValue.Bool(s.enabled)
        o["note"] = s.note?.let { ConfigValue.Str(it) } ?: ConfigValue.Null
        o["url"] = s.url?.let { ConfigValue.Str(it) } ?: ConfigValue.Null
        o["command"] = s.command?.let { ConfigValue.Str(it) } ?: ConfigValue.Null
        o["args"] = ConfigValue.Arr(s.args.map { ConfigValue.Str(it) })
        o["headers"] = redactedMap(s.headers)
        o["env"] = redactedMap(s.env)
        o["startupTimeoutSeconds"] = s.startupTimeoutSeconds?.let { ConfigValue.Int(it) } ?: ConfigValue.Null
        o["hasOAuth"] = ConfigValue.Bool(s.oauth != null)
        return ConfigValue.Obj(o)
    }

    /**
     * Saved prior servers for audit-revert, one JSON file per token in an
     * app-private directory the guest cannot see. Keeps the newest [cap].
     */
    class RevertVault(private val dir: File, private val cap: Int = 500) {
        fun save(s: MCPServerConfig): String {
            dir.mkdirs()
            val token = UUID.randomUUID().toString()
            File(dir, "$token.json").writeText(serverToJson(s).toString())
            prune()
            return token
        }

        fun load(token: String): MCPServerConfig? {
            if (!TOKEN_RE.matches(token)) return null
            val f = File(dir, "$token.json")
            if (!f.isFile) return null
            return runCatching { serverFromJson(JSONObject(f.readText())) }.getOrNull()
        }

        private fun prune() {
            val files = dir.listFiles { f -> f.name.endsWith(".json") } ?: return
            if (files.size <= cap) return
            files.sortedBy { it.lastModified() }.take(files.size - cap).forEach { it.delete() }
        }

        private companion object {
            val TOKEN_RE = Regex("^[0-9a-f-]{36}$")
        }
    }

    companion object {
        const val BASE = "mcp"
        const val MASK = "***"
        /** Field value `{RESTORE_KEY: token}`: audit-revert of a header / env write. */
        const val RESTORE_KEY = "minis_restore"
        /** Add payload `{RESTORE_TOKEN: token}`: audit-revert of a removal. */
        const val RESTORE_TOKEN = "restore_token"
        const val MIN_TIMEOUT = 1
        const val MAX_TIMEOUT = 900
        const val DEFAULT_TIMEOUT = 60

        private val ENV_REF = Regex("^\\$\\$[A-Za-z_][A-Za-z0-9_]*$")
        private val ID_BAD = Regex("[\\s./]")

        const val SUMMARY_DESCRIPTION =
            "MCP (Model Context Protocol) servers, Settings > MCP Integrations; stored in " +
                "/var/minis/mcp-servers/servers.json. Minis supports MCP natively: an empty list only means none is " +
                "configured yet. `get mcp` lists them as {id, transport (http|stdio), enabled, target, note?, " +
                "startupTimeoutSeconds?, hasOAuth, headerKeys, envKeys} (supports --filter / --page); " +
                "`get mcp.<id>` returns one entry, `get mcp.<id>.<field>` one field. " +
                "Add: `add mcp '{\"id\":\"github\",\"url\":\"https://example.com/mcp\",\"headers\":{\"Authorization\":\"Bearer \$\$GITHUB_TOKEN\"}}'` " +
                "or `add mcp '{\"id\":\"fs\",\"command\":\"npx\",\"args\":[\"-y\",\"@modelcontextprotocol/server-filesystem\",\"/var/minis/workspace\"]}'` " +
                "(id, alias name: required, no spaces, dots or slashes; url OR command required; optional args, headers, " +
                "env, note, enabled (default true), startupTimeoutSeconds 1-900). " +
                "Edit: `set mcp.<id>.<field> <value-json>`; writable fields: enabled, note, url, command, args, headers, " +
                "env, startupTimeoutSeconds (null resets to 60 s; one of url / command must remain). " +
                "Remove: `set mcp.remove '\"<id>\"'`. Every write asks the user and can be reverted from the audit log. " +
                "Secrets: put \$\$ENV_VAR references in header / env values (resolved at runtime from App environment " +
                "variables) rather than literal tokens; header / env values read back as \"***\" unless they are a pure " +
                "\$\$VAR reference, and \"***\" in a write keeps the stored value. Runtime use: `minis-mcp-cli list --all`, " +
                "`minis-mcp-cli tools <server>`, `minis-mcp-cli call <server> <tool> [args]`, `minis-mcp-cli ping <server>`."

        /** `get mcp`: the summary list. Registered as the flat `mcp` field. */
        fun summaryField(repo: MCPRepository): ConfigField = ReadOnlyField(
            path = BASE,
            displayName = "MCP servers (summary)",
            description = SUMMARY_DESCRIPTION,
            valueSchema = ConfigSchema.Json,
            reader = {
                repo.reloadFromDisk()
                ConfigValue.Arr(repo.servers.value.sortedBy { it.id.lowercase() }.map { summaryValue(it) })
            },
        )

        fun summaryValue(s: MCPServerConfig): ConfigValue {
            val o = LinkedHashMap<String, ConfigValue>()
            o["id"] = ConfigValue.Str(s.id)
            o["transport"] = ConfigValue.Str(transportOf(s))
            o["enabled"] = ConfigValue.Bool(s.enabled)
            o["target"] = ConfigValue.Str(s.transportSummary)
            s.note?.takeIf { it.isNotBlank() }?.let { o["note"] = ConfigValue.Str(it) }
            s.startupTimeoutSeconds?.let { o["startupTimeoutSeconds"] = ConfigValue.Int(it) }
            o["hasOAuth"] = ConfigValue.Bool(s.oauth != null)
            o["headerKeys"] = ConfigValue.Arr(s.headers.keys.sorted().map { ConfigValue.Str(it) })
            o["envKeys"] = ConfigValue.Arr(s.env.keys.sorted().map { ConfigValue.Str(it) })
            return ConfigValue.Obj(o)
        }

        fun transportOf(s: MCPServerConfig): String = when {
            !s.command.isNullOrBlank() -> "stdio"
            !s.url.isNullOrBlank() -> "http"
            else -> "unknown"
        }

        /** A pure `$$VAR` reference stays; any other value becomes `***`. */
        fun redactSecret(value: String): String = if (ENV_REF.matches(value)) value else MASK

        fun redactedMap(m: Map<String, String>): ConfigValue =
            ConfigValue.Obj(m.toSortedMap().mapValues { ConfigValue.Str(redactSecret(it.value)) })

        /** Masks the string values of a headers / env object; anything else passes. */
        fun redactMapValue(v: ConfigValue): ConfigValue {
            val m = (v as? ConfigValue.Obj)?.value ?: return v
            if (m.size == 1 && m.containsKey(RESTORE_KEY)) return v
            return ConfigValue.Obj(m.mapValues { (_, x) -> if (x is ConfigValue.Str) ConfigValue.Str(redactSecret(x.value)) else x })
        }

        /** "KEY=***, X=$$TOKEN" for the readable sentence (values already masked). */
        private fun mapSummary(v: ConfigValue): String {
            val m = (v as? ConfigValue.Obj)?.value ?: return "(none)"
            if (m.containsKey(RESTORE_KEY)) return "(previous value)"
            if (m.isEmpty()) return "(none)"
            return m.entries.joinToString(", ") { (k, x) -> "$k=${(x as? ConfigValue.Str)?.value?.let(::redactSecret) ?: "?"}" }
        }

        /** A new server from an `add` payload (pure; [add] checks duplicates). */
        internal fun serverFromPayload(payload: ConfigValue): MCPServerConfig {
            val d = (payload as? ConfigValue.Obj)?.value
                ?: throw ConfigError.TypeMismatch("object, e.g. {\"id\":\"github\",\"url\":\"https://example.com/mcp\"}")
            fun string(key: String): String? = when (val v = d[key]) {
                null, ConfigValue.Null -> null
                is ConfigValue.Str -> v.value.trim().ifEmpty { null }
                else -> throw ConfigError.InvalidValue("$key must be a string")
            }
            val id = string("id") ?: string("name")
                ?: throw ConfigError.InvalidValue("id is required (the server name, e.g. \"github\")")
            if (ID_BAD.containsMatchIn(id)) throw ConfigError.InvalidValue("id must not contain spaces, dots or slashes")
            val url = string("url")
            val command = string("command")
            if (url == null && command == null) throw ConfigError.InvalidValue("either url (HTTP) or command (STDIO) is required")
            url?.let { validateUrl(it) }
            val enabled = when (val v = d["enabled"]) {
                null, ConfigValue.Null -> true
                is ConfigValue.Bool -> v.value
                else -> throw ConfigError.InvalidValue("enabled must be true or false")
            }
            val timeout = when (val v = d["startupTimeoutSeconds"]) {
                null, ConfigValue.Null -> null
                is ConfigValue.Int -> v.value.takeIf { it in MIN_TIMEOUT..MAX_TIMEOUT }
                    ?: throw ConfigError.InvalidValue("startupTimeoutSeconds must be an integer $MIN_TIMEOUT-$MAX_TIMEOUT")
                else -> throw ConfigError.InvalidValue("startupTimeoutSeconds must be an integer $MIN_TIMEOUT-$MAX_TIMEOUT")
            }
            return MCPServerConfig(
                id = id,
                note = string("note"),
                enabled = enabled,
                url = url,
                headers = d["headers"]?.takeIf { it != ConfigValue.Null }?.let { newSecretMap(it, "headers") }.orEmpty(),
                command = command,
                args = d["args"]?.takeIf { it != ConfigValue.Null }?.let { stringList(it, "args") }.orEmpty(),
                env = d["env"]?.takeIf { it != ConfigValue.Null }?.let { newSecretMap(it, "env") }.orEmpty(),
                startupTimeoutSeconds = timeout,
            )
        }

        private fun validateUrl(url: String) {
            val lower = url.lowercase()
            if (!lower.startsWith("http://") && !lower.startsWith("https://") && !lower.startsWith("\$\$")) {
                throw ConfigError.InvalidValue("url must start with http:// or https://")
            }
        }

        private fun checkTransport(s: MCPServerConfig): MCPServerConfig {
            if (s.url.isNullOrBlank() && s.command.isNullOrBlank()) {
                throw ConfigError.InvalidValue("an MCP server needs a url or a command; set the other one first")
            }
            return s
        }

        private fun optString(v: ConfigValue): String? = when (v) {
            ConfigValue.Null -> null
            is ConfigValue.Str -> v.value.trim().ifEmpty { null }
            else -> throw ConfigError.TypeMismatch("string or null")
        }

        /**
         * [FIX-261130-04] A new server's headers / env. "***" is the
         * placeholder reads print; on `set` it means "keep the stored value",
         * but a new server has none, so it was stored as the literal secret
         * and sent to the server (iOS and Windows refuse it).
         */
        internal fun newSecretMap(v: ConfigValue, what: String): Map<String, String> {
            val m = stringMap(v, what)
            m.entries.firstOrNull { it.value == MASK }?.let {
                throw ConfigError.InvalidValue(
                    "$what.${it.key} is \"$MASK\", the placeholder reads print for a hidden value; a new server " +
                        "has no stored value to keep - give the real value or a \$\$ENV_VAR reference",
                )
            }
            return m
        }

        internal fun stringMap(v: ConfigValue, what: String): Map<String, String> {
            val m = (v as? ConfigValue.Obj)?.value
                ?: throw ConfigError.InvalidValue("$what must be a JSON object of strings")
            val out = LinkedHashMap<String, String>()
            for ((k, x) in m) {
                if (k.isBlank()) throw ConfigError.InvalidValue("$what keys must not be empty")
                out[k] = (x as? ConfigValue.Str)?.value ?: throw ConfigError.InvalidValue("$what.$k must be a string")
            }
            return out
        }

        internal fun stringList(v: ConfigValue, what: String): List<String> {
            val a = (v as? ConfigValue.Arr)?.value ?: throw ConfigError.InvalidValue("$what must be a JSON array of strings")
            return a.map { (it as? ConfigValue.Str)?.value ?: throw ConfigError.InvalidValue("$what must contain only strings") }
        }

        private fun mapValue(m: Map<String, String>): ConfigValue = ConfigValue.Obj(m.mapValues { ConfigValue.Str(it.value) })

        /** Full, unredacted copy of a server for [RevertVault]. */
        internal fun serverToJson(s: MCPServerConfig): JSONObject = JSONObject().apply {
            put("id", s.id)
            s.note?.let { put("note", it) }
            put("enabled", s.enabled)
            s.url?.let { put("url", it) }
            put("headers", JSONObject(s.headers))
            s.command?.let { put("command", it) }
            put("args", JSONArray(s.args))
            put("env", JSONObject(s.env))
            s.startupTimeoutSeconds?.let { put("startupTimeoutSeconds", it) }
            s.oauth?.let { put("oauth", it.toJson()) }
            put("createdAt", s.createdAt)
        }

        internal fun serverFromJson(o: JSONObject): MCPServerConfig {
            fun map(key: String): Map<String, String> {
                val obj = o.optJSONObject(key) ?: return emptyMap()
                val out = LinkedHashMap<String, String>()
                for (k in obj.keys()) out[k] = obj.optString(k, "")
                return out
            }
            val args = o.optJSONArray("args")?.let { a -> (0 until a.length()).map { a.optString(it) } }.orEmpty()
            return MCPServerConfig(
                id = o.getString("id"),
                note = if (o.has("note")) o.optString("note") else null,
                enabled = o.optBoolean("enabled", true),
                url = if (o.has("url")) o.optString("url") else null,
                headers = map("headers"),
                command = if (o.has("command")) o.optString("command") else null,
                args = args,
                env = map("env"),
                startupTimeoutSeconds = if (o.has("startupTimeoutSeconds")) o.optInt("startupTimeoutSeconds") else null,
                oauth = MCPOAuthConfig.fromJson(o.optJSONObject("oauth")),
                createdAt = o.optLong("createdAt", System.currentTimeMillis()),
            )
        }
    }
}
