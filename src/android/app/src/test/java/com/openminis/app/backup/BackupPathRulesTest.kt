package com.openminis.app.backup

import com.openminis.app.backup.BackupPathRules.LineRejection
import com.openminis.app.backup.BackupPathRules.Rejection
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * [PAR-261101-06] What a package's own index may say. Ports of iOS 4a3e36c19
 * (paths checked as text first, refusals say why), 8579c8c4e (an index line is
 * never dropped uncounted) and 1c30c6854 (a skill's script stays executable).
 */
class BackupPathRulesTest {

    private lateinit var tmp: File

    @Before fun setUp() { tmp = File.createTempFile("minisbak-rules", "").apply { delete(); mkdirs() } }
    @After fun tearDown() { tmp.deleteRecursively() }

    @Test
    fun `paths any Minis writes pass`() {
        for (p in listOf(
            "skills/a/SKILL.md", "chats/s1/workspace/报告 🙂.md", "skills/a/.hidden", "a/./b",
            "skills/a/c:notes.md", "skills/foo..bar", "a\\b",
        )) assertNull(p, BackupPathRules.lexical(p))
    }

    @Test
    fun `unsafe paths are refused with their reason`() {
        val cases = mapOf(
            "" to Rejection.EMPTY,
            "." to Rejection.EMPTY,
            "../x" to Rejection.PARENT,
            "skills/a/../../x" to Rejection.PARENT,
            "skills\\..\\x" to Rejection.PARENT,
            "/etc/passwd" to Rejection.ABSOLUTE,
            "\\x" to Rejection.ABSOLUTE,
            "C:\\x" to Rejection.DRIVE_PREFIX,
            "c:/x" to Rejection.DRIVE_PREFIX,
            "//server/share" to Rejection.DRIVE_PREFIX,
            "\\\\server\\share" to Rejection.DRIVE_PREFIX,
            "a//b" to Rejection.EMPTY_SEGMENT,
            "a/" to Rejection.EMPTY_SEGMENT,
            "a/" + "x".repeat(256) to Rejection.TOO_LONG,
            "a/" + "汉".repeat(86) to Rejection.TOO_LONG,
            List(300) { "abcd" }.joinToString("/") to Rejection.TOO_LONG,
        )
        for ((path, reason) in cases) assertEquals(path.take(40), reason, BackupPathRules.lexical(path))
        assertNull("255 bytes is the limit", BackupPathRules.lexical("a/" + "x".repeat(255)))
    }

    @Test
    fun `an index line is an entry or a counted refusal`() {
        val d = BackupPathRules.decodeLines(sequenceOf(
            """{"path":"skills/a/empty.txt","category":"skills","sha256":"e3"}""", // no size: Android leaves it out
            "",
            """{"path":"skills/a/dir","category":"skills","isDirectory":true}""",
            "not json",
            """{"category":"skills"}""",
            """{"path":"x"}""",
            """{"path":"","category":"skills"}""",
            """{"path":"x","category":"skills","size":"big"}""",
            """{"path":"skills/a/run.sh","category":"skills","sha256":"ab","mode":493,"futureField":1}""",
        ))
        assertEquals(listOf("skills/a/empty.txt", "skills/a/dir", "skills/a/run.sh"), d.entries.map { it.path })
        assertEquals(0L, d.entries[0].size)
        assertEquals(493, d.entries[2].mode)
        assertEquals(
            listOf(
                4 to LineRejection.NOT_JSON, 5 to LineRejection.NO_PATH, 6 to LineRejection.NO_CATEGORY,
                7 to LineRejection.NO_PATH, 8 to LineRejection.BAD_FIELD,
            ),
            d.rejected,
        )
        assertTrue(BackupPathRules.summary(d.rejected).contains("no path: 2"))
    }

    @Test
    fun `mode round trips through the bits`() {
        val f = File(tmp, "run.sh").apply { writeText("#!/bin/sh\n") }
        assertTrue(BackupPathRules.applyMode(f, 0b111_101_101))
        assertEquals(0b111_101_101, BackupPathRules.readMode(f))
        assertEquals(setOf("rwxr-xr-x"), setOf(java.nio.file.attribute.PosixFilePermissions.toString(Files.getPosixFilePermissions(f.toPath()))))
        assertTrue(BackupPathRules.applyMode(f, 0b110_100_100))
        assertEquals(0b110_100_100, BackupPathRules.readMode(f))
    }

    @Test
    fun `only a shebang gets the fallback`() {
        assertEquals(0b111_101_101, BackupPathRules.shebangMode(File(tmp, "a").apply { writeText("#!/bin/sh") }))
        assertNull(BackupPathRules.shebangMode(File(tmp, "b").apply { writeText("text") }))
        assertNull(BackupPathRules.shebangMode(File(tmp, "c").apply { writeText("") }))
        assertNull(BackupPathRules.shebangMode(File(tmp, "missing")))
    }

    @Test
    fun `a skill's mode goes into the index, nothing else's does`() {
        val src = com.openminis.app.ProductionSources.read("backup/BackupFileTreeExporter.kt")
        assertTrue(src.contains("if (category == BackupCategory.SKILLS) BackupPathRules.readMode(file) else null"))
    }
}
