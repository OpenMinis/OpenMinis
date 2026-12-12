package com.openminis.app.data.model

import com.openminis.app.ProductionSources
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261111-03] Every voice template says how to get its key, with a link to
 * the vendor's key page (iOS 1d8b2801b, FEAT-261105-16). Android ships no copy
 * of ProviderTemplates.json, so the texts and URLs live in resources / code and
 * this test holds them to the shared file.
 */
class VoiceKeyGuideTest {

    private val shared: Map<String, JsonObject> by lazy {
        val f = listOf(
            File("../shared/provider-templates/ProviderTemplates.json"),
            File("../../shared/provider-templates/ProviderTemplates.json"),
        ).first { it.isFile }
        Json.parseToJsonElement(f.readText()).jsonArray.associate { t ->
            t.jsonObject["id"]!!.jsonPrimitive.content to t.jsonObject
        }
    }

    private val res: File by lazy { File(ProductionSources.mainRoot()!!, "../../../../res") }

    /** name -> text of one strings file, with Android's escapes undone. */
    private fun strings(dir: String): Map<String, String> {
        val xml = File(res, "$dir/strings_voice_key_guide.xml").readText()
        return Regex("""<string name="([^"]+)">(.*?)</string>""").findAll(xml).associate { m ->
            m.groupValues[1] to m.groupValues[2]
                .replace("\\'", "'").replace("\\\"", "\"")
                .replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")
        }
    }

    @Test
    fun `every voice template's key page is the shared voice endpoint's`() {
        for (t in VoiceProviderTemplate.all) {
            val tpl = shared[t.id] ?: error("${t.id} is not in ProviderTemplates.json")
            val endpoint = tpl["endpoints"]!!.jsonArray.map { it.jsonObject }
                .first { it["kind"]!!.jsonPrimitive.content == "voice" && it["baseURL"]!!.jsonPrimitive.content == t.baseURL }
            assertEquals(t.id, endpoint["keyApplyURL"]!!.jsonPrimitive.content, t.keyApplyURL)
        }
    }

    @Test
    fun `the guide texts are the shared ones in en, zh-Hans and zh-Hant`() {
        for ((dir, key) in listOf("values" to "en", "values-zh" to "zh", "values-zh-rTW" to "zhHant")) {
            val s = strings(dir)
            assertTrue(dir, s.containsKey("voice_key_get_api_key"))
            for (t in VoiceProviderTemplate.all) {
                val guide = shared[t.id]!!["keyGuide"]!!.jsonObject[key]!!.jsonPrimitive.content
                assertEquals("$dir ${t.id}", guide, s["voice_key_guide_" + t.id.replace('-', '_')])
            }
        }
    }

    @Test
    fun `every template has a guide and the form shows it`() {
        val form = ProductionSources.read("ui/settings/AddProviderScreen.kt")
        for (t in VoiceProviderTemplate.all) {
            assertTrue(t.id, form.contains("\"${t.id}\" -> R.string.voice_key_guide_${t.id.replace('-', '_')}"))
        }
        assertTrue(form.contains("keyGuide = voiceTemplate?.let { voiceKeyGuideRes(it.id) }?.let { stringResource(it) },"))
        assertTrue(form.contains("keyApplyURL = voiceTemplate?.keyApplyURL,"))
        assertTrue(form.contains("KeyGuideBlock(keyGuide, keyApplyURL)"))
    }
}
