package com.openminis.app.data.model

/**
 * [PAR-261111-03] Which base URLs belong to a hosted vendor that always issues
 * API keys (port of iOS ProviderEndpointTraits.requiresAPIKey, 0ce35e612 +
 * 682682a70, FIX-261111-18 / FIX-261111-21).
 *
 * [T-empty-key-compat-endpoints] lets an OpenAI / Anthropic instance with a
 * custom base URL save and run without a key, for local gateways and relays
 * (Ollama, LM Studio, LiteLLM). Typing a vendor's own address there (OpenCode
 * Go, DeepSeek, ...) or picking a voice template therefore saved with an empty
 * key and a green "No key required"; the first request then failed with a 401.
 *
 * Matched by HOST, not the whole URL, so dropping "https://", a trailing
 * "/v1" or editing one path segment (OpenCode Zen <-> Go, a region) is still
 * the vendor. A look-alike host (opencode.ai.example.com), another subdomain,
 * a userinfo trick (opencode.ai@example.com), a LAN address and a user's own
 * relay may stay keyless.
 */
object ProviderEndpointTraits {

    /**
     * Hosts of every endpoint, chat and voice, of the provider templates in
     * src/shared/provider-templates/ProviderTemplates.json whose `noKey` is
     * false (every template but Ollama and LM Studio). Android ships no copy
     * of that file; ProviderEndpointTraitsTest checks this list against it and
     * against [VoiceProviderTemplate.all].
     */
    val KEYED_HOSTS: Set<String> = setOf(
        "api-inference.modelscope.cn",
        "api.cerebras.ai",
        "api.deepgram.com",
        "api.deepseek.com",
        "api.elevenlabs.io",
        "api.fireworks.ai",
        "api.fish.audio",
        "api.groq.com",
        "api.longcat.chat",
        "api.minimax.io",
        "api.minimaxi.com",
        "api.mistral.ai",
        "api.moonshot.ai",
        "api.moonshot.cn",
        "api.siliconflow.cn",
        "api.siliconflow.com",
        "api.stepfun.ai",
        "api.stepfun.com",
        "api.together.xyz",
        "api.xiaomimimo.com",
        "api.z.ai",
        "ark.cn-beijing.volces.com",
        "coding-intl.dashscope.aliyuncs.com",
        "coding.dashscope.aliyuncs.com",
        "dashscope-intl.aliyuncs.com",
        "dashscope.aliyuncs.com",
        "eastasia.tts.speech.microsoft.com",
        "iat-api.xfyun.cn",
        "integrate.api.nvidia.com",
        "open.bigmodel.cn",
        "opencode.ai",
        "openspeech.bytedance.com",
        "qianfan.baidubce.com",
        "router.huggingface.co",
        "token-plan-cn.xiaomimimo.com",
    )

    /** The host of a base URL as typed: lower case, with or without a scheme; null when there is none. */
    fun host(baseURL: String?): String? {
        val trimmed = baseURL?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        val withScheme = if (trimmed.contains("://")) trimmed else "https://$trimmed"
        return runCatching { java.net.URI(withScheme).host }.getOrNull()
            ?.lowercase()
            ?.takeIf { it.isNotEmpty() }
    }

    /**
     * Whether [baseURL] is a hosted vendor's own service, which always needs a
     * key. False for local servers, LAN boxes and any host no template lists.
     */
    fun requiresApiKey(baseURL: String?, keyedHosts: Set<String> = KEYED_HOSTS): Boolean {
        val h = host(baseURL) ?: return false
        return h in keyedHosts
    }
}
