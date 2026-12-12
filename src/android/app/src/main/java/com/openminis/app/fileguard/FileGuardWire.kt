package com.openminis.app.fileguard

import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

// [FEAT-261121-06] What proot's delete_guard extension and the app say to
// each other (deps/proot/src/extension/delete_guard/delete_guard.c), and what
// the app tells proot it may stop asking about. Pure: tested without a socket.

/** One question from proot. */
class FileGuardWireRequest(
    val operation: Int,
    val traceePid: Int,
    val prootPid: Int,
    val isDirectory: Boolean,
    /** Creation time, seconds since 1970; 0 = the file system keeps none. */
    val birthSeconds: Long,
    val birthNanos: Int,
    /** MINIS_CHAT_SESSION_ID of the proot that asks; "" = none. */
    val session: String,
    val hostPath: String,
    /** The protocol version of the proot that asks. 2 and later understand
     *  the answer "the app removed it" (FileGuardVerdict.REMOVED). */
    val version: Int = FileGuardWire.VERSION,
) {
    val birthTime: Double?
        get() = if (birthSeconds > 1) birthSeconds.toDouble() + birthNanos / 1e9 else null
}

/** "Deletes under [prefix] need not be asked about for [ttlMs]." */
data class FileGuardHint(val prefix: String, val ttlMs: Int)

object FileGuardWire {
    const val MAGIC_REQUEST = 0x51524744 // "DGRQ"
    const val MAGIC_RESPONSE = 0x53524744 // "DGRS"
    /** The newest version this app speaks; version 1 (a proot from before
     *  the Trash) is still answered, with the three verdicts it knows. */
    const val VERSION = 2
    const val VERSION_REMOVED = 2
    private const val MAX_STRING = 8192

    class ProtocolException(message: String) : java.io.IOException(message)

    /**
     * Reads one request. Returns null when the connection was closed between
     * two requests (the proot that held it has exited); throws on anything
     * that is not a request.
     */
    fun readRequest(input: InputStream): FileGuardWireRequest? {
        val head = ByteArray(36)
        if (!readFully(input, head, eofAtStartIsNull = true)) return null
        val b = ByteBuffer.wrap(head).order(ByteOrder.LITTLE_ENDIAN)
        val magic = b.int
        val version = b.int
        if (magic != MAGIC_REQUEST) throw ProtocolException("bad magic ${Integer.toHexString(magic)}")
        if (version < 1 || version > VERSION) throw ProtocolException("unknown version $version")
        val operation = b.int
        val traceePid = b.int
        val prootPid = b.int
        val isDirectory = b.int != 0
        val birthSeconds = b.long
        val birthNanos = b.int
        val session = readString(input)
        val hostPath = readString(input)
        return FileGuardWireRequest(operation, traceePid, prootPid, isDirectory, birthSeconds, birthNanos, session, hostPath, version)
    }

    /** One write, so an answer is never seen half-sent. */
    fun writeResponse(output: OutputStream, verdict: Int, hint: FileGuardHint?) {
        output.write(encodeResponse(verdict, hint))
        output.flush()
    }

    fun encodeResponse(verdict: Int, hint: FileGuardHint?): ByteArray {
        val prefix = (hint?.prefix ?: "").toByteArray(Charsets.UTF_8)
        // proot's buffer for the prefix is 4096 bytes: a longer one is not sent.
        val usable = hint != null && prefix.size in 1..4000 && hint.ttlMs > 0
        val b = ByteBuffer.allocate(16 + if (usable) prefix.size else 0).order(ByteOrder.LITTLE_ENDIAN)
        b.putInt(MAGIC_RESPONSE)
        b.putInt(verdict)
        b.putInt(if (usable) hint!!.ttlMs else 0)
        b.putInt(if (usable) prefix.size else 0)
        if (usable) b.put(prefix)
        return b.array()
    }

    private fun readString(input: InputStream): String {
        val lenBytes = ByteArray(4)
        readFully(input, lenBytes, eofAtStartIsNull = false)
        val len = ByteBuffer.wrap(lenBytes).order(ByteOrder.LITTLE_ENDIAN).int
        if (len < 0 || len > MAX_STRING) throw ProtocolException("string of $len bytes")
        val bytes = ByteArray(len)
        if (len > 0) readFully(input, bytes, eofAtStartIsNull = false)
        return String(bytes, Charsets.UTF_8)
    }

    private fun readFully(input: InputStream, into: ByteArray, eofAtStartIsNull: Boolean): Boolean {
        var at = 0
        while (at < into.size) {
            val n = input.read(into, at, into.size - at)
            if (n < 0) {
                if (at == 0 && eofAtStartIsNull) return false
                throw EOFException("connection closed inside a request")
            }
            at += n
        }
        return true
    }
}

/**
 * What proot may stop asking about after a delete went through. Without it a
 * `rm -rf` of a large tree is one round trip per file.
 *
 * A prefix is only named when everything under it would get the same answer
 * for as long as it lasts:
 *  - an unprotected folder, for a few seconds (so that turning its
 *    protection on reaches a running shell soon);
 *  - a build directory of a workspace (node_modules, ...), for longer: what
 *    is below it is exempt whatever is decided;
 *  - a folder the user has just allowed, for one second: long enough for the
 *    rest of the `rm -rf`. proot keeps the prefix per PROCESS, not per
 *    command, so this is only said when that proot runs nothing but the
 *    command that was allowed ([allowedOnceIsPerProcess]): a pooled shell
 *    runs one command after another in one proot, and "allow once" for one
 *    of them must not let the next one through unasked.
 * Never when a protected folder lies below the prefix, and never for the
 * exemptions that are judged file by file (nothing there, git's files, a
 * file the command made itself, an empty directory). And never for an
 * allowed delete while the Trash is on ([FileGuardResult.viaTrash]): every
 * file has to come to the app, which is the one that moves it.
 */
object FileGuardHints {
    const val UNPROTECTED_TTL_MS = 3_000
    const val EXCLUDED_DIRECTORY_TTL_MS = 30_000
    const val ALLOWED_TTL_MS = 1_000
    const val SESSION_ALLOWANCE_TTL_MS = 3_000

    /**
     * [allowedOnceIsPerProcess]: the proot that asked exists for this one
     * command (a fresh-process shell), or the delete belongs to no command
     * at all (the terminal, whose answer is kept for a burst of deletes
     * anyway). False for a pooled shell: then an "allow once" is not cached.
     */
    fun hint(
        result: FileGuardResult,
        hostPath: String,
        config: FileGuardConfiguration,
        allowedOnceIsPerProcess: Boolean = true,
    ): FileGuardHint? {
        if (result.verdict != FileGuardVerdict.PROCEED && result.verdict != FileGuardVerdict.PROCEED_AFTER_WAIT) return null
        if (result.viaTrash && result.pass == FileGuardPass.ALLOWED) return null
        val placement = result.placement ?: return null
        val written = FileGuardPaths.tidy(hostPath)
        return when (result.pass) {
            FileGuardPass.UNPROTECTED -> {
                val prefix = unprotectedPrefix(written, placement, config) ?: return null
                if (protectedBelow(prefix, config)) null else FileGuardHint(prefix, UNPROTECTED_TTL_MS)
            }
            FileGuardPass.EXEMPT -> {
                val root = placement.keyRoot ?: return null
                if (!root.id.isWorkspace) return null
                val directory = FileGuardExclusions.excludedDirectoryPrefix(placement.relativePath) ?: return null
                val rootSpelling = spellingIn(written, root.spellings) ?: return null
                val prefix = "$rootSpelling/$directory"
                if (!FileGuardPaths.isInside(written, prefix) || protectedBelow(prefix, config, except = root.id)) null
                else FileGuardHint(prefix, EXCLUDED_DIRECTORY_TTL_MS)
            }
            FileGuardPass.ALLOWED -> {
                val root = placement.keyRoot ?: return null
                if (!result.bySessionAllowance && !allowedOnceIsPerProcess) return null
                val prefix = spellingIn(written, root.spellings) ?: return null
                if (protectedBelow(prefix, config, except = root.id)) null
                else FileGuardHint(prefix, if (result.bySessionAllowance) SESSION_ALLOWANCE_TTL_MS else ALLOWED_TTL_MS)
            }
            null -> null
        }
    }

    /** The folder an unprotected path lies in, in proot's spelling. */
    private fun unprotectedPrefix(written: String, placement: FileGuardPlacement, config: FileGuardConfiguration): String? {
        placement.roots.firstOrNull()?.let { root -> spellingIn(written, root.spellings)?.let { return it } }
        // Another bucket of a chat (attachments, offloads, ...): never protected.
        for (base in config.sessionsBaseSpellings) {
            if (!written.startsWith("$base/")) continue
            val parts = written.substring(base.length + 1).split("/")
            if (parts.size >= 2 && parts[0].isNotEmpty() && parts[1].isNotEmpty()) return "$base/${parts[0]}/${parts[1]}"
        }
        return null
    }

    private fun spellingIn(written: String, spellings: List<String>): String? =
        spellings.firstOrNull { FileGuardPaths.isInside(written, it) }

    /** A protected folder other than [except] is [prefix] or lies inside it. */
    private fun protectedBelow(prefix: String, config: FileGuardConfiguration, except: FileGuardRootID? = null): Boolean {
        for (root in config.roots) {
            if (!root.isProtected || root.id == except) continue
            if (root.spellings.any { FileGuardPaths.isInside(it, prefix) }) return true
        }
        if (config.workspaceProtected && except?.isWorkspace != true) {
            // Workspaces lie two levels below the base: any prefix that
            // holds the base, or a chat's folder, holds one.
            for (base in config.sessionsBaseSpellings) {
                if (FileGuardPaths.isInside(base, prefix)) return true
                if (prefix.startsWith("$base/") && prefix.substring(base.length + 1).count { it == '/' } == 0) return true
                if (FileGuardPaths.workspaceSession(prefix, base) != null) return true
            }
        }
        return false
    }
}
