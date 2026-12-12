package com.openminis.app.fileguard

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import com.openminis.app.logging.AppLogger
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * [FEAT-261121-06] The socket proot's delete_guard extension asks on.
 *
 * One connection per proot process, kept for that proot's life; one thread
 * per connection, which answers its questions one after another (a proot
 * asks one at a time: it stands still while it waits). The thread blocks in
 * [FileGuardCenter.evaluate] while the user is asked.
 *
 * Abstract sockets have no file permissions, so every client's uid is
 * checked: the only legitimate one is proot, which runs as this app.
 *
 * If this server cannot bind, or a connection breaks, proot refuses the
 * delete itself and says why in the command's output - a guard that cannot
 * ask never lets a protected delete through.
 */
object FileGuardServer {
    private const val TAG = "FileGuardServer"

    val socketName: String by lazy { "minis-delete-guard-${android.os.Process.myUid()}-${android.os.Process.myPid()}" }

    @Volatile private var serverSocket: LocalServerSocket? = null
    @Volatile private var disabledForTesting = false

    /** How many questions have been answered, and the time the last ones
     *  took inside the app (microseconds) - for the diagnostics RPC. */
    val answered = AtomicLong(0)
    val lastServiceMicros = AtomicLong(0)

    /** The creation time proot reported with its last question (seconds
     *  since 1970; 0 = the file system gave none). */
    val lastBirthSeconds = AtomicLong(-1)

    /** For device measurements: answer without telling proot what it may
     *  stop asking about, so every delete is one round trip. */
    @Volatile var hintsDisabledForTesting = false

    val isListening: Boolean get() = serverSocket != null

    /** Idempotent. Never throws: a failure leaves the server down, and proot
     *  then refuses protected deletes. */
    @Synchronized
    fun start() {
        if (serverSocket != null || disabledForTesting) return
        val socket = try {
            LocalServerSocket(socketName)
        } catch (e: Exception) {
            AppLogger.error(TAG, "cannot bind '$socketName': ${e.message}")
            return
        }
        // Keep the listening socket out of every process we exec (see
        // NativeOffloadServer.setCloseOnExec for why, and why only on API 30+).
        if (com.openminis.app.sandbox.canSetCloseOnExec(android.os.Build.VERSION.SDK_INT)) {
            try {
                Os.fcntlInt(socket.fileDescriptor, OsConstants.F_SETFD, OsConstants.FD_CLOEXEC)
            } catch (t: Throwable) {
                AppLogger.warning(TAG, "FD_CLOEXEC failed: ${t.javaClass.simpleName}: ${t.message}")
            }
        }
        serverSocket = socket
        thread(name = "file-guard-accept", isDaemon = true) { acceptLoop(socket) }
        AppLogger.info(TAG, "listening on '$socketName'")
    }

    /** For device tests of the failure path: takes the server down (and
     *  keeps it down) or brings it back. */
    @Synchronized
    fun setDisabledForTesting(disabled: Boolean) {
        disabledForTesting = disabled
        if (disabled) {
            val socket = serverSocket
            serverSocket = null
            runCatching { socket?.close() }
            AppLogger.warning(TAG, "server taken down for a test")
        }
    }

    private fun acceptLoop(socket: LocalServerSocket) {
        while (serverSocket === socket) {
            val client = try {
                socket.accept()
            } catch (e: Exception) {
                if (serverSocket === socket) AppLogger.warning(TAG, "accept failed: ${e.message}")
                break
            }
            // Closing a LocalServerSocket does not wake a blocked accept():
            // one more client can arrive on a server that was taken down.
            if (serverSocket !== socket) {
                runCatching { client.close() }
                break
            }
            try {
                thread(name = "file-guard-client", isDaemon = true) { serve(client) }
            } catch (t: Throwable) {
                // No thread to be had: closing makes proot refuse, and say so.
                AppLogger.error(TAG, "no thread for a guard client: ${t.javaClass.simpleName}")
                runCatching { client.close() }
            }
        }
    }

    private fun serve(client: LocalSocket) {
        try {
            val peerUid = try { client.peerCredentials.uid } catch (e: Exception) { -1 }
            if (!com.openminis.app.sandbox.PeerCheck.allowed(peerUid, android.os.Process.myUid())) {
                AppLogger.warning(TAG, "refused guard client uid=$peerUid")
                return
            }
            val input = client.inputStream
            val output = client.outputStream
            while (true) {
                val request = FileGuardWire.readRequest(input) ?: return
                val started = System.nanoTime()
                lastBirthSeconds.set(request.birthSeconds)
                val (verdict, hint) = FileGuardWiring.answer(request) { peerGone(client) }
                FileGuardWire.writeResponse(output, verdict.wire, if (hintsDisabledForTesting) null else hint)
                lastServiceMicros.set((System.nanoTime() - started) / 1000)
                answered.incrementAndGet()
            }
        } catch (e: Exception) {
            // The proot went away mid-question, or sent something else: the
            // connection is dropped, and a proot still there refuses.
            AppLogger.info(TAG, "guard connection ended: ${e.javaClass.simpleName}: ${e.message}")
        } finally {
            runCatching { client.close() }
        }
    }

    /**
     * The proot at the other end has gone (killed with its command). It sends
     * nothing while it waits for an answer, so anything readable - or a
     * hang-up - means there is nobody left to answer.
     */
    private fun peerGone(client: LocalSocket): Boolean = try {
        val fd = StructPollfd()
        fd.fd = client.fileDescriptor
        fd.events = (OsConstants.POLLIN or OsConstants.POLLHUP or OsConstants.POLLERR).toShort()
        Os.poll(arrayOf(fd), 0) > 0
    } catch (_: Exception) {
        true
    }
}
