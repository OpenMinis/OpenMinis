package com.openminis.app.crash

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * A minimal record of an uncaught exception, written on the crashing thread
 * BEFORE ACRA runs (GH #426).
 *
 * ACRA collects its report by submitting collectors to a thread pool and
 * running `logcat` - both need a new thread or process. When a process dies
 * because it ran out of mappings or threads, that is exactly what fails: the
 * 1.15 report shows `OutOfMemoryError: pthread_create failed` thrown inside
 * ACRA's own handler, and neither the original exception nor any report
 * reached disk. This record needs no thread, no process and almost no
 * allocation: the exception, the first frames, and the process's mapping and
 * thread counts, in `logs/crash-<stamp>-early.log`. When ACRA does succeed,
 * its fuller `crash-<stamp>.log` follows; CrashFrequencyDetector counts the
 * pair once.
 */
object EarlyCrashRecord {
    const val SUFFIX = "-early.log"
    private const val MAX_FRAMES = 30
    private const val DEFAULT_MAX_MAP_COUNT = 65_530

    /** Never throws. */
    fun write(logsDir: File, thread: Thread, throwable: Throwable) {
        try {
            logsDir.mkdirs()
            val now = System.currentTimeMillis()
            val maps = countLines("/proc/self/maps")
            val threads = statusField("Threads:")
            val maxMaps = readInt("/proc/sys/vm/max_map_count")
            val sb = StringBuilder(4096)
            sb.append("=== Minis Java/Kotlin Crash (early record) ===\n")
            sb.append("Time: ").append(CrashStamp.timeLine(now)).append('\n')
            sb.append("Thread: ").append(thread.name).append('\n')
            sb.append("Resources: maps=").append(maps).append(" threads=").append(threads)
                .append(" max_map_count=").append(maxMaps ?: DEFAULT_MAX_MAP_COUNT)
                .append(if (maxMaps == null) " (default; not readable)" else "").append('\n')
            val limit = maxMaps ?: DEFAULT_MAX_MAP_COUNT
            if (maps > 0 && maps.toLong() * 100 >= limit.toLong() * 95) {
                sb.append("likely VMA exhaustion (maps=").append(maps).append(" of max_map_count ").append(limit).append(")\n")
            }
            sb.append('\n')
            var t: Throwable? = throwable
            var depth = 0
            while (t != null && depth < 5) {
                sb.append(if (depth == 0) "" else "Caused by: ").append(t.javaClass.name)
                t.message?.let { sb.append(": ").append(it.take(500)) }
                sb.append('\n')
                for (frame in t.stackTrace.take(MAX_FRAMES)) sb.append("    at ").append(frame).append('\n')
                if (t.stackTrace.size > MAX_FRAMES) sb.append("    ... ").append(t.stackTrace.size - MAX_FRAMES).append(" more\n")
                t = t.cause.takeIf { it !== t }
                depth++
            }
            FileOutputStream(File(logsDir, "crash-" + CrashStamp.file(now) + SUFFIX)).use {
                it.write(sb.toString().toByteArray())
            }
        } catch (_: Throwable) {
            // Out of memory, out of descriptors, read-only storage: nothing
            // left to try that would not risk the delegation that follows.
        }
    }

    /** True when an early record has a regular crash report within [windowMs] of it. */
    fun isCoveredBy(early: File, others: List<File>, windowMs: Long = 15_000): Boolean =
        others.any { !it.name.endsWith(SUFFIX) && kotlin.math.abs(it.lastModified() - early.lastModified()) <= windowMs }

    /** Lines in a /proc file, read through one fixed buffer. -1 when unreadable. */
    private fun countLines(path: String): Int = try {
        FileInputStream(path).use { input ->
            val buf = ByteArray(8192)
            var lines = 0
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                for (i in 0 until n) if (buf[i] == '\n'.code.toByte()) lines++
            }
            lines
        }
    } catch (_: Throwable) { -1 }

    private fun statusField(name: String): String = try {
        File("/proc/self/status").readLines().firstOrNull { it.startsWith(name) }
            ?.substringAfter(name)?.trim() ?: "?"
    } catch (_: Throwable) { "?" }

    private fun readInt(path: String): Int? = try {
        File(path).readText().trim().toIntOrNull()?.takeIf { it > 0 }
    } catch (_: Throwable) { null }
}
