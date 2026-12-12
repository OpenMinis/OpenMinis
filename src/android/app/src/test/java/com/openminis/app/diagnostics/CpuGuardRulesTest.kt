package com.openminis.app.diagnostics

import com.openminis.app.ProductionSources
import com.openminis.app.diagnostics.CpuGuardRules.Frame
import com.openminis.app.diagnostics.CpuGuardRules.IoClass
import com.openminis.app.diagnostics.CpuGuardRules.StackKind
import com.openminis.app.diagnostics.CpuGuardRules.StackSample
import com.openminis.app.diagnostics.CpuGuardRules.ThreadSample
import com.openminis.app.diagnostics.CpuGuardRules.Tracked
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261120-01] The CPU guard (OpenMinis/OpenMinis#588) must find a thread
 * that spins in place and must leave every kind of real work alone. A false
 * alarm is the worse mistake, so most of these are "does not report" cases.
 */
class CpuGuardRulesTest {
    private val tck = 100L
    private val tick = 30_000L
    private val worker = "DefaultDispatch"

    /** One simulated thread: its CPU and I/O counters after each tick. */
    private class Sim(val tid: Int, val name: String, val start: Long = 1000) {
        var cpu = 0L
        var io: Long? = 0
        var bytes: Long? = 0
        fun sample() = ThreadSample(tid, name, start, cpu, io, bytes)
    }

    private var state: Map<Int, Tracked> = emptyMap()

    /**
     * Advance one tick: each thread used [share] of a core and made [ioCalls]
     * read / write calls carrying [ioBytes] in all (64 KB a call unless said).
     */
    private fun step(
        threads: List<Sim>, share: Double, busy: Boolean = false, ioCalls: Long = 0, wallMs: Long = tick,
        ioBytes: Long = ioCalls * 65_536,
    ): CpuGuardRules.Tick {
        threads.forEach {
            it.cpu += (share * tck * wallMs / 1000).toLong()
            it.io = it.io?.plus(ioCalls)
            it.bytes = it.bytes?.plus(ioBytes)
        }
        return CpuGuardRules.advance(state, threads.map { it.sample() }, wallMs, tck, busy).also { state = it.tracked }
    }

    private fun baseline(threads: List<Sim>) {
        state = CpuGuardRules.advance(emptyMap(), threads.map { it.sample() }, 0, tck, false).tracked
    }

    // ── which threads, and for how long ─────────────────────────────────────

    @Test fun `a pool thread pinned with no IO is a candidate at the third tick, not before`() {
        val t = listOf(Sim(11, worker))
        baseline(t)
        assertTrue(step(t, 0.99).candidates.isEmpty())
        assertTrue(step(t, 0.99).candidates.isEmpty())
        val third = step(t, 0.99)
        assertEquals(listOf(11), third.candidates.map { it.tid })
        assertEquals(3, third.candidates.single().hotTicks)
        assertFalse(third.candidates.single().busyInStreak)
        // And it stays one while it goes on (the record itself is rate limited).
        assertEquals(listOf(11), step(t, 0.99).candidates.map { it.tid })
    }

    @Test fun `a short burst is nothing - two ticks, then quiet`() {
        val t = listOf(Sim(11, worker))
        baseline(t)
        step(t, 1.0); step(t, 1.0)
        assertTrue(step(t, 0.20).candidates.isEmpty())
        // The streak starts again from zero.
        step(t, 1.0); assertTrue(step(t, 1.0).candidates.isEmpty())
        assertEquals(2, state.getValue(11).hotTicks)
    }

    @Test fun `the threshold - 90 percent of a core counts, 89 does not`() {
        val at = listOf(Sim(1, worker)); baseline(at)
        repeat(2) { step(at, 0.90) }
        assertEquals(1, step(at, 0.90).candidates.size)
        state = emptyMap()
        val below = listOf(Sim(2, worker)); baseline(below)
        repeat(5) { assertTrue(step(below, 0.89).candidates.isEmpty()) }
        assertEquals(0, state.getValue(2).hotTicks)
    }

    @Test fun `only coroutine pool threads are looked at - not the UI, the renderer, the GC or the sandbox`() {
        val others = listOf(
            Sim(1, "m.openminis.app"), Sim(2, "RenderThread"), Sim(3, "HeapTaskDaemon"), Sim(4, "native-offload-"),
            Sim(5, "proot"), Sim(6, "OkHttp TaskRunn"), Sim(7, "arch_disk_io_1"), Sim(8, "Jit thread pool"), Sim(9, "JankDiag"),
        )
        baseline(others)
        repeat(20) { val r = step(others, 1.0); assertTrue(r.candidates.isEmpty() && r.suspects.isEmpty()) }
        assertTrue("nothing is even tracked", state.isEmpty())
    }

    @Test fun `a thread that reads or writes is working, however long and however busy`() {
        // A backup, an export, an upload, a scan: pinned for ten minutes, with I/O in every tick.
        val t = listOf(Sim(11, worker)); baseline(t)
        repeat(20) { val r = step(t, 1.0, ioCalls = 400); assertTrue(r.candidates.isEmpty() && r.suspects.isEmpty()) }
        assertEquals(0, state.getValue(11).hotTicks)
        // A couple of stray calls are still "none", whatever they carried.
        state = emptyMap(); val quiet = listOf(Sim(12, worker)); baseline(quiet)
        repeat(2) { step(quiet, 1.0, ioCalls = CpuGuardRules.IO_QUIET_MAX) }
        val third = step(quiet, 1.0, ioCalls = CpuGuardRules.IO_QUIET_MAX)
        assertEquals(1, third.candidates.size)
        assertEquals(IoClass.QUIET, third.candidates.single().io)
    }

    @Test fun `one tick with IO in the middle of a streak starts it over`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        step(t, 1.0); step(t, 1.0)
        step(t, 1.0, ioCalls = 50)
        assertEquals("real I/O ends the streak", 0, state.getValue(11).hotTicks)
        assertTrue(step(t, 1.0).candidates.isEmpty())
        assertTrue(step(t, 1.0).candidates.isEmpty())
        assertEquals(1, step(t, 1.0).candidates.size)
    }

    // ── a task is running ───────────────────────────────────────────────────

    @Test fun `with a task running the same thread needs ten ticks, and the third only leaves a note`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        val notes = ArrayList<Int>()
        for (n in 1..9) {
            val r = step(t, 1.0, busy = true)
            assertTrue("tick $n", r.candidates.isEmpty())
            if (r.suspects.isNotEmpty()) notes += n
        }
        assertEquals("one note, at the third tick", listOf(CpuGuardRules.SUSPECT_TICKS), notes)
        val tenth = step(t, 1.0, busy = true)
        assertEquals(listOf(11), tenth.candidates.map { it.tid })
        assertTrue(tenth.candidates.single().busyInStreak)
    }

    @Test fun `a task that ran at any tick of the streak keeps the long threshold`() {
        // A reply streamed for one tick, then ended: the thread is not judged as idle for this streak.
        val t = listOf(Sim(11, worker)); baseline(t)
        step(t, 1.0, busy = true)
        repeat(8) { assertTrue(step(t, 1.0, busy = false).candidates.isEmpty()) }
        assertEquals(1, step(t, 1.0, busy = false).candidates.size)
        // ...and the other way round: idle for two ticks, then a task starts.
        state = emptyMap(); val u = listOf(Sim(12, worker)); baseline(u)
        step(u, 1.0); step(u, 1.0)
        repeat(7) { assertTrue(step(u, 1.0, busy = true).candidates.isEmpty()) }
        assertEquals(1, step(u, 1.0, busy = true).candidates.size)
    }

    @Test fun `streaming a long reply - busy threads that take turns never build a streak`() {
        // Parsing and layout move between workers: each is hot in some ticks only.
        val a = Sim(1, worker); val b = Sim(2, worker); baseline(listOf(a, b))
        repeat(30) { n ->
            a.cpu += if (n % 2 == 0) 2950 else 300
            b.cpu += if (n % 2 == 0) 300 else 2950
            val r = CpuGuardRules.advance(state, listOf(a.sample(), b.sample()), tick, tck, true)
            state = r.tracked
            assertTrue(r.candidates.isEmpty() && r.suspects.isEmpty())
        }
    }

    // ── ticks that prove nothing ────────────────────────────────────────────

    @Test fun `a tick that was too long or too short is a new baseline, not evidence`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        step(t, 1.0); step(t, 1.0)
        // The phone slept, or the timer was starved: 5 minutes between two reads.
        assertTrue(step(t, 1.0, wallMs = 300_000).candidates.isEmpty())
        assertEquals(0, state.getValue(11).hotTicks)
        assertTrue(step(t, 1.0, wallMs = 5_000).candidates.isEmpty())
        assertEquals(0, state.getValue(11).hotTicks)
    }

    @Test fun `a thread id that was reused is a new thread`() {
        val old = listOf(Sim(11, worker, start = 1000)); baseline(old)
        step(old, 1.0); step(old, 1.0)
        val reused = Sim(11, worker, start = 9000).also { it.cpu = old[0].cpu }
        val r = CpuGuardRules.advance(state, listOf(reused.sample()), tick, tck, false)
        assertTrue(r.candidates.isEmpty())
        assertEquals(0, r.tracked.getValue(11).hotTicks)
    }

    @Test fun `unreadable IO counters double the wait instead of being read as quiet`() {
        val t = listOf(Sim(11, worker).also { it.io = null; it.bytes = null }); baseline(t)
        repeat(5) { assertTrue(step(t, 1.0).candidates.isEmpty()) }
        val sixth = step(t, 1.0)
        assertEquals(1, sixth.candidates.size)
        // ...and such a thread only ever gets the strict stack check.
        assertTrue(sixth.candidates.single().let { it.ioUnknown && it.strictStack })
        // Calls readable but bytes not: a count alone cannot tell a log line from a megabyte, so still unknown.
        state = emptyMap(); val half = listOf(Sim(12, worker).also { it.bytes = null }); baseline(half)
        repeat(5) { assertTrue(step(half, 1.0, ioCalls = 100_000).candidates.isEmpty()) }
        assertTrue(step(half, 1.0, ioCalls = 100_000).candidates.single().ioUnknown)
        assertEquals(6, CpuGuardRules.requiredTicks(busyInStreak = false, ioUnknownInStreak = true))
        assertEquals(20, CpuGuardRules.requiredTicks(busyInStreak = true, ioUnknownInStreak = true))
    }

    // ── the stack check ─────────────────────────────────────────────────────

    private fun f(cls: String, method: String, line: Int, native: Boolean = false) = Frame(cls, method, line, native)
    private val pool = listOf(
        f("kotlinx.coroutines.scheduling.CoroutineScheduler\$Worker", "run", 96),
        f("kotlinx.coroutines.scheduling.CoroutineScheduler\$Worker", "runWorker", 760),
        f("kotlinx.coroutines.DispatchedTask", "run", 104),
        f("kotlin.coroutines.jvm.internal.BaseContinuationImpl", "resumeWith", 33),
    )
    /** Top first, as Thread.getStackTrace gives it; [inner] is the work above the pool's frames. */
    private fun stack(vararg inner: Frame, runnable: Boolean = true) = StackSample(inner.toList() + pool.asReversed(), runnable)

    @Test fun `the Markdown loop of 588 - one call path, the loop moving inside its function - is stuck`() {
        val caller = f("com.openminis.app.ui.chat.MarkdownParseCaches", "blocks", 4841)
        fun look(line: Int, vararg leaf: Frame) = stack(
            *leaf, f("com.openminis.app.ui.chat.StreamingMarkdownTextKt", "parseMarkdownBlocks", line), caller,
        )
        val verdict = CpuGuardRules.stackVerdict(
            listOf(
                look(2951),
                look(2963, f("kotlin.collections.CollectionsKt___CollectionsKt", "joinToString", 2620)),
                look(2947, f("java.util.ArrayList", "<init>", 191)),
            ),
        )
        assertEquals(StackKind.STUCK, verdict.kind)
        assertEquals("parseMarkdownBlocks", verdict.stuckIn!!.method)
    }

    @Test fun `a worker that runs different things each time is working`() {
        val verdict = CpuGuardRules.stackVerdict(
            listOf(
                stack(f("com.openminis.app.ui.chat.StreamingMarkdownTextKt", "parseMarkdownIncremental", 2602)),
                stack(f("com.openminis.app.ui.chat.ChatScreenKt", "buildFlatChatItems", 900)),
                stack(f("com.openminis.app.data.repository.ChatRepository", "appendMessage", 400)),
            ),
        )
        assertEquals(StackKind.MOVING, verdict.kind)
        assertNull(verdict.stuckIn)
    }

    @Test fun `the same function reached from different call sites is working too`() {
        // A long job calling one helper from its steps: the helper is on top every time, the caller's line moves.
        fun look(callerLine: Int) = stack(
            f("com.openminis.app.backup.BackupZip", "copy", 120),
            f("com.openminis.app.backup.BackupExporter", "export", callerLine),
        )
        val verdict = CpuGuardRules.stackVerdict(listOf(look(160), look(170), look(181)))
        // What is common with one call site is `export` itself: a long job in one function.
        assertEquals(StackKind.STUCK, verdict.kind)
        assertEquals("export", verdict.stuckIn!!.method)
        // This is why the stack alone is never enough: such a job reads and writes,
        // so it is never a candidate in the first place (see the I/O cases above).
    }

    @Test fun `a thread that waits in any sample is waiting, not spinning`() {
        val spin = f("com.openminis.app.ui.chat.StreamingMarkdownTextKt", "parseMarkdownBlocks", 2951)
        val verdict = CpuGuardRules.stackVerdict(listOf(stack(spin), stack(spin, runnable = false), stack(spin)))
        assertEquals(StackKind.WAITING, verdict.kind)
    }

    @Test fun `inside one native call every time - a decoder, a model, a blocking read - is not reported`() {
        fun look() = stack(
            f("ai.onnxruntime.OrtSession", "run", -2, native = true),
            f("com.openminis.app.speech.LocalTranscriber", "transcribe", 88),
        )
        assertEquals(StackKind.NATIVE, CpuGuardRules.stackVerdict(listOf(look(), look(), look())).kind)
        // A Kotlin loop that calls into native now and then is still a loop.
        val loop = f("com.openminis.app.ui.markdown.MarkdownParser", "parse", 130)
        val mixed = listOf(
            stack(f("java.util.regex.Matcher", "findImpl", -2, native = true), loop),
            stack(loop),
            stack(f("java.util.regex.Matcher", "findImpl", -2, native = true), loop),
        )
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(mixed).kind)
    }

    @Test fun `only the pool's own frames in common says nothing`() {
        val idle = StackSample(listOf(f("kotlinx.coroutines.scheduling.CoroutineScheduler\$Worker", "park", 800)) + pool.asReversed().drop(2), true)
        assertEquals(StackKind.MOVING, CpuGuardRules.stackVerdict(listOf(idle, idle, idle)).kind)
        assertEquals(StackKind.MOVING, CpuGuardRules.stackVerdict(listOf(stack(), stack(), stack())).kind)
        assertEquals(StackKind.MOVING, CpuGuardRules.stackVerdict(emptyList()).kind)
        assertTrue(CpuGuardRules.isPlumbing(pool[0]) && !CpuGuardRules.isPlumbing(f("com.openminis.app.X", "y", 1)))
    }

    // ── [FEAT-261120-03] a loop that also writes a little ───────────────────
    // Measured on a Pixel 6, one pool thread at 99%, per 30 s tick:
    //   a log line every pass      5.7 M calls,   69 MB, 12 bytes a call
    //   a log line a second          30 calls,   1.7 KB
    //   SHA-256 of a file          2.8 M calls,   23 GB, 8191 bytes a call
    //   64 KB blocks to a file     1.7 M calls,  105 GB, 63550 bytes a call
    //   a file in 50-byte records 10.8 M calls,  510 MB, 47 bytes a call   <- work that looks like logging

    @Test fun `the classes of one tick's IO, at their edges`() {
        assertEquals(IoClass.QUIET, CpuGuardRules.ioClass(0, 0))
        assertEquals(IoClass.QUIET, CpuGuardRules.ioClass(CpuGuardRules.IO_QUIET_MAX, 10_000_000))
        val light = CpuGuardRules.IO_LIGHT_MAX_BYTES
        assertEquals(IoClass.LIGHT, CpuGuardRules.ioClass(3, 300))
        assertEquals("exactly the light limit is still light", IoClass.LIGHT, CpuGuardRules.ioClass(30, light))
        assertEquals("one byte more, in large calls, is work", IoClass.WORK, CpuGuardRules.ioClass(30, light + 1))
        val avg = CpuGuardRules.IO_CHATTY_MAX_AVG_BYTES
        assertEquals("exactly the small-call limit is chatty", IoClass.CHATTY, CpuGuardRules.ioClass(100_000, 100_000 * avg))
        assertEquals("just over it is work", IoClass.WORK, CpuGuardRules.ioClass(100_000, 100_000 * (avg + 1)))
        // The measured loads.
        assertEquals(IoClass.CHATTY, CpuGuardRules.ioClass(5_737_033, 69_159_440))
        assertEquals(IoClass.LIGHT, CpuGuardRules.ioClass(30, 1_724))
        assertEquals(IoClass.WORK, CpuGuardRules.ioClass(2_801_909, 22_950_436_864))
        assertEquals(IoClass.WORK, CpuGuardRules.ioClass(1_663_041, 105_686_368_256))
        assertEquals("looks like logging by the numbers: the stack has to tell", IoClass.CHATTY, CpuGuardRules.ioClass(10_849_958, 509_948_026))
    }

    @Test fun `a loop with a log line every pass is a candidate at the fifth tick, for the strict check`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        repeat(4) { n -> assertTrue("tick ${n + 1}", step(t, 0.99, ioCalls = 5_737_033, ioBytes = 69_159_440).candidates.isEmpty()) }
        val fifth = step(t, 0.99, ioCalls = 5_737_033, ioBytes = 69_159_440).candidates.single()
        assertEquals(5, fifth.hotTicks)
        assertEquals(IoClass.CHATTY, fifth.io)
        assertTrue(fifth.strictStack && fifth.recordable)
        assertEquals(CpuGuardRules.IO_TICKS, CpuGuardRules.requiredTicks(false, false, IoClass.CHATTY))
        assertEquals(CpuGuardRules.IO_TICKS, CpuGuardRules.requiredTicks(false, false, IoClass.LIGHT))
    }

    @Test fun `a loop with a log line a second - light IO - also waits for the fifth tick`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        repeat(4) { assertTrue(step(t, 0.99, ioCalls = 30, ioBytes = 1_724).candidates.isEmpty()) }
        assertEquals(IoClass.LIGHT, step(t, 0.99, ioCalls = 30, ioBytes = 1_724).candidates.single().io)
    }

    @Test fun `one tick of small IO in a quiet streak makes the whole streak wait longer`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        step(t, 1.0); step(t, 1.0, ioCalls = 20, ioBytes = 900)
        assertTrue("third tick: no longer enough", step(t, 1.0).candidates.isEmpty())
        assertTrue(step(t, 1.0).candidates.isEmpty())
        val fifth = step(t, 1.0).candidates.single()
        assertEquals(IoClass.LIGHT, fifth.io)
        assertTrue(fifth.strictStack)
    }

    @Test fun `busy for a few ticks with small IO, then done - nothing`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        repeat(4) { step(t, 1.0, ioCalls = 5_000_000, ioBytes = 60_000_000) }
        val after = step(t, 0.10)
        assertTrue(after.candidates.isEmpty() && after.suspects.isEmpty())
        assertEquals(0, state.getValue(11).hotTicks)
    }

    @Test fun `hashing, copying, a download - megabytes in real-sized calls - never build a streak`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        repeat(30) {
            val r = step(t, 0.99, ioCalls = 2_801_909, ioBytes = 22_950_436_864)
            assertTrue(r.candidates.isEmpty() && r.suspects.isEmpty())
            assertEquals(0, state.getValue(11).hotTicks)
        }
        // A modest job too: 2 MB a tick in 4 KB reads (a database scan).
        state = emptyMap(); val scan = listOf(Sim(12, worker)); baseline(scan)
        repeat(30) { assertTrue(step(scan, 0.99, ioCalls = 512, ioBytes = 2_097_152).candidates.isEmpty()) }
        assertEquals(0, state.getValue(12).hotTicks)
    }

    @Test fun `with a task running a thread that does small IO is never recorded - one note at the tenth tick`() {
        val t = listOf(Sim(11, worker)); baseline(t)
        val notes = ArrayList<Int>()
        for (n in 1..40) {
            val r = step(t, 0.99, busy = true, ioCalls = 5_000_000, ioBytes = 60_000_000)
            assertTrue("tick $n: no record candidate, ever", r.candidates.isEmpty())
            if (r.suspects.isNotEmpty()) notes += n
        }
        assertEquals("the early note and the one at the long threshold", listOf(CpuGuardRules.SUSPECT_TICKS, CpuGuardRules.BUSY_TICKS), notes)
        // The task ended long ago but ran during the streak: still not recordable.
        assertFalse(CpuGuardRules.Hot(11, 40, 0.99, busyInStreak = true, io = IoClass.CHATTY).recordable)
        assertFalse(CpuGuardRules.Hot(11, 40, 0.99, busyInStreak = true, io = IoClass.QUIET, ioUnknown = true).recordable)
        assertTrue(CpuGuardRules.Hot(11, 40, 0.99, busyInStreak = true, io = IoClass.QUIET).recordable)
    }

    // The strict stack check.
    private val loop = f("com.openminis.app.ui.chat.StreamingMarkdownTextKt", "parseMarkdownBlocks", 2951)
    private val logNative = f("android.util.Log", "println_native", -2, native = true)
    private val logD = f("android.util.Log", "d", 172)

    @Test fun `strict - a loop caught logging, or just computing, in one function is stuck`() {
        val looks = listOf(
            stack(logNative, logD, loop), stack(loop), stack(logNative, logD, loop),
            stack(f("java.util.ArrayList", "add", 500), loop), stack(logNative, logD, loop), stack(loop),
        )
        val chatty = CpuGuardRules.stackVerdict(looks, strict = true, chatty = true)
        assertEquals(StackKind.STUCK, chatty.kind)
        assertEquals("parseMarkdownBlocks", chatty.stuckIn!!.method)
        assertTrue(chatty.loggingSeen)
        // The app's own logger writing its line to a file is logging too.
        val viaLogger = listOf(
            stack(f("java.io.FileOutputStream", "write", 350), f("java.io.PrintWriter", "println", 700), f("com.openminis.app.logging.AppLogger", "log", 410), f("com.openminis.app.logging.AppLogger", "warning", 335), loop),
            stack(loop), stack(loop),
        )
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(viaLogger, strict = true, chatty = true).kind)
        // Light I/O needs no logging on show, only nothing else.
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(listOf(stack(loop), stack(loop), stack(loop)), strict = true).kind)
    }

    @Test fun `strict - a function writing a file in small records is working, not logging`() {
        // The measured awkward case: same numbers as a log line per pass.
        val export = f("com.openminis.app.share.SessionExporter", "writeLines", 220)
        val write = listOf(f("libcore.io.Linux", "writeBytes", -2, native = true), f("libcore.io.IoBridge", "write", 650), f("java.io.FileOutputStream", "write", 350))
        val looks = listOf(stack(*write.toTypedArray(), export), stack(export), stack(*write.toTypedArray(), export), stack(export), stack(export), stack(export))
        assertEquals(StackKind.DATA_IO, CpuGuardRules.stackVerdict(looks, strict = true, chatty = true).kind)
        assertEquals(StackKind.DATA_IO, CpuGuardRules.stackVerdict(looks, strict = true, chatty = false).kind)
        // A database, a socket, an archive: the same.
        for (cls in listOf("android.database.sqlite.SQLiteConnection", "okio.RealBufferedSource", "java.util.zip.ZipOutputStream", "java.net.SocketInputStream", "kotlin.io.FilesKt__FileReadWriteKt")) {
            val l = listOf(stack(f(cls, "x", 1), export), stack(export), stack(export))
            assertEquals(cls, StackKind.DATA_IO, CpuGuardRules.stackVerdict(l, strict = true).kind)
        }
        // Without the strict check this stack would have passed as "one function": why I/O streaks need it.
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(looks).kind)
    }

    @Test fun `strict - many small calls that no sample explains are not reported`() {
        // Chatty by the numbers, and never seen logging: whatever writes, it is not known to be a log line.
        val looks = List(6) { stack(loop) }
        assertEquals(StackKind.IO_UNEXPLAINED, CpuGuardRules.stackVerdict(looks, strict = true, chatty = true).kind)
    }

    @Test fun `strict - a job that moves between its own functions is working, even inside one outer call`() {
        val outer = f("com.openminis.app.backup.BackupExporter", "export", 160)
        val looks = listOf(
            stack(f("com.openminis.app.backup.BackupExporter", "exportChats", 300), outer),
            stack(f("com.openminis.app.backup.BackupExporter", "exportSkills", 420), outer),
            stack(f("com.openminis.app.backup.BackupExporter", "exportChats", 310), outer),
        )
        // Loose: stuck in `export` (one call site). Strict: the innermost function changes.
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(looks).kind)
        assertEquals(StackKind.MOVING, CpuGuardRules.stackVerdict(looks, strict = true).kind)
    }

    @Test fun `strict - waiting and one long native call are still what they were`() {
        assertEquals(StackKind.WAITING, CpuGuardRules.stackVerdict(listOf(stack(loop), stack(loop, runnable = false), stack(loop)), strict = true, chatty = true).kind)
        val model = stack(f("ai.onnxruntime.OrtSession", "run", -2, native = true), f("com.openminis.app.speech.LocalTranscriber", "transcribe", 88))
        assertEquals(StackKind.NATIVE, CpuGuardRules.stackVerdict(listOf(model, model, model), strict = true).kind)
        // The logger's native write on top every time is not "one long native call".
        val logging = stack(logNative, logD, loop)
        assertEquals(StackKind.STUCK, CpuGuardRules.stackVerdict(List(6) { logging }, strict = true, chatty = true).kind)
    }

    // ── records ─────────────────────────────────────────────────────────────

    @Test fun `at most one record an hour, across restarts and clock changes`() {
        val hour = CpuGuardRules.MIN_RECORD_GAP_MS
        assertTrue(CpuGuardRules.recordDue(nowMs = 5_000, lastRecordMs = 0))
        assertFalse(CpuGuardRules.recordDue(nowMs = 10_000 + hour - 1, lastRecordMs = 10_000))
        assertTrue(CpuGuardRules.recordDue(nowMs = 10_000 + hour, lastRecordMs = 10_000))
        assertTrue("the clock went back: do not wait for ever", CpuGuardRules.recordDue(nowMs = 5_000, lastRecordMs = 10_000))
    }

    @Test fun `the record says what ran, which threads and where - and nothing else`() {
        val frame = f("com.openminis.app.ui.chat.StreamingMarkdownTextKt", "parseMarkdownBlocks", 2951)
        val text = CpuGuardRules.recordText(
            header = listOf("CPU guard record", "version: 1.16-beta.7 (45) build: release commit: abc"),
            busyReasons = emptyList(),
            hot = listOf(CpuGuardRules.Hot(7278, 3, 0.987, false), CpuGuardRules.Hot(7365, 3, 0.983, false)),
            stuck = listOf(Triple("DefaultDispatcher-worker-3", frame, List(40) { f("a.B", "m$it", it) })),
        )
        assertTrue(text.contains("tasks running: none"))
        assertTrue(text.contains("tid 7278 99% for 3 ticks, tid 7365 98% for 3 ticks"))
        assertTrue(text.contains("thread \"DefaultDispatcher-worker-3\" stuck in com.openminis.app.ui.chat.StreamingMarkdownTextKt.parseMarkdownBlocks(Unknown Source:2951)"))
        // [FEAT-261120-03] Frames print as a stack trace does, so R8's retrace reads a release build's record as it is.
        assertEquals("H4.n.n0(SourceFile:55)", Frame("H4.n", "n0", 55, file = "SourceFile").toString())
        assertEquals("a.B.c(Native Method)", Frame("a.B", "c", -2, native = true, file = "B.kt").toString())
        assertEquals("a.B.c(B.kt)", Frame("a.B", "c", -1, file = "B.kt").toString())
        assertTrue(text.lines().filter { it.startsWith("  at ") }.all { Regex("""  at [\w.${'$'}]+\((Native Method|Unknown Source(:\d+)?|[\w.]+(:\d+)?)\)""").matches(it) })
        assertEquals("fifteen frames, no more", CpuGuardRules.RECORD_FRAMES, text.lines().count { it.startsWith("  at ") })
        assertTrue(CpuGuardRules.recordText(listOf("h"), listOf("chat", "backup"), emptyList(), emptyList()).contains("tasks running: chat, backup"))
    }

    // ── /proc ───────────────────────────────────────────────────────────────

    @Test fun `stat and io lines as the kernel writes them`() {
        val stat = "7278 (DefaultDispatch) R 1234 1234 0 0 -1 4194368 100 0 0 0 5000 250 0 0 20 0 60 0 987654 1000000 500 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0"
        val s = CpuGuardRules.parseStat(7278, stat, 12, 3400)!!
        assertEquals(ThreadSample(7278, "DefaultDispatch", 987654, 5250, 12, 3400), s)
        assertEquals(30L, CpuGuardRules.parseIoBytes("rchar: 10\nwchar: 20\nsyscr: 30\nsyscw: 12\n"))
        assertNull(CpuGuardRules.parseIoBytes("syscr: 30\nsyscw: 12\n"))
        // A name with spaces and brackets does not shift the fields.
        assertEquals("a (b) c", CpuGuardRules.parseStat(1, stat.replace("(DefaultDispatch)", "(a (b) c)"), null)!!.name)
        assertNull(CpuGuardRules.parseStat(1, "garbage", null))
        assertEquals(42L, CpuGuardRules.parseIoSyscalls("rchar: 10\nwchar: 20\nsyscr: 30\nsyscw: 12\nread_bytes: 0\n"))
        assertNull(CpuGuardRules.parseIoSyscalls("rchar: 10\n"))
    }

    @Test fun `source - a release build keeps the class names the stack rules go by`() {
        // R8 renamed kotlinx.coroutines.DispatchedTask to i5.I: the coroutine
        // machinery then read as the app's own code (found on a minified build).
        val rules = java.io.File(ProductionSources.mainRoot()!!, "../../../../../../proguard-rules.pro").readText()
        for (pkg in listOf("kotlinx.coroutines.**", "kotlin.**", "com.openminis.app.logging.**", "okio.**", "okhttp3.**", "androidx.room.**", "androidx.sqlite.**")) {
            assertTrue(pkg, rules.contains("-keepnames class $pkg"))
        }
        // Every prefix the rules name is either kept by those lines or a platform class R8 never sees.
        val platform = listOf("java.", "javax.", "android.", "dalvik.", "libcore.", "sun.", "com.android.", "timber.log.")
        val src = ProductionSources.read("diagnostics/CpuGuardRules.kt")
        val named = Regex("\"([a-z][\\w.]*\\.)[A-Za-z]*\"").findAll(src.substringAfter("private val plumbing").substringBefore("fun stackVerdict")).map { it.groupValues[1] }.toSet()
        val kept = listOf("kotlinx.coroutines.", "kotlin.", "com.openminis.app.logging.", "okio.", "okhttp3.", "androidx.room.", "androidx.sqlite.")
        val unkept = named.filter { n -> platform.none { n.startsWith(it) } && kept.none { n.startsWith(it) } }
        assertEquals("class-name prefixes R8 may rename", emptyList<String>(), unkept)
        assertTrue(named.size >= 20)
    }

    // ── what the guard may never do ─────────────────────────────────────────

    @Test fun `source - the guard only reads and writes a record, and rides the diagnostics tick`() {
        val guard = ProductionSources.read("diagnostics/CpuGuard.kt") + ProductionSources.read("diagnostics/CpuGuardRules.kt")
        for (forbidden in listOf(".interrupt()", ".stop()", "killProcess", "exitProcess", "System.exit", ".cancel(", "Toast", "AlertDialog", "startActivity", "Notification")) {
            assertFalse("the guard must not use $forbidden", guard.contains(forbidden))
        }
        assertTrue(guard.contains("Thread.getAllStackTraces()"))
        val jank = ProductionSources.read("diagnostics/JankDiag.kt")
        assertTrue(jank.contains("if (windows % HEARTBEAT_EVERY == 0) {") && jank.contains("CpuGuard.onTick(app)"))
        assertFalse("no timer of its own", guard.contains("Timer(") || guard.contains("postDelayed") || guard.contains("Handler("))
        // The self-test that makes a spinning thread exists in debug builds only.
        val rpc = ProductionSources.read("debug/DebugRPCHandler.kt").substringAfter("\"debug.cpuGuard\" -> {").substringBefore("}")
        assertTrue(rpc.contains("if (!com.openminis.app.BuildConfig.DEV_TOOLS) throw"))
    }
}
