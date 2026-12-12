package com.openminis.app.accessibility

import android.content.pm.PackageInstaller
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-restricted-settings] Install-source classification.
 *
 * [RestrictedSettingsManager.isRestrictedSource] is deliberately pure so it
 * can run on the JVM — this module has no Robolectric, so `isRestricted`
 * itself (Context + PackageManager) is untestable here. The classification is
 * the part with real risk in both directions: a false positive puts a "your
 * install is blocked by Android" section in front of a user whose install is
 * fine, and a false negative leaves the reporting user staring at a
 * greyed-out toggle with no explanation.
 *
 * The values mirror AOSP `InstallPackageHelper.installPackagesLI`, which
 * applies the flag for exactly LOCAL_FILE and DOWNLOADED_FILE:
 *
 * ```java
 * if (installRequest.getPackageSource() == PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE
 *         || installRequest.getPackageSource() == PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE) {
 *     enableRestrictedSettings(pkgName, pkg.getUid());
 * }
 * ```
 *
 * Corroborated on a Pixel 4a (Android 13) across 25 installed third-party
 * packages: every package with `packageSource` 3 or 4 read `deny` from
 * `cmd appops` (= MODE_ERRORED, what `enableRestrictedSettings` sets), and
 * every `packageSource=0` package read `allow` or had no entry.
 */
class RestrictedSettingsManagerTest {

    /** A file manager installing a downloaded APK — the reported case. */
    @Test
    fun `LOCAL_FILE is restricted`() {
        assertTrue(
            RestrictedSettingsManager.isRestrictedSource(
                PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE,
            ),
        )
    }

    /** A browser installing straight from its own download. */
    @Test
    fun `DOWNLOADED_FILE is restricted`() {
        assertTrue(
            RestrictedSettingsManager.isRestrictedSource(
                PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE,
            ),
        )
    }

    /**
     * `adb install` / `pm install` leave the source UNSPECIFIED and are never
     * flagged. This is why the bug is invisible in development, and why this
     * case must not read as restricted — every internal test build takes it.
     */
    @Test
    fun `UNSPECIFIED is not restricted`() {
        assertFalse(
            RestrictedSettingsManager.isRestrictedSource(
                PackageInstaller.PACKAGE_SOURCE_UNSPECIFIED,
            ),
        )
    }

    /** Play / any app store. */
    @Test
    fun `STORE is not restricted`() {
        assertFalse(
            RestrictedSettingsManager.isRestrictedSource(
                PackageInstaller.PACKAGE_SOURCE_STORE,
            ),
        )
    }

    /** The installer declared something else explicitly. */
    @Test
    fun `OTHER is not restricted`() {
        assertFalse(
            RestrictedSettingsManager.isRestrictedSource(
                PackageInstaller.PACKAGE_SOURCE_OTHER,
            ),
        )
    }

    /** An unknown / future source must not be guessed into a scary banner. */
    @Test
    fun `unknown sources are not restricted`() {
        assertFalse(RestrictedSettingsManager.isRestrictedSource(Int.MAX_VALUE))
        assertFalse(RestrictedSettingsManager.isRestrictedSource(-1))
    }

    private val mgr = RestrictedSettingsManager
    private val unknown = RestrictedSettingsManager.OpState.UNKNOWN
    private val none = RestrictedSettingsManager.Guidance.NONE
    private val flagged = RestrictedSettingsManager.Guidance.FLAGGED
    private val possible = RestrictedSettingsManager.Guidance.POSSIBLE

    @Test
    fun `nothing before the gate existed`() {
        assertEquals(none, mgr.guidanceFor(32, RestrictedSettingsManager.OpState.BLOCKED, null))
    }

    @Test
    fun `a readable op decides, whatever the source says`() {
        assertEquals(none, mgr.guidanceFor(34, RestrictedSettingsManager.OpState.ALLOWED, PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE))
        assertEquals(flagged, mgr.guidanceFor(34, RestrictedSettingsManager.OpState.BLOCKED, PackageInstaller.PACKAGE_SOURCE_STORE))
    }

    @Test
    fun `the measured case - source 0 and a blocked op - is flagged`() {
        assertEquals(flagged, mgr.guidanceFor(33, RestrictedSettingsManager.OpState.BLOCKED, PackageInstaller.PACKAGE_SOURCE_UNSPECIFIED))
    }

    @Test
    fun `android 13 asks when nothing can be read`() {
        assertEquals(possible, mgr.guidanceFor(33, unknown, null))
    }

    @Test
    fun `an unreadable op falls back to the source`() {
        assertEquals(flagged, mgr.guidanceFor(34, unknown, PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE))
        assertEquals(none, mgr.guidanceFor(34, unknown, PackageInstaller.PACKAGE_SOURCE_STORE))
    }

    @Test
    fun `source 0 alone asks instead of asserting, so an adb install sees no false claim`() {
        assertEquals(possible, mgr.guidanceFor(34, unknown, PackageInstaller.PACKAGE_SOURCE_UNSPECIFIED))
    }

    @Test
    fun `both shell spellings of blocked are understood`() {
        val blocked = RestrictedSettingsManager.OpState.BLOCKED
        assertEquals(blocked, mgr.opStateOfShell("ACCESS_RESTRICTED_SETTINGS: ignore; rejectTime=+15s348ms ago"))
        assertEquals(blocked, mgr.opStateOfShell("ACCESS_RESTRICTED_SETTINGS: deny"))
    }

    @Test
    fun `allowed, default and never-set all read as not blocked`() {
        val allowed = RestrictedSettingsManager.OpState.ALLOWED
        assertEquals(allowed, mgr.opStateOfShell("ACCESS_RESTRICTED_SETTINGS: allow"))
        assertEquals(allowed, mgr.opStateOfShell("ACCESS_RESTRICTED_SETTINGS: default"))
        assertEquals(allowed, mgr.opStateOfShell("No operations."))
    }

    @Test
    fun `unparseable output is unknown, not allowed`() {
        assertEquals(unknown, mgr.opStateOfShell("Error: something"))
    }

    @Test
    fun `app op modes map the same way`() {
        assertEquals(RestrictedSettingsManager.OpState.BLOCKED, mgr.opStateOfMode(android.app.AppOpsManager.MODE_IGNORED))
        assertEquals(RestrictedSettingsManager.OpState.BLOCKED, mgr.opStateOfMode(android.app.AppOpsManager.MODE_ERRORED))
        assertEquals(RestrictedSettingsManager.OpState.ALLOWED, mgr.opStateOfMode(android.app.AppOpsManager.MODE_ALLOWED))
    }

    @Test
    fun `the guidance does not send everyone to the overflow menu alone`() {
        val src = java.io.File(com.openminis.app.ProductionSources.mainRoot(), "../../../../res/values/strings.xml").readText()
        val steps = Regex("name=\"system_permissions_a11y_restricted_manual_steps\">(.*?)</string>").find(src)!!.groupValues[1]
        assertTrue(steps.contains("prompt"))
        assertTrue(steps.contains("info page"))
    }

    @Test
    fun `the steps go in the footer, where they cannot be cut off`() {
        val screen = com.openminis.app.ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        val footer = screen.substring(screen.indexOf("internal fun restrictedFooter"))
        assertEquals(2, Regex("restricted_manual_steps").findAll(footer).count())
        for (f in listOf("ui/settings/PermissionsDeviceControl.kt")) {
            assertTrue(f, com.openminis.app.ProductionSources.read(f).contains("subtitle = stringResource(R.string.system_permissions_a11y_restricted_manual_open)"))
        }
    }
}
