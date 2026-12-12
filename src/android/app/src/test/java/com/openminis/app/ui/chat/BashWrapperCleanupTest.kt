package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.zip.GZIPInputStream

/**
 * [FIX-261121-05] (found while verifying OpenMinis/OpenMinis#593) The bash
 * wrapper removes its temp script with busybox by absolute path. A `rm` found
 * through PATH can be a wrapper that deletes nothing: on a test Pixel 4a a
 * leftover mock in /usr/local/sbin answered every `rm` with exit 0.
 */
class BashWrapperCleanupTest {

    private val wrapper: String by lazy {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val start = vm.indexOf("private fun wrapForBash(script: String): String {")
        assertTrue("wrapForBash not found", start >= 0)
        vm.substring(start, vm.indexOf("\n    }", start))
    }

    @Test
    fun `the temp script is removed with busybox by absolute path`() {
        assertTrue(wrapper.contains("""/bin/busybox rm -f /tmp/.minis-exec-\${'$'}\${'$'}.sh; exit \${'$'}rc )"""))
    }

    @Test
    fun `no rm in the wrapper is looked up in PATH`() {
        val bare = Regex("""(?<!/bin/busybox )\brm -""").findAll(wrapper).map { it.value }.toList()
        assertEquals(emptyList<String>(), bare)
    }

    @Test
    fun `the script is still written, run and its exit code kept`() {
        assertTrue(wrapper.contains("""base64 -d > /tmp/.minis-exec-\${'$'}\${'$'}.sh && """))
        assertTrue(wrapper.contains("""bash /tmp/.minis-exec-\${'$'}\${'$'}.sh; rc=\${'$'}?; """))
        assertTrue("the wrapper must stay a subshell", wrapper.contains("return \"( command -v bash"))
    }

    @Test
    fun `the bundled rootfs has busybox at that path and sh is a link to it`() {
        val tar = generateSequence(File("").absoluteFile) { it.parentFile }
            .flatMap { sequenceOf(File(it, "src/main/assets"), File(it, "app/src/main/assets"), File(it, "src/android/app/src/main/assets")) }
            .map { File(it, "alpine-minirootfs.tar.gz") }
            .firstOrNull { it.isFile }
        assertTrue("alpine-minirootfs.tar.gz not found", tar != null)
        val entries = HashMap<String, Pair<Char, String>>()
        GZIPInputStream(tar!!.inputStream().buffered()).use { input ->
            val header = ByteArray(512)
            while (true) {
                if (!readFully(input, header)) break
                if (header.all { it == 0.toByte() }) break
                val name = cString(header, 0, 100).removePrefix("./")
                val size = cString(header, 124, 12).trim().ifEmpty { "0" }.toLong(8)
                entries[name] = Pair(header[156].toInt().toChar(), cString(header, 157, 100))
                var skip = (size + 511) / 512 * 512
                while (skip > 0) {
                    val n = input.skip(skip)
                    if (n <= 0) { if (input.read() < 0) break; skip -= 1 } else skip -= n
                }
            }
        }
        val busybox = entries["bin/busybox"]
        assertTrue("bin/busybox is a regular file", busybox != null && (busybox.first == '0' || busybox.first == '\u0000'))
        assertEquals("/bin/busybox", entries["bin/sh"]?.second)
        assertEquals("/bin/busybox", entries["bin/rm"]?.second)
    }

    private fun readFully(input: java.io.InputStream, buf: ByteArray): Boolean {
        var off = 0
        while (off < buf.size) {
            val n = input.read(buf, off, buf.size - off)
            if (n < 0) return false
            off += n
        }
        return true
    }

    private fun cString(buf: ByteArray, off: Int, len: Int): String {
        var end = off
        while (end < off + len && buf[end] != 0.toByte()) end++
        return String(buf, off, end - off, Charsets.US_ASCII)
    }
}
