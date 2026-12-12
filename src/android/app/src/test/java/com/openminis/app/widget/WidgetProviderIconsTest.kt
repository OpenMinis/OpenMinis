package com.openminis.app.widget

import com.openminis.app.data.model.ProviderType
import com.openminis.app.quota.QuotaVendor
import com.openminis.app.ui.settings.providerIcon
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-WIDGET-USAGE-POLISH-ANDROID] Every provider the quota module knows has
 * an icon in the widget's picker and on the widget, built from the app's own
 * icons - no vendor artwork.
 */
class WidgetProviderIconsTest {

    @Test
    fun `every known vendor has an icon of its own, only unknown is the default`() {
        for (vendor in QuotaVendor.entries) {
            val style = WidgetProviderIcons.style(vendor)
            if (vendor == QuotaVendor.unknown) {
                assertEquals(WidgetProviderIcons.DEFAULT, style)
            } else {
                assertNotEquals("$vendor has no icon of its own", WidgetProviderIcons.DEFAULT, style)
            }
        }
    }

    @Test
    fun `a vendor with a provider type of its own uses the Add Provider screen's icon unchanged`() {
        val pairs = mapOf(
            QuotaVendor.openAIPlatform to ProviderType.openAI,
            QuotaVendor.codexSubscription to ProviderType.openAI,
            QuotaVendor.anthropicPlatform to ProviderType.anthropic,
            QuotaVendor.claudeSubscription to ProviderType.anthropic,
            QuotaVendor.geminiAPIKey to ProviderType.gemini,
            QuotaVendor.geminiCodeAssist to ProviderType.gemini,
            QuotaVendor.openRouter to ProviderType.openRouter,
            QuotaVendor.xAI to ProviderType.xAI,
            QuotaVendor.kimiCode to ProviderType.kimiCode,
            QuotaVendor.githubCopilot to ProviderType.githubCopilot,
        )
        for ((vendor, type) in pairs) {
            val (icon, color) = providerIcon(type)
            assertEquals("$vendor", WidgetProviderIcons.Style(icon, color), WidgetProviderIcons.style(vendor))
        }
    }

    @Test
    fun `OpenAI-compatible vendors share a glyph and each has its own colour`() {
        val compatible = listOf(
            QuotaVendor.deepSeek, QuotaVendor.moonshot, QuotaVendor.siliconFlow, QuotaVendor.xiaomiMiMo,
            QuotaVendor.miniMax, QuotaVendor.openCode, QuotaVendor.customRelay,
        )
        val styles = compatible.map { WidgetProviderIcons.style(it) }
        assertEquals("one glyph", 1, styles.map { it.icon.name }.distinct().size)
        assertEquals("a colour each", compatible.size, styles.map { it.color }.distinct().size)
        val openAI = WidgetProviderIcons.style(QuotaVendor.openAIPlatform)
        assertTrue("and none is mistaken for OpenAI itself", styles.none { it.color == openAI.color })
    }

    @Test
    fun `an undetected vendor falls back to the provider type, then to the default`() {
        assertEquals(WidgetProviderIcons.style(QuotaVendor.xAI), WidgetProviderIcons.style(null, ProviderType.xAI))
        assertEquals(WidgetProviderIcons.style(QuotaVendor.xAI), WidgetProviderIcons.style(QuotaVendor.unknown, ProviderType.xAI))
        assertEquals(WidgetProviderIcons.DEFAULT, WidgetProviderIcons.style(null, null))
        assertEquals(WidgetProviderIcons.style(QuotaVendor.deepSeek), WidgetProviderIcons.style(QuotaVendor.deepSeek, ProviderType.openAI))
    }
}
