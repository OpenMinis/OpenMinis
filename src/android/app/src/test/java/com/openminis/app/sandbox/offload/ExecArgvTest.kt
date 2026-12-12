package com.openminis.app.sandbox.offload

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [FIX-261111-01] `android-shizuku-cli exec` argv -> `sh -c` string
 * (ref OpenMinis/OpenMinis#515). See [ExecArgv].
 */
class ExecArgvTest {

    private fun cmd(vararg argv: String) = ExecArgv.parse(argv.toList()).command

    @Test fun `a quoted argument stays one word`() {
        assertEquals("sh -c 'a b'", cmd("sh", "-c", "a b"))
        assertEquals("sh -c 'pm list packages | grep google'", cmd("sh", "-c", "pm list packages | grep google"))
    }

    @Test fun `a quote inside a word is escaped`() {
        assertEquals("echo 'it'\\''s'", cmd("echo", "it's"))
        assertEquals("echo '\"x\"'", cmd("echo", "\"x\""))
    }

    @Test fun `a single token runs verbatim, pipes included`() {
        assertEquals("logcat -d -t 200 | grep MyTag", cmd("logcat -d -t 200 | grep MyTag"))
        assertEquals("settings get global airplane_mode_on", cmd("settings get global airplane_mode_on"))
    }

    @Test fun `bare metacharacters keep their shell meaning`() {
        assertEquals("ls | wc", cmd("ls", "|", "wc"))
        assertEquals("echo \$HOME > /sdcard/x", cmd("echo", "\$HOME", ">", "/sdcard/x"))
    }

    @Test fun `plain words join exactly as before`() {
        val argv = listOf("pm", "list", "packages", "-f")
        assertEquals(argv.joinToString(" "), ExecArgv.parse(argv).command)
    }

    @Test fun `a leading timeout is read and kept out of the command`() {
        val p = ExecArgv.parse(listOf("--timeout-ms", "5000", "dumpsys", "battery"))
        assertEquals("dumpsys battery", p.command)
        assertEquals(5000L, p.timeoutMs)
        val q = ExecArgv.parse(listOf("--timeout-ms=7000", "dumpsys", "battery"))
        assertEquals("dumpsys battery", q.command)
        assertEquals(7000L, q.timeoutMs)
    }

    @Test fun `a bad timeout is an error, not a command`() {
        val p = ExecArgv.parse(listOf("--timeout-ms", "soon", "dumpsys"))
        assertNotNull(p.error)
        assertNull(p.command)
        assertNotNull(ExecArgv.parse(listOf("--timeout-ms")).error)
        assertNotNull(ExecArgv.parse(listOf("--timeout-ms=x", "ls")).error)
    }

    @Test fun `leading output flags are stripped`() {
        assertEquals("dumpsys battery", cmd("-q", "--compact", "dumpsys", "battery"))
        assertEquals("dumpsys battery", cmd("--quiet", "dumpsys", "battery"))
    }

    @Test fun `the command's own -q is kept`() {
        assertEquals("grep -q foo /x", cmd("grep", "-q", "foo", "/x"))
        // Trailing options are part of the command, unchanged from before.
        assertEquals("dumpsys battery --compact -q", cmd("dumpsys", "battery", "--compact", "-q"))
        assertEquals("ls --timeout-ms 5", cmd("ls", "--timeout-ms", "5"))
        assertNull(ExecArgv.parse(listOf("ls", "--timeout-ms", "5")).timeoutMs)
    }

    @Test fun `double dash ends the options`() {
        assertEquals("-q", cmd("--", "-q"))
        assertEquals("--timeout-ms 5 ls", cmd("--compact", "--", "--timeout-ms", "5", "ls"))
        // Only the first `--` is ours.
        assertEquals("ls -- x", cmd("--", "ls", "--", "x"))
    }

    @Test fun `nothing left after the options`() {
        assertNull(cmd("--timeout-ms", "5000"))
        assertNull(cmd("-q", "--"))
        assertNull(ExecArgv.parse(listOf("--compact")).error)
    }
}
