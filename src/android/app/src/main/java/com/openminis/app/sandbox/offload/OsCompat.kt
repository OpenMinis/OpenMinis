package com.openminis.app.sandbox.offload

import android.content.Context
import android.os.Build

/**
 * Runtime OS-compatibility helpers shared by android-* offload handlers.
 *
 * Focused on detecting environments where an offload cannot work at all
 * so the handler can fail fast with a clear message instead of crashing.
 */
internal object OsCompat {

    /**
     * What this device says about HarmonyOS, gathered once per process.
     *
     * @property harmony some HarmonyOS signal is present (system feature,
     *   version property or a HongMeng kernel).
     * @property version the HarmonyOS version string ("7.0.0"), or null when
     *   no version property could be read.
     * @property hongMengKernel `/proc/version` names the HongMeng kernel. That
     *   is the strongest signal of all: it is the kernel every syscall of our
     *   PRoot sandbox actually reaches, Android compatibility layer or not.
     */
    data class HarmonyInfo(
        val harmony: Boolean,
        val version: String?,
        val hongMengKernel: Boolean,
        /**
         * [FIX-261031-12] Android API level the system reports; 0 when not
         * given (the old three-argument form). See [compatLayer].
         */
        val sdkInt: Int = 0,
    ) {
        /** Major version parsed from [version]; null when absent or unparsable. */
        val major: Int? get() = parseMajor(version)

        /**
         * [FIX-261031-12] HarmonyOS signals on an Android API level no
         * AOSP-based HarmonyOS (2 to 4, Android 10 to 12) ever shipped: this
         * is the Android compatibility layer of HarmonyOS NEXT. The reporter's
         * HarmonyOS 7.0.0 tablet read "4.0.0" from its version property and
         * its `/proc/version` says "Linux 6.6.98" with no HongMeng in it, so
         * neither older signal recognised it.
         */
        val compatLayer: Boolean get() = harmony && sdkInt >= COMPAT_LAYER_MIN_SDK

        /**
         * HarmonyOS NEXT (5 and later), where apps run on the HongMeng kernel
         * through an Android compatibility layer instead of on AOSP's Linux.
         */
        val next: Boolean get() = hongMengKernel || (harmony && (major ?: 0) >= NEXT_MAJOR) || compatLayer

        /** Short form for logs and bug reports, e.g. "HarmonyOS 7.0.0 (HongMeng kernel)". */
        fun label(): String = when {
            !harmony -> "not HarmonyOS"
            else -> buildString {
                append("HarmonyOS ")
                append(version ?: "(version unknown)")
                if (hongMengKernel) append(" (HongMeng kernel)")
                // The version property is not the system's version there: say so.
                if (compatLayer && !hongMengKernel && (major ?: 0) < NEXT_MAJOR) {
                    append(" (Android compatibility layer, SDK $sdkInt)")
                }
            }
        }
    }

    /** First HarmonyOS major version without the AOSP Linux kernel underneath. */
    const val NEXT_MAJOR = 5

    /**
     * [FIX-261031-12] Android 13. The AOSP-based HarmonyOS releases (2 to 4)
     * are Android 10 to 12 (API 29 to 31); only the HarmonyOS NEXT
     * compatibility layer reports a newer API level alongside HarmonyOS
     * signals.
     */
    const val COMPAT_LAYER_MIN_SDK = 33

    /**
     * Version properties, most specific first. `hw_sc.build.platform.version`
     * carries the HarmonyOS version on Huawei builds ("7.0.0"); the others
     * are fallbacks seen on other builds. `hw_sc.build.os.enable` is NOT one of
     * them: it is a boolean flag, and reading it as a version (as this file
     * used to) made every check fail.
     */
    private val VERSION_PROPS = listOf(
        "hw_sc.build.platform.version",
        "ro.build.version.harmony",
        "hw_sc.build.os.version",
    )

    /**
     * Parse the major version out of a HarmonyOS version string. Tolerates the
     * forms seen in the field: "7.0.0", "7.0.0.109", "5", "HarmonyOS 5.0.1".
     */
    fun parseMajor(version: String?): Int? {
        if (version.isNullOrBlank()) return null
        return Regex("""(\d+)""").find(version)?.groupValues?.get(1)?.toIntOrNull()
    }

    /**
     * Pure decision behind [harmonyInfo], split out so it can be unit tested
     * without a device.
     *
     * @param hasHarmonyFeature package manager reports a HarmonyOS feature.
     * @param versionProp first non-empty value of [VERSION_PROPS], or null.
     * @param kernelVersion contents of `/proc/version`, or null if unreadable.
     * @param sdkInt [FIX-261031-12] `Build.VERSION.SDK_INT`; see
     *   [HarmonyInfo.compatLayer]. 0 keeps the old result. The version
     *   property itself is still the first non-empty one: on that tablet it
     *   says 4.0.0 and which property would say 7.0.0 is not known, so the
     *   label shows what was read and names the compatibility layer instead
     *   of guessing another property.
     */
    fun classifyHarmony(
        hasHarmonyFeature: Boolean,
        versionProp: String?,
        kernelVersion: String?,
        sdkInt: Int = 0,
    ): HarmonyInfo {
        val hongMeng = kernelVersion?.contains("HongMeng", ignoreCase = true) == true
        val version = versionProp?.trim()?.takeIf { it.isNotEmpty() && parseMajor(it) != null }
        return HarmonyInfo(
            harmony = hasHarmonyFeature || hongMeng || version != null,
            version = version,
            hongMengKernel = hongMeng,
            sdkInt = sdkInt,
        )
    }

    @Volatile
    private var cachedInfo: HarmonyInfo? = null

    /**
     * Read the HarmonyOS signals of this device. Cached: none of them change
     * while the process lives.
     */
    fun harmonyInfo(context: Context): HarmonyInfo {
        cachedInfo?.let { return it }
        val info = try {
            val pm = context.packageManager
            val hasFeature = pm.hasSystemFeature("com.huawei.software.features.ohos") ||
                pm.hasSystemFeature("ohos.system.harmony")
            val version = VERSION_PROPS.asSequence().map { systemProp(it) }.firstOrNull { it.isNotBlank() }
            val kernel = runCatching { java.io.File("/proc/version").readText() }.getOrNull()
            classifyHarmony(hasFeature, version, kernel, sdkInt = Build.VERSION.SDK_INT)
        } catch (_: Throwable) {
            HarmonyInfo(harmony = false, version = null, hongMengKernel = false)
        }
        cachedInfo = info
        return info
    }

    /**
     * Detect HarmonyOS NEXT (5 and later, including 6 and 7): the system where
     * the kernel under the Android compatibility layer is HongMeng, not Linux.
     * A version threshold rather than a list of versions, so a new major does
     * not silently fall out of the check again (7.0.0 used to return false).
     */
    fun isHarmonyOsNext(context: Context): Boolean = harmonyInfo(context).next

    /**
     * Read an Android system property via reflection. Returns "" on any failure.
     */
    fun systemProp(key: String): String {
        return try {
            val cls = Class.forName("android.os.SystemProperties")
            val m = cls.getMethod("get", String::class.java)
            (m.invoke(null, key) as? String).orEmpty()
        } catch (_: Throwable) {
            ""
        }
    }

    /** Is this a Xiaomi MIUI / HyperOS device? */
    val isXiaomi: Boolean
        get() = Build.MANUFACTURER.equals("Xiaomi", ignoreCase = true) ||
            Build.MANUFACTURER.equals("Redmi", ignoreCase = true)

    /** Is this a Huawei / Honor device? */
    val isHuawei: Boolean
        get() = Build.MANUFACTURER.equals("HUAWEI", ignoreCase = true) ||
            Build.MANUFACTURER.equals("HONOR", ignoreCase = true)

    /** Build a short label like "Xiaomi MIUI" / "Samsung One UI" for error messages. */
    fun oemLabel(): String {
        val mfr = Build.MANUFACTURER.ifBlank { "Android" }
        return mfr.replaceFirstChar { it.titlecase() }
    }
}
