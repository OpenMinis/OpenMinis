package com.openminis.app.config.collections

import com.openminis.app.config.ConfigActionResult
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.repository.CodexDiscoveryAuthException
import com.openminis.app.data.repository.ProviderRepository.ModelRefreshOutcome
import com.openminis.app.data.repository.ProviderRepository.ModelRefreshSource
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

/**
 * [FEAT-261125-39] `minis-config set providers.<id>.refreshModels true`: the
 * Settings page's "Refresh model list", run for minis-config and told back
 * as a result.
 *
 * It is the same refresh the button starts (the caller passes the
 * repository's `refreshModels(instance, forceRefresh = true)`), so what a
 * provider with no key, no list to ask, or a failing endpoint does is exactly
 * what the page shows - but where the page prints a sentence under the row,
 * this answers `ok: false` with the reason. Success means the provider's own
 * list was used; a stand-in (the built-in list, models.dev, the list that was
 * already there) is reported as a failure that says which one stayed.
 *
 * Kept free of Android types so a JVM test can drive it.
 */
object ProviderModelRefresh {
    /** How this caller reads in the log, next to the button's own refresh. */
    const val CALLER = "refreshModels(config)"

    /** The offload call must end; a provider that never answers is a failure. */
    const val TIMEOUT_MS = 120_000L

    /**
     * Runs [refresh] for [instance] and waits for it. [secret] is the
     * instance's stored credential, if any: it is cut out of every message
     * (some providers echo the key they refused).
     */
    fun run(
        instance: ProviderInstance?,
        secret: String?,
        timeoutMs: Long = TIMEOUT_MS,
        refresh: suspend (ProviderInstance) -> ModelRefreshOutcome,
    ): ConfigActionResult {
        if (instance == null) {
            return ConfigActionResult.failure("unknown_provider", "This provider no longer exists.")
        }
        val outcome = try {
            runBlocking { withTimeout(timeoutMs) { refresh(instance) } }
        } catch (e: TimeoutCancellationException) {
            return ConfigActionResult.failure(
                "timeout",
                "The provider did not answer within ${timeoutMs / 1000} s; the model list was left as it was.",
            )
        } catch (e: CodexDiscoveryAuthException) {
            // The page shows "sign in again" for this one.
            return ConfigActionResult.failure(
                "auth_failed",
                "The provider rejected the saved sign-in (HTTP ${e.status}). Ask the user to sign in again in " +
                    "Settings → the provider, then refresh.",
            )
        } catch (e: Exception) {
            return ConfigActionResult.failure(
                "refresh_failed",
                "The model list could not be refreshed: ${scrub(e.message ?: e.javaClass.simpleName, secret)}",
            )
        }
        val result = result(outcome, secret)
        // The page refreshes a disabled provider too; say that its models
        // are still not offered to chats.
        return if (instance.isEnabled) result else result.copy(data = result.data + ("warning" to DISABLED_WARNING))
    }

    const val DISABLED_WARNING =
        "This provider is disabled: its list was refreshed, but its models stay unavailable until it is enabled."

    /** The outcome as the action's result (the page's subtitle, as data). */
    fun result(o: ModelRefreshOutcome, secret: String? = null): ConfigActionResult {
        val data = linkedMapOf<String, Any?>(
            "source" to sourceName(o.source),
            "total" to o.total,
            "added" to o.added,
            "removed" to o.removed,
            "listIncomplete" to o.listIncomplete,
        )
        val error = o.vendorError?.let { scrub(it, secret) }
            ?: return ConfigActionResult(ok = true, error = null, reason = null, data = data)
        val kept = when (o.source) {
            ModelRefreshSource.BUILT_IN -> "${o.added} built-in model(s) were added instead; ${o.total} in the list now."
            ModelRefreshSource.MODELS_DEV -> "The models.dev catalogue filled the empty list instead (${o.total} models)."
            ModelRefreshSource.KEPT, ModelRefreshSource.VENDOR -> "The list was left as it was (${o.total} models)."
        }
        return ConfigActionResult.failure(
            "refresh_failed",
            "The provider's own model list was not used: $error. $kept",
            data,
        )
    }

    private fun sourceName(s: ModelRefreshSource): String = when (s) {
        // The names iOS answers with, plus "kept".
        ModelRefreshSource.VENDOR -> "vendor"
        ModelRefreshSource.BUILT_IN -> "built-in"
        ModelRefreshSource.MODELS_DEV -> "models.dev"
        ModelRefreshSource.KEPT -> "kept"
    }

    /** [message] without the credential, however the provider quoted it. */
    internal fun scrub(message: String, secret: String?): String =
        if (secret.isNullOrEmpty() || secret.length < 6) message else message.replace(secret, "•••")
}
