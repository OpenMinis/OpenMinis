package com.openminis.app.config

import com.openminis.app.config.readable.ConfigReadable
import org.json.JSONArray
import org.json.JSONObject

/**
 * [FEAT-261125-39] A field whose `set` DOES something instead of storing a
 * value (`providers.<id>.refreshModels true`). It goes through the same
 * resolve -> confirmation dialog -> audit path as any write; the bridge calls
 * [perform] where it would call [ConfigField.write], puts the outcome in the
 * response (`applied[].result`) and in the audit row's new value, and turns a
 * failed action into an `ok: false` response instead of a silent success.
 *
 * An action is never revertable: there is no old value to put back.
 */
interface ConfigActionField : ConfigField {
    /** Run the action. Never throws for an ordinary failure: that is a result. */
    fun perform(value: ConfigValue): ConfigActionResult
}

/**
 * What an action did. [error] is a short code (`refresh_failed`), [reason] a
 * sentence the agent can relay; both are null when [ok]. [data] is the
 * action's own fields (counts, source, ...). Nothing in here may carry a
 * credential.
 */
data class ConfigActionResult(
    val ok: Boolean,
    val error: String?,
    val reason: String?,
    val data: Map<String, Any?>,
) {
    /** `{ok, error?, reason?, ...data}`: `applied[].result` and the audit row's new value. */
    fun toJson(): JSONObject = JSONObject().apply {
        put("ok", ok)
        if (error != null) put("error", error)
        if (reason != null) put("reason", reason)
        for ((k, v) in data) put(k, v ?: JSONObject.NULL)
    }

    companion object {
        fun failure(error: String, reason: String, data: Map<String, Any?> = emptyMap()): ConfigActionResult =
            ConfigActionResult(ok = false, error = error, reason = reason, data = data)

        /**
         * The batch's response once its actions have run. [failed] holds the
         * `{path, result}` of every action that did not succeed: with any, the
         * response is `ok: false` carrying the first one's `error` / `reason`
         * and all of them under `failed_actions` - the rows that did apply
         * (and their audit ids) stay listed, since they happened.
         */
        fun finish(response: JSONObject, failed: List<JSONObject>): JSONObject {
            val first = failed.firstOrNull() ?: return response
            val result = first.optJSONObject("result") ?: JSONObject()
            response.put("ok", false)
            response.put("error", result.optString("error", "action_failed"))
            response.put("reason", result.optString("reason", "The action did not succeed."))
            response.put("failed_actions", JSONArray(failed))
            response.put("user_message", result.optString("reason", "The action did not succeed."))
            return response
        }
    }
}

/**
 * [FEAT-261125-39] An action field built from closures, like
 * [com.openminis.app.config.fields.ClosureField]. [validator] runs before the
 * confirmation dialog, so a request that cannot run is refused without
 * asking the user.
 */
class ActionField(
    override val path: String,
    override val displayName: String,
    override val description: String,
    override val valueSchema: ConfigSchema,
    override val risk: ConfigRisk = ConfigRisk.NORMAL,
    override val readable: ConfigReadable,
    private val reader: () -> ConfigValue,
    private val validator: (ConfigValue) -> Unit,
    private val action: (ConfigValue) -> ConfigActionResult,
) : ConfigActionField {
    override val access: ConfigAccess get() = ConfigAccess.READWRITE
    override val revertable: Boolean get() = false
    override fun validate(value: ConfigValue) = validator(value)
    override fun read(): ConfigValue = reader()
    override fun perform(value: ConfigValue): ConfigActionResult {
        valueSchema.validate(value)
        validator(value)
        return action(value)
    }

    /** For a caller that only knows [ConfigField]: a failed action is an error. */
    override fun write(value: ConfigValue) {
        val result = perform(value)
        if (!result.ok) throw ConfigError.InvalidValue(result.reason ?: result.error ?: "action failed")
    }
}
