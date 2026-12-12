package com.openminis.app.provider

/**
 * [FIX-261103-13, OpenMinis#520] Recognises an Alibaba Bailian (DashScope) base URL.
 *
 * Bailian now also hands out a per-workspace domain,
 * `{WorkspaceId}.cn-beijing.maas.aliyuncs.com/compatible-mode`, which carries no
 * "dashscope" in it. Matching on "dashscope" alone sent those instances to the
 * generic OpenAI paths: chat-based ASR posted bare base64 (Bailian accepts only a
 * public URL or a `data:` URI, so 400) and `/v1/audio/transcriptions` (absent in
 * compatible mode, so 404). Every place that keys behaviour on Bailian goes
 * through here so the two domains cannot drift apart again.
 */
object BailianEndpoint {
    /** Lower-case substrings of a base URL that mean Bailian. */
    val MARKERS: List<String> = listOf("dashscope", "maas.aliyuncs.com")

    fun matches(baseURL: String?): Boolean {
        val base = baseURL?.lowercase() ?: return false
        return MARKERS.any { base.contains(it) }
    }
}
