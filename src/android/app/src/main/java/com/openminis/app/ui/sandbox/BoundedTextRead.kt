package com.openminis.app.ui.sandbox

import java.io.File

/**
 * [FIX-261121-02] (OpenMinis/OpenMinis#593) The start of a text file, for a
 * preview that only ever shows the start.
 *
 * The previews read the whole file and then kept its first 500 KB: a 150 MB
 * log cost 150 MB of heap to show 500 KB of it, and a larger one ended the
 * app with OutOfMemoryError. Here no more than the limit is ever read.
 */
internal object BoundedTextRead {
    class Result(val text: String, val truncated: Boolean)

    /**
     * At most [maxBytes] bytes from the start of [file], as UTF-8.
     * [Result.truncated] says the file goes on. A cut never lands inside a
     * character: an unfinished multi-byte sequence at the end is left out.
     */
    fun read(file: File, maxBytes: Int): Result {
        // Grows as it reads, so a length the file system reports wrongly
        // (0 for some virtual files) decides nothing.
        var buf = ByteArray(minOf(maxBytes.toLong(), file.length() + 1).toInt().coerceIn(1, maxOf(1, maxBytes)))
        var len = 0
        var more = false
        file.inputStream().use { input ->
            while (len < maxBytes) {
                if (len == buf.size) buf = buf.copyOf(minOf(maxBytes.toLong(), buf.size.toLong() * 2 + 8192).toInt())
                val n = input.read(buf, len, buf.size - len)
                if (n < 0) break
                len += n
            }
            // One more byte tells whether the file goes on.
            if (len >= maxBytes) more = input.read() >= 0
        }
        val end = if (more) completeUtf8Length(buf, len) else len
        return Result(String(buf, 0, end, Charsets.UTF_8), more)
    }

    /**
     * [len], or less when the bytes end part way through a UTF-8 sequence:
     * then the length up to that sequence's lead byte. Bytes that are not
     * UTF-8 at all are left alone (the decoder shows them as U+FFFD, as it
     * did before).
     */
    fun completeUtf8Length(buf: ByteArray, len: Int): Int {
        var i = len - 1
        var back = 0
        while (i >= 0 && back < 3 && (buf[i].toInt() and 0xC0) == 0x80) { i--; back++ }
        if (i < 0) return len
        val lead = buf[i].toInt() and 0xFF
        val need = when {
            lead < 0x80 -> 1
            lead shr 5 == 0b110 -> 2
            lead shr 4 == 0b1110 -> 3
            lead shr 3 == 0b11110 -> 4
            else -> return len
        }
        return if (need > len - i) i else len
    }
}
