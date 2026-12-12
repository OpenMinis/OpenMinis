package com.openminis.app.provider.openai

/**
 * [FIX-261029-10] Who gets `prompt_cache_key`, and which key. Port of iOS
 * OpenAIAgentProvider `shouldSendPromptCacheKey` / `azureSharesPromptCacheKey`
 * (22bed195e). Pure, so the rules are unit-tested without a provider.
 */
object PromptCacheKeys {

    /**
     * The allowlist (iOS 44825641c): the field is a cache-locality hint, and a
     * strict-schema gateway answers `400 UNKNOWN_FIELD: prompt_cache_key`
     * instead of ignoring it, so the default is "don't send".
     *
     * Allowed: the official OpenAI endpoint (no custom base, not Azure), the
     * Codex OAuth backend, and a base the user explicitly switched to the
     * Responses API (sub2api-style relays need the key, as on iOS). Before
     * this, Android's Responses path sent it to every endpoint and its Chat
     * path to none.
     */
    fun allowed(officialBase: Boolean, isAzure: Boolean, codexOAuth: Boolean, responsesOptIn: Boolean): Boolean =
        (officialBase && !isAzure) || codexOAuth || responsesOptIn

    /**
     * GH #504 (owner decision D5): on Azure GPT-5.6+ / GPT-6 new chats share
     * the cached system prompt, so the key names the model and the system
     * prompt instead of the chat's first message. Recognised from the model
     * id ("gpt-6", "gpt-6.1-sol", "gpt-5.6-terra", "gpt-5.7", optionally
     * behind "vendor/"); an Azure deployment named something else keeps the
     * per-conversation key.
     */
    fun azureShares(isAzure: Boolean, modelId: String): Boolean {
        if (!isAzure) return false
        val id = modelId.lowercase().substringAfterLast('/')
        if (!id.startsWith("gpt-")) return false
        val version = id.removePrefix("gpt-").takeWhile { it.isDigit() || it == '.' }
        val nums = version.split('.').mapNotNull { it.toIntOrNull() }
        val major = nums.firstOrNull() ?: return false
        if (major >= 6) return true
        return major == 5 && (nums.getOrNull(1) ?: 0) >= 6
    }

    /** "minis-" + the first 32 hex of the SHA-256 of [input]: iOS cacheKey(hashing:). */
    fun hashed(input: String): String {
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        return "minis-" + digest.joinToString("") { "%02x".format(it) }.take(32)
    }

    /** The shared key: same input as iOS, so both platforms route alike. */
    fun azureSharedKey(modelId: String, systemPrompt: String?): String =
        hashed("azure-prefix|$modelId|${systemPrompt ?: ""}")
}
