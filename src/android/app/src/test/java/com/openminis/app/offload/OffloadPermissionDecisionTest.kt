package com.openminis.app.offload

import com.openminis.app.offload.OffloadPermissionManager.DenyReason
import com.openminis.app.offload.OffloadPermissionManager.PermissionLevel
import com.openminis.app.offload.OffloadPermissionManager.Response
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.sandbox.offload.AccessibilityOffloadHandler
import com.openminis.app.sandbox.offload.ShizukuOffloadHandler
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * [FEAT-261111-01] Every gate decision path names its reason, and the a11y /
 * shizuku PERMISSION_DENIED replies carry it as an additive `error.reason`
 * (ref OpenMinis/OpenMinis#515).
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class OffloadPermissionDecisionTest {
    private val timeout = OffloadPermissionManager.DECISION_TIMEOUT_MS
    private val session = "feat261111-01"

    @Before fun setUp() {
        OffloadPermissionManager.init(RuntimeEnvironment.getApplication())
        OffloadPermissionManager.resetAll()
        OffloadPermissionManager.clearSessionGrants(session)
    }

    @After fun tearDown() {
        OffloadPermissionManager.resetAll()
        OffloadPermissionManager.clearSessionGrants(session)
    }

    private suspend fun detailed(tool: String = "contacts") =
        OffloadPermissionManager.checkPermissionDetailed(tool, tool, session)

    @Test fun `the wire values are fixed`() {
        assertEquals(
            listOf("level_not_allowed", "denied_by_session_cache", "dialog_denied", "timeout", "no_turn"),
            DenyReason.values().map { it.wire },
        )
    }

    @Test fun `bypass allows without a reason`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.BYPASS)
        val d = detailed()
        assertTrue(d.allowed)
        assertEquals("bypass", d.source)
        assertNull(d.reason)
    }

    @Test fun `not allowed is level_not_allowed`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.NOT_ALLOWED)
        val d = detailed()
        assertFalse(d.allowed)
        assertEquals(DenyReason.LEVEL_NOT_ALLOWED, d.reason)
        assertFalse(OffloadPermissionManager.checkPermission("contacts", "Contacts", session))
    }

    @Test fun `a dialog deny is dialog_denied, the next call denied_by_session_cache`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val call = async { detailed() }
        runCurrent()
        OffloadPermissionManager.respondToRequest(Response.DENY_SESSION)
        runCurrent()
        val first = call.await()
        assertEquals(DenyReason.DIALOG_DENIED, first.reason)
        assertEquals("dialog:DENY_SESSION", first.source)
        val second = detailed()
        assertEquals(DenyReason.DENIED_BY_SESSION_CACHE, second.reason)
        assertNull("no dialog for the cached denial", OffloadPermissionManager.pendingRequest.value)
    }

    @Test fun `allow for the session is remembered as session_grant`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val call = async { detailed() }
        runCurrent()
        OffloadPermissionManager.respondToRequest(Response.ALLOW_SESSION)
        runCurrent()
        assertEquals("dialog:ALLOW_SESSION", call.await().source)
        val again = detailed()
        assertTrue(again.allowed)
        assertEquals("session_grant", again.source)
    }

    @Test fun `allow once allows with no reason`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val call = async { detailed() }
        runCurrent()
        OffloadPermissionManager.respondToRequest(Response.ALLOW_ONCE)
        runCurrent()
        val d = call.await()
        assertTrue(d.allowed)
        assertNull(d.reason)
    }

    @Test fun `an unanswered dialog is timeout`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val call = async { detailed() }
        runCurrent()
        advanceTimeBy(timeout + 1); runCurrent()
        assertEquals(DenyReason.TIMEOUT, call.await().reason)
    }

    @Test fun `no turn for the dialog is no_turn`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val turn = OffloadPermissionManager.permissionDialogTurnForTest
        turn.lock()
        try {
            val call = async { detailed() }
            runCurrent()
            advanceTimeBy(timeout + 1); runCurrent()
            assertEquals(DenyReason.NO_TURN, call.await().reason)
        } finally {
            turn.unlock()
        }
    }

    // ── the replies ────────────────────────────────────────────────────────

    private fun request(vararg argv: String) =
        NativeOffloadRequest(pid = 1, argv = argv.toList(), env = emptyMap(), cwd = "/", sessionId = session)

    private fun error(output: String): JSONObject = JSONObject(output).getJSONObject("error")

    @Test fun `a11y denial keeps code and message and adds the reason`() {
        OffloadPermissionManager.setLevel("a11y_cli", PermissionLevel.NOT_ALLOWED)
        val r = AccessibilityOffloadHandler(RuntimeEnvironment.getApplication()).handle(request("android-a11y-cli", "ui", "dump"))
        assertEquals(1, r.exitCode)
        val e = error(r.output)
        assertEquals("PERMISSION_DENIED", e.getString("code"))
        assertEquals(
            "Agent is not allowed to use android-a11y-cli. Open Settings → Permissions → Integrations to change.",
            e.getString("message"),
        )
        assertEquals("level_not_allowed", e.getString("reason"))
    }

    @Test fun `shizuku denial keeps code and message and adds the reason`() {
        OffloadPermissionManager.setLevel("shizuku_cli", PermissionLevel.NOT_ALLOWED)
        val r = ShizukuOffloadHandler(RuntimeEnvironment.getApplication()).handle(request("android-shizuku-cli", "package", "list"))
        assertEquals(1, r.exitCode)
        val e = error(r.output)
        assertEquals("PERMISSION_DENIED", e.getString("code"))
        assertEquals(
            "Agent is not allowed to use android-shizuku-cli. Open Settings → Permissions → Integrations to change.",
            e.getString("message"),
        )
        assertEquals("level_not_allowed", e.getString("reason"))
    }

    @Test fun `quiet still prints the error object, now with the reason`() {
        OffloadPermissionManager.setLevel("shizuku_cli", PermissionLevel.NOT_ALLOWED)
        val r = ShizukuOffloadHandler(RuntimeEnvironment.getApplication())
            .handle(request("android-shizuku-cli", "package", "list", "-q"))
        assertEquals("level_not_allowed", JSONObject(r.output).getString("reason"))
    }

    @Test fun `the shizuku-not-authorized reason is its own value`() {
        assertEquals("shizuku_not_authorized", ShizukuOffloadHandler.REASON_SHIZUKU_NOT_AUTHORIZED)
    }
}
