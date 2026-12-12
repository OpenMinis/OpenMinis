package com.openminis.app.tools

import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Test

/**
 * [FIX-261124-04] Measures what parallel file_edit / file_write calls on one
 * file do, through the same entry points the tools use (runEdit / write on
 * FileToolIO's pool). Prints numbers only; FileToolParallelEditTest holds
 * the assertions. Rounds come from the MINIS_MEASURE_ROUNDS environment variable (default 20).
 */
class FileEditParallelMeasureTest {

    private val rounds = (System.getenv("MINIS_MEASURE_ROUNDS") ?: "20").toInt()

    private fun line(i: Int) = "row-%03d=old\n".format(i)

    @Test fun `measure parallel edits of different lines`() {
        val dir = Files.createTempDirectory("TEST-ZZ-measure").toFile()
        try {
            for (n in listOf(2, 5, 20, 100)) {
                var calls = 0; var ok = 0; var landed = 0; var notFound = 0; var other = 0
                val callers = Executors.newFixedThreadPool(n)
                repeat(rounds) { r ->
                    val f = File(dir, "f-$n-$r.txt")
                    f.writeText((0 until n).joinToString("") { line(it) })
                    val start = CountDownLatch(1)
                    val futures: List<Future<ToolExecutionResult>> = (0 until n).map { i ->
                        callers.submit<ToolExecutionResult> {
                            start.await()
                            FileEditTool.runEdit(f, f.path, line(i), line(i).replace("old", "NEW"), false, "t")
                        }
                    }
                    start.countDown()
                    val results = futures.map { it.get(60, TimeUnit.SECONDS) }
                    calls += n
                    ok += results.count { it.success }
                    notFound += results.count { !it.success && it.output.contains("not found") }
                    other += results.count { !it.success && !it.output.contains("not found") }
                    val text = f.readText()
                    landed += (0 until n).count { text.contains(line(it).replace("old", "NEW")) }
                }
                callers.shutdown()
                println("MEASURE N=$n calls=$calls reportedSuccess=$ok inFile=$landed notFound=$notFound otherErrors=$other")
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test fun `measure a reader against a writer`() {
        val dir = Files.createTempDirectory("TEST-ZZ-measure").toFile()
        try {
            for ((label, size) in listOf("64B" to 64, "64KB" to 64 * 1024, "2MB" to 2 * 1024 * 1024)) {
                val f = File(dir, "r-$label.txt")
                val content = "x".repeat(size)
                f.writeText(content)
                val stop = AtomicBoolean(false)
                val writes = AtomicInteger()
                val writer = Thread {
                    while (!stop.get()) {
                        FileWriteTool.write(f, f.path, content, append = false, createDirs = false)
                        writes.incrementAndGet()
                    }
                }
                writer.start()
                var reads = 0; var short = 0; var empty = 0
                val until = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(1500)
                while (System.nanoTime() < until) {
                    val got = try { f.readBytes().size } catch (_: Exception) { -1 }
                    reads++
                    if (got == 0) empty++
                    if (got != size) short++
                }
                stop.set(true); writer.join()
                println("MEASURE reader $label reads=$reads short=$short empty=$empty writes=${writes.get()}")
            }
        } finally {
            dir.deleteRecursively()
        }
    }
}
