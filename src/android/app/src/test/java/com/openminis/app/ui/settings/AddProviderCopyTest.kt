package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261112-02] The Add Provider flow's copy: the configure form is titled
 * after the voice vendor picked, and the texts that were still English in
 * every language (the auth methods' two descriptions, "Import Provider",
 * "API Format") are translated in all 26.
 */
class AddProviderCopyTest {

    private val form = ProductionSources.read("ui/settings/AddProviderScreen.kt")
    private val res = File(ProductionSources.mainRoot()!!, "../../../../res")
    // Only directories that hold strings are languages: values-v31 and
    // values-night-v31 carry the widgets' colours (FEAT-WIDGET-V1-ANDROID).
    private val locales = res.listFiles()!!
        .filter { it.name.startsWith("values-") && it.name != "values-night" && File(it, "strings.xml").isFile }
        .map { it.name }.sorted()

    private fun strings(dir: String): Map<String, String> =
        File(res, dir).listFiles()!!.filter { it.extension == "xml" }.flatMap { f ->
            Regex("""<string name="([^"]+)"[^>]*>(.*?)</string>""", RegexOption.DOT_MATCHES_ALL).findAll(f.readText()).map { it.groupValues[1] to it.groupValues[2] }
        }.toMap()

    @Test
    fun `a voice vendor's form is titled after the vendor, not the protocol`() {
        assertTrue(form.contains("title = stringResource(R.string.add_provider_configure_provider, voiceTemplate?.name ?: providerType.displayName),"))
        assertFalse(form.contains("title = stringResource(R.string.add_provider_configure_provider, providerType.displayName),"))
    }

    @Test
    fun `the auth methods' descriptions are resources, not English literals`() {
        val body = form.substringAfter("private fun apiKeyDescription(").substringBefore("// -- Step 3: Configure & Save --")
        assertFalse("an English literal is left: $body", Regex("-> \"").containsMatchIn(body))
        assertTrue(body.contains("R.string.auth_desc_api_key_account"))
        assertTrue(body.contains("R.string.auth_desc_oauth_claude"))
    }

    @Test
    fun `every language has its own text for the auth descriptions, Import Provider and API Format`() {
        assertEquals(25, locales.size)
        val en = strings("values")
        val keys = en.keys.filter { it.startsWith("auth_desc_") }
        assertEquals(13, keys.size)
        for (dir in locales) {
            val s = strings(dir)
            for (k in keys + listOf("provider_list_import_provider", "provider_detail_api_format")) {
                assertTrue("$dir/$k is missing", s.containsKey(k))
                // "API Format" is the same words in Filipino and Croatian only by case.
                if (k == "provider_detail_api_format" && dir == "values-fil") continue
                assertNotEquals("$dir/$k is still the English text", en[k], s[k])
            }
            assertTrue("$dir keeps the account placeholder", s["auth_desc_api_key_account"]!!.contains("%1\$s"))
        }
    }
}
