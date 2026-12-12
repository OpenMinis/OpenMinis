package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-03] A new chat becomes exactly one session, and only through an
 * explicit action (iOS e73f76264, d587a5b61, INV-261108-02).
 */
class DraftPromotionTest {

    /** A fake store: a slow createSession that hands out a new id per call. */
    private class FakeDraft {
        var realId = ""
        var created = 0
        val gate = CompletableDeferred<Unit>()
        suspend fun create(): String {
            gate.await() // the DB write: suspends while other callers arrive
            created++
            realId = "s$created"
            return realId
        }
    }

    @Test
    fun `callers arriving while the session is being created share one`() = runTest {
        val draft = FakeDraft()
        val promotion = DraftPromotion()
        var joins = 0
        val callers = List(5) {
            async { promotion.promote({ draft.realId }, onJoin = { joins++ }) { draft.create() } }
        }
        yield()
        draft.gate.complete(Unit)
        val ids = callers.awaitAll()
        assertEquals(1, draft.created)
        assertEquals(setOf("s1"), ids.toSet())
        assertEquals(4, joins)
    }

    /** What the old unguarded check-then-create did with the same callers. */
    @Test
    fun `without the single flight the same callers made five sessions`() = runTest {
        val draft = FakeDraft()
        val callers = List(5) { async { if (draft.realId.isNotEmpty()) draft.realId else draft.create() } }
        yield()
        draft.gate.complete(Unit)
        callers.awaitAll()
        assertEquals(5, draft.created)
    }

    @Test
    fun `a stored session is returned without creating`() = runTest {
        val promotion = DraftPromotion()
        var made = 0
        assertEquals("abc", promotion.promote({ "abc" }) { made++; "x" })
        assertEquals(0, made)
    }

    private val vm: String by lazy { ProductionSources.read("ui/chat/ChatViewModel.kt") }

    private fun body(signature: String): String {
        val start = vm.indexOf(signature)
        assertTrue("`$signature` not found", start >= 0)
        val rest = vm.substring(start + signature.length)
        val end = Regex("""\n    (?:private |internal )?(?:suspend )?fun """).find(rest)?.range?.first ?: rest.length
        return rest.substring(0, end).lines()
            .filterNot { it.trimStart().startsWith("//") || it.trimStart().startsWith("*") }
            .joinToString("\n")
    }

    @Test
    fun `every creation goes through the single flight and names its reason`() {
        val ensure = body("private suspend fun ensureSession(reason: SessionCreationReason): String")
        assertTrue(ensure.contains("draftPromotion.promote("))
        assertTrue(ensure.contains("createDraftSession(reason)"))
        // This chat's own row is made in one place (a sub agent's child session
        // is another chat, created by the delegate tool).
        assertEquals(1, Regex("""realSessionId = session\.id""").findAll(vm).count())
        assertTrue(body("private suspend fun createDraftSession(reason: SessionCreationReason): String")
            .contains("chatRepository.createSession("))
        // Every call names a reason; no bare ensureSession() is left.
        val calls = Regex("""ensureSession\(([^)]*)\)""").findAll(
            vm.lines().filterNot { it.trimStart().startsWith("//") || it.trimStart().startsWith("*") }.joinToString("\n"),
        ).map { it.groupValues[1] }.toList()
        assertTrue(calls.isNotEmpty())
        for (arg in calls) {
            assertTrue("ensureSession($arg)", arg.startsWith("SessionCreationReason.") || arg.startsWith("reason: "))
        }
    }

    /** The model picker keeps its pick on the draft: no row until the send. */
    @Test
    fun `switching the model never creates a session`() {
        for (sig in listOf(
            "fun selectGroup(groupId: String)",
            "fun selectGroupEntry(groupId: String, entryId: String)",
            "fun selectEntry(entryId: String)",
            "private fun persistBinding(bindingJson: String)",
        )) {
            assertFalse(sig, body(sig).contains("ensureSession("))
        }
        assertTrue(body("private fun persistBinding(bindingJson: String)")
            .contains("val sid = realSessionId.takeIf { it.isNotEmpty() } ?: return"))
        // The draft's pick is written when the send creates the row.
        assertTrue(body("private suspend fun createDraftSession(reason: SessionCreationReason): String")
            .contains("chatRepository.updateSessionBinding(realSessionId, binding, modelId)"))
    }
}
