package com.openminis.app.tools

import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.text.Normalizer
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import kotlin.concurrent.thread

/**
 * [FIX-261124-04] (OpenMinis#608) Several file_edit / file_write calls on one
 * file in the same turn: every edit lands, each sees the one before it, a
 * reader never sees a half-written file, and different files still run in
 * parallel. Calls go through FileEditTool.runEdit / FileWriteTool.write, the
 * same entry points the tools use.
 */
class FileToolParallelEditTest {

    private lateinit var dir: File

    @Before fun setUp() {
        dir = Files.createTempDirectory("TEST-ZZ-parallel-edit").toFile()
    }

    @After fun tearDown() {
        dir.walkBottomUp().forEach { it.setWritable(true) }
        dir.deleteRecursively()
        assertEquals("no lock entry leaks", 0, FileToolIO.pathLocks.activeKeyCount())
    }

    private fun line(i: Int) = "row-%03d=old\n".format(i)
    private fun edited(i: Int) = line(i).replace("old", "NEW")

    private fun editAll(file: File, edits: List<Pair<String, String>>, paths: List<File> = listOf(file)): List<ToolExecutionResult> {
        val callers = Executors.newFixedThreadPool(edits.size)
        try {
            val start = CountDownLatch(1)
            val futures = edits.mapIndexed { i, (old, new) ->
                callers.submit<ToolExecutionResult> {
                    start.await()
                    val f = paths[i % paths.size]
                    FileEditTool.runEdit(f, f.path, old, new, false, "t")
                }
            }
            start.countDown()
            return futures.map { it.get(60, TimeUnit.SECONDS) }
        } finally {
            callers.shutdown()
        }
    }

    @Test fun `parallel edits of different lines all land and the file stays whole`() {
        for (n in listOf(2, 5, 20, 100)) {
            repeat(if (n == 100) 5 else 20) { round ->
                val f = File(dir, "n$n-$round.txt")
                f.writeText((0 until n).joinToString("") { line(it) })
                val results = editAll(f, (0 until n).map { line(it) to edited(it) })
                assertEquals("N=$n all report success: ${results.filter { !it.success }.map { it.output }.take(3)}", n, results.count { it.success })
                assertEquals("N=$n the file holds every edit", (0 until n).joinToString("") { edited(it) }, f.readText())
            }
        }
    }

    @Test fun `twenty edits of one line give one success and nineteen real not-found errors`() {
        val f = File(dir, "same.txt")
        f.writeText("a\nTARGET\nc\n")
        val results = editAll(f, (0 until 20).map { "TARGET" to "done-$it" })
        assertEquals(1, results.count { it.success })
        val failures = results.filter { !it.success }
        assertEquals(19, failures.size)
        failures.forEach { assertEquals("Error: old_string not found in ${f.path}", it.output) }
        val winner = Regex("done-\\d+").find(f.readText())!!.value
        assertEquals("a\n$winner\nc\n", f.readText())
    }

    @Test fun `one key never runs two bodies at once`() {
        val pool = FileToolIO.newPool(16)
        val f = File(dir, "one.txt").apply { writeText("x") }
        val running = AtomicInteger()
        val peak = AtomicInteger()
        try {
            val callers = List(40) {
                thread {
                    FileToolIO.runLockedOn(pool, 16, "w", true, 30_000, lockFile = f) {
                        val now = running.incrementAndGet()
                        peak.accumulateAndGet(now) { a, b -> maxOf(a, b) }
                        Thread.sleep(2)
                        running.decrementAndGet()
                    }
                }
            }
            callers.forEach { it.join(30_000) }
            assertEquals(1, peak.get())
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun `different files run at the same time`() {
        val pool = FileToolIO.newPool(16)
        val all = CountDownLatch(8)
        val peak = AtomicInteger()
        val running = AtomicInteger()
        try {
            val callers = List(8) { i ->
                val f = File(dir, "k$i.txt").apply { writeText("x") }
                thread {
                    FileToolIO.runLockedOn(pool, 16, "w", true, 10_000, lockFile = f) {
                        peak.accumulateAndGet(running.incrementAndGet()) { a, b -> maxOf(a, b) }
                        all.countDown()
                        // Every body waits for all eight: only possible if they overlap.
                        assertTrue("eight bodies ran together", all.await(5, TimeUnit.SECONDS))
                        running.decrementAndGet()
                    }
                }
            }
            callers.forEach { it.join(10_000) }
            assertEquals(8, peak.get())
        } finally {
            pool.shutdownNow()
        }
    }

    /** Holds [f]'s turn on [pool] until the returned latch is released. */
    private fun hold(pool: java.util.concurrent.ExecutorService, f: File): Pair<CountDownLatch, Thread> {
        val release = CountDownLatch(1)
        val holding = CountDownLatch(1)
        val t = thread {
            FileToolIO.runLockedOn(pool, 16, "hold", true, 30_000, lockFile = f) { holding.countDown(); release.await() }
        }
        assertTrue(holding.await(5, TimeUnit.SECONDS))
        return release to t
    }

    private fun awaitLine(key: String, length: Int) {
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (FileToolIO.pathLocks.lineLength(key) < length) {
            if (System.nanoTime() > until) fail("line never reached $length")
            Thread.sleep(2)
        }
    }

    @Test fun `waiters run in arrival order`() {
        val pool = FileToolIO.newPool(16)
        val f = File(dir, "order.txt").apply { writeText("x") }
        val key = FileToolIO.lockKey(f)
        val order = Collections.synchronizedList(mutableListOf<Int>())
        try {
            val (release, holder) = hold(pool, f)
            val waiters = (0 until 10).map { i ->
                val t = thread { FileToolIO.runLockedOn(pool, 16, "w$i", true, 30_000, lockFile = f) { order.add(i) } }
                awaitLine(key, i + 2)
                t
            }
            release.countDown()
            (waiters + holder).forEach { it.join(10_000) }
            assertEquals((0 until 10).toList(), order)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun `a waiter that times out returns at once, says nothing was written, and never runs`() {
        val pool = FileToolIO.newPool(16)
        val f = File(dir, "held.txt").apply { writeText("x") }
        val ran = AtomicBoolean(false)
        try {
            val (release, holder) = hold(pool, f)
            val t0 = System.nanoTime()
            try {
                FileToolIO.runLockedOn(pool, 16, "Editing held.txt", true, 1_000, lockFile = f) { ran.set(true) }
                fail("should time out")
            } catch (e: FileToolIO.TimedOut) {
                val ms = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0)
                assertTrue("returned at its own timeout ($ms ms)", ms in 900..2_500)
                assertEquals(FileToolIO.queuedTimedOutMessage("Editing held.txt", 1_000), e.message)
                assertTrue(e.message!!.contains("Nothing was written"))
            }
            // Through the tool: same message, flagged timed out, file untouched.
            val r = FileEditTool.runEdit(f, f.path, "x", "y", false, "t", timeoutMs = 500)
            assertFalse(r.success)
            assertTrue(r.timedOut)
            assertTrue(r.output.contains("Nothing was written"))
            release.countDown()
            holder.join(5_000)
            Thread.sleep(200)
            assertFalse("the timed-out body never ran", ran.get())
            assertEquals("x", f.readText())
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun `an interrupted waiter returns at once and never runs`() {
        val pool = FileToolIO.newPool(16)
        val f = File(dir, "int.txt").apply { writeText("x") }
        val key = FileToolIO.lockKey(f)
        val ran = AtomicBoolean(false)
        val interrupted = AtomicBoolean(false)
        try {
            val (release, holder) = hold(pool, f)
            val waiter = thread {
                try {
                    FileToolIO.runLockedOn(pool, 16, "w", true, 30_000, lockFile = f) { ran.set(true) }
                } catch (_: InterruptedException) {
                    interrupted.set(true)
                }
            }
            awaitLine(key, 2)
            val t0 = System.nanoTime()
            waiter.interrupt()
            waiter.join(2_000)
            assertTrue(interrupted.get())
            assertTrue(System.nanoTime() - t0 < TimeUnit.SECONDS.toNanos(1))
            // The pool-side wait leaves the line too.
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
            while (FileToolIO.pathLocks.lineLength(key) > 1 && System.nanoTime() < until) Thread.sleep(5)
            assertEquals(1, FileToolIO.pathLocks.lineLength(key))
            release.countDown()
            holder.join(5_000)
            Thread.sleep(100)
            assertFalse(ran.get())
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun `every spelling of one file maps to one key and edits through all of them land`() {
        val sub = File(dir, "sub").apply { mkdirs() }
        val f = File(sub, "Notes.txt")
        f.writeText((0 until 40).joinToString("") { line(it) })
        val linkDir = File(dir, "linkdir").toPath()
        Files.createSymbolicLink(linkDir, sub.toPath())
        val linkFile = File(dir, "link.txt").toPath()
        Files.createSymbolicLink(linkFile, f.toPath())
        val spellings = listOf(
            f,
            File(sub, "./Notes.txt"),
            File(dir, "sub/../sub/Notes.txt"),
            File(linkDir.toFile(), "Notes.txt"),
            linkFile.toFile(),
            File(sub, "NOTES.TXT"),
            File(sub, Normalizer.normalize("Notes.txt", Normalizer.Form.NFD)),
        )
        val key = FileToolIO.lockKey(f)
        spellings.forEach { assertEquals(it.path, key, FileToolIO.lockKey(it)) }
        // A file that does not exist yet resolves through its existing parent.
        assertEquals(FileToolIO.lockKey(File(sub, "new.txt")), FileToolIO.lockKey(File(linkDir.toFile(), "./new.txt")))

        val results = editAll(f, (0 until 40).map { line(it) to edited(it) }, paths = spellings.take(5))
        assertEquals(40, results.count { it.success })
        assertEquals((0 until 40).joinToString("") { edited(it) }, f.readText())
        assertTrue("the symlink is still a link", Files.isSymbolicLink(linkFile))
    }

    @Test fun `parallel writes and edits of one file interleave whole`() {
        val f = File(dir, "mixed.txt")
        f.writeText((0 until 10).joinToString("") { line(it) })
        val callers = Executors.newFixedThreadPool(20)
        val start = CountDownLatch(1)
        val futures = (0 until 10).map { i ->
            callers.submit<Boolean> { start.await(); FileEditTool.runEdit(f, f.path, line(i), edited(i), false, "t").success }
        } + (0 until 10).map { i ->
            callers.submit<Boolean> { start.await(); FileWriteTool.write(f, f.path, "tail-$i\n", append = true, createDirs = false); true }
        }
        start.countDown()
        assertTrue(futures.all { it.get(30, TimeUnit.SECONDS) })
        callers.shutdown()
        val text = f.readText()
        (0 until 10).forEach {
            assertTrue("edit $it", text.contains(edited(it)))
            assertTrue("append $it", text.contains("tail-$it\n"))
        }
    }

    @Test fun `a reader never sees a short file while it is rewritten`() {
        for (size in listOf(64, 64 * 1024, 2 * 1024 * 1024)) {
            val f = File(dir, "r$size.txt")
            val a = "a".repeat(size)
            val b = "b".repeat(size)
            f.writeText(a)
            val stop = AtomicBoolean(false)
            // Alternates a whole-file file_write and a whole-file file_edit.
            val writer = thread {
                var current = a
                var n = 0
                while (!stop.get()) {
                    val next = if (current == a) b else a
                    if (n++ % 2 == 0) FileWriteTool.write(f, f.path, next, false, false)
                    else check(FileEditTool.runEdit(f, f.path, current, next, false, "t").success)
                    current = next
                }
            }
            var reads = 0
            var short = 0
            val until = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(800)
            while (System.nanoTime() < until || reads < 50) {
                if (f.readBytes().size != size) short++
                reads++
            }
            stop.set(true)
            writer.join(10_000)
            assertEquals("size $size: $short of $reads reads were short", 0, short)
        }
    }

    @Test fun `mode is kept`() {
        val f = File(dir, "mode.txt").apply { writeText("old") }
        Files.setPosixFilePermissions(f.toPath(), PosixFilePermissions.fromString("rw-r-----"))
        assertTrue(FileEditTool.runEdit(f, f.path, "old", "new", false, "t").success)
        assertEquals("new", f.readText())
        assertEquals("rw-r-----", PosixFilePermissions.toString(Files.getPosixFilePermissions(f.toPath())))
        FileWriteTool.write(f, f.path, "again", false, false)
        assertEquals("rw-r-----", PosixFilePermissions.toString(Files.getPosixFilePermissions(f.toPath())))
    }

    @Test fun `a symlink stays a link and its target changes`() {
        val target = File(dir, "target.txt").apply { writeText("old") }
        val link = File(dir, "link.txt")
        Files.createSymbolicLink(link.toPath(), target.toPath())
        assertTrue(FileEditTool.runEdit(link, link.path, "old", "new", false, "t").success)
        assertTrue(Files.isSymbolicLink(link.toPath()))
        assertEquals("new", target.readText())
        FileWriteTool.write(link, link.path, "written", false, false)
        assertTrue(Files.isSymbolicLink(link.toPath()))
        assertEquals("written", target.readText())
    }

    @Test fun `a hard-linked file is written in place so both names see it`() {
        val a = File(dir, "a.txt").apply { writeText("old") }
        val b = File(dir, "b.txt")
        Files.createLink(b.toPath(), a.toPath())
        assertTrue(FileEditTool.runEdit(a, a.path, "old", "new", false, "t").success)
        assertEquals("new", a.readText())
        assertEquals("new", b.readText())
    }

    @Test fun `a file in a read-only folder is still edited in place`() {
        val ro = File(dir, "ro").apply { mkdirs() }
        val f = File(ro, "f.txt").apply { writeText("old") }
        ro.setWritable(false)
        try {
            assertTrue(FileEditTool.runEdit(f, f.path, "old", "new", false, "t").success)
            assertEquals("new", f.readText())
            assertEquals("no temporary file left", listOf("f.txt"), ro.list()!!.toList())
        } finally {
            ro.setWritable(true)
        }
    }

    @Test fun `create, create with folders, and append`() {
        val f = File(dir, "deep/er/new.txt")
        assertEquals(5L, FileWriteTool.write(f, f.path, "hello", append = false, createDirs = true))
        assertEquals("hello", f.readText())
        assertEquals(11L, FileWriteTool.write(f, f.path, " world", append = true, createDirs = false))
        assertEquals("hello world", f.readText())
        assertEquals("no temporary files left", listOf("new.txt"), f.parentFile!!.list()!!.toList())
    }
}
