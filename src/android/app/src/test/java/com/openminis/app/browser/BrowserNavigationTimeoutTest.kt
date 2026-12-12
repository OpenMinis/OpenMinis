package com.openminis.app.browser

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-23] `navigate` after its 30 s wait: a navigation that has not
 * committed is stopped, one that has is left loading, and the result says
 * which. The wait itself ends once, and its timer cannot outlive it.
 */
class BrowserNavigationTimeoutTest {

    private val rule = BrowserNavigationTimeoutRule

    @Test
    fun `only a navigation that never reached the page is stopped`() {
        assertEquals(BrowserNavigationTimeoutRule.Outcome.STOPPED, rule.onTimeout(committed = false))
        assertEquals(BrowserNavigationTimeoutRule.Outcome.LEFT_LOADING, rule.onTimeout(committed = true))
        assertTrue(rule.note(BrowserNavigationTimeoutRule.Outcome.STOPPED, 30).startsWith("Timed out: true (no response after 30s; loading was stopped"))
        assertTrue(rule.note(BrowserNavigationTimeoutRule.Outcome.LEFT_LOADING, 30).contains("was still loading after 30s; it was left loading"))
    }

    @Test
    fun `navigate applies the rule on the timer, and nowhere else stops a load`() {
        val src = ProductionSources.read("browser/BrowserUseManager.kt")
        val nav = src.substringAfter("private suspend fun navigate(urlString: String?): BrowserActionResult {")
            .substringBefore("private suspend fun navigationMetadata(): String {")
        assertTrue(nav.contains("BrowserNavigationTimeoutRule.onTimeout(committed = navigationCommitted)"))
        assertTrue(nav.contains("if (outcome == BrowserNavigationTimeoutRule.Outcome.STOPPED) runCatching { webView.stopLoading() }"))
        assertEquals("stopLoading only on the timeout", 1, Regex("""stopLoading\(\)""").findAll(nav).count())
        // The timer acts only on the wait it was started for, and is removed however the wait ends.
        val timer = nav.substringAfter("val timeoutRunnable = Runnable {").substringBefore("handler.postDelayed(timeoutRunnable")
        assertTrue(timer.contains("if (navigationDeferred === deferred) {"))
        assertTrue(nav.contains("try {\n            deferred.await()\n        } finally {\n            handler.removeCallbacks(timeoutRunnable)\n        }"))
        // A new navigation ends the wait it replaces and starts uncommitted.
        assertTrue(nav.contains("navigationDeferred?.complete(Unit)\n            navigationDeferred = deferred\n            navigationCommitted = false"))
        // Committed = the page has content, or finished.
        assertTrue(src.contains("override fun onPageCommitVisible(view: WebView, url: String?) {"))
        assertEquals(2, Regex("""navigationCommitted = true""").findAll(src).count())
        // The result carries the note.
        assertTrue(nav.contains("BrowserNavigationTimeoutRule.note(it, NAVIGATION_TIMEOUT_MS / 1000)"))
    }

    @Test
    fun `a page that stopped answering is already caught well before the action deadline`() {
        // Why Android adds no iOS-style heartbeat: every script evaluation
        // has its own deadline, far below the action's.
        assertEquals(15_000L, BrowserActionGuard.JS_EVAL_TIMEOUT_MS)
        assertEquals(75_000L, BrowserActionGuard.ACTION_DEAD_TIMEOUT_MS)
        val src = ProductionSources.read("browser/BrowserUseManager.kt")
        assertTrue(src.contains("BrowserActionGuard.JS_EVAL_TIMEOUT_MS"))
    }
}
