package com.openminis.app.config.fields

import com.openminis.app.config.ConfigAccess
import com.openminis.app.config.ConfigError
import com.openminis.app.config.ConfigField
import com.openminis.app.config.ConfigRisk
import com.openminis.app.config.ConfigSchema
import com.openminis.app.config.ConfigValue
import com.openminis.app.config.readable.ConfigReadable

/**
 * Hand-rolled field — use when the storage backend is not a simple
 * SharedPreferences key (a repository, a DB row, a singleton). Mirrors
 * iOS `ClosureField`.
 *
 * Schema validation runs in the bridge before [writer] is invoked; the
 * writer may still throw [ConfigError] on extra invariants ("the new
 * primary group must already exist").
 */
class ClosureField(
    override val path: String,
    override val displayName: String,
    override val description: String,
    override val valueSchema: ConfigSchema,
    override val access: ConfigAccess = ConfigAccess.READWRITE,
    override val risk: ConfigRisk = ConfigRisk.NORMAL,
    override val revertable: Boolean = true,
    /** [T-config-readable] Required (no default) — see [ConfigField.readable]. */
    override val readable: ConfigReadable,
    private val reader: () -> ConfigValue,
    private val writer: (ConfigValue) -> Unit,
    /** [FEAT-261021-03] See [ConfigField.normalize]. */
    private val normalizer: ((ConfigValue) -> ConfigValue)? = null,
    /** [FEAT-261021-03] See [ConfigField.validate]. */
    private val validator: ((ConfigValue) -> Unit)? = null,
    /** [FEAT-261129-01] See [ConfigField.redactForDisplay]. */
    private val displayRedactor: ((ConfigValue) -> ConfigValue)? = null,
    /** [FEAT-261129-01] See [ConfigField.auditOldValue]. */
    private val auditOldCapture: ((ConfigValue) -> ConfigValue)? = null,
) : ConfigField {
    override fun normalize(value: ConfigValue): ConfigValue = normalizer?.invoke(value) ?: value
    override fun validate(value: ConfigValue) {
        validator?.invoke(value)
    }
    override fun redactForDisplay(value: ConfigValue): ConfigValue = displayRedactor?.invoke(value) ?: value
    override fun auditOldValue(readValue: ConfigValue): ConfigValue = auditOldCapture?.invoke(readValue) ?: readValue
    override fun read(): ConfigValue = reader()
    override fun write(value: ConfigValue) {
        valueSchema.validate(value)
        writer(value)
    }
}

/**
 * A read-only field. Useful for stats / status surfaces (audit log
 * usage, summary aggregates). Any write attempt returns
 * `permission_denied`; the bridge shouldn't even reach `write` since
 * `access = READONLY`, but we throw to be safe.
 */
class ReadOnlyField(
    override val path: String,
    override val displayName: String,
    override val description: String,
    override val valueSchema: ConfigSchema,
    override val risk: ConfigRisk = ConfigRisk.NORMAL,
    private val reader: () -> ConfigValue,
) : ConfigField {
    override val access: ConfigAccess get() = ConfigAccess.READONLY
    override val revertable: Boolean get() = false
    override val readable: ConfigReadable get() = ConfigReadable.notWritable
    override fun read(): ConfigValue = reader()
    override fun write(value: ConfigValue) {
        throw ConfigError.PermissionDenied("Read-only")
    }
}

/**
 * A field that exists purely to be hidden. The registry keeps it
 * around so the bridge can return a precise `permission_denied` rather
 * than leaking implementation details with `unknown_path`.
 */
class HiddenField(
    override val path: String,
    override val displayName: String,
    override val description: String,
    private val reason: String,
) : ConfigField {
    override val valueSchema: ConfigSchema get() = ConfigSchema.Json
    override val access: ConfigAccess get() = ConfigAccess.HIDDEN
    override val risk: ConfigRisk get() = ConfigRisk.DESTRUCTIVE
    override val revertable: Boolean get() = false
    override val readable: ConfigReadable get() = ConfigReadable.notWritable
    override fun read(): ConfigValue {
        throw ConfigError.PermissionDenied(reason)
    }
    override fun write(value: ConfigValue) {
        throw ConfigError.PermissionDenied(reason)
    }
}
