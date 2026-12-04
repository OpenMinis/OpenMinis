package com.openminis.app.data

import android.content.Context
import com.openminis.app.provider.ModelRequestConcurrency

/** Device-local model request cap, stored and applied independently per provider instance. */
object ModelRequestSettings {
    private const val PREFS = "model_request_settings"
    private const val KEY_PREFIX = "model.requests.maxConcurrency."
    private const val LEGACY_KEY_MAX_CONCURRENCY = "model.requests.maxConcurrency"

    fun maxConcurrent(context: Context, instanceId: String): Int {
        val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_PREFIX + instanceId, null)
            // Preserve the former global cap on upgrades until a user saves an
            // instance-specific value for that provider.
            ?: prefs.getString(LEGACY_KEY_MAX_CONCURRENCY, null)
        return resolve(raw)
    }

    /** Apply settings for this instance as soon as its provider is constructed. */
    fun prime(context: Context, instanceId: String) {
        ModelRequestConcurrency.scheduler.updateLimit(instanceId, maxConcurrent(context, instanceId))
    }

    fun setMaxConcurrent(context: Context, instanceId: String, value: Int): Boolean {
        if (value !in MIN_CONCURRENCY..MAX_CONCURRENCY) return false
        context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_PREFIX + instanceId, value.toString())
            .apply()
        ModelRequestConcurrency.scheduler.updateLimit(instanceId, value)
        return true
    }

    @Deprecated("Specify provider instance id")
    fun maxConcurrent(context: Context): Int = resolve(
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("model.requests.maxConcurrency", null),
    )
    @Deprecated("Specify provider instance id")
    fun prime(context: Context) = Unit
    @Deprecated("Specify provider instance id")
    fun setMaxConcurrent(context: Context, value: Int): Boolean = value in MIN_CONCURRENCY..MAX_CONCURRENCY

    internal fun resolve(raw: String?): Int {
        if (raw == null) return DEFAULT_CONCURRENCY
        val parsed = raw.trim().toIntOrNull() ?: return DEFAULT_CONCURRENCY
        return parsed.takeIf { it in MIN_CONCURRENCY..MAX_CONCURRENCY } ?: DEFAULT_CONCURRENCY
    }

    const val DEFAULT_CONCURRENCY = 3
    const val MIN_CONCURRENCY = 2
    const val MAX_CONCURRENCY = 999
}
