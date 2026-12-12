package com.openminis.app.browser

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-24] `set_viewport` goes tab by tab under each tab's serial lock:
 * a tab already at the size is skipped, a busy one takes the size before its
 * next action, the rest are laid out and reloaded now. It used to resize and
 * reload every tab at once, under a running full-page capture or navigate.
 */
class BrowserSetViewportSerialTest {

    private val rule = ViewportApplyRule
    private val pool = ProductionSources.read("browser/BrowserTabPool.kt")

    @Test
    fun `unchanged is skipped, busy is deferred, free is applied`() {
        val target = 794 to 1123
        assertEquals(ViewportApplyRule.Step.SKIP, rule.step(794 to 1123, target, busy = false))
        assertEquals("a busy tab already at the size needs nothing either", ViewportApplyRule.Step.SKIP, rule.step(794 to 1123, target, busy = true))
        assertEquals(ViewportApplyRule.Step.DEFER, rule.step(1440 to 900, target, busy = true))
        assertEquals(ViewportApplyRule.Step.APPLY, rule.step(1440 to 900, target, busy = false))
        assertEquals("never laid out yet", ViewportApplyRule.Step.APPLY, rule.step(null, target, busy = false))
        assertEquals("", rule.deferredNote(0))
        assertEquals("; 1 busy tab will take it before the next action there", rule.deferredNote(1))
        assertEquals("; 2 busy tabs will take it before the next action there", rule.deferredNote(2))
    }

    @Test
    fun `each tab is resized under its own lock, or not at all`() {
        val apply = pool.substringAfter("private suspend fun applyViewportToAllTabs(): Int {")
            .substringBefore("private val pendingViewportTabs = HashSet<Int>()")
        assertTrue(apply.contains("val busy = tab.inUse || lock.isLocked"))
        assertTrue(apply.contains("ViewportApplyRule.step(tab.manager.appliedViewport, target, busy)"))
        // The layout and the reload sit between tryLock and unlock.
        val locked = apply.substringAfter("if (!lock.tryLock())").substringBefore("lock.unlock()")
        assertTrue(locked.contains("tab.manager.applyViewport(target.first, target.second)"))
        assertTrue(locked.contains("tab.manager.reloadAndWait()"))
        assertEquals("no resize outside the lock", 1, Regex("""tab\.manager\.applyViewport\(""").findAll(apply).count())
        assertEquals(1, Regex("""reloadAndWait\(\)""").findAll(apply).count())
        // A tab that lost the race for its lock is deferred, not resized anyway.
        assertTrue(apply.contains("if (!lock.tryLock()) { pendingViewportTabs.add(tab.id); deferred++; continue }"))
    }

    @Test
    fun `a busy tab takes the size before its next action, resolved at that moment`() {
        val run = pool.substringAfter("private suspend fun runAcquiredAction(").substringBefore("BrowserActionGuard.runGuarded(")
        val acquire = run.indexOf("val tab = acquireTab(requestedId, owner)")
        val pending = run.indexOf("applyPendingViewport(tab, input.action)")
        assertTrue("after the tab is acquired, before the action runs", acquire in 0 until pending)
        val fn = pool.substringAfter("private suspend fun applyPendingViewport(tab: Tab, action: BrowserAction)").substringBefore("\n    }\n")
        assertTrue(fn.contains("if (!pendingViewportTabs.remove(tab.id)) return@withContext"))
        assertTrue("the size as it is now, not as it was asked", fn.contains("customViewportOverride() ?: tab.manager.profileFlow.value.viewportSize"))
        assertTrue(fn.contains("if (tab.manager.appliedViewport == target) return@withContext"))
        assertTrue("navigate lays the page out itself", fn.contains("if (action != BrowserAction.NAVIGATE) tab.manager.reloadAndWait()"))
    }

    @Test
    fun `the session override, reset and persistence are as before`() {
        val set = pool.substringAfter("suspend fun setSessionViewport(width: Int, height: Int): Int {").substringBefore("\n    }\n")
        assertTrue(set.contains("_sessionViewportWidth.value = width.coerceAtLeast(0)"))
        assertTrue(set.contains("saveState()"))
        val reset = pool.substringAfter("suspend fun resetSessionViewport(): Int {").substringBefore("\n    }\n")
        assertTrue(reset.contains("_sessionViewportWidth.value = 0"))
        assertTrue(reset.contains("saveState()"))
        assertTrue(pool.contains("json.put(\"sessionViewportWidth\", _sessionViewportWidth.value)"))
        assertTrue(pool.contains("val w = json.optInt(\"sessionViewportWidth\", 0)"))
        // The result text keeps its opening; only a note is added when tabs were busy.
        assertTrue(pool.contains("\"Viewport set to \${w}x\$h (session override)\" + ViewportApplyRule.deferredNote(deferred)"))
        assertTrue(pool.contains("\"Viewport reset to default (\${w}x\$h)\" + ViewportApplyRule.deferredNote(deferred)"))
        assertFalse("set_viewport is still a pool-level action", pool.contains("BrowserAction.SET_VIEWPORT -> executeSerialized"))
    }
}
