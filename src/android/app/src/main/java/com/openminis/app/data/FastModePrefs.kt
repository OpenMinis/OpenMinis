package com.openminis.app.data

import android.content.Context
import android.content.SharedPreferences

/**
 * [T-speed-tier] The speed the user asked for. Wire values are what the
 * Responses API takes in `service_tier`; STANDARD omits the key entirely.
 *
 * FAST is `"priority"`, not `"fast"`: "Fast" is only the UI name (openai/codex
 * `ServiceTier::Fast` serializes to "priority"), and a literal "fast" is
 * rejected with HTTP 400 (CLIProxyAPI issue #5924).
 */
enum class SpeedTier(val storageValue: String, val wireValue: String?) {
    STANDARD("off", null),
    FAST("fast", "priority"),
    ULTRAFAST("ultrafast", "ultrafast"),
    ;

    companion object {
        fun fromStorage(value: String?): SpeedTier? = entries.firstOrNull { it.storageValue == value }
    }
}

/**
 * [T-codex-fast-mode] App-level persisted speed choice (was a Fast Mode
 * boolean mirroring iOS UserDefaults key `codexFastModeEnabled`, commit
 * fb671083). Durable and shared across sessions: switching to another chat
 * reads the same choice.
 *
 * The provider layer has no Context, and the choice is read at REQUEST-BUILD
 * time so a change applies to the very next request of an ongoing session —
 * including offload / title-gen calls that never pass through the
 * ChatViewModel. To make that possible, [prime] captures the application
 * context once at app startup (MinisApp.onCreate) and warms a volatile cache;
 * the context-free [tier] / [isEnabled] are then safe from any request builder.
 *
 * [T-speed-tier] Storage went from a boolean to three states:
 *  - the tier lives under [KEY_TIER] as "off" / "fast" / "ultrafast";
 *  - an install that only has the legacy boolean [KEY_LEGACY_ENABLED] is
 *    migrated in [prime] (true → FAST, false/absent → STANDARD) and the result
 *    written to [KEY_TIER], so the migration runs once;
 *  - every write keeps the legacy boolean in step (true for FAST and
 *    ULTRAFAST), so a downgrade to a build that only reads the boolean still
 *    sees Fast Mode as the user left it instead of silently turning it off.
 * An unreadable [KEY_TIER] value (a future build's new tier) falls back to the
 * legacy boolean for the same reason.
 */
object FastModePrefs {
    private const val PREFS = "minis_fast_mode_prefs"
    private const val KEY_LEGACY_ENABLED = "codexFastModeEnabled"
    private const val KEY_TIER = "codexSpeedTier"
    /** [T-android-ultrafast-align] iOS `catalogUltrafastKey`. */
    private const val KEY_CATALOG_ULTRAFAST = "codexCatalogUltrafastModels"
    /** [FIX-261118-02] Ids the last catalogue listed with service tiers at all. */
    private const val KEY_CATALOG_TIERED = "codexCatalogTieredModels"

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var cachedTier: SpeedTier = SpeedTier.STANDARD

    @Volatile
    private var cachedCatalogUltrafast: List<String> = emptyList()

    @Volatile
    private var cachedCatalogTiered: List<String> = emptyList()

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * The migration rule, kept pure for unit tests. [storedTier] is the raw
     * [KEY_TIER] value (null when absent), [legacyEnabled] the legacy boolean
     * (null when absent).
     */
    internal fun resolveStoredTier(storedTier: String?, legacyEnabled: Boolean?): SpeedTier =
        SpeedTier.fromStorage(storedTier)
            ?: if (legacyEnabled == true) SpeedTier.FAST else SpeedTier.STANDARD

    /** Capture the app context, migrate the legacy boolean once, warm the cache. Called from MinisApp.onCreate. */
    fun prime(context: Context) {
        appContext = context.applicationContext
        val p = prefs(context)
        val stored = p.getString(KEY_TIER, null)
        val legacy = if (p.contains(KEY_LEGACY_ENABLED)) p.getBoolean(KEY_LEGACY_ENABLED, false) else null
        val tier = resolveStoredTier(stored, legacy)
        cachedTier = tier
        cachedCatalogUltrafast = p.getString(KEY_CATALOG_ULTRAFAST, null).orEmpty()
            .split(',').filter { it.isNotBlank() }
        cachedCatalogTiered = p.getString(KEY_CATALOG_TIERED, null).orEmpty()
            .split(',').filter { it.isNotBlank() }
        if (stored == null) {
            p.edit().putString(KEY_TIER, tier.storageValue).apply()
        }
    }

    /**
     * Context-free read for request builders: the tier the USER chose. The
     * tier actually sent also depends on the model (see [SpeedTiers.effective]).
     * STANDARD before [prime] has ever run — matches a fresh install, and prime
     * runs before any request can be built.
     */
    fun tier(): SpeedTier = cachedTier

    /** True for FAST and ULTRAFAST: the user asked for a faster tier than standard. */
    fun isEnabled(): Boolean = cachedTier != SpeedTier.STANDARD

    fun setTier(context: Context, tier: SpeedTier) {
        cachedTier = tier
        prefs(context).edit()
            .putString(KEY_TIER, tier.storageValue)
            .putBoolean(KEY_LEGACY_ENABLED, tier != SpeedTier.STANDARD)
            .apply()
    }

    /**
     * [T-android-ultrafast-align] Lowercased ids whose Codex catalogue entry
     * declares an "ultrafast" tier, as of the last discovery (iOS
     * `catalogUltrafastKey`). Persisted so a request made before this launch's
     * discovery still knows it; empty until a discovery has run.
     */
    fun catalogUltrafastIds(): List<String> = cachedCatalogUltrafast

    /**
     * [FIX-261118-02] Lowercased ids the last successful discovery listed WITH
     * service tiers (whatever they were). An id here and not in
     * [catalogUltrafastIds] is one the catalogue describes without Ultrafast.
     * Kept across launches and across a failed discovery (a failure records
     * nothing), so the last good answer stands. Empty on an install that has
     * not discovered since this was added - then only the whitelist speaks.
     */
    fun catalogTieredIds(): List<String> = cachedCatalogTiered

    /**
     * Written by every successful Codex discovery (network or cache hit): the
     * whole lists, replacing the last ones. [tiered] null leaves that list as
     * it is.
     */
    fun recordCatalogUltrafast(context: Context?, ids: List<String>, tiered: List<String>? = null) {
        val lowered = ids.map { it.lowercase() }.distinct()
        cachedCatalogUltrafast = lowered
        val loweredTiered = tiered?.map { it.lowercase() }?.distinct()
        if (loweredTiered != null) cachedCatalogTiered = loweredTiered
        val ctx = context ?: appContext ?: return
        prefs(ctx).edit().apply {
            putString(KEY_CATALOG_ULTRAFAST, lowered.joinToString(","))
            if (loweredTiered != null) putString(KEY_CATALOG_TIERED, loweredTiered.joinToString(","))
        }.apply()
    }

    /**
     * [T-android-xai-priority] Set ONLY the in-memory cache, with no Context and
     * no persistence. Exists so JVM unit tests can exercise the real read path
     * that request builders consult — there is no Robolectric in this module,
     * so the Context-taking setter is unusable there. Not for production use: a
     * write here is lost on restart.
     */
    @androidx.annotation.VisibleForTesting
    internal fun setCachedEnabledForTest(enabled: Boolean) {
        cachedTier = if (enabled) SpeedTier.FAST else SpeedTier.STANDARD
    }

    @androidx.annotation.VisibleForTesting
    internal fun setCachedTierForTest(tier: SpeedTier) {
        cachedTier = tier
    }
}

/**
 * [T-speed-tier] Which tiers a model may use, and the tier a request actually
 * sends.
 */
object SpeedTiers {
    /**
     * FALLBACK Ultrafast whitelist, matched as a lowercased id prefix (iOS
     * `ultrafastModelPrefixes`). Consulted only when no catalogue describes
     * the model (see [supportsUltrafast]).
     *
     * [FIX-261118-02] GPT-6.2 Sol only (dotted, or dashed by a relay): it is
     * the one model the Codex catalogue declares "ultrafast" for. gpt-6-astra
     * was here from the speed docs; the catalogue lists it with "priority"
     * alone, so it is gone.
     *
     * Callers must also be on the Responses path (Codex OAuth or a
     * useResponsesAPI instance); xAI never gets Ultrafast (Priority only).
     */
    internal val ULTRAFAST_MODEL_PREFIXES = listOf("gpt-6.2-sol", "gpt-6-2-sol")

    /** The whitelist check alone (by id). Prefer the [LLMModel] overload. */
    fun supportsUltrafast(modelId: String): Boolean {
        val id = modelId.lowercase()
        return ULTRAFAST_MODEL_PREFIXES.any { id.startsWith(it) }
    }

    /**
     * [FIX-261118-02] What the Codex catalogue says about Ultrafast for
     * [model]: true / false when it describes the model, null when it does not.
     *  1. the model's own catalogue entry ([LLMModel.serviceTiers]) is final;
     *  2. else the lists the last successful discovery recorded - declared
     *     ([catalogIds]) or listed with other tiers only ([tieredIds]). They
     *     outlive a failed discovery and cover the same id on another instance;
     *  3. else null: nothing describes it.
     */
    fun catalogVerdict(
        model: com.openminis.app.data.model.LLMModel,
        catalogIds: Collection<String> = FastModePrefs.catalogUltrafastIds(),
        tieredIds: Collection<String> = FastModePrefs.catalogTieredIds(),
    ): Boolean? {
        model.serviceTiers?.let { own -> return own.any { it == SpeedTier.ULTRAFAST.wireValue } }
        val id = model.id.lowercase()
        if (id in catalogIds) return true
        if (id in tieredIds) return false
        return null
    }

    /** Whether the Codex catalogue declares "ultrafast" for [model] (see [catalogVerdict]). */
    fun catalogDeclaresUltrafast(
        model: com.openminis.app.data.model.LLMModel,
        catalogIds: Collection<String> = FastModePrefs.catalogUltrafastIds(),
        tieredIds: Collection<String> = FastModePrefs.catalogTieredIds(),
    ): Boolean = catalogVerdict(model, catalogIds, tieredIds) == true

    /**
     * Whether [model] may use Ultrafast (same rule as iOS `supportsUltrafast`).
     *
     * [FIX-261118-02] The catalogue decides when it describes the model: no
     * "ultrafast" there means no Ultrafast, whitelisted or not. The whitelist
     * answers only for a model no catalogue describes. This replaces the
     * union rule of T-android-ultrafast-align.
     */
    fun supportsUltrafast(
        model: com.openminis.app.data.model.LLMModel,
        catalogIds: Collection<String> = FastModePrefs.catalogUltrafastIds(),
        tieredIds: Collection<String> = FastModePrefs.catalogTieredIds(),
    ): Boolean = catalogVerdict(model, catalogIds, tieredIds) ?: supportsUltrafast(model.id)

    /**
     * The tier to send (and to show) for [chosen] on [model]. Ultrafast on a
     * model that may not use it (see [supportsUltrafast]), or on a path that
     * cannot carry it ([ultrafastPathAllowed] false), falls back to FAST. The
     * user's stored choice is left alone, so moving back to an allowed model
     * restores Ultrafast.
     */
    fun effective(
        chosen: SpeedTier,
        model: com.openminis.app.data.model.LLMModel,
        ultrafastPathAllowed: Boolean = true,
        catalogIds: Collection<String> = FastModePrefs.catalogUltrafastIds(),
        tieredIds: Collection<String> = FastModePrefs.catalogTieredIds(),
    ): SpeedTier =
        if (chosen == SpeedTier.ULTRAFAST && !(ultrafastPathAllowed && supportsUltrafast(model, catalogIds, tieredIds))) {
            SpeedTier.FAST
        } else {
            chosen
        }

    /**
     * [T-android-ultrafast-align] Port of iOS
     * `SpeedTierSettings.ultrafastUnsupportedNote`: a log line for a request
     * where Ultrafast was chosen but is not what the model / account supports,
     * or null when there is nothing to report (another tier chosen, Ultrafast
     * declared by the catalogue, or a non-gpt id - xAI has its own "priority"
     * path, so a line there would be wrong). Two cases:
     *  - the model is not offered Ultrafast: the request goes out as Fast
     *    ("priority");
     *  - the model is offered only by the whitelist and the catalogue does not
     *    declare it: "ultrafast" is sent, but an account without the
     *    entitlement gets a 200 served at Standard, and the echo cannot tell.
     * The caller logs it under "[SpeedTier]", once per request.
     */
    fun ultrafastUnsupportedNote(
        chosen: SpeedTier,
        model: com.openminis.app.data.model.LLMModel,
        catalogIds: Collection<String> = FastModePrefs.catalogUltrafastIds(),
        tieredIds: Collection<String> = FastModePrefs.catalogTieredIds(),
    ): String? {
        if (chosen != SpeedTier.ULTRAFAST || !model.id.contains("gpt", ignoreCase = true)) return null
        val declared = catalogIds.toList()
        val sent = effective(chosen, model, catalogIds = catalogIds, tieredIds = tieredIds).wireValue ?: "none"
        if (!supportsUltrafast(model, catalogIds, tieredIds)) {
            return "Ultrafast not supported for model=${model.id} (whitelist=$ULTRAFAST_MODEL_PREFIXES, " +
                "catalogue declares=$declared); sending service_tier=$sent"
        }
        if (!catalogDeclaresUltrafast(model, catalogIds, tieredIds)) {
            return "Ultrafast for model=${model.id} comes from the fallback whitelist only; the account catalogue " +
                "declares it for $declared - an account without the entitlement is likely served at Standard " +
                "(service_tier=$sent)"
        }
        return null
    }

    /**
     * The tier the chat UI shows for [chosen] on the active model:
     *  - [fastEligible] false → STANDARD (no speed control, no badge);
     *  - Ultrafast chosen but [ultrafastEligible] false → FAST, the same
     *    fallback [effective] applies to the request.
     */
    fun displayed(chosen: SpeedTier, fastEligible: Boolean, ultrafastEligible: Boolean): SpeedTier = when {
        !fastEligible -> SpeedTier.STANDARD
        chosen == SpeedTier.ULTRAFAST && !ultrafastEligible -> SpeedTier.FAST
        else -> chosen
    }
}
