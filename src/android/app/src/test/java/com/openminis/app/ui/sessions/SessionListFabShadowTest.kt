package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [UI-261101-11] Both home buttons are glass with no outer shadow, as on iOS: the
 * rim lifts them, and a shadow reads as a halo. This replaces T-newchat-fab-shadow,
 * which pinned a shadow on both. Its ordering lesson still holds for the glass: it
 * must precede the clip, or the clip cuts the rim, and the clip must still precede
 * the long-press clickable so the ripple stays round.
 */
class SessionListFabShadowTest {
    private val src = ProductionSources.read("ui/sessions/SessionListScreen.kt")
    private val chatFab = src.substringAfter("val chatFab: @Composable () -> Unit = {").substringBefore("val searchFab:")
    private val searchFab = src.substringAfter("val searchFab: @Composable () -> Unit = {").substringBefore("\n    Row(")

    private val noElevation = "FloatingActionButtonDefaults.elevation(0.dp, 0.dp, 0.dp, 0.dp)"

    @Test fun `new chat glass is drawn before the clip, clip still before the long-press clickable`() {
        val glass = chatFab.indexOf(".chatGlass(")
        val clip = chatFab.indexOf(".clip(CircleShape)\n") // the modifier line, not a comment mentioning it
        val click = chatFab.indexOf(".combinedClickable(")
        assertTrue("glass present", glass >= 0)
        assertTrue("glass before clip", glass < clip)
        assertTrue("clip before combinedClickable (round ripple)", clip in 0 until click)
    }

    @Test fun `neither button has a shadow, and their containers leave the glass showing`() {
        for ((name, fab) in listOf("chat" to chatFab, "search" to searchFab)) {
            assertTrue("$name glass", fab.contains(".chatGlass("))
            assertEquals("$name shadow", 1, fab.split(".shadow(").size)
        }
        // Search is still a FloatingActionButton: its elevation and container
        // must stay off so only the glass shows.
        assertTrue("search elevation", searchFab.contains(noElevation))
        assertTrue("search container", searchFab.contains("containerColor = Color.Transparent"))
        // [PAR-261104-02] New chat is a plain Box (a FAB's own click swallowed
        // the long press): no elevation to zero, and no fill of its own over the glass.
        assertTrue("chat has no FAB elevation", !chatFab.contains("elevation ="))
        assertTrue("chat has no fill over the glass", !chatFab.contains(".background("))
    }
}
