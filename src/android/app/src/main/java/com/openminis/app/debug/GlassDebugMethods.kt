package com.openminis.app.debug

import android.content.Context
import android.os.Build
import com.openminis.app.BuildConfig
import com.openminis.app.ui.chat.GlassDevice
import com.openminis.app.ui.chat.GlassLevel
import com.openminis.app.ui.chat.readGlassReduceSignals
import com.openminis.app.ui.chat.resolveGlass
import com.openminis.app.ui.settings.KEY_GLASS_STYLE
import com.openminis.app.ui.settings.getAppearancePrefs
import org.json.JSONObject

/**
 * [UI-261102-08] `debug.glass`: what the setting resolves to on this device, and
 * how many frames recorded a backdrop, which is how a test sees that Off records
 * nothing. Reads only: the setting itself goes through debug.minisConfig.exec.
 * The tier is reported as null while nothing has asked for it, since asking
 * compiles the shaders.
 */
internal object GlassDebugMethods {

    fun state(context: Context): JSONObject {
        if (!BuildConfig.DEV_TOOLS) throw RPCException(-32601, "debug.glass is only available in debug builds")
        val stored = getAppearancePrefs(context).getString(KEY_GLASS_STYLE, null)
        val signals = readGlassReduceSignals(context)
        val known = GlassDevice.tierIfAsked
        val policy = resolveGlass(GlassLevel.of(stored), signals) { known ?: GlassDevice.ASSUMED_UNTIL_ASKED }
        return JSONObject().apply {
            put("sdk", Build.VERSION.SDK_INT)
            put("stored", stored ?: JSONObject.NULL)
            put("tier", known?.name ?: JSONObject.NULL)
            put("effective", policy.level.token)
            put("limit", policy.limit.name)
            put("contrast", signals.contrast?.toDouble() ?: JSONObject.NULL)
            put("highContrastText", signals.highContrastText ?: JSONObject.NULL)
            put("windowBlursDisabled", signals.windowBlursDisabled ?: JSONObject.NULL)
            put("reduces", signals.reduces)
            put("recordings", GlassDevice.recordings)
        }
    }
}
