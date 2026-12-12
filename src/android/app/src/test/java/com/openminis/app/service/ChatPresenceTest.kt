package com.openminis.app.service

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261030-51] Presence follows the chat the scaffold shows, not the NavHost
 * route. Field report: after a user_ask question, the ongoing notification
 * stayed up ("In session") with nothing left to answer. Reproduced on a
 * Pixel 4a: a chat opened through `chat/{id}` (the question's notification)
 * kept the foreground service after Back to the list, because Back only pops
 * the scaffold's pane and the route stays `chat/{id}`.
 */
class ChatPresenceTest {

    @After fun tearDown() = ChatPresence.resetForTest()

    @Test
    fun `off the chat route nothing is present`() {
        assertNull(ChatPresence.presentSession(null, emptyMap()))
        assertNull(ChatPresence.presentSession(null, mapOf("a" to "a")))
    }

    @Test
    fun `a chat route the scaffold has not reported yet holds its own chat`() {
        assertEquals("a", ChatPresence.presentSession("a", emptyMap()))
    }

    @Test
    fun `the chat on screen is present`() {
        ChatPresence.report("a", "a")
        assertEquals("a", ChatPresence.presentSession("a", ChatPresence.visible.value))
    }

    @Test
    fun `back to the list inside the scaffold ends presence while the route is still chat`() {
        ChatPresence.report("a", "a")
        ChatPresence.report("a", null)
        assertNull(ChatPresence.presentSession("a", ChatPresence.visible.value))
    }

    @Test
    fun `another chat opened in the pane takes presence over`() {
        ChatPresence.report("a", "b")
        assertEquals("b", ChatPresence.presentSession("a", ChatPresence.visible.value))
    }

    @Test
    fun `a popped entry no longer speaks for its route`() {
        ChatPresence.report("a", null)
        ChatPresence.clear("a")
        // A new `chat/a` entry opens on its own chat again.
        assertEquals("a", ChatPresence.presentSession("a", ChatPresence.visible.value))
    }

    // [FIX-261114-43] OpenMinis#575: presence registered for a window nobody sees.

    @Test
    fun `the torn-down entry of a draft route falls back to the draft id - where the phantom presence came from`() {
        val route = "__new__65a45a17-0000-4000-8000-000000000000"
        // The entry was opened as a draft; Back showed the list (no presence).
        ChatPresence.report(route, null)
        assertNull(ChatPresence.presentSession(route, ChatPresence.visible.value))
        // The activity's composition is torn down: the scaffold clears its
        // report while the route is still `chat/__new__...`.
        ChatPresence.clear(route)
        assertEquals(route, ChatPresence.presentSession(route, ChatPresence.visible.value))
    }

    @Test
    fun `a stopped window does not acquire presence`() {
        assertFalse(ChatPresence.mayRegister(windowStopped = true, handover = false))
    }

    @Test
    fun `a stopped window hands presence over to the chat that replaced the one it held`() {
        assertTrue(ChatPresence.mayRegister(windowStopped = true, handover = true))
    }

    @Test
    fun `a window on screen registers presence either way`() {
        assertTrue(ChatPresence.mayRegister(windowStopped = false, handover = false))
        assertTrue(ChatPresence.mayRegister(windowStopped = false, handover = true))
    }

    @Test
    fun `the activity asks before registering and registers what was withheld when it starts again`() {
        val src = com.openminis.app.ProductionSources.read("MainActivity.kt")
        val collector = src.substringAfter("if (sid != previous) {").substringBefore("currentChatSessionId = sid")
        assertTrue(collector.contains("val handover = previous != null && !presenceWithheld"))
        assertTrue(collector.contains("ChatPresence.mayRegister(windowStopped, handover)"))
        assertTrue(collector.contains("presenceWithheld = true"))
        // Only one place registers from the nav flow, and it is the guarded one.
        assertEquals(1, Regex("SessionActivityTracker\\.setPresent\\(sid\\)").findAll(src).count())
        val onStop = src.substringAfter("override fun onStop() {").substringBefore("}")
        assertTrue(onStop.contains("windowStopped = true"))
        val onStart = src.substringAfter("override fun onStart() {").substringBefore("if (!hasResumedFromBackground)")
        assertTrue(onStart.indexOf("windowStopped = false") in 0 until onStart.indexOf("if (presenceWithheld)"))
        assertTrue(onStart.contains("currentChatSessionId?.let { SessionActivityTracker.setPresent(it) }"))
    }

    @Test
    fun `entries are tracked per route session`() {
        ChatPresence.report("a", null)
        ChatPresence.report("b", "b")
        assertNull(ChatPresence.presentSession("a", ChatPresence.visible.value))
        assertEquals("b", ChatPresence.presentSession("b", ChatPresence.visible.value))
    }
}
