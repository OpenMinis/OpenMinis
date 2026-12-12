package com.openminis.app.ui.settings

import android.content.Context
import com.openminis.app.BuildConfig

/**
 * [FIX-261030-14] The environment facts a bug report or feedback mail carries,
 * and the two bodies built from them. Pure, so the bodies can be unit tested;
 * [current] is the only part that reads the device.
 */
internal data class FeedbackEnvironment(
    val osVersion: String,
    val sdkInt: Int,
    val versionName: String,
    val versionCode: Int,
    val manufacturer: String,
    val model: String,
    /** [FIX-261030-09] e.g. "HarmonyOS 7.0.0 (HongMeng kernel), NEXT" or "not HarmonyOS". */
    val harmony: String,
    /** [FIX-261030-09] ProotCompatMode's state. */
    val sandboxMode: String,
    /** [FIX-261030-14] ProotSeccompDiag's summary, e.g. "unavailable (1 Operation not permitted)". */
    val prootSeccomp: String,
    /** [FEAT-261102-01] AccessibilityKeepOnline's one-line state. */
    val accessibility: String,
) {

    /** The GitHub issue body. Triple-backtick fences survive percent-encoding cleanly. */
    fun issueBody(): String = """
        ## 📝 Problem Summary

        <!-- Briefly describe the issue you encountered -->


        ## 📱 Basic Information

        | Field | Value |
        |-------|-------|
        | Platform | Android |
        | OS Version | Android $osVersion (API $sdkInt) |
        | Minis Version | $versionName (build $versionCode) |
        | Device Model | $manufacturer $model |
        | HarmonyOS | $harmony |
        | Sandbox Mode | $sandboxMode |
        | PRoot seccomp | $prootSeccomp |
        | Accessibility | $accessibility |

        ## 🔁 Steps to Reproduce

        1.
        2.
        3.

        ## ❌ Error Details

        ```
        paste error here
        ```

        ## ✅ Expected Behavior



        ## 🗂️ Additional Information

    """.trimIndent()

    /** The feedback mail body. Mirrors iOS `ContentView.makeFeedbackEmailURL()`. */
    fun mailBody(): String = """
        Please describe your feedback:


        ---
        App Version: $versionName ($versionCode)
        Android Version: $osVersion (SDK $sdkInt)
        Device: $manufacturer $model
        HarmonyOS: $harmony
        Sandbox Mode: $sandboxMode
        PRoot seccomp: $prootSeccomp
        Accessibility: $accessibility

        Screenshot (optional): Please attach a screenshot if relevant.
    """.trimIndent()

    companion object {
        fun current(context: Context): FeedbackEnvironment {
            // diagnosticsLines() is "HarmonyOS: …", "Sandbox Mode: …"; the
            // table and the mail want the values.
            val lines = com.openminis.app.sandbox.ProotCompatMode.diagnosticsLines(context)
                .map { it.substringAfter(": ") }
            com.openminis.app.sandbox.ProotSeccompDiag.init(context)
            com.openminis.app.sandbox.ProotSeccompDiag.collect()
            return FeedbackEnvironment(
                osVersion = android.os.Build.VERSION.RELEASE,
                sdkInt = android.os.Build.VERSION.SDK_INT,
                versionName = BuildConfig.VERSION_NAME,
                versionCode = BuildConfig.VERSION_CODE,
                manufacturer = android.os.Build.MANUFACTURER,
                model = android.os.Build.MODEL,
                harmony = lines.getOrNull(0) ?: "unknown",
                sandboxMode = lines.getOrNull(1) ?: "unknown",
                prootSeccomp = com.openminis.app.sandbox.ProotSeccompDiag.current.reportValue(),
                accessibility = com.openminis.app.accessibility.AccessibilityKeepOnline.diagnostics(context),
            )
        }
    }
}
