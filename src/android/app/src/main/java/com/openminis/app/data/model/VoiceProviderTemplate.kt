package com.openminis.app.data.model

/**
 * [T-android-provider-voice] Voice provider templates — Android port of iOS
 * VoiceProviderTemplate.swift (single source of truth for voice vendors).
 *
 * Voice-specialised vendors (MiniMax / Alibaba / Doubao / iFlytek / MiMo …)
 * are NOT distinct ProviderType cases — they ride on an OpenAI/Anthropic-
 * compatible instance identified by its base URL. A template:
 *   1. Preseeds the Add-Provider flow (underlying type + base URL).
 *   2. Carries mock voice models tagged with the exact single-flag SEED
 *      modality shape (see VoiceModality): ASR seed = inputs ["audio"] only,
 *      TTS seed = outputs ["audio"] only. These vendors have no OpenAI-style
 *      /models endpoint, so addInstance seeds these entries directly. Once
 *      seeded they are ordinary ModelEntry values.
 *
 * `baseURLMarkers` serve TWO narrow roles only: (1) seed the mock voice models
 * at add-time, (2) route voice REQUESTS to the right vendor adapter in
 * VoiceProviderFactory. They never classify an instance as "voice-only" —
 * voice visibility is per-model-modality (shadow view over audio entries).
 *
 * Model ids / display names / base URLs are kept byte-identical to iOS so a
 * config exported on one platform imports losslessly on the other.
 */
data class VoiceProviderTemplate(
    val id: String,
    val name: String,
    val providerType: ProviderType,
    val baseURL: String,
    val appendV1: Boolean,
    /** What the vendor can do — UI localizes the label from this. */
    val capability: Capability,
    val baseURLMarkers: List<String>,
    val mockModels: List<LLMModel>,
    /** Optional caveat surfaced in the UI (extra credentials etc.). */
    val note: String? = null,
    /**
     * [PAR-261111-03] Where the vendor's key is created: the voice endpoint's
     * keyApplyURL in src/shared/provider-templates/ProviderTemplates.json (iOS
     * 1d8b2801b). Shown as "Get an API Key" under the vendor's key guide.
     */
    val keyApplyURL: String? = null,
) {
    enum class Capability { TTS, ASR, BOTH }

    companion object {
        /** The template whose base-URL markers match [baseURL], if any. */
        fun template(forBaseURL: String?): VoiceProviderTemplate? {
            val base = forBaseURL?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
            return all.firstOrNull { tpl -> tpl.baseURLMarkers.any { base.contains(it) } }
        }

        /** Build the seed ModelEntry list for an instance matching a template. */
        fun mockEntries(instance: ProviderInstance): List<ModelEntry> {
            val tpl = template(instance.customBaseURL) ?: return emptyList()
            return tpl.mockModels.map { ModelEntry(providerInstanceId = instance.id, baseModel = it) }
        }

        private fun tts(id: String, name: String, provider: String) = LLMModel(
            id = id, displayName = name, provider = provider,
            outputModalities = listOf("audio"),
        )

        private fun asr(id: String, name: String, provider: String) = LLMModel(
            id = id, displayName = name, provider = provider,
            inputModalities = listOf("audio"),
        )

        val all: List<VoiceProviderTemplate> = listOf(
            VoiceProviderTemplate(
                id = "elevenlabs",
                keyApplyURL = "https://elevenlabs.io/app/settings/api-keys",
                name = "ElevenLabs",
                providerType = ProviderType.openAI,
                baseURL = "https://api.elevenlabs.io",
                appendV1 = false,
                capability = Capability.TTS,
                baseURLMarkers = listOf("elevenlabs"),
                mockModels = listOf(
                    // The model `id` is the ElevenLabs voice_id.
                    tts("21m00Tcm4TlvDq8ikWAM", "Rachel (EN, F)", "elevenlabs"),
                    tts("pNInz6obpgDQGcFmaJgB", "Adam (EN, M)", "elevenlabs"),
                    tts("EXAVITQu4vr4xnSDxMaL", "Bella (EN, F)", "elevenlabs"),
                    tts("ErXwobaYiN019PkySvjV", "Antoni (EN, M)", "elevenlabs"),
                ),
            ),
            // [FEAT-261105-01] Fish Audio through its OpenAI-compatible layer
            // (voice_pack/fishaudio/25_compat_openai.txt). The base already
            // ends in /v1, so appendV1 stays off. No voice ids are preset: the
            // docs name no fixed public voice - users paste their own.
            VoiceProviderTemplate(
                id = "fishaudio",
                keyApplyURL = "https://fish.audio/app/api-keys/",
                name = "Fish Audio",
                providerType = ProviderType.openAI,
                baseURL = "https://api.fish.audio/compat/v1",
                appendV1 = false,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("fish.audio"),
                mockModels = listOf(
                    tts("fish-audio/s2.1-pro-free", "Fish S2.1 Pro (Free)", "fishaudio"),
                    tts("fish-audio/s2.1-pro", "Fish S2.1 Pro", "fishaudio"),
                    asr("fish-audio/transcribe-1", "Fish Transcribe-1 (ASR)", "fishaudio"),
                ),
                note = "Fish Audio: copy a voice ID from the fish.audio voice library (or clone one and copy its ID), " +
                    "then paste it in Add Custom Model on this provider. For free development use " +
                    "fish-audio/s2.1-pro-free. API key: https://fish.audio/app/developers/get-started/",
            ),
            VoiceProviderTemplate(
                id = "deepgram",
                keyApplyURL = "https://console.deepgram.com/",
                name = "Deepgram",
                providerType = ProviderType.openAI,
                baseURL = "https://api.deepgram.com",
                appendV1 = false,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("deepgram"),
                mockModels = listOf(
                    asr("nova-2", "Nova-2 (ASR)", "deepgram"),
                    asr("nova-3", "Nova-3 (ASR)", "deepgram"),
                    tts("aura-asteria-en", "Aura Asteria (TTS, EN F)", "deepgram"),
                    tts("aura-luna-en", "Aura Luna (TTS, EN F)", "deepgram"),
                    tts("aura-orion-en", "Aura Orion (TTS, EN M)", "deepgram"),
                ),
            ),
            VoiceProviderTemplate(
                id = "azure-tts",
                keyApplyURL = "https://portal.azure.com/",
                name = "Azure TTS",
                providerType = ProviderType.openAI,
                baseURL = "https://eastasia.tts.speech.microsoft.com",
                appendV1 = false,
                capability = Capability.TTS,
                baseURLMarkers = listOf("tts.speech.microsoft.com"),
                mockModels = listOf(
                    // Chinese (Mandarin)
                    tts("zh-CN-XiaoxiaoNeural", "Xiaoxiao (ZH, F)", "azure-tts"),
                    tts("zh-CN-YunxiNeural", "Yunxi (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunyangNeural", "Yunyang (ZH, M)", "azure-tts"),
                    tts("zh-CN-XiaoyiNeural", "Xiaoyi (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaochenNeural", "Xiaochen (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaohanNeural", "Xiaohan (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaomengNeural", "Xiaomeng (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaomoNeural", "Xiaomo (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaoruiNeural", "Xiaorui (ZH, F)", "azure-tts"),
                    tts("zh-CN-XiaoshuangNeural", "Xiaoshuang (ZH, F, Child)", "azure-tts"),
                    tts("zh-CN-XiaoyouNeural", "Xiaoyou (ZH, F, Child)", "azure-tts"),
                    tts("zh-CN-XiaozhenNeural", "Xiaozhen (ZH, F)", "azure-tts"),
                    tts("zh-CN-YunfengNeural", "Yunfeng (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunhaoNeural", "Yunhao (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunjianNeural", "Yunjian (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunxiaNeural", "Yunxia (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunyeNeural", "Yunye (ZH, M)", "azure-tts"),
                    tts("zh-CN-YunzeNeural", "Yunze (ZH, M)", "azure-tts"),
                    // Chinese (Cantonese)
                    tts("zh-HK-HiuMaanNeural", "HiuMaan (HK, F)", "azure-tts"),
                    tts("zh-HK-WanLungNeural", "WanLung (HK, M)", "azure-tts"),
                    tts("zh-HK-HiuGaaiNeural", "HiuGaai (HK, F)", "azure-tts"),
                    // Chinese (Taiwanese)
                    tts("zh-TW-HsiaoChenNeural", "HsiaoChen (TW, F)", "azure-tts"),
                    tts("zh-TW-YunJheNeural", "YunJhe (TW, M)", "azure-tts"),
                    tts("zh-TW-HsiaoYuNeural", "HsiaoYu (TW, F)", "azure-tts"),
                    // English (US) — popular picks
                    tts("en-US-JennyNeural", "Jenny (EN, F)", "azure-tts"),
                    tts("en-US-GuyNeural", "Guy (EN, M)", "azure-tts"),
                    tts("en-US-AriaNeural", "Aria (EN, F)", "azure-tts"),
                    tts("en-US-DavisNeural", "Davis (EN, M)", "azure-tts"),
                    tts("en-US-AvaNeural", "Ava (EN, F)", "azure-tts"),
                    tts("en-US-AndrewNeural", "Andrew (EN, M)", "azure-tts"),
                    tts("en-US-EmmaNeural", "Emma (EN, F)", "azure-tts"),
                    tts("en-US-BrianNeural", "Brian (EN, M)", "azure-tts"),
                    // Japanese
                    tts("ja-JP-NanamiNeural", "Nanami (JA, F)", "azure-tts"),
                    tts("ja-JP-KeitaNeural", "Keita (JA, M)", "azure-tts"),
                    tts("ja-JP-AoiNeural", "Aoi (JA, F)", "azure-tts"),
                    tts("ja-JP-DaichiNeural", "Daichi (JA, M)", "azure-tts"),
                    tts("ja-JP-ShioriNeural", "Shiori (JA, F)", "azure-tts"),
                    // Korean
                    tts("ko-KR-SunHiNeural", "SunHi (KO, F)", "azure-tts"),
                    tts("ko-KR-InJoonNeural", "InJoon (KO, M)", "azure-tts"),
                ),
                note = "Enter the Azure Speech Services subscription key. Set the base URL to your region, e.g. https://eastasia.tts.speech.microsoft.com",
            ),
            VoiceProviderTemplate(
                id = "minimax",
                keyApplyURL = "https://platform.minimax.io/user-center/basic-information/interface-key",
                name = "MiniMax",
                providerType = ProviderType.anthropic,
                baseURL = "https://api.minimax.io",
                appendV1 = false,
                capability = Capability.TTS,
                baseURLMarkers = listOf("minimax"),
                mockModels = listOf(
                    tts("speech-2.8-hd", "MiniMax Speech 2.8 HD", "minimax"),
                    tts("speech-2.8-turbo", "MiniMax Speech 2.8 Turbo", "minimax"),
                ),
            ),
            VoiceProviderTemplate(
                id = "alibaba",
                keyApplyURL = "https://bailian.console.aliyun.com/?tab=model#/api-key",
                name = "Alibaba Bailian",
                providerType = ProviderType.openAI,
                baseURL = "https://dashscope.aliyuncs.com/compatible-mode",
                appendV1 = true,
                capability = Capability.BOTH,
                baseURLMarkers = com.openminis.app.provider.BailianEndpoint.MARKERS,
                mockModels = listOf(
                    asr("qwen3-asr-flash", "Qwen3 ASR Flash", "alibaba"),
                    tts("cosyvoice-v2", "CosyVoice v2", "alibaba"),
                ),
            ),
            VoiceProviderTemplate(
                id = "doubao",
                keyApplyURL = "https://console.volcengine.com/speech/new",
                name = "Doubao (Volcano)",
                providerType = ProviderType.openAI,
                baseURL = "https://openspeech.bytedance.com",
                appendV1 = false,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("openspeech.bytedance", "volcano"),
                mockModels = listOf(
                    asr("bigmodel", "Doubao ASR (bigmodel)", "doubao"),
                    // [FIX-261104-25] Model 2.0 resources, sent as the
                    // X-Api-Resource-Id (CloudAsrProtocols.doubaoResource). The
                    // flash endpoint answered both with correct text on a live
                    // account (voice_pack/doubao/FINDINGS_live_tests.md §2).
                    asr("volc.seedasr.sauc.duration", "Doubao ASR 2.0 (hourly)", "doubao"),
                    asr("volc.seedasr.auc", "Doubao ASR 2.0 (file)", "doubao"),
                    // Seed TTS 2.0 (big model, uranus)
                    tts("zh_female_cancan_uranus_bigtts", "灿灿 (通用, 女)", "doubao"),
                    tts("zh_female_vv_uranus_bigtts", "Vivi (表现力, 女)", "doubao"),
                    tts("zh_male_liufei_uranus_bigtts", "刘飞 (通用, 男)", "doubao"),
                    tts("zh_male_m191_uranus_bigtts", "云舟 (清爽, 男)", "doubao"),
                    // Seed TTS 1.0 (big model, moon)
                    tts("zh_female_shuangkuaisisi_moon_bigtts", "爽快思思 (爽朗, 女)", "doubao"),
                    tts("zh_female_sajiaonvyou_moon_bigtts", "撒娇女友 (撒娇, 女)", "doubao"),
                    tts("zh_female_gaolengyujie_moon_bigtts", "高冷御姐 (御姐, 女)", "doubao"),
                    tts("multi_female_shuangkuaisisi_moon_bigtts", "爽快思思 (多语, 女)", "doubao"),
                ),
                note = "Enter the API Key from the Volcano Engine new console (old console: APP ID;Access Token). " +
                    "Newly opened accounts: use Doubao ASR 2.0 (hourly) or (file); for the concurrent edition add " +
                    "the model volc.seedasr.sauc.concurrent.",
            ),
            VoiceProviderTemplate(
                id = "xunfei",
                keyApplyURL = "https://console.xfyun.cn/services/iat",
                name = "iFlytek (Xunfei)",
                providerType = ProviderType.openAI,
                baseURL = "https://iat-api.xfyun.cn",
                appendV1 = false,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("xfyun"),
                mockModels = listOf(
                    asr("iat", "iFlytek IAT (ASR)", "xunfei"),
                    tts("xiaoyan", "讯飞·晓燕 (TTS, 中文女)", "xunfei"),
                    tts("aisjiuxu", "讯飞·许久 (TTS, 中文男)", "xunfei"),
                ),
                note = "iFlytek needs App ID and API Secret — enter them as \"appId;apiKey;apiSecret\" in the API Key field.",
            ),
            VoiceProviderTemplate(
                id = "mimo",
                keyApplyURL = "https://platform.xiaomimimo.com/#/console/api-keys",
                name = "Xiaomi MiMo",
                providerType = ProviderType.openAI,
                baseURL = "https://api.xiaomimimo.com",
                appendV1 = true,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("xiaomimimo"),
                mockModels = listOf(
                    asr("mimo-v2.5-asr", "MiMo ASR v2.5", "mimo"),
                    tts("mimo_default", "MiMo 默认 (Auto)", "mimo"),
                    tts("冰糖", "冰糖 (中文, 女)", "mimo"),
                    tts("茉莉", "茉莉 (中文, 女)", "mimo"),
                    tts("苏打", "苏打 (中文, 男)", "mimo"),
                    tts("白桦", "白桦 (中文, 男)", "mimo"),
                    tts("Mia", "Mia (EN, F)", "mimo"),
                    tts("Chloe", "Chloe (EN, F)", "mimo"),
                    tts("Milo", "Milo (EN, M)", "mimo"),
                    tts("Dean", "Dean (EN, M)", "mimo"),
                ),
            ),
            // [FEAT-261114-09] DeepSeek speech (/v1/tools/tts and /v1/tools/asr)
            // on the chat instance's own key. The marker is the vendor's host,
            // not "deepseek": a relay with that word in its name has no such
            // endpoints. It also matches the chat bases (.../v1, .../anthropic),
            // so ensureVoiceTemplateModels gives an existing DeepSeek provider
            // these three entries. Ids and names are the same on iOS and Windows.
            VoiceProviderTemplate(
                id = "deepseek",
                keyApplyURL = "https://platform.deepseek.com/api_keys",
                name = "DeepSeek",
                providerType = ProviderType.openAI,
                baseURL = "https://api.deepseek.com",
                appendV1 = true,
                capability = Capability.BOTH,
                baseURLMarkers = listOf("api.deepseek.com"),
                mockModels = listOf(
                    tts("stella", "stella（女声）", "deepseek"),
                    tts("tide", "tide（男声）", "deepseek"),
                    asr("deepseek-asr", "DeepSeek ASR", "deepseek"),
                ),
                note = "DeepSeek: speech synthesis is billed by character (a Chinese character counts as 2) and " +
                    "speech recognition by audio length. See DeepSeek's website for current prices.",
            ),
        )
    }
}
