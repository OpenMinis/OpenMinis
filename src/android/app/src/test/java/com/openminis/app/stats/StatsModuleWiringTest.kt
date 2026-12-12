package com.openminis.app.stats

import android.app.Application
import android.net.Uri
import com.openminis.app.ext.AppEventSink
import com.openminis.app.ext.NoopAppEventSink
import com.openminis.app.ext.SettingsExtensions
import com.openminis.app.ext.TopBanners
import com.openminis.app.deeplink.DeepLinkAction
import com.openminis.app.deeplink.DeepLinkHandler
import com.openminis.app.ui.navigation.Routes
import java.nio.file.Files
import java.time.LocalDate
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * [FEAT-261115-06] With a configured build the module hooks into the
 * extension points: the Settings section and its settings/ext/stats link,
 * the event sink, and the notice once the server config is known.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class StatsModuleWiringTest {

    @After
    fun tearDown() {
        StatsModule.resetForTest()
        TopBanners.clearForTest()
    }

    @Test
    fun `a configured build registers the section, its link and the event sink`() {
        val app = RuntimeEnvironment.getApplication()
        StatsModule.install(app, StatsSettings("https://example.invalid", "ab".repeat(32)))
        assertNotNull(StatsModule.engine)
        assertTrue(SettingsExtensions.find(StatsModule.SECTION_ID) != null)
        assertNotSame(NoopAppEventSink, AppEventSink.current)
        val action = DeepLinkHandler.parse(Uri.parse("minis://settings/ext/stats")) as DeepLinkAction.OpenSettingsScreen
        assertEquals(Routes.settingsExtension("stats"), action.route)
    }

    @Test
    fun `the notice is offered once the server config is known, and not again after it was shown`() {
        val server = MockWebServer()
        server.enqueue(MockResponse().setBody("""{"enabled":true,"consent_required":false,"next_after":3600,"max_batch":7,"pow_bits":4}"""))
        server.start()
        val dir = Files.createTempDirectory("stats-wiring").toFile()
        try {
            val e = StatsEngine(
                versionKey = ByteArray(32),
                store = StatsStore(dir),
                client = StatsClient(server.url("/").toString().trimEnd('/'), "1.16.0"),
                env = { StatsEnvironment("1.16.0", "Android 15", "dev", "en", "") },
            )
            StatsModule.offerNotice(e)
            assertTrue("no config yet: no notice", TopBanners.pending.value.isEmpty())
            assertTrue(e.ensureConfig())
            StatsModule.offerNotice(e)
            assertEquals(listOf("stats-notice"), TopBanners.pending.value.map { it.id })
            TopBanners.clearForTest()
            e.acknowledgeNotice()
            StatsModule.offerNotice(e)
            assertTrue(TopBanners.pending.value.isEmpty())
        } finally {
            server.shutdown()
            dir.deleteRecursively()
        }
    }
}
