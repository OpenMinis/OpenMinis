package com.openminis.app.util

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [FIX-261104-06] ReusedRegex must answer exactly what the same Regex answers,
 * while making one Matcher per thread instead of one per call.
 */
class ReusedRegexTest {

    private val patterns = listOf(
        "^[-*+]\\s+.*", "^\\d+[.)\\s]+", "^(\\d+)", "^!\\[(.*)\\]\\((.*)\\)", "(a)?(b)", "x",
    )
    private val inputs = listOf(
        "", "- a", "-a", "12) x", "3. y", "123", "![alt](u)", "![](u) z", "b", "ab", "zzz x zz x",
        "x".repeat(5000),
    )

    @Test
    fun sameAnswersAsRegex() {
        for (p in patterns) {
            val r = Regex(p)
            val reused = ReusedRegex(p)
            for (s in inputs) {
                assertEquals("$p matches '$s'", r.matches(s), reused.matches(s))
                assertEquals("$p contains '$s'", r.containsMatchIn(s), reused.containsMatchIn(s))
                assertEquals("$p find '$s'", r.find(s)?.groupValues, reused.findGroups(s))
                assertEquals("$p replaceFirst '$s'", s.replaceFirst(r, ""), reused.removeFirst(s))
            }
        }
    }

    @Test
    fun oneMatcherPerThread() {
        val reused = ReusedRegex("^[-*+]\\s+.*")
        reused.matches("- warm")
        val before = ReusedRegex.matchersCreated.get()
        repeat(10_000) { reused.matches("- line $it"); reused.removeFirst("* x$it") }
        assertEquals(before, ReusedRegex.matchersCreated.get())

        val t = Thread { reused.matches("- other thread") }
        t.start(); t.join()
        assertEquals(before + 1, ReusedRegex.matchersCreated.get())
    }
}
