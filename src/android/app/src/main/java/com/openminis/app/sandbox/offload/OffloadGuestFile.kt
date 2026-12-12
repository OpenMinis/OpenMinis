package com.openminis.app.sandbox.offload

import android.content.Context
import com.openminis.app.sandbox.PRootKernel
import com.openminis.app.sandbox.RootfsManager
import com.openminis.app.sandbox.SessionMounts
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

/**
 * [FEAT-261111-07] Read a small text file named by its guest (Linux) path,
 * for an offload option that takes a file instead of an inline value
 * (`minis-scheduled create --prompt-file`, ref OpenMinis/OpenMinis#514).
 *
 * Resolution follows ModelUse / Config's readLinuxPath
 * ([PRootKernel.resolveHostPath]) with three additions:
 *  - the guest path is made absolute against the shell's cwd and its `.` /
 *    `..` segments are folded in guest space, so `..` cannot climb out of
 *    the rootfs on the host side;
 *  - a per-session `/var/minis/...` path resolves against the CALLER's own
 *    session ([PRootKernel.resolveSessionHostPath]), not whichever session
 *    last booted a shell;
 *  - the canonical host file must lie inside the rootfs or one of the bind
 *    mounts, so a guest symlink to an absolute host path (the app's private
 *    files) is refused rather than followed.
 * Then: a regular file, at most [maxBytes], valid UTF-8.
 */
internal object OffloadGuestFile {

    sealed class Result {
        data class Ok(val text: String) : Result()
        data class Err(val message: String) : Result()
    }

    /** [path] as an absolute, normalised guest path; null when it is empty. */
    fun normalize(path: String, cwd: String?): String? {
        if (path.isBlank()) return null
        val joined = if (path.startsWith("/")) path else "${cwd?.ifBlank { null } ?: "/"}/$path"
        val out = ArrayDeque<String>()
        for (seg in joined.split('/')) {
            when (seg) {
                "", "." -> {}
                ".." -> out.removeLastOrNull()
                else -> out.addLast(seg)
            }
        }
        return "/" + out.joinToString("/")
    }

    fun read(context: Context, path: String, cwd: String?, sessionId: String?, maxBytes: Int): Result {
        val guest = normalize(path, cwd) ?: return Result.Err("empty path")
        val host = if (sessionId != null) {
            PRootKernel.resolveSessionHostPath(sessionId, guest, context)
        } else {
            PRootKernel.resolveHostPath(guest)
        }
        val roots = buildList {
            add(RootfsManager.getInstance(context).rootfsDir)
            PRootKernel.bindMounts.values.forEach { add(File(it)) }
            if (sessionId != null) {
                for (sub in SessionMounts.SESSION_SUBDIRS) add(File(context.filesDir, "minis-sessions/$sessionId/$sub"))
            }
        }
        return readHost(guest, host, roots, maxBytes)
    }

    /** The checks on an already-resolved host file. Pure apart from the file system, for tests. */
    internal fun readHost(guest: String, host: File?, allowedRoots: List<File>, maxBytes: Int): Result {
        if (host == null) return Result.Err("$guest: cannot be resolved inside the Linux file system")
        if (!host.exists()) return Result.Err("$guest: no such file")
        val canonical = runCatching { host.canonicalFile }.getOrNull()
            ?: return Result.Err("$guest: cannot be resolved inside the Linux file system")
        val inside = allowedRoots.any { root ->
            val r = runCatching { root.canonicalFile }.getOrNull() ?: return@any false
            canonical == r || canonical.path.startsWith(r.path + File.separator)
        }
        if (!inside) return Result.Err("$guest: resolves outside the Linux file system")
        if (!canonical.isFile) return Result.Err("$guest: not a regular file")
        val size = canonical.length()
        if (size > maxBytes) return Result.Err("$guest: $size bytes, more than the ${maxBytes / 1024} KB limit")
        // Read at most maxBytes + 1, so a file that grows after the size check
        // is still refused rather than read whole.
        val bytes = try {
            canonical.inputStream().use { it.readNBytesCompat(maxBytes + 1) }
        } catch (e: Exception) {
            return Result.Err("$guest: cannot be read (${e.message})")
        }
        if (bytes.size > maxBytes) return Result.Err("$guest: more than the ${maxBytes / 1024} KB limit")
        val text = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (_: CharacterCodingException) {
            return Result.Err("$guest: not valid UTF-8 text")
        }
        return Result.Ok(text.removePrefix("﻿"))
    }

    private fun java.io.InputStream.readNBytesCompat(n: Int): ByteArray {
        val buf = java.io.ByteArrayOutputStream()
        val chunk = ByteArray(8192)
        var left = n
        while (left > 0) {
            val r = read(chunk, 0, minOf(chunk.size, left))
            if (r < 0) break
            buf.write(chunk, 0, r)
            left -= r
        }
        return buf.toByteArray()
    }
}
