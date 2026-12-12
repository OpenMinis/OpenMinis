package com.openminis.app.offload

import com.openminis.app.offload.OffloadPermissionManager.DenyReason
import com.openminis.app.offload.OffloadPermissionManager.PermissionLevel
import com.openminis.app.offload.OffloadPermissionManager.Response
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * [FIX-261111-02] OpenMinis/OpenMinis#540: a dismissed permission dialog
 * denies only that call; "Deny in this session" is still remembered; a level
 * change or reset drops stale session answers; the caches are thread-safe
 * and leave no empty entries; a deleted session's answers go with it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class OffloadPermissionSessionCacheTest {
    private val a = "fix261111-02-a"
    private val b = "fix261111-02-b"

    @Before fun setUp() {
        OffloadPermissionManager.init(RuntimeEnvironment.getApplication())
        OffloadPermissionManager.resetAll()
    }

    @After fun tearDown() {
        OffloadPermissionManager.resetAll()
    }

    /** Runs one ASK_ONCE check, answers its dialog with [response], returns the decision. */
    private suspend fun TestScope.answer(tool: String, sid: String, response: Response): OffloadPermissionManager.Decision {
        val call = async { OffloadPermissionManager.checkPermissionDetailed(tool, tool, sid) }
        runCurrent()
        assertEquals("a dialog is shown for $tool", tool, OffloadPermissionManager.pendingRequest.value?.toolName)
        OffloadPermissionManager.respondToRequest(response)
        runCurrent()
        return call.await()
    }

    /** True when a check for [tool] in [sid] shows a dialog (it is then answered ALLOW_ONCE). */
    private suspend fun TestScope.asks(tool: String, sid: String): Boolean {
        val call = async { OffloadPermissionManager.checkPermissionDetailed(tool, tool, sid) }
        runCurrent()
        val shown = OffloadPermissionManager.pendingRequest.value != null
        if (shown) { OffloadPermissionManager.respondToRequest(Response.ALLOW_ONCE); runCurrent() }
        call.await()
        return shown
    }

    @Test fun `deny once refuses this call and the next call asks again`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val d = answer("contacts", a, Response.DENY_ONCE)
        assertFalse(d.allowed)
        assertEquals(DenyReason.DIALOG_DENIED, d.reason)
        assertEquals("dialog:DENY_ONCE", d.source)
        assertTrue("nothing remembered", asks("contacts", a))
        assertEquals(0, OffloadPermissionManager.sessionEntryCountForTest())
    }

    @Test fun `deny for the session is still remembered`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        assertFalse(answer("contacts", a, Response.DENY_SESSION).allowed)
        val again = async { OffloadPermissionManager.checkPermissionDetailed("contacts", "contacts", a) }
        runCurrent()
        assertNull("no second dialog", OffloadPermissionManager.pendingRequest.value)
        assertEquals(DenyReason.DENIED_BY_SESSION_CACHE, again.await().reason)
        assertTrue("other sessions are not affected", asks("contacts", b))
    }

    @Test fun `setLevel drops that tool's grants and denials in every session, not other tools`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        OffloadPermissionManager.setLevel("photos", PermissionLevel.ASK_ONCE)
        assertTrue(answer("contacts", a, Response.ALLOW_SESSION).allowed)
        assertFalse(answer("contacts", b, Response.DENY_SESSION).allowed)
        assertTrue(answer("photos", a, Response.ALLOW_SESSION).allowed)

        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)

        assertTrue("grant in A dropped", asks("contacts", a))
        assertTrue("denial in B dropped", asks("contacts", b))
        assertFalse("photos keeps its grant", asks("photos", a))
    }

    @Test fun `resetAll drops every grant and denial`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        OffloadPermissionManager.setLevel("photos", PermissionLevel.ASK_ONCE)
        answer("contacts", a, Response.ALLOW_SESSION)
        answer("photos", b, Response.DENY_SESSION)
        assertEquals(2, OffloadPermissionManager.sessionEntryCountForTest())
        OffloadPermissionManager.resetAll()
        assertEquals(0, OffloadPermissionManager.sessionEntryCountForTest())
    }

    @Test fun `asking creates no empty session entries`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        answer("contacts", a, Response.ALLOW_ONCE)
        OffloadPermissionManager.setLevel("photos", PermissionLevel.NOT_ALLOWED)
        OffloadPermissionManager.checkPermissionDetailed("photos", "photos", b)
        assertEquals(0, OffloadPermissionManager.sessionEntryCountForTest())
        answer("contacts", a, Response.ALLOW_SESSION)
        assertEquals(1, OffloadPermissionManager.sessionEntryCountForTest())
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        assertEquals("an emptied session loses its entry", 0, OffloadPermissionManager.sessionEntryCountForTest())
    }

    @Test fun `clearSessionGrants drops one session only`() = runTest {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        answer("contacts", a, Response.ALLOW_SESSION)
        answer("contacts", b, Response.ALLOW_SESSION)
        OffloadPermissionManager.clearSessionGrants(a)
        assertTrue(asks("contacts", a))
        assertFalse(asks("contacts", b))
    }

    @Test fun `concurrent record, check, setLevel and clear do not throw`() {
        OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
        val failure = AtomicReference<Throwable?>(null)
        val pool = Executors.newFixedThreadPool(8)
        repeat(8) { t ->
            pool.execute {
                try {
                    repeat(2_000) { i ->
                        val sid = "s${(i + t) % 16}"
                        when (i % 4) {
                            0 -> OffloadPermissionManager.recordForTest(sid, "contacts", deny = i % 8 == 0)
                            // Cached paths only: an uncached check would wait for a dialog.
                            1 -> OffloadPermissionManager.sessionEntryCountForTest()
                            2 -> OffloadPermissionManager.setLevel("contacts", PermissionLevel.ASK_ONCE)
                            else -> OffloadPermissionManager.clearSessionGrants(sid)
                        }
                    }
                } catch (e: Throwable) {
                    failure.compareAndSet(null, e)
                }
            }
        }
        pool.shutdown()
        assertTrue(pool.awaitTermination(60, TimeUnit.SECONDS))
        assertNull(failure.get())
        OffloadPermissionManager.resetAll()
        assertEquals(0, OffloadPermissionManager.sessionEntryCountForTest())
    }

    // ── wiring, pinned at the source ──────────────────────────────────────

    private fun src(path: String) = File("src/main/java/com/openminis/app/$path").readText()

    @Test fun `dismissing the dialog answers DENY_ONCE, the deny button DENY_SESSION`() {
        val dialog = src("ui/chat/OffloadPermissionDialog.kt")
        val dismiss = dialog.substringAfter("onDismissRequest = {").substringBefore("},")
        assertTrue(dismiss, dismiss.contains("Response.DENY_ONCE"))
        assertNotNull(Regex("""MinisTextButton\(\s*onClick = \{ OffloadPermissionManager\.respondToRequest\(OffloadPermissionManager\.Response\.DENY_SESSION\) \}""").find(dialog))
    }

    @Test fun `deleting a session clears its permission answers`() {
        val deleter = src("data/session/SessionDeleter.kt")
        val loop = deleter.substringAfter("for (id in ids) {").substringBefore("AppLogger.info(")
        assertTrue(loop.contains("OffloadPermissionManager.clearSessionGrants(id)"))
    }
}
