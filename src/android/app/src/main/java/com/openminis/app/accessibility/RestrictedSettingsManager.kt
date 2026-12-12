package com.openminis.app.accessibility

import android.app.AppOpsManager
import android.content.Context
import android.content.pm.PackageInstaller
import android.os.Build
import android.os.Process
import com.openminis.app.logging.AppLogger
import com.openminis.app.offload.ShizukuManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * [T-android-restricted-settings] Detects Android 13+ "restricted settings"
 * and offers to clear it.
 *
 * ## Why this exists
 *
 * A user on Redmi Note 12 Pro+ 5G (HyperOS 2.0.10 / Android 14) updated Minis
 * from the website and could no longer enable the accessibility service
 * backing `android-a11y-cli`: tapping Minis under Settings → Accessibility
 * pops "Restricted setting — for your security, this setting is currently
 * unavailable" and the toggle never moves. Older builds enabled fine.
 *
 * ## Root cause (an OS policy, not a Minis regression)
 *
 * AOSP `InstallPackageHelper.installPackagesLI` ends with:
 *
 * ```java
 * // Apply restricted settings on potentially dangerous packages.
 * if (installRequest.getPackageSource() == PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE
 *         || installRequest.getPackageSource() == PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE) {
 *     enableRestrictedSettings(pkgName, pkg.getUid());
 * }
 * ```
 *
 * and `enableRestrictedSettings` sets `OP_ACCESS_RESTRICTED_SETTINGS` to
 * `MODE_ERRORED` for every user. While that op is errored the Settings app
 * refuses to arm the accessibility toggle (same gate covers notification
 * listeners and device admin).
 *
 * The trigger is purely the `packageSource` the INSTALLING app declared via
 * `SessionParams.setPackageSource`. The framework does not infer or police it
 * — see `PackageInstallerService.createSession`, which passes
 * `params.packageSource` into `InstallSource.create` unchecked. So:
 *
 * - A first `adb install` / `pm install` leaves it `PACKAGE_SOURCE_UNSPECIFIED`
 *   (0) and no flag. This is why the problem is invisible in development.
 * - A file manager or browser installing a downloaded APK declares 3/4 →
 *   restricted.
 * - A store declares `PACKAGE_SOURCE_STORE` (2) → not restricted.
 *
 * The flag belongs to the app, not to the latest install, so source 0 proves
 * nothing on its own. Measured on a Pixel 4a (Android 13): `adb install -r` over
 * a sideloaded copy reported `packageSource=0` while the system still blocked
 * the toggle, with the op reading `ignore` and a recent `rejectTime`. Both
 * `deny` and `ignore` therefore mean blocked.
 *
 * Confirmed on a Pixel 4a (Android 13) across 25 installed third-party
 * packages: every `packageSource=3`/`4` package reads `deny` (= MODE_ERRORED)
 * for this op, and every `packageSource=0` package reads `allow`/default. The
 * correlation is exact.
 *
 * ### Why the user's "old version worked" and why SAI did not help
 *
 * Nothing changed in Minis. What changed is how that particular copy was
 * installed: an APK opened from a browser/file manager download declares
 * `DOWNLOADED_FILE`, so the flag is applied at install time and then persists
 * across in-place updates. SAI is session-based, but session-based is NOT the
 * exemption — SAI still declares a local-file source, so reinstalling through
 * it re-applies the very same flag. That is exactly what the user observed.
 *
 * ### Why we cannot fix this from inside the app
 *
 * `ACCESS_RESTRICTED_SETTINGS` is set on OUR uid by the installer, and
 * clearing it needs `android.permission.MANAGE_APP_OPS_MODES` (signature).
 * An app cannot exempt itself — by design, since the whole point is to stop a
 * sideloaded app from talking the user into granting it screen-reading power.
 * The op is additionally `restrictRead`, so we cannot even *observe* it (see
 * [isRestricted]). So the honest remedy is detection via the install source
 * plus accurate guidance, with an optional one-tap fix when the user already
 * has Shizuku (which runs as shell and does hold the permission).
 *
 * ## What this does NOT do
 *
 * It does not change how Minis is packaged or installed, and deliberately so.
 * We could make the in-app updater install through a `PackageInstaller`
 * session declaring `PACKAGE_SOURCE_STORE` — the framework does not verify
 * that claim — and self-updates would stop being flagged. That is a
 * misrepresentation of provenance made solely to dodge a user-protection
 * prompt, it would not help the reported user (whose copy came from a browser
 * download, not from our updater), and it cannot fix an already-flagged
 * install anyway. Guidance is the correct fix; the user stays the one who
 * decides.
 */
object RestrictedSettingsManager {

    private const val TAG = "RestrictedSettings"

    /** The app op's value, when something can read it. */
    internal enum class OpState { ALLOWED, BLOCKED, UNKNOWN }

    /**
     * The op as last read through Shizuku's shell. Deliberately in-memory: a
     * fresh process reads it again, and the user can change it at any time.
     */
    @Volatile
    private var shellOp = OpState.UNKNOWN

    /** What the Settings screens should say about the restricted-settings gate. */
    enum class Guidance {
        NONE,

        /** The op or the install source says the OS blocks this install. */
        FLAGGED,

        /**
         * Nothing readable settles it, so the screen asks instead of asserting.
         * Android 13 has no readable install source, and on later versions
         * source 0 does not rule out a flag kept from an earlier sideload.
         */
        POSSIBLE,
    }

    /**
     * True when the OS is known to block the accessibility toggle for this
     * install. Unlike [guidance] this never guesses: it is what the Agent is
     * told as fact.
     */
    fun isRestricted(context: Context): Boolean = guidance(context) == Guidance.FLAGGED

    fun guidance(context: Context): Guidance = guidanceFor(
        sdkInt = Build.VERSION.SDK_INT,
        op = readOp(context),
        packageSource = readPackageSource(context),
    )

    /**
     * The op is the real gate, so it decides whenever it is readable. Only then
     * does the install source count: a flagged source is the same condition the
     * framework applies, a store source is exempt, and anything else is open.
     *
     * @param packageSource null when the platform cannot report it.
     */
    internal fun guidanceFor(sdkInt: Int, op: OpState, packageSource: Int?): Guidance = when {
        sdkInt < Build.VERSION_CODES.TIRAMISU -> Guidance.NONE
        op == OpState.ALLOWED -> Guidance.NONE
        op == OpState.BLOCKED -> Guidance.FLAGGED
        packageSource == null -> Guidance.POSSIBLE
        isRestrictedSource(packageSource) -> Guidance.FLAGGED
        packageSource == PackageInstaller.PACKAGE_SOURCE_UNSPECIFIED -> Guidance.POSSIBLE
        else -> Guidance.NONE
    }

    /**
     * ### Why this rarely has an answer
     *
     * The op is declared `.setRestrictRead(true)`, and `AppOpsService` turns
     * that into `enforcePermission(MANAGE_APPOPS)` for every caller, reading
     * your own op included: verified on a Pixel 4a (Android 13), where the
     * probe throws SecurityException. It is still tried, once per call and
     * never in a loop, because the rule is the platform's to relax. Shizuku's
     * shell can read the op, and [syncWithShizuku] records that.
     */
    private fun readOp(context: Context): OpState {
        if (shellOp != OpState.UNKNOWN) return shellOp
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return OpState.UNKNOWN
        return try {
            opStateOfMode(
                context.getSystemService(AppOpsManager::class.java).unsafeCheckOpNoThrow(
                    "android:access_restricted_settings",
                    Process.myUid(),
                    context.packageName,
                ),
            )
        } catch (t: Throwable) {
            OpState.UNKNOWN
        }
    }

    internal fun opStateOfMode(mode: Int): OpState = when (mode) {
        AppOpsManager.MODE_ALLOWED, AppOpsManager.MODE_DEFAULT -> OpState.ALLOWED
        AppOpsManager.MODE_ERRORED, AppOpsManager.MODE_IGNORED -> OpState.BLOCKED
        else -> OpState.UNKNOWN
    }

    /** `getPackageSource()` was added in Android 14; null before that or on failure. */
    private fun readPackageSource(context: Context): Int? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return null
        return try {
            context.packageManager.getInstallSourceInfo(context.packageName).packageSource
        } catch (t: Throwable) {
            AppLogger.info(TAG, "install-source probe unavailable: ${t.javaClass.simpleName}")
            null
        }
    }

    /**
     * Read the op through Shizuku, which also notices a manual "Allow restricted
     * settings". Without Shizuku nothing in the app can see that change, so the
     * guidance stays until the service is enabled, and its footer says so.
     */
    suspend fun syncWithShizuku(context: Context) = withContext(Dispatchers.IO) {
        if (!ShizukuManager.isReady()) return@withContext
        val get = ShizukuManager.runProcess(
            arrayOf("appops", "get", context.packageName, "ACCESS_RESTRICTED_SETTINGS"),
        )
        if (get.exitCode == 0) shellOp = opStateOfShell(get.combined)
    }

    /**
     * `cmd appops get` prints "ACCESS_RESTRICTED_SETTINGS: ignore; rejectTime=…"
     * or "No operations." when the op was never set, which leaves it allowed.
     */
    internal fun opStateOfShell(output: String): OpState {
        if (output.contains("No operations", ignoreCase = true)) return OpState.ALLOWED
        return when (Regex("ACCESS_RESTRICTED_SETTINGS:\\s*(\\w+)").find(output)?.groupValues?.get(1)) {
            "allow", "default" -> OpState.ALLOWED
            "deny", "ignore" -> OpState.BLOCKED
            else -> OpState.UNKNOWN
        }
    }

    /**
     * Classify a `PackageInstaller.PACKAGE_SOURCE_*` value. Split out so the
     * decision is testable on the JVM (no Robolectric in this module).
     *
     * Mirrors `InstallPackageHelper`'s condition exactly — only LOCAL_FILE and
     * DOWNLOADED_FILE trigger the flag. UNSPECIFIED (adb/pm), STORE and OTHER
     * must NOT, or we would put a "your install is blocked" banner in front of
     * users whose install is perfectly fine.
     */
    internal fun isRestrictedSource(packageSource: Int): Boolean =
        packageSource == PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE ||
            packageSource == PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE

    /**
     * Clear the flag via Shizuku, which runs as `shell` and so holds
     * `MANAGE_APP_OPS_MODES`. This is the same privileged channel
     * [AccessibilityRecoveryManager.repairWithShizuku] uses.
     *
     * Equivalent to the command the reporting user ran by hand:
     * `appops set com.openminis.app ACCESS_RESTRICTED_SETTINGS allow`.
     *
     * Main-safe, for the same reason as
     * [AccessibilityRecoveryManager.repairWithShizuku]: both shell commands
     * block their thread and the callers are composition scopes.
     *
     * @return true once the op reads back as allowed.
     */
    suspend fun clearWithShizuku(context: Context): Boolean = withContext(Dispatchers.IO) {
        clearBlocking(context)
    }

    private fun clearBlocking(context: Context): Boolean {
        if (!ShizukuManager.isReady()) {
            AppLogger.info(TAG, "clear skipped: Shizuku not ready")
            return false
        }
        val set = ShizukuManager.runProcess(
            arrayOf(
                "appops", "set", context.packageName,
                "ACCESS_RESTRICTED_SETTINGS", "allow",
            ),
        )
        if (set.exitCode != 0) {
            AppLogger.warning(TAG, "appops set failed: exit=${set.exitCode} ${set.combined}")
            return false
        }
        // Verify rather than trust the exit code. It has to be read back through
        // Shizuku too: the op is read-restricted to MANAGE_APPOPS holders, so
        // the in-process probe cannot observe this write.
        val get = ShizukuManager.runProcess(
            arrayOf("appops", "get", context.packageName, "ACCESS_RESTRICTED_SETTINGS"),
        )
        val ok = get.exitCode == 0 && opStateOfShell(get.combined) == OpState.ALLOWED
        if (ok) shellOp = OpState.ALLOWED
        AppLogger.info(TAG, "cleared restricted settings via Shizuku; ok=$ok (${get.combined.trim()})")
        return ok
    }
}
