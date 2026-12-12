package com.openminis.app.data.repository

import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ModelOverrides
import com.openminis.app.data.model.ProviderConfig
import com.openminis.app.data.model.hasVoiceModality
import com.openminis.app.data.model.withInferredVoiceModality
import org.json.JSONObject

/**
 * [FIX-261103-01] How far a fetched model list may change the stored one.
 * Mirrors iOS `ModelListAuthority`.
 */
enum class ModelListAuthority {
    /** The provider's whole list: a stored model it does not name is gone. */
    COMPLETE,

    /** Part of a list, or not the provider's: adds and updates, deletes nothing. */
    PARTIAL,
}

/**
 * [FIX-261103-01] What a model-list fetch learned besides the models, filled
 * in by the provider's API object as it goes. The list alone cannot say
 * whether it is the provider's whole answer, a page of it, or the built-in
 * list standing in for a failed call, and only the first may delete anything.
 */
class ModelListReport {
    /** Why the list may not be whole; null when nothing suggests that. */
    @Volatile var incompleteReason: String? = null
        private set

    /** Why the provider's own list was not obtained; null when it was. */
    @Volatile var failureReason: String? = null
        private set

    fun incomplete(reason: String) {
        if (incompleteReason == null) incompleteReason = reason
    }

    fun failed(reason: String) {
        if (failureReason == null) failureReason = reason
    }

    val authority: ModelListAuthority
        get() = if (failureReason == null && incompleteReason == null) {
            ModelListAuthority.COMPLETE
        } else {
            ModelListAuthority.PARTIAL
        }
}

/**
 * [FIX-261103-01] The rules of [ProviderRepository.replaceEntries], free of the
 * repository. Mirrors iOS `ModelListReconcile`, so the two platforms answer the
 * same list the same way.
 */
object ModelListReconcile {
    data class Stored(val modelId: String, val isCustom: Boolean)

    /**
     * Stored models to delete: unnamed by a complete list, not added by the
     * user, not a voice template seed.
     */
    fun modelIdsToDelete(
        stored: List<Stored>,
        listed: Set<String>,
        seeds: Set<String>,
        authority: ModelListAuthority,
    ): Set<String> {
        if (authority != ModelListAuthority.COMPLETE || listed.isEmpty()) return emptySet()
        return stored
            .filter { !it.isCustom && it.modelId !in listed && it.modelId !in seeds }
            .map { it.modelId }
            .toSet()
    }

    /**
     * A list under half its size may be a degraded answer that looks like a
     * success. It still replaces the list; references wait for a healthy one.
     */
    fun isSuspiciousShrink(existingCount: Int, listedCount: Int): Boolean =
        existingCount >= 4 && listedCount * 2 < existingCount

    enum class Pointer { MAIN, VISION, LIGHT, VOICE }

    sealed interface PointerRepair {
        /** The pointer's group still has members. */
        data object Keep : PointerRepair

        /** The group stays, with this entry as its only member. */
        data class Refill(val entryId: String) : PointerRepair

        /** The pointer moves to this other group. */
        data class Repoint(val groupId: String) : PointerRepair

        data object Clear : PointerRepair
    }

    /**
     * What a selector does when its group lost its last member.
     *
     * Main must keep working, so it takes the best model left on the same
     * provider, else moves to the first group with members, else clears.
     * Vision takes the best image-capable model left on the provider, else
     * clears, which turns the feature off. Light and voice clear: Light falls
     * back to the session's model and voice to the system voice, either of
     * which beats quietly running on a model nobody chose for that job.
     *
     * @param candidates entry ids fit for the job, best first.
     * @param otherGroups ids of groups that still have members.
     */
    fun pointerRepair(
        pointer: Pointer,
        pointsAt: String?,
        emptied: Set<String>,
        candidates: List<String>,
        otherGroups: List<String>,
    ): PointerRepair {
        if (pointsAt == null || pointsAt !in emptied) return PointerRepair.Keep
        return when (pointer) {
            Pointer.MAIN -> candidates.firstOrNull()?.let { PointerRepair.Refill(it) }
                ?: otherGroups.firstOrNull()?.let { PointerRepair.Repoint(it) }
                ?: PointerRepair.Clear
            Pointer.VISION -> candidates.firstOrNull()?.let { PointerRepair.Refill(it) }
                ?: PointerRepair.Clear
            Pointer.LIGHT, Pointer.VOICE -> PointerRepair.Clear
        }
    }

    /** What [merge] makes of an instance's entries. */
    class Merge(
        /** The instance's entries after this list: listed first, then what stays. */
        val entries: List<ModelEntry>,
        /** Model ids deleted. */
        val deletedIds: Set<String>,
        /** Model ids the list did not name and that stay. */
        val keptUnnamed: List<String>,
    )

    /**
     * Apply a fetched list to an instance's entries. A listed model is added or
     * has its `baseModel` replaced, keeping `uuid`, `overrides`, `isHidden`,
     * `userModifiedAt` and `isCustom`; an unnamed one is dropped or kept by
     * [modelIdsToDelete].
     *
     * @param voiceSeeds this instance's voice-template models by id: never
     *   deleted, and their modality beats whatever the list implied.
     */
    fun merge(
        instanceId: String,
        existing: List<ModelEntry>,
        models: List<LLMModel>,
        voiceSeeds: Map<String, LLMModel>,
        authority: ModelListAuthority,
    ): Merge {
        // Some /models endpoints name an id twice; one id is one entry.
        val listedModels = models.distinctBy { it.id }
        // Prefer a non-custom entry if an id is held twice, so its uuid is reused.
        val priorByModelId = mutableMapOf<String, ModelEntry>()
        for (entry in existing) {
            val current = priorByModelId[entry.baseModel.id]
            if (current == null || current.isCustom) priorByModelId[entry.baseModel.id] = entry
        }
        val listed = listedModels.map { model ->
            val prior = priorByModelId[model.id]
            // Dedicated ASR/TTS id/name patterns fill the exact voice shape when
            // the API returned no modality info; the template's shape wins last.
            var resolved = model.withInferredVoiceModality()
            voiceSeeds[model.id]?.let { seed ->
                resolved = resolved.copy(
                    inputModalities = seed.inputModalities,
                    outputModalities = seed.outputModalities,
                )
            }
            // A bare id as the name must not replace a good one the entry has:
            // "DeepSeek V4 Pro" stays, it does not turn into "deepseek-v4-pro".
            val name = when {
                model.displayName.isBlank() || model.displayName == model.id ->
                    prior?.baseModel?.displayName?.takeIf { it.isNotBlank() && it != model.id }
                        ?: model.displayName
                else -> model.displayName
            }
            ModelEntry(
                providerInstanceId = instanceId,
                baseModel = resolved.copy(displayName = name),
                overrides = prior?.overrides ?: ModelOverrides(),
                isCustom = prior?.isCustom ?: false,
                isHidden = prior?.isHidden ?: false,
                uuid = prior?.id ?: java.util.UUID.randomUUID().toString(),
                userModifiedAt = prior?.userModifiedAt,
            )
        }
        val listedIds = listedModels.map { it.id }.toSet()
        val deleted = modelIdsToDelete(
            stored = existing.map { Stored(it.baseModel.id, it.isCustom) },
            listed = listedIds,
            seeds = voiceSeeds.keys,
            authority = authority,
        )
        val kept = existing.filter { it.baseModel.id !in listedIds && it.baseModel.id !in deleted }
        return Merge(listed + kept, deleted, kept.map { it.baseModel.id })
    }

    /**
     * Clear references to deleted entries from groups and the agent loop, then
     * repair the group pointers left pointing at an empty group (rules in
     * [pointerRepair]). A session on one of these models re-resolves through
     * its group or the default at send time.
     *
     * @param ranked orders entries best first.
     */
    fun removeEntryReferences(
        config: ProviderConfig,
        ids: Set<String>,
        instanceId: String,
        ranked: (List<ModelEntry>) -> List<ModelEntry>,
    ) {
        val emptied = mutableSetOf<String>()
        for (group in config.modelGroups) {
            if (group.memberEntryIds.removeAll { it in ids } && group.memberEntryIds.isEmpty()) {
                emptied.add(group.id)
            }
        }
        // T171: same cascade for agent-loop direct-entry pins.
        config.agentLoopModelEntryIds.removeAll { it in ids }
        if (emptied.isEmpty()) return
        config.agentLoopGroupIds.removeAll { it in emptied }

        val left = config.modelEntries.filter { it.providerInstanceId == instanceId && !it.isHidden }
        val chat = ranked(left.filter { it.model.isTextOutput }).map { it.id }
        val vision = ranked(
            left.filter { it.model.isTextOutput && it.model.inputModalities.orEmpty().contains("image") },
        ).map { it.id }
        val otherGroups = config.modelGroups.filter { it.memberEntryIds.isNotEmpty() }.map { it.id }
        fun apply(pointer: Pointer, groupId: String?, candidates: List<String>, set: (String?) -> Unit) {
            when (val repair = pointerRepair(pointer, groupId, emptied, candidates, otherGroups)) {
                PointerRepair.Keep -> Unit
                is PointerRepair.Refill ->
                    config.modelGroups.firstOrNull { it.id == groupId }?.memberEntryIds?.add(repair.entryId)
                is PointerRepair.Repoint -> set(repair.groupId)
                PointerRepair.Clear -> set(null)
            }
        }
        apply(Pointer.MAIN, config.defaultPrimaryGroupId, chat) { config.defaultPrimaryGroupId = it }
        apply(Pointer.VISION, config.visionGroupId, vision) { config.visionGroupId = it }
        apply(Pointer.LIGHT, config.defaultSubGroupId, chat) { config.defaultSubGroupId = it }
        apply(Pointer.VOICE, config.voiceInputGroupId, emptyList()) { config.voiceInputGroupId = it }
        apply(Pointer.VOICE, config.voiceOutputGroupId, emptyList()) { config.voiceOutputGroupId = it }
        // [T-sub-agents-v1] A sub agent pinned to a group left empty goes back to Auto.
        val stillEmpty = config.modelGroups.filter { it.id in emptied && it.memberEntryIds.isEmpty() }.map { it.id }.toSet()
        config.subAgents.forEachIndexed { i, def ->
            if (def.modelGroupId in stillEmpty) config.subAgents[i] = def.copy(modelGroupId = null)
        }
    }

    /**
     * [FIX-261118-01] Whether an OpenAI-type instance points at somebody
     * else's OpenAI-compatible server (a company gateway, vLLM, Ollama, a
     * relay): a base URL that is not OpenAI's own. Its models are its own -
     * the built-in GPT list does not describe them, and ChatGPT's backend
     * cannot be asked about them.
     */
    fun isThirdPartyOpenAI(isOpenAIType: Boolean, customBaseURL: String?): Boolean {
        if (!isOpenAIType) return false
        val custom = customBaseURL?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return false
        return listOf("api.openai.com", "chatgpt.com").none { custom.contains(it) }
    }

    /**
     * [FIX-261118-01] Whether a new instance starts with the build's own
     * model list. A sign-in instance does (its list often cannot be asked),
     * and so does an API key on the official endpoint - but never an instance
     * on a third-party OpenAI-compatible base, WHATEVER its credential.
     *
     * The credential used to be checked first, so "OpenAI > Or Configure
     * Manually" (a token and a base URL, saved as a sign-in instance) put ten
     * GPT models under a server that serves none of them. A tester's
     * recording shows them in the first model picker beside the one model the
     * server has.
     */
    fun seedsBuiltIn(isThirdPartyOpenAI: Boolean): Boolean = !isThirdPartyOpenAI

    /**
     * [FIX-261118-01] Whether a refresh asks ChatGPT's Codex backend: only
     * for an OpenAI sign-in on OpenAI's own endpoint. With a third-party base
     * the token is that server's key, and its own /v1/models is the list.
     */
    fun usesCodexDiscovery(isOpenAIType: Boolean, isOAuth: Boolean, customBaseURL: String?): Boolean =
        isOpenAIType && isOAuth && !isThirdPartyOpenAI(isOpenAIType, customBaseURL)

    /** Which list stands in when the provider's own failed or was empty. */
    enum class Substitute { NONE, MODELS_DEV, BUILT_IN }

    /**
     * A failure never touches a list that exists. An empty instance may be
     * filled, except that an unreachable relay's models are its own: neither
     * the catalog nor the built-in GPT list describes them.
     */
    fun substituteFor(
        vendorThrew: Boolean,
        isThirdParty: Boolean,
        localEntryCount: Int,
        catalogCount: Int,
        builtInCount: Int,
    ): Substitute = when {
        localEntryCount > 0 -> Substitute.NONE
        vendorThrew && isThirdParty -> Substitute.NONE
        catalogCount > 0 -> Substitute.MODELS_DEV
        !isThirdParty && builtInCount > 0 -> Substitute.BUILT_IN
        else -> Substitute.NONE
    }

    private val listKeys = listOf("data", "models", "items", "results", "result")
    private val moreFlags = listOf("has_more", "hasMore", "has_next", "hasNext")
    private val nextMarkers = listOf(
        "next", "next_page", "nextPage", "next_cursor", "nextCursor",
        "next_page_token", "nextPageToken", "next_token",
    )
    private val totalKeys = listOf("total", "total_count", "totalCount")

    /**
     * True when a list body says it is one page of several: Anthropic's
     * `has_more`, Gemini's `nextPageToken`, or a gateway's marker or a `total`
     * above what came back, at the top level or one level down. Mirrors iOS
     * `ModelListParsing.hasMorePages`.
     */
    fun hasMorePages(body: JSONObject): Boolean {
        if (saysMore(body)) return true
        return listKeys.any { key -> body.optJSONObject(key)?.let(::saysMore) == true }
    }

    private fun saysMore(o: JSONObject): Boolean {
        if (moreFlags.any { o.opt(it) == true }) return true
        if (nextMarkers.any { (o.opt(it) as? String)?.isNotBlank() == true }) return true
        val total = totalKeys.firstNotNullOfOrNull { key -> (o.opt(key) as? Number)?.toInt()?.takeIf { it > 0 } }
            ?: return false
        val listed = listKeys.firstNotNullOfOrNull { o.optJSONArray(it)?.length() } ?: return false
        return listed < total
    }
}
