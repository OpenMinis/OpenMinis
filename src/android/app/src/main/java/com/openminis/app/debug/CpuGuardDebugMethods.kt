package com.openminis.app.debug

import android.content.Context
import com.openminis.app.diagnostics.CpuGuard
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.File

/**
 * [FEAT-261120-01] Debug builds only: something for the CPU guard to find, and
 * something it must leave alone, so both can be checked on a device without
 * shipping a real endless loop.
 *
 * - `spin`: one pool thread at 100% inside one function, allocating as the
 *   Markdown loop of #588 did, with no I/O. The guard should record it.
 * - `work`: one pool thread at 100% doing real work - it writes and reads a
 *   scratch file all the time. The guard should say nothing.
 * Both end by themselves after `seconds` (at most 900), or on `stop`.
 */
internal object CpuGuardDebugMethods {
    private const val MAX_SECONDS = 900
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var jobs = ArrayList<Job>()
    @Volatile private var stopAt = 0L

    fun run(context: Context, params: JSONObject): JSONObject {
        when (val op = params.optString("op", "status")) {
            "spin", "work", "spinlog", "spinlight", "hash", "smallwrites" -> {
                val seconds = params.optInt("seconds", 120).coerceIn(1, MAX_SECONDS)
                stopAt = System.currentTimeMillis() + seconds * 1000L
                val scratch = File(context.cacheDir, "cpu-guard-selftest-${System.nanoTime()}.bin")
                jobs += scope.launch {
                    when (op) {
                        "spin" -> spinInPlace()
                        "spinlog" -> spinWithLogLine()
                        "spinlight" -> spinWithRareLog()
                        "hash" -> hashLargeFile(scratch)
                        "smallwrites" -> writeSmallRecords(scratch)
                        else -> workWithIo(scratch)
                    }
                }
            }
            "stop" -> {
                stopAt = 0L
                jobs.forEach { it.cancel() }
                jobs = ArrayList()
            }
            "markRead" -> CpuGuard.markRead(context)
            // The one-record-an-hour limit would make a second device check wait an hour.
            "resetLimit" -> CpuGuard.forgetLastRecordForSelfTest(context)
            "status" -> Unit
            else -> throw IllegalArgumentException("op must be spin | spinlog | spinlight | work | hash | smallwrites | stop | markRead | resetLimit | status")
        }
        return JSONObject()
            .put("running", jobs.count { it.isActive })
            .put("secondsLeft", ((stopAt - System.currentTimeMillis()) / 1000).coerceAtLeast(0))
            .put("unreadRecord", CpuGuard.unreadRecord(context) ?: JSONObject.NULL)
            .put("tasksRunning", org.json.JSONArray(CpuGuard.busyReasons()))
            .put("poolThreads", CpuGuard.streaks().size)
            .put("lastTick", org.json.JSONArray(CpuGuard.lastTick()))
            .put("streaks", JSONObject(CpuGuard.streaks().filterValues { it > 0 }.mapKeys { it.key.toString() }))
    }

    /** No suspension point and no I/O, on purpose; ends at [stopAt]. */
    private fun spinInPlace() {
        var sink = 0
        while (System.currentTimeMillis() < stopAt) {
            val lines = ArrayList<String>()
            lines.add("#tag")
            sink += lines.joinToString("\n").length
        }
        if (sink == -1) println(sink)
    }

    /** [FEAT-261120-03] The loop of #588 with a log line on every pass: very many tiny writes. */
    private fun spinWithLogLine() {
        var pass = 0L
        while (System.currentTimeMillis() < stopAt) {
            val lines = ArrayList<String>()
            lines.add("#tag")
            android.util.Log.d("CpuGuardSelfTest", "retrying parse, pass ${pass++} " + lines.joinToString("\n").length)
        }
    }

    /** [FEAT-261120-03] The same loop with a log line now and then: a little I/O. */
    private fun spinWithRareLog() {
        var pass = 0L
        var nextLog = 0L
        while (System.currentTimeMillis() < stopAt) {
            val lines = ArrayList<String>()
            lines.add("#tag")
            pass += lines.joinToString("\n").length
            val now = System.currentTimeMillis()
            if (now >= nextLog) {
                nextLog = now + 1_000
                android.util.Log.d("CpuGuardSelfTest", "still trying, pass $pass")
            }
        }
    }

    /** [FEAT-261120-03] Real work: SHA-256 over a 64 MB file, again and again (what a backup's integrity pass does). */
    private fun hashLargeFile(scratch: File) {
        try {
            scratch.outputStream().use { out -> val block = ByteArray(1 shl 20) { it.toByte() }; repeat(64) { out.write(block) } }
            val buffer = ByteArray(8 * 1024)
            while (System.currentTimeMillis() < stopAt) {
                val digest = java.security.MessageDigest.getInstance("SHA-256")
                scratch.inputStream().use { input ->
                    while (true) {
                        val n = input.read(buffer)
                        if (n <= 0) break
                        digest.update(buffer, 0, n)
                    }
                }
                digest.digest()
            }
        } finally {
            scratch.delete()
        }
    }

    /**
     * [FEAT-261120-03] Real work of the awkward kind: a file written as very
     * many small unbuffered records (an export line by line). Small calls as
     * a log line, but it is data going to a file.
     */
    private fun writeSmallRecords(scratch: File) {
        try {
            while (System.currentTimeMillis() < stopAt) {
                scratch.outputStream().use { out ->
                    val record = "{\"id\":123456,\"role\":\"assistant\",\"text\":\"line\"}\n".toByteArray()
                    repeat(20_000) { out.write(record) }
                }
            }
        } finally {
            scratch.delete()
        }
    }

    /** As busy, but it is work: a file written and read back, block after block. */
    private fun workWithIo(scratch: File) {
        val block = ByteArray(64 * 1024) { it.toByte() }
        try {
            while (System.currentTimeMillis() < stopAt) {
                scratch.outputStream().use { out -> repeat(16) { out.write(block) } }
                scratch.inputStream().use { input -> while (input.read(block) > 0) Unit }
            }
        } finally {
            scratch.delete()
        }
    }
}
