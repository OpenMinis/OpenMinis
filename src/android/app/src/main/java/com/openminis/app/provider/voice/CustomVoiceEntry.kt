package com.openminis.app.provider.voice

import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry

/**
 * [PAR-261111-03] "Add Custom Voice" on the Voice Services page (port of iOS
 * CustomVoiceEntryPolicy, d330dba8e, FEAT-261105-05).
 *
 * The only way to add a cloned / custom voice id was "Add Custom Model" at the
 * bottom of the provider detail, which assumed the user knew a voice is a model
 * entry, and its per-vendor hint showed only there. Voice Services - the page
 * users open to look at and test voices - had no way in.
 *
 * Offered for exactly the vendors that have a custom-voice hint
 * ([VoiceProviderFactory.customVoiceVendor]: ElevenLabs, MiniMax, Doubao,
 * Alibaba, Zhipu, iFlytek, Fish Audio). The entry saved is an ordinary custom
 * model entry with Audio Output on and every other modality off.
 */
object CustomVoiceEntry {

    /** A voice id example, only where the vendor documents its shape (Zhipu has none). */
    fun placeholder(vendor: CustomVoiceProtocols.Vendor?): String? = when (vendor) {
        CustomVoiceProtocols.Vendor.FISHAUDIO -> "9a9cf47702da476aa4629e2506d4a857"
        CustomVoiceProtocols.Vendor.ELEVENLABS -> "21m00Tcm4TlvDq8ikWAM"
        CustomVoiceProtocols.Vendor.MINIMAX -> "my_voice_01"
        CustomVoiceProtocols.Vendor.DOUBAO -> "S_xxxxxxxx"
        CustomVoiceProtocols.Vendor.ALIBABA -> "cosyvoice-v3-plus-myvoice-xxxxxxxx"
        CustomVoiceProtocols.Vendor.XUNFEI -> "x5_clone:<res_id>"
        CustomVoiceProtocols.Vendor.ZHIPU, null -> null
    }

    /** The model of a custom voice: text in, audio out, nothing else. */
    fun model(voiceId: String, displayName: String, provider: String): LLMModel {
        val id = voiceId.trim()
        return LLMModel(
            id = id,
            displayName = displayName.trim().ifEmpty { id },
            provider = provider,
            inputModalities = listOf("text"),
            outputModalities = listOf("audio"),
        )
    }

    /**
     * [PAR-261112-02] "Test Voice": the entry Quick Test runs on - the voice as
     * typed, never saved (iOS makeAuditionEntry). None while the id is empty.
     */
    fun auditionEntry(instanceId: String, voiceId: String, displayName: String, provider: String): ModelEntry? {
        if (voiceId.isBlank()) return null
        return ModelEntry(providerInstanceId = instanceId, baseModel = model(voiceId, displayName, provider), isCustom = true)
    }
}
