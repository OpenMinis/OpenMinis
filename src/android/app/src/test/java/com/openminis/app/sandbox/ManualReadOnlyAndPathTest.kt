package com.openminis.app.sandbox

import com.openminis.app.ProductionSources
import com.openminis.app.data.repository.EnvVarRepository
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/**
 * [DOC-261106-05]
 *  - /var/minis/docs is read-only inside PRoot: every launcher hands PRoot
 *    PROOT_READONLY_PATHS (the readonly_paths extension in deps/proot), last,
 *    so no user or per-call variable can clear it.
 *  - Quote characters never break PATH: minis.sh strips them from PATH,
 *    and a `*PATH` variable from Settings loses one pair of wrapping quotes.
 */
class ManualReadOnlyAndPathTest {

    @Test
    fun `the read-only paths name the manual's host directory, as bound and canonical`() {
        val files = Files.createTempDirectory("files").toFile()
        try {
            val paths = MinisManual.readOnlyHostPaths(files)
            assertEquals(File(files, "minis-global/docs").absolutePath, paths.first())
            assertTrue(paths.contains(File(files, "minis-global/docs").canonicalPath))
            assertEquals(paths.distinct(), paths)
        } finally {
            files.deleteRecursively()
        }
    }

    @Test
    fun `the guard overrides a user variable of the same name`() {
        val files = Files.createTempDirectory("files").toFile()
        try {
            MinisManual.configureReadOnly(files)
            val env = mutableMapOf(MinisManual.PROOT_READONLY_ENV to "")
            MinisManual.applyReadOnlyEnv(env)
            assertEquals(MinisManual.readOnlyHostPaths(files).joinToString(":"), env[MinisManual.PROOT_READONLY_ENV])
        } finally {
            files.deleteRecursively()
        }
    }

    @Test
    fun `every PRoot launcher applies the guard after the user's variables`() {
        // PersistentShell / FreshProcessShell / ShellExecutor / TerminalSession
        // each build their own environment; one that forgets the guard gives
        // that path a writable manual again.
        for (rel in listOf("sandbox/PersistentShell.kt", "sandbox/FreshProcessShell.kt",
            "sandbox/ShellExecutor.kt", "sandbox/TerminalSession.kt")) {
            val src = ProductionSources.read(rel)
            val guard = src.indexOf("MinisManual.applyReadOnlyEnv(")
            assertTrue("$rel does not apply the manual's read-only guard", guard >= 0)
            val userVars = listOf("for ((k, v) in envVars)", "for ((key, value) in environment)", "allAsDict()",
                "for ((key, value) in PRootKernel.customEnvironment)")
                .map { src.lastIndexOf(it) }.filter { it >= 0 }
            assertTrue("$rel: guard comes before other variables", userVars.all { it < guard })
        }
    }

    @Test
    fun `a search-path variable loses one pair of wrapping quotes`() {
        assertEquals("/opt/x/bin:/usr/bin", EnvVarRepository.injectedValue("PATH", "\"/opt/x/bin:/usr/bin\""))
        assertEquals("/a:/b", EnvVarRepository.injectedValue("LD_LIBRARY_PATH", "'/a:/b'"))
        assertEquals("/a", EnvVarRepository.injectedValue("PythonPath", " \"/a\" "))
        assertEquals("unbalanced stays", "\"/a:/b", EnvVarRepository.injectedValue("PATH", "\"/a:/b"))
        assertEquals("plain stays", "/a:/b", EnvVarRepository.injectedValue("PATH", "/a:/b"))
    }

    @Test
    fun `other variables keep their quotes`() {
        assertEquals("\"quoted\"", EnvVarRepository.injectedValue("GREETING", "\"quoted\""))
        assertEquals("'x'", EnvVarRepository.injectedValue("API_KEY", "'x'"))
    }

    @Test
    fun `minis_sh removes quote characters from PATH`() {
        val sh = File("/bin/sh")
        assumeTrue("needs a POSIX sh", sh.canExecute())
        val script = File(ProductionSources.mainRoot()!!.parentFile.parentFile.parentFile.parentFile,
            "assets/default_mount/etc/profile.d/minis.sh")
        assertTrue(script.path, script.isFile)

        fun pathAfterSourcing(path: String): String {
            val p = ProcessBuilder(sh.path, "-c", ". \"$1\" >/dev/null 2>&1; printf '%s' \"\$PATH\"", "sh", script.path)
                .apply { environment().clear(); environment()["PATH"] = path; environment()["HOME"] = "/tmp" }
                .start()
            p.waitFor(10, TimeUnit.SECONDS)
            return p.inputStream.readBytes().toString(Charsets.UTF_8)
        }

        // What /etc/profile.d/android-sdk.sh's `export PATH=\"$JAVA_HOME/bin:$PATH\"` produced.
        assertEquals("/usr/lib/jvm/java-17-openjdk/bin:/usr/bin:/bin",
            pathAfterSourcing("\"/usr/lib/jvm/java-17-openjdk/bin:/usr/bin:/bin\""))
        assertEquals("/a:/b", pathAfterSourcing("'/a':/b"))
        assertEquals("unchanged without quotes", "/usr/bin:/bin", pathAfterSourcing("/usr/bin:/bin"))
    }
}
