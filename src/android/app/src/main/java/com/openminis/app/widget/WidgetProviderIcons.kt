package com.openminis.app.widget

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Hub
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import com.openminis.app.data.model.ProviderType
import com.openminis.app.quota.QuotaVendor
import com.openminis.app.ui.settings.providerIcon

/**
 * [FEAT-WIDGET-USAGE-POLISH-ANDROID] The icon a provider gets in the widget's
 * provider picker and beside its name on the widget.
 *
 * The app ships no vendor logos and this adds none: the glyphs are the system
 * icons the Add Provider screen already uses ([providerIcon]), on a disc of
 * one colour per vendor. A vendor with a provider type of its own takes that
 * screen's icon and colour unchanged; one reached through the
 * OpenAI-compatible type (DeepSeek, Moonshot, SiliconFlow, MiMo, MiniMax,
 * OpenCode, a relay) keeps that type's glyph and gets its own colour, so two
 * of them can be told apart. Anything unknown is the neutral cloud.
 */
object WidgetProviderIcons {

    data class Style(val icon: ImageVector, val color: Color)

    val DEFAULT = Style(Icons.Default.Cloud, Color(0xFF9E9E9E))

    /** The OpenAI-compatible glyph, for vendors that are an OpenAI-type instance on another host. */
    private val compatible: ImageVector = Icons.Default.Hub

    private fun ofType(type: ProviderType): Style = providerIcon(type).let { Style(it.first, it.second) }

    /**
     * Exhaustive on purpose: a vendor added to [QuotaVendor] does not compile
     * here until it is given an icon (WidgetProviderIconsTest also checks
     * that every vendor but `unknown` gets something other than the default).
     */
    fun style(vendor: QuotaVendor): Style = when (vendor) {
        QuotaVendor.openAIPlatform, QuotaVendor.codexSubscription -> ofType(ProviderType.openAI)
        QuotaVendor.anthropicPlatform, QuotaVendor.claudeSubscription -> ofType(ProviderType.anthropic)
        QuotaVendor.geminiAPIKey, QuotaVendor.geminiCodeAssist -> ofType(ProviderType.gemini)
        QuotaVendor.openRouter -> ofType(ProviderType.openRouter)
        QuotaVendor.xAI -> ofType(ProviderType.xAI)
        QuotaVendor.kimiCode -> ofType(ProviderType.kimiCode)
        QuotaVendor.githubCopilot -> ofType(ProviderType.githubCopilot)
        // The app's own icon for this type is the neutral cloud; keep the
        // glyph, give it Gemini's family colour so it is not "unknown".
        QuotaVendor.antigravity -> Style(Icons.Default.Cloud, Color(0xFF42A5F5))
        // OpenAI-compatible hosts: one glyph, a colour each.
        QuotaVendor.deepSeek -> Style(compatible, Color(0xFF4D6BFE))
        QuotaVendor.moonshot -> Style(compatible, Color(0xFF5C6BC0))
        QuotaVendor.siliconFlow -> Style(compatible, Color(0xFF7C4DFF))
        QuotaVendor.xiaomiMiMo -> Style(compatible, Color(0xFFFF6900))
        QuotaVendor.miniMax -> Style(compatible, Color(0xFFE0457B))
        QuotaVendor.openCode -> Style(compatible, Color(0xFF546E7A))
        QuotaVendor.zhipu -> Style(compatible, Color(0xFF3859FF))
        QuotaVendor.stepFun -> Style(compatible, Color(0xFF00897B))
        QuotaVendor.modelScope -> Style(compatible, Color(0xFF624AFF))
        QuotaVendor.ollamaCloud -> Style(compatible, Color(0xFF455A64))
        QuotaVendor.aiHubMix -> Style(compatible, Color(0xFF8E24AA))
        QuotaVendor.customRelay -> Style(compatible, Color(0xFF009688))
        QuotaVendor.unknown -> DEFAULT
    }

    /**
     * @param vendor what the quota module made of the instance (its host and
     *   credential); null when that could not be worked out.
     * @param type the instance's provider type, the fallback.
     */
    fun style(vendor: QuotaVendor?, type: ProviderType?): Style = when {
        vendor != null && vendor != QuotaVendor.unknown -> style(vendor)
        type != null -> ofType(type)
        else -> DEFAULT
    }
}
