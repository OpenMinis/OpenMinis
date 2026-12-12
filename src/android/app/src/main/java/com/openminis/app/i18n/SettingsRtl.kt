package com.openminis.app.i18n

import androidx.compose.animation.AnimatedContentScope
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.LayoutDirection
import androidx.navigation.NamedNavArgument
import androidx.navigation.NavBackStackEntry
import androidx.navigation.NavGraphBuilder
import androidx.navigation.compose.composable as androidxComposable
import com.openminis.app.ui.navigation.Routes
import java.util.Locale

/**
 * [FEAT-261105-12] Minimal right-to-left layout for Arabic and Persian, on
 * settings-type screens only.
 *
 * The app as a whole stays left-to-right in every language
 * ([LocaleWrap.forceLtr] is untouched): chat, terminal, code, file browsing,
 * paths, URLs, Markdown and overlays were never designed mirrored. What is
 * mirrored is a whitelist of routes built from standard Material rows -
 * settings, providers, models, forms, the language picker, About - where a
 * mirrored layout is what an ar/fa reader expects and costs nothing to get
 * right: Compose mirrors Row/padding/alignment from [LocalLayoutDirection],
 * and every direction icon on these screens is an `Icons.AutoMirrored` one.
 *
 * Every other language gets no CompositionLocalProvider at all, so its
 * composition is exactly what it was before this change.
 */
object SettingsRtl {

    /** Only these languages mirror; any other RTL script stays as it was. */
    private val RTL_LANGUAGES = setOf("ar", "fa", "ug")

    /**
     * Routes whose whole screen is mirrored under ar/fa. Deliberately absent:
     * chat and session list, terminal, file browser/preview, chat files,
     * agent transcript, skill/memory/soul file editors and Markdown skill
     * pages, logs and config-audit detail (raw text), backup history /
     * remote browsing and session storage detail (paths), folder detail
     * pages (paths), scheduled tasks (prompt editor), onboarding.
     */
    val MIRRORED_ROUTES: Set<String> = setOf(
        Routes.SETTINGS,
        Routes.APPEARANCE,
        Routes.ABOUT,
        Routes.BACKGROUND,
        Routes.PROVIDER_LIST,
        Routes.ADD_PROVIDER,
        Routes.PROVIDER_DETAIL,
        Routes.SHADOW_VOICE_DETAIL,
        Routes.MODEL_GROUPS,
        Routes.MODEL_GROUP_DETAIL,
        Routes.ADD_MODELS_TO_GROUP,
        Routes.ADD_MODELS_TO_AGENT_LOOP,
        Routes.ADD_GROUPS_TO_AGENT_LOOP,
        Routes.AGENT_LOOP_MODELS,
        Routes.MODEL_ENTRY_DETAIL,
        Routes.ADD_CUSTOM_MODEL,
        Routes.USAGE_STATS,
        Routes.STORAGE,
        Routes.BACKUP,
        Routes.BACKUP_DESTINATIONS,
        Routes.RESTORE_SERVERS,
        Routes.ENV_VARS,
        Routes.NETWORK,
        Routes.NETWORK_TAILSCALE,
        Routes.NETWORK_PROXIES,
        Routes.CONTAINER_DNS,
        Routes.AGENTS,
        Routes.SUB_AGENTS,
        Routes.AGENT_TOOLS,
        Routes.MCP,
        Routes.PERMISSIONS,
        Routes.SHIZUKU,
        Routes.SYSTEM_PERMISSIONS,
        Routes.MOUNTED_FOLDERS,
        Routes.SHARED_FOLDERS,
    )

    fun isRtlLanguage(locale: Locale): Boolean = locale.language in RTL_LANGUAGES

    /**
     * The layout direction [route] should be given, or null to leave the
     * inherited one alone. Null for every non-ar/fa language and for every
     * route outside [MIRRORED_ROUTES].
     */
    fun overrideFor(route: String?, locale: Locale): LayoutDirection? =
        if (route != null && route in MIRRORED_ROUTES && isRtlLanguage(locale)) LayoutDirection.Rtl else null

    /** Wraps [content] in the direction [overrideFor] picks; no wrapper when it picks none. */
    @Composable
    fun Provide(route: String?, content: @Composable () -> Unit) {
        val locales = LocalConfiguration.current.locales
        val locale = if (locales.isEmpty) Locale.getDefault() else locales[0]
        val direction = overrideFor(route, locale)
        if (direction == null) {
            content()
            return
        }
        val typography = MaterialTheme.typography
        val mirrored = remember(typography) { mirroredTypography(typography) }
        MaterialTheme(
            colorScheme = MaterialTheme.colorScheme,
            shapes = MaterialTheme.shapes,
            typography = mirrored,
        ) {
            CompositionLocalProvider(LocalLayoutDirection provides direction) { content() }
        }
    }

    /**
     * The app's type styles pin `TextAlign.Left` (Theme.kt `bidi()`) so that,
     * under the app-wide LTR layout, an Arabic paragraph keeps its RTL word
     * order but sits where every label sits. On a mirrored screen the same
     * rule mirrored is `Right`: each paragraph keeps its own direction from
     * its content, and all of them line up on the layout's start edge - the
     * right one - including English labels and URLs. Styles that set their
     * own alignment at the call site (Center, ...) are unaffected.
     */
    fun mirroredTypography(t: Typography): Typography = t.copy(
        displayLarge = t.displayLarge.copy(textAlign = TextAlign.Right),
        displayMedium = t.displayMedium.copy(textAlign = TextAlign.Right),
        displaySmall = t.displaySmall.copy(textAlign = TextAlign.Right),
        headlineLarge = t.headlineLarge.copy(textAlign = TextAlign.Right),
        headlineMedium = t.headlineMedium.copy(textAlign = TextAlign.Right),
        headlineSmall = t.headlineSmall.copy(textAlign = TextAlign.Right),
        titleLarge = t.titleLarge.copy(textAlign = TextAlign.Right),
        titleMedium = t.titleMedium.copy(textAlign = TextAlign.Right),
        titleSmall = t.titleSmall.copy(textAlign = TextAlign.Right),
        bodyLarge = t.bodyLarge.copy(textAlign = TextAlign.Right),
        bodyMedium = t.bodyMedium.copy(textAlign = TextAlign.Right),
        bodySmall = t.bodySmall.copy(textAlign = TextAlign.Right),
        labelLarge = t.labelLarge.copy(textAlign = TextAlign.Right),
        labelMedium = t.labelMedium.copy(textAlign = TextAlign.Right),
        labelSmall = t.labelSmall.copy(textAlign = TextAlign.Right),
    )
}

/**
 * Drop-in for `androidx.navigation.compose.composable` used by AppNavigation's
 * graph: same parameters (the graph only passes route and arguments), with the
 * destination's content wrapped in [SettingsRtl.Provide] keyed by its route.
 * Doing it here keeps the whitelist in one place instead of in ~65 call sites.
 */
fun NavGraphBuilder.composable(
    route: String,
    arguments: List<NamedNavArgument> = emptyList(),
    content: @Composable AnimatedContentScope.(NavBackStackEntry) -> Unit,
) {
    androidxComposable(route = route, arguments = arguments) { entry ->
        SettingsRtl.Provide(route) { content(entry) }
    }
}
