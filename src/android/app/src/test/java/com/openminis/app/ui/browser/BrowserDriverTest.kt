package com.openminis.app.ui.browser

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261102-01 Android] Who drives the browser, from the pool's state. */
class BrowserDriverTest {

    @Test
    fun `takeover waits for the action in flight, then the user drives`() {
        assertEquals(BrowserDriver.PAUSING, BrowserDriver.of(agentHoldsTab = true, takeoverActive = true, actionsInFlight = 1))
        assertEquals(BrowserDriver.USER_IN_CONTROL, BrowserDriver.of(agentHoldsTab = false, takeoverActive = true, actionsInFlight = 0))
        // A grace hold left on a tab does not keep the user out after takeover.
        assertEquals(BrowserDriver.USER_IN_CONTROL, BrowserDriver.of(agentHoldsTab = true, takeoverActive = true, actionsInFlight = 0))
    }

    @Test
    fun `without takeover the agent drives while it holds a tab or runs an action`() {
        assertEquals(BrowserDriver.AGENT, BrowserDriver.of(agentHoldsTab = true, takeoverActive = false, actionsInFlight = 0))
        assertEquals(BrowserDriver.AGENT, BrowserDriver.of(agentHoldsTab = false, takeoverActive = false, actionsInFlight = 2))
        assertEquals(BrowserDriver.USER_IDLE, BrowserDriver.of(agentHoldsTab = false, takeoverActive = false, actionsInFlight = 0))
    }

    @Test
    fun `the user is locked out only while the agent drives or is pausing`() {
        assertTrue(BrowserDriver.AGENT.lockedForUser)
        assertTrue(BrowserDriver.PAUSING.lockedForUser)
        assertFalse(BrowserDriver.USER_IN_CONTROL.lockedForUser)
        assertFalse(BrowserDriver.USER_IDLE.lockedForUser)
    }
}
