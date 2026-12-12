package com.openminis.app.ext

import androidx.compose.runtime.Composable
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261115-03] The three extension points: AppEventSink, SettingsExtensions,
 * StartupNotices. Defaults are empty and inert; a registered fake is seen.
 */
class ExtensionPointsTest {

    private class RecordingSink : AppEventSink {
        val events = mutableListOf<String>()
        override fun onForeground() { events += "fg" }
        override fun onBackground() { events += "bg" }
        override fun onFeatureUsed(name: String) { events += "feature:$name" }
    }

    private class FakeNotice(override val id: String) : StartupNotice {
        var dismissed = 0
        @Composable override fun Content(onDone: () -> Unit) = Unit
        override fun onDismissed() { dismissed++ }
    }

    private fun section(id: String) = SettingsExtension(id = id, title = { "Fake $id" }, content = {})

    @After
    fun tearDown() {
        AppEventSink.current = NoopAppEventSink
        SettingsExtensions.clearForTest()
        StartupNotices.clearForTest()
    }

    // AppEventSink

    @Test
    fun `the default sink is the no-op one and reporting through it does nothing`() {
        assertSame(NoopAppEventSink, AppEventSink.current)
        AppEvents.foreground()
        AppEvents.background()
        AppFeature.ALL.forEach { AppEvents.featureUsed(it) }
    }

    @Test
    fun `a replaced sink receives every event`() {
        val sink = RecordingSink()
        AppEventSink.current = sink
        AppEvents.foreground()
        AppEvents.featureUsed(AppFeature.SHELL)
        AppEvents.background()
        assertEquals(listOf("fg", "feature:shell", "bg"), sink.events)
    }

    @Test
    fun `a sink that throws cannot reach the caller`() {
        AppEventSink.current = object : AppEventSink {
            override fun onForeground() = error("boom")
            override fun onBackground() = throw OutOfMemoryError("fake")
            override fun onFeatureUsed(name: String) = throw IllegalStateException(name)
        }
        AppEvents.foreground()
        AppEvents.background()
        AppEvents.featureUsed(AppFeature.VOICE)
    }

    @Test
    fun `the feature names are the five public ones`() {
        assertEquals(listOf("shell", "browser", "skill", "mcp", "voice"), AppFeature.ALL)
    }

    @Test
    fun `an MCP call is a shell command whose first word is the MCP CLI`() {
        assertTrue(AppFeature.isMcpCommand("minis-mcp-cli call github list_issues"))
        assertTrue(AppFeature.isMcpCommand("  minis-mcp-cli tools fake-server"))
        assertTrue(AppFeature.isMcpCommand("minis-mcp-cli"))
        assertFalse(AppFeature.isMcpCommand("ls -la"))
        assertFalse(AppFeature.isMcpCommand("echo minis-mcp-cli"))
        assertFalse(AppFeature.isMcpCommand("minis-mcp-client run"))
        assertFalse(AppFeature.isMcpCommand(""))
    }

    // SettingsExtensions

    @Test
    fun `settings extensions start empty`() {
        assertTrue(SettingsExtensions.sections.value.isEmpty())
        assertNull(SettingsExtensions.find("fake-section"))
    }

    @Test
    fun `a registered section is listed, found, replaced by id and removed`() {
        val a = section("fake-a")
        SettingsExtensions.register(a)
        SettingsExtensions.register(section("fake-b"))
        assertEquals(listOf("fake-a", "fake-b"), SettingsExtensions.sections.value.map { it.id })
        assertSame(a, SettingsExtensions.find("fake-a"))

        val a2 = section("fake-a")
        SettingsExtensions.register(a2)
        assertEquals(listOf("fake-b", "fake-a"), SettingsExtensions.sections.value.map { it.id })
        assertSame(a2, SettingsExtensions.find("fake-a"))

        SettingsExtensions.unregister("fake-b")
        assertEquals(listOf("fake-a"), SettingsExtensions.sections.value.map { it.id })
    }

    // StartupNotices

    @Test
    fun `startup notices start empty`() {
        assertTrue(StartupNotices.pending.value.isEmpty())
    }

    @Test
    fun `notices queue in order and leave the queue when completed`() {
        val first = FakeNotice("fake-first")
        val second = FakeNotice("fake-second")
        StartupNotices.register(first)
        StartupNotices.register(second)
        assertEquals(listOf("fake-first", "fake-second"), StartupNotices.pending.value.map { it.id })

        StartupNotices.complete("fake-first")
        assertEquals(listOf("fake-second"), StartupNotices.pending.value.map { it.id })
        assertEquals(1, first.dismissed)
        assertEquals(0, second.dismissed)

        StartupNotices.complete("fake-unknown")
        assertEquals(listOf("fake-second"), StartupNotices.pending.value.map { it.id })
    }

    @Test
    fun `a notice whose dismiss callback throws still leaves the queue`() {
        StartupNotices.register(object : StartupNotice {
            override val id = "fake-throws"
            @Composable override fun Content(onDone: () -> Unit) = Unit
            override fun onDismissed() = error("boom")
        })
        StartupNotices.complete("fake-throws")
        assertTrue(StartupNotices.pending.value.isEmpty())
    }
}
