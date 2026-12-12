package com.openminis.app.ui.chat

import android.app.UiModeManager
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.provider.Settings
import android.view.accessibility.AccessibilityManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.openminis.app.BuildConfig
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.settings.KEY_GLASS_STYLE
import com.openminis.app.ui.settings.getAppearancePrefs

/** [UI-261102-08] The glass in effect here; everything that draws glass reads this. */
internal val LocalGlassPolicy = staticCompositionLocalOf { GlassPolicy.SOLID }

/** Keys with no public constant. An unreadable one counts as not asking for less glass. */
private const val SETTING_DISABLE_WINDOW_BLURS = "disable_window_blurs"
private const val SETTING_HIGH_TEXT_CONTRAST = "high_text_contrast_enabled"

/** One system setting's answer, or null when this build refuses to give it. */
internal inline fun <T> glassSignal(read: () -> T): T? = try {
    read()
} catch (e: SecurityException) {
    null
} catch (e: IllegalArgumentException) {
    null
}

internal fun readGlassReduceSignals(context: Context): GlassReduceSignals {
    val resolver = context.contentResolver
    return GlassReduceSignals(
        contrast = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            glassSignal { context.getSystemService(UiModeManager::class.java)?.contrast }
        } else {
            null
        },
        highContrastText = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            glassSignal { context.getSystemService(AccessibilityManager::class.java)?.isHighContrastTextEnabled }
        } else {
            glassSignal { Settings.Secure.getInt(resolver, SETTING_HIGH_TEXT_CONTRAST, 0) == 1 }
        },
        windowBlursDisabled = glassSignal { Settings.Global.getInt(resolver, SETTING_DISABLE_WINDOW_BLURS, 0) == 1 },
    )
}

/**
 * What this device can draw, asked once. Main thread, like the shaders it compiles.
 * Asked only for a level that needs it, so Off compiles nothing.
 */
internal object GlassDevice {
    private val asked = lazy(LazyThreadSafetyMode.NONE) {
        glassCapability(
            Build.VERSION.SDK_INT,
            refractionCompiles = { Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && ChatGlassShaders.refraction != null },
            rimCompiles = { Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && ChatGlassShaders.rim != null },
        )
    }
    val tier: GlassTier get() = asked.value

    /** For debug.glass, which must not compile anything just by looking. */
    val tierIfAsked: GlassTier? get() = if (asked.isInitialized()) asked.value else null
    val ASSUMED_UNTIL_ASKED = GlassTier.REFRACTION

    /** Frames that recorded a backdrop. Counted in DEV_TOOLS builds only; see debug.glass. */
    @Volatile var recordings = 0L
        private set

    fun noteRecording() {
        if (BuildConfig.DEV_TOOLS) recordings++
    }
}

/** What the policy is made from, for the setting's rows as well. */
internal data class GlassInputs(val chosen: GlassLevel, val signals: GlassReduceSignals)

/**
 * The choice follows its preference at once, so minis-config applies live. The
 * system settings change outside the app, so they are read again whenever it
 * comes back: no listener for each of them, and no cost in between.
 */
@Composable
internal fun rememberGlassInputs(): GlassInputs {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val prefs = remember(context) { getAppearancePrefs(context) }
    var chosen by remember(prefs) { mutableStateOf(GlassLevel.of(prefs.getString(KEY_GLASS_STYLE, null))) }
    var signals by remember(context) { mutableStateOf(readGlassReduceSignals(context)) }
    DisposableEffect(prefs) {
        // Held strongly by this effect: SharedPreferences keeps listeners weakly.
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
            if (key == KEY_GLASS_STYLE) chosen = GlassLevel.of(p.getString(KEY_GLASS_STYLE, null))
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    DisposableEffect(lifecycle, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) signals = readGlassReduceSignals(context)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    return GlassInputs(chosen, signals)
}

@Composable
internal fun rememberGlassPolicy(): GlassPolicy {
    val inputs = rememberGlassInputs()
    val policy = remember(inputs) { resolveGlass(inputs.chosen, inputs.signals) { GlassDevice.tier } }
    LaunchedEffect(policy) {
        AppLogger.info(
            "ChatGlass",
            "[Glass] chosen=${inputs.chosen.token} effective=${policy.level.token} limit=${policy.limit} signals=${inputs.signals}",
        )
    }
    return policy
}
