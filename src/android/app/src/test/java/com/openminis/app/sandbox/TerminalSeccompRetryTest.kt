package com.openminis.app.sandbox

import android.app.Application
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicInteger

/**
 * [FIX-261113-08 / GH#572] The interactive terminal's seccomp retry.
 *
 * On the reporter's phone proot died of SIGSYS 11 ms after every terminal
 * start. The retry logged "retrying once with PROOT_NO_SECCOMP=1" and then
 * called start() while the state was still RUNNING, which returns at once: no
 * second shell, no exit line, and every key dropped in silence.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class)
class TerminalSeccompRetryTest {

    private val sigsys = -159 // PtyBridge.waitFor: -(128 + SIGSYS)

    /** A PTY whose children live until the test ends them. */
    private class FakePty : TerminalSession.Pty {
        class Child(val fd: Int, val pid: Int, val env: List<String>) {
            val exit = CompletableFuture<Int>()
            val toRead = LinkedBlockingQueue<ByteArray>()
            val written = CopyOnWriteArrayList<String>()
        }

        private val next = AtomicInteger(0)
        val children = CopyOnWriteArrayList<Child>()
        val closedFds = CopyOnWriteArrayList<Int>()
        private val byFd = ConcurrentHashMap<Int, Child>()
        private val byPid = ConcurrentHashMap<Int, Child>()

        override fun forkExec(
            cmd: String, argv: Array<String>, envp: Array<String>, cwd: String?,
            cols: Int, rows: Int, outPid: IntArray,
        ): Int {
            val n = next.incrementAndGet()
            val child = Child(fd = 100 + n, pid = 1000 + n, env = envp.toList())
            byFd[child.fd] = child
            byPid[child.pid] = child
            children.add(child)
            outPid[0] = child.pid
            return child.fd
        }

        /** Blocks like a real master read; an empty chunk stands for EOF / EIO. */
        override fun readBytes(fd: Int, buf: ByteArray, off: Int, len: Int): Int {
            val chunk = byFd.getValue(fd).toRead.take()
            if (chunk.isEmpty()) return -5
            chunk.copyInto(buf, off)
            return chunk.size
        }

        override fun writeBytes(fd: Int, buf: ByteArray, off: Int, len: Int): Int {
            byFd.getValue(fd).written.add(String(buf, off, len))
            return len
        }

        override fun setWindowSize(fd: Int, cols: Int, rows: Int) = 0
        override fun closeFd(fd: Int): Int { closedFds.add(fd); return 0 }
        override fun sendSignal(pid: Int, sig: Int): Int { byPid[pid]?.let { die(it, -(128 + sig)) }; return 0 }
        override fun waitFor(pid: Int): Int = byPid.getValue(pid).exit.get()

        /** The child is gone: its master read fails, then waitpid returns. */
        fun die(child: Child, status: Int) {
            child.toRead.put(ByteArray(0))
            child.exit.complete(status)
        }
    }

    private val pty = FakePty()
    private val output = StringBuffer()
    private val collector = CoroutineScope(Dispatchers.Unconfined)
    private var session: TerminalSession? = null

    /** When set, the spawn preparation waits for it: the terminal is "booting". */
    @Volatile
    private var bootGate: java.util.concurrent.CountDownLatch? = null

    private fun newSession(): TerminalSession {
        val s = TerminalSession(org.robolectric.RuntimeEnvironment.getApplication(), pty) {
            bootGate?.await()
            TerminalSession.Spawn(listOf("/fake/proot", "/bin/sh"), linkedMapOf("TERM" to "xterm"), null)
        }
        collector.launch { s.outputBytes.collect { output.append(String(it)) } }
        session = s
        return s
    }

    @After
    fun tearDown() {
        session?.stop()
        collector.cancel()
    }

    private fun waitUntil(what: String, timeoutMs: Long = 5_000, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) throw AssertionError("timed out waiting for: $what\noutput=$output")
            Thread.sleep(10)
        }
    }

    private fun hasNoSeccomp(child: FakePty.Child) = "PROOT_NO_SECCOMP=1" in child.env

    @Test
    fun `an early SIGSYS starts a second shell with PROOT_NO_SECCOMP`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        val first = pty.children[0]
        assertFalse("the first start keeps the seccomp fast path", hasNoSeccomp(first))

        pty.die(first, sigsys)

        waitUntil("the retry to spawn a second shell") { pty.children.size == 2 }
        waitUntil("RUNNING again") { s.state.value == TerminalSession.State.RUNNING }
        val second = pty.children[1]
        assertTrue("the retry carries PROOT_NO_SECCOMP=1: ${second.env}", hasNoSeccomp(second))
        waitUntil("the dead attempt's pty fd to be closed") { first.fd in pty.closedFds }

        // Keys reach the new shell, not the dead one.
        s.sendRawBytes("ls\r".toByteArray())
        waitUntil("input on the second shell") { "ls\r" in second.written }
        assertTrue(first.written.isEmpty())
        assertFalse("no exit line for a retry that worked: $output", "Process exited" in output)
    }

    @Test
    fun `the banner prints once across a retry`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        pty.die(pty.children[0], sigsys)
        waitUntil("second shell") { pty.children.size == 2 }
        waitUntil("banner") { "Global terminal" in output }
        Thread.sleep(500) // past both banner delays
        assertEquals(1, Regex("Global terminal").findAll(output).count())
    }

    @Test
    fun `a retry that dies the same way says so and does not loop`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        pty.die(pty.children[0], sigsys)
        waitUntil("second shell") { pty.children.size == 2 && s.state.value == TerminalSession.State.RUNNING }
        pty.die(pty.children[1], sigsys)

        waitUntil("STOPPED") { s.state.value == TerminalSession.State.STOPPED }
        waitUntil("the exit line") { "Process exited" in output }
        assertTrue(output.toString(), "exit code 159" in output)
        assertTrue(output.toString(), "SIGSYS" in output)
        assertTrue(output.toString(), "compatibility mode" in output)
        Thread.sleep(200)
        assertEquals("one retry only", 2, pty.children.size)
    }

    @Test
    fun `a shell that printed something is not restarted`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        val first = pty.children[0]
        first.toRead.put("localhost:~# ".toByteArray())
        waitUntil("the prompt") { "localhost" in output }
        pty.die(first, sigsys)

        waitUntil("STOPPED") { s.state.value == TerminalSession.State.STOPPED }
        waitUntil("the exit line") { "exit code 159" in output }
        assertEquals(1, pty.children.size)
        assertFalse(output.toString(), "compatibility mode" in output)
    }

    @Test
    fun `stop during the first shell does not restart it`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        s.stop()
        pty.children[0].exit.complete(sigsys) // even if the death looks like the seccomp one
        Thread.sleep(300)
        assertEquals(1, pty.children.size)
        assertEquals(TerminalSession.State.STOPPED, s.state.value)
    }

    @Test
    fun `input with no shell shows one notice instead of vanishing`() {
        val s = newSession()
        s.start()
        waitUntil("first shell") { pty.children.size == 1 && s.state.value == TerminalSession.State.RUNNING }
        pty.die(pty.children[0], 1) // ordinary exit, no retry
        waitUntil("STOPPED") { s.state.value == TerminalSession.State.STOPPED }
        s.stop() // what leaving the screen does: masterFd is gone

        s.sendRawBytes("a".toByteArray())
        s.sendRawBytes("b".toByteArray())
        s.sendRawBytes(byteArrayOf(0x1b)) // toolbar Esc
        waitUntil("the notice") { "shell is not running" in output }
        Thread.sleep(100)
        assertEquals(1, Regex("shell is not running").findAll(output).count())
        assertTrue(pty.children[0].written.none { it == "a" || it == "b" })
    }

    @Test
    fun `exit notice wording`() {
        assertEquals("\r\n[Process exited: exit code 0]\r\n", TerminalSession.exitNotice(0, false))
        assertEquals("\r\n[Process exited: exit code 127]\r\n", TerminalSession.exitNotice(127, true))
        assertEquals("\r\n[Process exited: exit code 143]\r\n", TerminalSession.exitNotice(-143, false))
        assertEquals(
            "\r\n[Process exited: killed by SIGSYS, exit code 159]\r\n",
            TerminalSession.exitNotice(-159, false),
        )
        assertEquals(
            "\r\n[Process exited: killed by SIGSYS, exit code 159] The shell also failed to start in " +
                "compatibility mode (PROOT_NO_SECCOMP=1).\r\n",
            TerminalSession.exitNotice(-159, true),
        )
        assertTrue("still starting" in TerminalSession.inputDroppedNotice(TerminalSession.State.BOOTING))
        assertTrue("not running" in TerminalSession.inputDroppedNotice(TerminalSession.State.STOPPED))
    }

    /** [FIX-261115-10] Closing a terminal that is still booting leaves nothing behind. */
    @Test
    fun `a terminal closed while it boots ends the shell it was starting and stays stopped`() {
        val gate = java.util.concurrent.CountDownLatch(1)
        bootGate = gate
        val s = newSession()
        s.start()
        assertEquals(TerminalSession.State.BOOTING, s.state.value)
        s.stop()
        assertEquals(TerminalSession.State.STOPPED, s.state.value)
        gate.countDown()

        waitUntil("the abandoned start to fork and clean up") { pty.children.size == 1 && pty.children[0].fd in pty.closedFds }
        val child = pty.children[0]
        waitUntil("the abandoned shell to be signalled") { child.exit.isDone }
        assertEquals(-(128 + 15), child.exit.get())
        Thread.sleep(500) // past the start's own delays
        assertEquals("not brought back to RUNNING", TerminalSession.State.STOPPED, s.state.value)
        assertTrue("nothing typed into the dead shell", child.written.isEmpty())
        assertFalse("no banner for a closed terminal: $output", output.isNotEmpty())

        // The same terminal can be started again afterwards.
        bootGate = null
        s.start()
        waitUntil("a second shell") { pty.children.size == 2 && s.state.value == TerminalSession.State.RUNNING }
    }
}
