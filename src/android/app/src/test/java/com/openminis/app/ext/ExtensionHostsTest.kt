package com.openminis.app.ext

import android.net.Uri
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import com.openminis.app.ProductionSources
import com.openminis.app.deeplink.DeepLinkAction
import com.openminis.app.deeplink.DeepLinkHandler
import com.openminis.app.ui.ext.SettingsExtensionList
import com.openminis.app.ui.ext.StartupNoticeHost
import com.openminis.app.ui.ext.TopBannerHost
import com.openminis.app.ui.navigation.Routes
import androidx.compose.foundation.layout.size
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.unit.dp
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

/**
 * [FEAT-261115-03] The Compose hosts and the deep link, with fake registrations.
 * With nothing registered nothing is drawn; a registered fake appears.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ExtensionHostsTest {

    private class FakeNotice(override val id: String, private val shown: MutableList<String>) : StartupNotice {
        var done: (() -> Unit)? = null
        var dismissed = 0
        @Composable
        override fun Content(onDone: () -> Unit) {
            done = onDone
            SideEffect { if (shown.lastOrNull() != id) shown += id }
        }
        override fun onDismissed() { dismissed++ }
    }

    @After
    fun tearDown() {
        SettingsExtensions.clearForTest()
        StartupNotices.clearForTest()
        TopBanners.clearForTest()
    }

    /** Let the effects of the first composition run. */
    private fun settle() = repeat(3) { ShadowLooper.idleMainLooper(50, java.util.concurrent.TimeUnit.MILLISECONDS) }

    private fun render(content: @Composable () -> Unit): ComponentActivity {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent { content() }
        settle()
        return activity
    }

    // StartupNoticeHost

    @Test
    fun `with no notice registered the host draws nothing`() {
        val drawn = mutableListOf<String>()
        render {
            StartupNoticeHost()
            SideEffect { drawn += "host-composed" }
        }
        assertEquals(listOf("host-composed"), drawn)
        assertTrue(StartupNotices.pending.value.isEmpty())
    }

    @Test
    fun `registered notices are shown one after another once the activity is resumed`() {
        val shown = mutableListOf<String>()
        val first = FakeNotice("fake-first", shown)
        val second = FakeNotice("fake-second", shown)
        StartupNotices.register(first)
        StartupNotices.register(second)
        render { StartupNoticeHost() }
        assertEquals("only the first notice is on screen", listOf("fake-first"), shown)

        // The notice's "done" takes it out of the queue at once.
        first.done!!.invoke()
        assertEquals(listOf("fake-second"), StartupNotices.pending.value.map { it.id })
        assertEquals(1, first.dismissed)

        // What the host draws for the queue as it now is. A new composition is
        // used rather than waiting for the old one to recompose: Compose's main
        // dispatcher is created once per JVM on the first test's looper, and
        // Robolectric gives each test a fresh one, so asynchronous recomposition
        // is not driven reliably after the first test of a run.
        render { StartupNoticeHost() }
        assertEquals(listOf("fake-first", "fake-second"), shown)

        second.done!!.invoke()
        assertTrue(StartupNotices.pending.value.isEmpty())
        assertEquals(1, second.dismissed)
    }

    // TopBannerHost (the chat screen's top bar)

    private class FakeBanner(override val id: String, private val drawn: MutableList<String>) : TopBanner {
        var done: (() -> Unit)? = null
        @Composable
        override fun Content(onDone: () -> Unit) {
            done = onDone
            androidx.compose.foundation.layout.Box(androidx.compose.ui.Modifier.size(40.dp))
            SideEffect { drawn += id }
        }
    }

    /** Where a 10dp box placed right under the host lands, and the column's height. */
    private fun measureUnderHost(): Pair<Int, Int> {
        var y = -1
        var h = -1
        render {
            androidx.compose.foundation.layout.Column(
                androidx.compose.ui.Modifier.onGloballyPositioned { h = it.size.height },
            ) {
                TopBannerHost()
                androidx.compose.foundation.layout.Box(
                    androidx.compose.ui.Modifier.size(10.dp).onGloballyPositioned { y = it.positionInParent().y.toInt() },
                )
            }
        }
        return y to h
    }

    @Test
    fun `with no banner registered the host takes no space and the layout is unchanged`() {
        var plainH = -1
        render {
            androidx.compose.foundation.layout.Column(
                androidx.compose.ui.Modifier.onGloballyPositioned { plainH = it.size.height },
            ) {
                androidx.compose.foundation.layout.Box(androidx.compose.ui.Modifier.size(10.dp))
            }
        }
        val (y, h) = measureUnderHost()
        assertEquals("content directly below, as if the host were not there", 0, y)
        assertEquals("same height as the column without the host", plainH, h)
        assertTrue(TopBanners.pending.value.isEmpty())
    }

    @Test
    fun `a registered banner is drawn above the content and leaves when done`() {
        val drawn = mutableListOf<String>()
        val banner = FakeBanner("fake-banner", drawn)
        TopBanners.register(banner)
        TopBanners.register(FakeBanner("fake-later", drawn))
        val (y, _) = measureUnderHost()
        assertEquals("only the first banner", listOf("fake-banner"), drawn.distinct())
        assertTrue("the content moved down below the banner", y > 0)
        banner.done!!.invoke()
        assertEquals(listOf("fake-later"), TopBanners.pending.value.map { it.id })
    }

    // SettingsExtensionList (what the Settings home draws)

    @Test
    fun `with no section registered the settings list draws no section`() {
        val drawn = mutableListOf<String>()
        render { SettingsExtensionList { drawn += it.id } }
        assertTrue(drawn.isEmpty())
    }

    @Test
    fun `registered sections are drawn in registration order`() {
        SettingsExtensions.register(SettingsExtension("fake-a", title = { "Fake A" }, content = {}))
        SettingsExtensions.register(SettingsExtension("fake-b", title = { "Fake B" }, content = {}))
        val drawn = mutableListOf<String>()
        render { SettingsExtensionList { s -> SideEffect { drawn += s.id } } }
        assertEquals(listOf("fake-a", "fake-b"), drawn)
    }

    // Deep link

    private fun route(link: String) = (DeepLinkHandler.parse(Uri.parse(link)) as DeepLinkAction.OpenSettingsScreen).route

    @Test
    fun `settings ext links open the Settings home unless the id is registered`() {
        assertEquals(Routes.SETTINGS, route("minis://settings/ext/fake-section"))
        assertEquals(Routes.SETTINGS, route("minis://settings/ext"))
        SettingsExtensions.register(SettingsExtension("fake-section", title = { "Fake" }, content = {}))
        assertEquals("settings_ext/fake-section", route("minis://settings/ext/fake-section"))
        assertEquals(Routes.settingsExtension("fake-section"), route("minis://settings/ext/fake-section"))
    }

    // Where the hosts and the five feature events are wired

    @Test
    fun `the hosts and events are wired once each where the app owns them`() {
        val settings = ProductionSources.read("ui/settings/SettingsScreen.kt")
        // [UI-261115-24] One row per section inside About; the section's rows
        // are on its own page, never on the Settings home.
        val ext = settings.indexOf("com.openminis.app.ui.ext.SettingsExtensionList {")
        val about = settings.indexOf("// -- About --")
        assertTrue("inside About", about in 0 until ext)
        assertTrue("above Privacy Policy", ext < settings.indexOf("R.string.settings_privacy_policy"))
        assertEquals(1, Regex(Regex.escape("SettingsExtensionList {")).findAll(settings).count())
        val row = settings.substring(ext, settings.indexOf("R.string.settings_privacy_policy"))
        assertTrue(row.contains("onClick = { onExtensionClick(section.id) }"))
        assertFalse("no section content on the home list", settings.contains("section.content()"))
        val split = ProductionSources.read("ui/navigation/SettingsSplit.kt")
        assertTrue(split.contains("onExtensionClick = { id -> open(Routes.settingsExtension(id)) }"))
        assertEquals(
            "Extension",
            com.openminis.app.ui.navigation.SettingsSplit.selectedRow(
                listOf(Routes.CHAT, Routes.SETTINGS, Routes.SETTINGS_EXTENSION),
            ),
        )
        assertTrue(ProductionSources.read("MainActivity.kt").contains("com.openminis.app.ui.ext.StartupNoticeHost()"))
        val app = ProductionSources.read("MinisApp.kt")
        assertTrue(app.contains("com.openminis.app.ext.AppEvents.foreground()"))
        assertTrue(app.contains("com.openminis.app.ext.AppEvents.background()"))

        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val skill = ProductionSources.read("data/repository/SkillRepository.kt")
        val speech = ProductionSources.read("speech/SpeechRecognitionManager.kt")
        val all = vm + skill + speech + app
        fun count(s: String, what: String) = Regex(Regex.escape(what)).findAll(s).count()
        assertEquals("shell / MCP: one call in the shell tool", 1, count(all, "AppFeature.isMcpCommand(command)"))
        assertEquals(1, count(all, "AppFeature.BROWSER)"))
        assertEquals(1, count(all, "AppFeature.SKILL)"))
        assertEquals(1, count(all, "AppFeature.VOICE)"))
        assertEquals("only the five calls report a feature", 4, count(all, "AppEvents.featureUsed("))
        // Each sits after its own early returns, so an invalid call is not counted.
        assertTrue(vm.indexOf("AppFeature.isMcpCommand(command)") > vm.indexOf("Error: 'command' is required"))
        assertTrue(vm.indexOf("AppFeature.BROWSER)") > vm.indexOf("Error: Invalid browser_use input"))
    }
}
