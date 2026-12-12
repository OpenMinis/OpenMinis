package com.openminis.app.backup

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.ProviderConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261031-08, GH #366] Restoring an iOS backup on an Android phone set up
 * with the same vendor left two of that provider, each with its own copy of
 * every model ("DeepSeek V4 Flash" and "DeepSeek-V4-Flash"). Instances stay
 * matched by id (B01); the restore report now names each look-alike pair.
 */
class RestoreProviderLookAlikeTest {

    private fun inst(id: String, label: String, type: String = "openAI", url: String? = "https://api.deepseek.com") =
        """{"id":"$id","label":"$label","providerType":"$type","credentialType":"apiKey",""" +
            """"isEnabled":true,"createdAt":"2026-10-01T08:00:00Z",""" +
            (if (url == null) "" else """"customBaseURL":"$url",""") +
            """"appendV1Suffix":true}"""

    private fun config(vararg instances: String): ProviderConfig =
        BackupImporter.parseProviderConfigLeniently(
            """{"instances":[${instances.joinToString(",")}],"modelEntries":[],"modelGroups":[]}""",
        ).config

    private fun lookAlikes(local: ProviderConfig, remote: ProviderConfig) =
        BackupProviderMerge.lookAlikes(BackupProviderMerge.merge(local, remote))

    @Test
    fun `a backup instance with another id but the same type and address is named`() {
        val got = lookAlikes(
            config(inst("android-1", "DeepSeek")),
            config(inst("ios-1", "DeepSeek (iPhone)", url = "https://API.deepseek.com/v1/")),
        )
        assertEquals(listOf(BackupProviderMerge.LookAlike("DeepSeek (iPhone)", "DeepSeek")), got)
    }

    @Test
    fun `the same id is a merge, not a look-alike`() {
        assertTrue(lookAlikes(config(inst("x", "A")), config(inst("x", "B"))).isEmpty())
    }

    @Test
    fun `another address or another type is a different provider`() {
        assertTrue(lookAlikes(config(inst("a", "A")), config(inst("b", "B", url = "https://relay.example.com"))).isEmpty())
        assertTrue(lookAlikes(config(inst("a", "A")), config(inst("b", "B", type = "anthropic"))).isEmpty())
    }

    @Test
    fun `two official providers with no custom address match by type`() {
        val got = lookAlikes(config(inst("a", "OpenAI", url = null)), config(inst("b", "OpenAI 2", url = null)))
        assertEquals(1, got.size)
    }

    @Test
    fun `the importer reports each pair as a localized notice`() {
        val src = ProductionSources.read("backup/BackupImporter.kt")
        assertTrue(src.contains("BackupProviderMerge.lookAlikes(m)"))
        assertTrue(src.contains("R.string.restore_provider_look_alike"))
    }
}
