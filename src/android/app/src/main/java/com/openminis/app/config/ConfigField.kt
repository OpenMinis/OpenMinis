package com.openminis.app.config

import com.openminis.app.config.readable.ConfigReadable

/**
 * One configurable setting. Concrete kinds: [com.openminis.app.config.fields.PrefsBoolField]
 * etc. for SharedPreferences-backed scalars; [com.openminis.app.config.fields.ClosureField]
 * when the storage backend is something more bespoke (a repository, a DB row, an
 * in-process singleton). Mirrors iOS `ConfigField` (Shared/Config/ConfigField.swift).
 */
interface ConfigField {
    /** Dot-path id, e.g. `appearance.theme` or `models.<uuid>.maxOutputTokens`. */
    val path: String

    /** Human-readable label rendered in the confirm dialog and topic-help. */
    val displayName: String

    /** One-line description rendered in topic-help. */
    val description: String

    val valueSchema: ConfigSchema
    val access: ConfigAccess
    val risk: ConfigRisk

    /** Whether `audit-revert` may roll a write back. */
    val revertable: Boolean

    /**
     * [T-config-readable] How a change to this field reads to the person
     * approving it (confirmation dialog) and reviewing it (Logs → Config
     * Changes). Deliberately has NO default: a new field does not compile
     * until it says how its values read. [ConfigReadable.generic] is the
     * explicit opt-out. Mirrors iOS `ConfigField.readable`.
     */
    val readable: ConfigReadable

    /**
     * [T-android-config-feature-unavailable] Non-null when the field's
     * underlying feature does not exist on this device / OS version (e.g. the
     * Android 16 "Live Updates" surface on a device without it). The bridge
     * short-circuits BOTH reads and writes with a `feature_unavailable` error
     * BEFORE validation and before the confirmation dialog — the Settings UI
     * already blocks these entries, and minis-config must not be a side door
     * around that gate.
     *
     * Default null = available everywhere; only [UnavailableField] overrides.
     * Mirrors iOS `ConfigField.unavailableReason` (dba46d42).
     */
    val unavailableReason: String?
        get() = null

    /**
     * [FEAT-261021-03] Rewrites a `set` value before validation and the
     * confirmation dialog (e.g. a proxy's name -> `proxy:<id>`), so the user
     * approves - and the audit log records - what will be stored. Default:
     * unchanged. Mirrors iOS `ConfigField.normalize`.
     */
    fun normalize(value: ConfigValue): ConfigValue = value

    /**
     * [FEAT-261021-03] Checks beyond the schema, run on the normalized value
     * BEFORE the confirmation dialog, so a value that cannot be stored is
     * refused without asking the user first. Throws [ConfigError]. Mirrors
     * iOS `ConfigField.validate`.
     */
    fun validate(value: ConfigValue) {}

    /**
     * [FEAT-261129-01] The copy of [value] that may be shown in the
     * confirmation sheet and written to the audit log. Default: unchanged.
     * A field holding secrets inside a structured value (MCP headers / env)
     * masks them here; the writer still receives the real value.
     */
    fun redactForDisplay(value: ConfigValue): ConfigValue = value

    /**
     * [FEAT-261129-01] What the audit row records as this field's old value,
     * given [readValue] (what [read] returned just before the write). Default:
     * [readValue], which audit-revert writes back. A field whose [read] is
     * redacted returns a restore reference here instead, so a revert can put
     * the real value back without the secret ever entering the audit log.
     */
    fun auditOldValue(readValue: ConfigValue): ConfigValue = readValue

    /** Read the current value. May throw [ConfigError] on backend failure. */
    fun read(): ConfigValue

    /** Apply [value]. Schema validation runs in the bridge before this. */
    fun write(value: ConfigValue)

    /** Top-level scope = first dot segment. Used for audit `--scope` filtering. */
    val scope: String
        get() = path.substringBefore('.', missingDelimiterValue = "unknown")
}

/**
 * [T-android-config-feature-unavailable] Wraps a real field so its path stays
 * REGISTERED (help/list keep showing it with correct metadata) while every read
 * and write is refused with `feature_unavailable` plus [reason].
 *
 * Keeping the path registered is the point: the agent gets a precise "this
 * device can't do that, and retrying won't help" instead of a confusing
 * `unknown_path` that looks like a typo. Mirrors iOS `UnavailableField`.
 */
class UnavailableField(
    private val delegate: ConfigField,
    private val reason: String,
) : ConfigField by delegate {
    override val unavailableReason: String = reason
}
