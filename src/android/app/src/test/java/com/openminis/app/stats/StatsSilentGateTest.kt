package com.openminis.app.stats

import android.app.Application

import com.openminis.app.BuildConfig
import com.openminis.app.ProductionSources
import com.openminis.app.ext.AppEventSink
import com.openminis.app.ext.NoopAppEventSink
import com.openminis.app.ext.SettingsExtensions
import com.openminis.app.ext.StartupNotices
import com.openminis.app.ext.TopBanners
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * [FEAT-261115-06] The default build - no endpoint, no version key - does
 * nothing at all: no file, no install id, no Settings section, no notice, no
 * event sink, no request. This test runs in that build.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class StatsSilentGateTest {

    @Test
    fun `this build carries no endpoint and no version key`() {
        assertEquals("", BuildConfig.STATS_ENDPOINT)
        assertEquals("", BuildConfig.STATS_VERSION_KEY)
        assertFalse(StatsSettings.fromBuild().configured)
    }

    @Test
    fun `install does nothing - no engine, no file, no section, no notice, no sink`() {
        val app = org.robolectric.RuntimeEnvironment.getApplication()
        val before = app.filesDir.list()?.toSet().orEmpty()
        StatsModule.install(app)
        assertNull(StatsModule.engine)
        assertFalse(File(app.filesDir, "stats").exists())
        assertEquals(before, app.filesDir.list()?.toSet().orEmpty())
        assertTrue(SettingsExtensions.sections.value.isEmpty())
        assertTrue(StartupNotices.pending.value.isEmpty())
        assertTrue(TopBanners.pending.value.isEmpty())
        assertSame(NoopAppEventSink, AppEventSink.current)
        // The chat hooks are no-ops too.
        StatsRecorder.onChatCreated()
        StatsRecorder.onChatTurn("chat")
        assertNull(StatsModule.engine)
    }

    @Test
    fun `either value missing, or not https, leaves it off`() {
        val key = "ab".repeat(32)
        assertFalse(StatsSettings("", key).configured)
        assertFalse(StatsSettings("https://example.invalid", "").configured)
        assertFalse(StatsSettings("https://example.invalid", "not-hex").configured)
        assertFalse(StatsSettings("http://example.invalid", key).configured)
        assertTrue(StatsSettings("https://example.invalid/", key).configured)
        assertEquals("https://example.invalid", StatsSettings("https://example.invalid/", key).endpoint)
    }

    @Test
    fun `the gradle file defaults both values to empty and the app installs the module`() {
        var dir: File? = File("").absoluteFile
        var gradle = ""
        while (dir != null && gradle.isEmpty()) {
            for (c in listOf("build.gradle.kts", "app/build.gradle.kts")) {
                val f = File(dir, c)
                if (f.isFile && f.readText().contains("STATS_ENDPOINT")) gradle = f.readText()
            }
            dir = dir.parentFile
        }
        assertTrue(gradle.contains("""((findProperty(name) as String?) ?: System.getenv(name) ?: "")"""))
        assertTrue(gradle.contains("""statsBuildValue("MINIS_STATS_ENDPOINT")"""))
        assertTrue(gradle.contains("""statsBuildValue("MINIS_STATS_VERSION_KEY")"""))
        assertTrue(ProductionSources.read("MinisApp.kt").contains("com.openminis.app.stats.StatsModule.install(this)"))
    }
}
