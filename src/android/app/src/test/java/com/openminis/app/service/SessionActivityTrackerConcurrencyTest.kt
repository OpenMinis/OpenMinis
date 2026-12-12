package com.openminis.app.service

import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.atomic.AtomicInteger

/**
 * [FIX-261129-03] Field report: activeSessions kept one id while nothing ran
 * (slots 0/6, no holders), onTaskRemoved kept the service alive on it, and
 * the service's wake lock stopped the device from suspending for hours.
 *
 * Two leaks, both covered here:
 *  - the tracker's sets were written with `value = value +/- id` from several
 *    threads (the stream job's IO thread, cancelStream / switch-model on main),
 *    so a write based on a stale read could put a removed id back;
 *  - ChatViewModel called setActive before the try whose finally runs
 *    setInactive + releaseSlot, so a throw in between skipped both.
 */
class SessionActivityTrackerConcurrencyTest {

    /** A live, promoted service: every update just refreshes it. */
    private class Driver : FgsStartGate.Driver {
        val starts = AtomicInteger()
        override fun dispatchStart(): Boolean { starts.incrementAndGet(); return true }
        override fun isLivePromoted(): Boolean = true
        override fun hasLive(): Boolean = true
        override fun refreshLive() = Unit
        override fun stopLiveIfNoStartInFlight(): Boolean = true
    }

    private val driver = Driver()
    private val completions = ConcurrentHashMap<String, AtomicInteger>()

    @Before
    fun setUp() {
        SessionActivityTracker.serviceDriver = driver
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setOverlayCompletionPending(false)
        SessionActivityTracker.setCompletionListener { sid, _ ->
            completions.getOrPut(sid) { AtomicInteger() }.incrementAndGet()
        }
    }

    @After
    fun tearDown() {
        SessionActivityTracker.setCompletionListener(null)
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.clearOverlayTasks()
        repeat(driver.starts.get()) { SessionActivityTracker.onServiceStartAnswered(serviceWantsStop = true) }
        SessionActivityTracker.resetServiceDriverForTest()
    }

    private fun race(threads: Int, body: (Int) -> Unit) {
        val barrier = CyclicBarrier(threads)
        val errors = java.util.Collections.synchronizedList(mutableListOf<Throwable>())
        val ts = (0 until threads).map { t ->
            Thread {
                try { barrier.await(); body(t) } catch (e: Throwable) { errors += e }
            }
        }
        ts.forEach { it.start() }
        ts.forEach { it.join() }
        if (errors.isNotEmpty()) throw errors.first()
    }

    @Test
    fun `interleaved runs of different chats leave no id behind`() {
        val threads = 4
        val rounds = 20_000
        race(threads) { t ->
            val id = "chat-$t"
            repeat(rounds) {
                SessionActivityTracker.setActive(id)
                SessionActivityTracker.setInactive(id)
            }
        }
        assertTrue(
            "stale ids: ${SessionActivityTracker.activeSessions.value}",
            SessionActivityTracker.activeSessions.value.isEmpty(),
        )
        for (t in 0 until threads) {
            assertEquals("completions for chat-$t", rounds, completions["chat-$t"]?.get() ?: 0)
        }
    }

    @Test
    fun `two racing setInactive calls for one chat notify completion once`() {
        val rounds = 3_000
        val id = "racing-stop"
        repeat(rounds) {
            SessionActivityTracker.setActive(id)
            // The stream job's finally (IO) and cancelStream (main) both end it.
            race(2) { SessionActivityTracker.setInactive(id) }
        }
        assertEquals(rounds, completions[id]?.get() ?: 0)
        assertTrue(SessionActivityTracker.activeSessions.value.isEmpty())
    }

    @Test
    fun `presence set and cleared from several threads ends empty`() {
        race(4) { t ->
            val id = "present-$t"
            repeat(20_000) {
                SessionActivityTracker.setPresent(id)
                SessionActivityTracker.setAbsent(id)
            }
        }
        assertTrue(
            "stale presence: ${SessionActivityTracker.presentSessions.value}",
            SessionActivityTracker.presentSessions.value.isEmpty(),
        )
    }

    /**
     * The stream job's shape after the fix, against the real tracker and the
     * real concurrency manager: a non-cancellation throw right after setActive
     * (where the fallback chain is built) still runs setInactive + releaseSlot.
     * The wiring in ChatViewModel itself is pinned by the source test below.
     */
    @Test
    fun `a throw right after setActive still clears the chat and its slot`() = runBlocking {
        val id = "gap-chat"
        try {
            SessionConcurrencyManager.acquireSlot(id)
            try {
                SessionActivityTracker.setActive(id, onStop = {})
                throw IllegalStateException("fallback chain failed")
            } catch (e: IllegalStateException) {
                // ChatViewModel's catch (e: Exception): inline error, no rethrow.
            } finally {
                SessionActivityTracker.setInactive(id)
                SessionConcurrencyManager.releaseSlot(id)
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        }
        assertTrue(id !in SessionActivityTracker.activeSessions.value)
        assertTrue(id !in SessionConcurrencyManager.runningSessions.value)
        assertTrue(id !in SessionActivityTracker.streamCancellerIdsForDiag())
    }

    // --- Source pins ---------------------------------------------------------

    private fun src(rel: String): String =
        listOf("src/main/java/com/openminis/app", "app/src/main/java/com/openminis/app")
            .map { File("$it/$rel") }.first { it.exists() }.readText()

    /** Index just past the `}` matching the `{` at [open], skipping strings and comments. */
    private fun matchBrace(s: String, open: Int): Int {
        require(s[open] == '{')
        var depth = 0
        var i = open
        while (i < s.length) {
            i = skipNonCode(s, i)
            if (i >= s.length) break
            when (s[i]) {
                '{' -> depth++
                '}' -> { depth--; if (depth == 0) return i + 1 }
            }
            i++
        }
        error("unbalanced brace at $open")
    }

    /** Skips a comment or string literal starting at [i]; returns [i] when on code. */
    private fun skipNonCode(s: String, start: Int): Int {
        var i = start
        while (i < s.length) {
            when {
                s.startsWith("//", i) -> { i = s.indexOf('\n', i).let { if (it < 0) s.length else it } }
                s.startsWith("/*", i) -> { i = s.indexOf("*/", i + 2) + 2 }
                s.startsWith("\"\"\"", i) -> { i = skipString(s, i + 3, "\"\"\"") }
                s[i] == '"' -> { i = skipString(s, i + 1, "\"") }
                s[i] == '\'' -> {
                    i = if (s[i + 1] == '\\') s.indexOf('\'', i + 3) + 1 else i + 3
                }
                else -> return i
            }
        }
        return i
    }

    private fun skipString(s: String, start: Int, end: String): Int {
        var i = start
        while (i < s.length) {
            if (end == "\"" && s[i] == '\\') { i += 2; continue }
            if (s.startsWith("\${", i)) { i = matchBrace(s, i + 1); continue }
            if (s.startsWith(end, i)) return i + end.length
            i++
        }
        error("unterminated string at $start")
    }

    private fun skipWs(s: String, start: Int): Int {
        var i = start
        while (true) {
            val j = skipNonCode(s, i).let { k -> var m = k; while (m < s.length && s[m].isWhitespace()) m++; m }
            if (j == i) return i
            i = j
        }
    }

    @Test
    fun `every setActive sits in a try whose finally runs setInactive then releaseSlot`() {
        val s = src("ui/chat/ChatViewModel.kt")
        val marker = "SessionActivityTracker.setActive("
        val sites = Regex(Regex.escape(marker)).findAll(s).map { it.range.first }.toList()
        assertEquals("setActive call sites in ChatViewModel", 5, sites.size)
        for (at in sites) {
            val line = s.substring(0, at).count { it == '\n' } + 1
            // The try that guards it opens right before it (comments aside).
            val tryAt = s.lastIndexOf("try {", at)
            assertTrue("no try before setActive at line $line", tryAt > 0)
            val between = s.substring(tryAt + "try {".length, at)
                .lines().map { it.trim() }.filter { it.isNotEmpty() && !it.startsWith("//") }
            assertTrue("code between try and setActive at line $line: $between", between.isEmpty())
            // Walk its catch blocks to its finally.
            var i = skipWs(s, matchBrace(s, tryAt + "try ".length))
            while (s.startsWith("catch", i)) {
                i = skipWs(s, matchBrace(s, s.indexOf('{', i)))
            }
            assertTrue("try at line $line has no finally", s.startsWith("finally", i))
            val open = s.indexOf('{', i)
            val fin = s.substring(open, matchBrace(s, open))
            val inactive = fin.indexOf("SessionActivityTracker.setInactive(")
            val release = fin.indexOf("SessionConcurrencyManager.releaseSlot(")
            assertTrue("finally at line $line lacks setInactive", inactive >= 0)
            assertTrue("finally at line $line lacks releaseSlot", release >= 0)
            assertTrue("finally at line $line releases the slot before setInactive", inactive < release)
            assertTrue("finally at line $line swallows with runCatching", !fin.contains("runCatching"))
        }
    }

    @Test
    fun `tracker sets are written atomically`() {
        val s = src("service/SessionActivityTracker.kt")
        for (set in listOf("_activeSessions", "_presentSessions", "_scheduledSessions")) {
            assertTrue("$set still assigned with .value =", !Regex("""$set\.value\s*=[^=]""").containsMatchIn(s))
        }
        assertTrue(s.contains("val wasActive = sessionId in _activeSessions.getAndUpdate { it - sessionId }"))
        assertTrue(s.contains("val wasRunIdle = _activeSessions.getAndUpdate { it + sessionId }.isEmpty()"))
    }

    @Test
    fun `onTaskRemoved logs presence, cancellers, per-id view model state and the wake lock`() {
        val s = src("service/AgentForegroundService.kt")
        val start = s.indexOf("private fun taskRemovalDiag(")
        assertTrue(start > 0)
        val body = s.substring(start, matchBrace(s, s.indexOf('{', start)))
        for (field in listOf("present=", "cancellers=", "vm=none", "vm=cached", "hasWorkInFlight=", "streamJobActive=", "wakeLockHeld=", "wakeLockHeldMs=")) {
            assertTrue(field, body.contains(field))
        }
        assertTrue(s.contains("taskRemovalDiag(activeAtRemoval)"))
    }
}
