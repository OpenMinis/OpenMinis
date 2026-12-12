package com.openminis.app.provider.voice

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.VoiceProviderTemplate
import com.openminis.app.data.model.hasAudioInput
import com.openminis.app.data.model.hasAudioOutput
import com.openminis.app.data.model.hasImageInput
import com.openminis.app.data.model.isVoiceOutputCandidate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261111-03] "Add Custom Voice" on Voice Services (iOS d330dba8e,
 * CustomVoiceEntryTests).
 */
class CustomVoiceEntryTest {

    private fun instance(base: String) = ProviderInstance(
        id = "v", label = "v", providerType = ProviderType.openAI,
        credentialType = ProviderCredential.apiKey, customBaseURL = base,
    )

    private fun vendor(templateId: String) =
        VoiceProviderFactory.customVoiceVendor(instance(VoiceProviderTemplate.all.first { it.id == templateId }.baseURL))

    @Test
    fun `offered for the vendors with a hint, not for the others`() {
        assertEquals(CustomVoiceProtocols.Vendor.ELEVENLABS, vendor("elevenlabs"))
        assertEquals(CustomVoiceProtocols.Vendor.FISHAUDIO, vendor("fishaudio"))
        assertEquals(CustomVoiceProtocols.Vendor.MINIMAX, vendor("minimax"))
        assertEquals(CustomVoiceProtocols.Vendor.ALIBABA, vendor("alibaba"))
        assertEquals(CustomVoiceProtocols.Vendor.DOUBAO, vendor("doubao"))
        assertEquals(CustomVoiceProtocols.Vendor.XUNFEI, vendor("xunfei"))
        assertNull(vendor("deepgram"))
        assertNull(vendor("azure-tts"))
        assertNull(vendor("mimo"))
        assertNull(VoiceProviderFactory.customVoiceVendor(instance("https://api.openai.com")))
    }

    @Test
    fun `placeholders only where the shape is documented`() {
        assertEquals("21m00Tcm4TlvDq8ikWAM", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.ELEVENLABS))
        assertEquals("9a9cf47702da476aa4629e2506d4a857", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.FISHAUDIO))
        assertEquals("my_voice_01", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.MINIMAX))
        assertEquals("S_xxxxxxxx", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.DOUBAO))
        assertEquals("cosyvoice-v3-plus-myvoice-xxxxxxxx", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.ALIBABA))
        assertEquals("x5_clone:<res_id>", CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.XUNFEI))
        assertNull(CustomVoiceEntry.placeholder(CustomVoiceProtocols.Vendor.ZHIPU))
        assertNull(CustomVoiceEntry.placeholder(null))
    }

    @Test
    fun `the saved model is a voice - audio out, nothing else`() {
        val m = CustomVoiceEntry.model("  S_abc123 ", "  ", "OpenAI")
        assertEquals("S_abc123", m.id)
        assertEquals("S_abc123", m.displayName)
        assertTrue(m.hasAudioOutput)
        assertTrue(m.isVoiceOutputCandidate)
        assertFalse(m.hasAudioInput)
        assertFalse(m.hasImageInput)
        assertEquals("My Voice", CustomVoiceEntry.model("x", " My Voice ", "p").displayName)
    }

    @Test
    fun `Voice Services links to the voice form, and the strings exist in en, zh-Hans, zh-Hant`() {
        val shadow = ProductionSources.read("ui/settings/ShadowVoiceDetailScreen.kt")
        assertTrue(shadow.contains("title = stringResource(R.string.custom_voice_add)"))
        assertTrue(shadow.contains("footer = customVoiceVendor?.let { stringResource(customVoiceHintRes(it)) }"))
        assertTrue(shadow.contains("if (outputModels.isNotEmpty() || customVoiceVendor != null) {"))
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        assertTrue(nav.contains("onAddCustomVoice = { id -> navController.navigate(Routes.addCustomVoice(id)) },"))
        assertTrue(nav.contains("voiceMode = true,"))
        val form = ProductionSources.read("ui/settings/AddCustomModelScreen.kt")
        assertTrue(form.contains("CustomVoiceEntry.model(modelId, displayName, instance.providerType.displayName)"))
        val res = File(ProductionSources.mainRoot()!!, "../../../../res")
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = File(res, "$dir/strings_custom_voice.xml").readText()
            for (key in listOf("custom_voice_add", "custom_voice_voice_id", "custom_voice_display_name_footer", "custom_voice_detail_footer")) {
                assertTrue("$dir/$key", xml.contains("name=\"$key\""))
            }
        }
    }

    // [PAR-261112-02] "Test Voice" (iOS d330dba8e): Quick Test on an unsaved copy.

    @Test
    fun `the audition entry is an unsaved custom voice, and none for an empty id`() {
        assertNull(CustomVoiceEntry.auditionEntry("inst", "   ", "x", "OpenAI"))
        val e = CustomVoiceEntry.auditionEntry("inst", " S_abc ", "", "OpenAI")!!
        assertEquals("inst", e.providerInstanceId)
        assertEquals("S_abc", e.model.id)
        assertTrue(e.isCustom)
        assertEquals(
            listOf(com.openminis.app.ui.components.QuickTestKind.SPEECH_OUT),
            com.openminis.app.ui.components.applicableKinds(e),
        )
    }

    @Test
    fun `the voice form offers Test Voice, never saving, in 26 languages`() {
        val form = ProductionSources.read("ui/settings/AddCustomModelScreen.kt")
        val voice = form.substringAfter("if (voiceMode) {\n            SettingsSection(footer = stringResource(R.string.custom_voice_test_footer))")
        assertTrue("the Test Voice section", voice.length < form.length)
        assertTrue(form.contains("title = stringResource(R.string.custom_voice_test)"))
        assertTrue(form.contains("auditionEntry = CustomVoiceEntry.auditionEntry(instanceId, modelId, displayName, instance.providerType.displayName)"))
        assertTrue(form.contains("QuickTestSheet("))
        // The only write is Save's.
        assertEquals(1, Regex("providerRepository\\.addEntry\\(").findAll(form).count())
        val res = File(ProductionSources.mainRoot()!!, "../../../../res")
        // Only directories that hold strings are languages: values-v31 and
        // values-night-v31 carry the widgets' colours (FEAT-WIDGET-V1-ANDROID).
        val dirs = res.listFiles()!!
            .filter { it.name.startsWith("values") && it.name != "values-night" && java.io.File(it, "strings.xml").isFile }
            .map { it.name }
        assertEquals(26, dirs.size)
        for (dir in dirs) {
            val f = File(res, "$dir/strings_custom_voice_test.xml")
            assertTrue(dir, f.isFile)
            val xml = f.readText()
            for (key in listOf("custom_voice_test", "custom_voice_test_footer")) assertTrue("$dir/$key", xml.contains("name=\"$key\""))
        }
    }
}
