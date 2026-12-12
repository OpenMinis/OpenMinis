package com.openminis.app.widget

import com.openminis.app.ProductionSources
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261115-10] The session table is followed only while a widget is on the
 * home screen, and the widget settings screen does not wait for the database
 * on the main thread.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class WidgetSessionWatchTest {

    @Test
    fun `no widget - the session table is not collected at all`() {
        val scope = TestScope(StandardTestDispatcher())
        val table = MutableStateFlow(0)
        var changes = 0
        val watch = WidgetSessionWatch(scope, table) { changes++ }
        watch.placed(0)
        scope.runCurrent()
        assertEquals(0, table.subscriptionCount.value)
        table.value = 1
        scope.runCurrent()
        assertEquals(0, changes)
        assertFalse(watch.active)
    }

    @Test
    fun `the first widget starts following, later redraws do not subscribe again, the last one going stops it`() {
        val scope = TestScope(StandardTestDispatcher())
        val table = MutableStateFlow(0)
        var changes = 0
        val watch = WidgetSessionWatch(scope, table) { changes++ }

        watch.placed(1)
        scope.runCurrent()
        assertEquals(1, table.subscriptionCount.value)
        assertEquals("the table as it is now was just drawn", 0, changes)
        table.value = 1
        scope.runCurrent()
        assertEquals(1, changes)

        watch.placed(3)
        watch.placed(2)
        scope.runCurrent()
        assertEquals(1, table.subscriptionCount.value)

        watch.placed(0)
        scope.runCurrent()
        assertEquals(0, table.subscriptionCount.value)
        table.value = 2
        scope.runCurrent()
        assertEquals(1, changes)

        // A widget placed again later is followed again.
        watch.placed(1)
        scope.runCurrent()
        table.value = 3
        scope.runCurrent()
        assertEquals(2, changes)
        assertTrue(watch.active)
        watch.placed(0)
    }

    @Test
    fun `every redraw reports the count, and the settings screen reads its groups off the main thread`() {
        val updater = ProductionSources.read("widget/WidgetUpdater.kt")
        assertTrue(updater.contains("WidgetRefresher.widgetsPlaced(chats.size + quick.size + usage.size)"))
        val refresher = ProductionSources.read("widget/WidgetRefresher.kt")
        assertFalse("no unconditional collector", refresher.contains("scope.launch { sessionChanges"))
        val config = ProductionSources.read("widget/WidgetConfigActivity.kt")
        assertFalse(config.contains("runBlocking"))
        assertTrue(config.contains("withContext(Dispatchers.IO)"))
    }
}
