package com.openminis.app.provider.gemini

import android.content.Context
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.repository.ModelListReconcile
import com.openminis.app.data.repository.ModelListReport
import com.openminis.app.provider.ModelsDevApi
import com.openminis.app.provider.ProviderModelsCache
import com.openminis.app.provider.applyUserAgentOverride
import com.openminis.app.provider.openai.OpenAIModelsApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject

object GeminiModelsApi {
    private val client = OkHttpClient()
    private val cache = ProviderModelsCache("gemini")

    private const val DEFAULT_MODELS_URL = "https://generativelanguage.googleapis.com/v1beta/models"
    private const val PAGE_SIZE = 1000

    /**
     * Fetch the Gemini model catalog. Three auth modes matching iOS
     * `GeminiModelsAPI`:
     *   - API key via `?key=<k>` query param
     *   - OAuth via `Authorization: Bearer <token>` (no key param)
     *   - Cloud Code Assist: no public list endpoint — caller passes
     *     `cloudCodeFallback=true` to short-circuit straight to the built-in
     *     `LLMModel.allGemini` list.
     *
     * The spec also requires a **403 fallback** on OAuth: when the OAuth
     * token lacks the `generative-language` scope (common for Cloud Code
     * Assist tokens) the endpoint returns 403 — we fall back to the built-in
     * list instead of surfacing an error, matching iOS.
     *
     * @param context When provided, enables the 7-day disk cache at
     *   `cacheDir/models-cache/gemini/<sha256>.json`.
     */
    suspend fun fetchModels(
        apiKey: String,
        isOAuth: Boolean = false,
        cloudCodeFallback: Boolean = false,
        context: Context? = null,
        forceRefresh: Boolean = false,
        // [FEAT-261021-16] The instance's Settings > Network tag (prov:<id>);
        // null follows the default route.
        netTag: String? = null,
        // [FIX-261103-01] The instance's own base URL (iOS `customBaseURL`); a
        // relay's list is the relay's, not Google's.
        customBaseURL: String? = null,
        // [FIX-261103-01] Told when the answer is partial or the built-in list
        // is standing in for it.
        report: ModelListReport? = null,
    ): List<LLMModel> = withContext(Dispatchers.IO) {
        if (cloudCodeFallback) return@withContext LLMModel.allGemini

        val cacheKey = (if (isOAuth) "oauth|" else "key|") + apiKey
        if (context != null && !forceRefresh) {
            cache.load(context, cacheKey)?.let { return@withContext it }
        }

        // [FIX-261103-01] pageSize at its maximum: the default page is 50, which
        // would otherwise read as "the rest of the models are gone".
        val builder = Request.Builder()
        if (isOAuth) {
            builder.url("${modelsURL(customBaseURL)}?pageSize=$PAGE_SIZE")
            builder.header("Authorization", "Bearer $apiKey")
        } else {
            builder.url("${modelsURL(customBaseURL)}?pageSize=$PAGE_SIZE&key=$apiKey")
        }

        // [T-android-default-ua] brand outbound /v1beta/models request.
        builder.applyUserAgentOverride(null)
        val response = com.openminis.app.network.NetworkHttp.client(netTag, client).newCall(builder.build()).execute()
        val body = response.body?.string() ?: run {
            report?.failed("the provider sent no response body")
            return@withContext LLMModel.allGemini
        }

        if (!response.isSuccessful) {
            report?.failed("HTTP ${response.code}: ${OpenAIModelsApi.errorSnippet(body)}")
            // 403 on OAuth almost always means the token lacks the
            // generative-language scope. Falling back to the built-in list
            // matches iOS and keeps Cloud Code Assist users functional.
            if (isOAuth && response.code == 403) return@withContext LLMModel.allGemini
            if (context != null && (response.code == 401 || response.code == 403)) {
                cache.invalidate(context, cacheKey)
            }
            return@withContext LLMModel.allGemini
        }

        val models = try {
            val json = JSONObject(body)
            if (ModelListReconcile.hasMorePages(json)) report?.incomplete("the provider says more pages exist")
            val arr = json.optJSONArray("models") ?: run {
                report?.failed("the response is not a model list: ${OpenAIModelsApi.errorSnippet(body)}")
                return@withContext LLMModel.allGemini
            }
            val result = mutableListOf<LLMModel>()
            for (i in 0 until arr.length()) {
                val obj = arr.getJSONObject(i)
                val name = obj.getString("name").removePrefix("models/")
                val displayName = obj.optString("displayName", "").ifBlank { LLMModel.modelDisplayName(name) }
                // Filter to chat-capable models (matching iOS).
                val supportsGen = obj.optJSONArray("supportedGenerationMethods")
                    ?.let { methods ->
                        (0 until methods.length()).any {
                            methods.getString(it).contains("generateContent")
                        }
                    } == true
                if (supportsGen) {
                    result.add(LLMModel(name, displayName, "Google"))
                }
            }
            if (result.isEmpty()) {
                report?.failed("the provider listed no chat models")
                return@withContext LLMModel.allGemini
            }
            ModelsDevApi.enrichModels(result)
        } catch (_: Exception) {
            report?.failed("the response is not a model list: ${OpenAIModelsApi.errorSnippet(body)}")
            return@withContext LLMModel.allGemini
        }

        if (context != null) cache.save(context, cacheKey, models)
        models
    }

    /** The /models URL of [customBaseURL], or Google's when there is none. */
    internal fun modelsURL(customBaseURL: String?): String {
        val base = customBaseURL?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() } ?: return DEFAULT_MODELS_URL
        return if (base.endsWith("/models")) base else "$base/models"
    }
}
