package com.openminis.app.ui.chat

import com.openminis.app.ui.chat.FolderOfferFormat.Recent
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [FEAT-261104-02] All example titles of one request share
 * [FolderOfferFormat.AUTO_GROUP_EXAMPLE_CHAR_BUDGET] characters, handed out
 * round-robin; the first title that does not fit ends the hand-out, and group
 * names are always sent.
 */
class AutoGroupExampleBudgetTest {

    private fun t(c: Char, n: Int) = c.toString().repeat(n)

    @Test
    fun `the budget is 1000 characters`() {
        assertEquals(1000, FolderOfferFormat.AUTO_GROUP_EXAMPLE_CHAR_BUDGET)
    }

    @Test
    fun `round robin - every group's first title, then every group's second`() {
        val groups = listOf(listOf("a1", "a2", "a3"), listOf("b1"), listOf("c1", "c2"))
        // Room for exactly five 2-char titles: a1 b1 c1 a2 c2; a3 is left out.
        assertEquals(
            listOf(listOf("a1", "a2"), listOf("b1"), listOf("c1", "c2")),
            FolderOfferFormat.allocate(groups, budget = 10),
        )
        // Room for four: rank 2 of the third group goes.
        assertEquals(
            listOf(listOf("a1", "a2"), listOf("b1"), listOf("c1")),
            FolderOfferFormat.allocate(groups, budget = 8),
        )
        // Room for two: the third group gets nothing even though it has titles.
        assertEquals(
            listOf(listOf("a1"), listOf("b1"), emptyList<String>()),
            FolderOfferFormat.allocate(groups, budget = 5),
        )
    }

    @Test
    fun `an early group cannot eat the whole budget`() {
        val big = List(5) { t('a', 40) }
        val small = listOf("b1")
        val out = FolderOfferFormat.allocate(listOf(big, small), budget = 45)
        assertEquals(listOf(listOf(t('a', 40)), listOf("b1")), out)
    }

    @Test
    fun `past the budget everything after is dropped - no title is cut, no later short one jumps in`() {
        val groups = listOf(listOf(t('a', 30), t('x', 2)), listOf(t('b', 30)), listOf("c"))
        // a(30) + b(30) = 60; "c" (1) would fit in 61, so it is sent; then
        // rank 2: x(2) would make 63 > 62 -> stop.
        assertEquals(
            listOf(listOf(t('a', 30)), listOf(t('b', 30)), listOf("c")),
            FolderOfferFormat.allocate(groups, budget = 62),
        )
        // With 59 the second 30 does not fit: the hand-out ends there, and the
        // 1-char "c" behind it is NOT sent either.
        assertEquals(
            listOf(listOf(t('a', 30)), emptyList(), emptyList<String>()),
            FolderOfferFormat.allocate(groups, budget = 59),
        )
    }

    @Test
    fun `a budget used exactly to the last character keeps that title`() {
        val groups = listOf(listOf(t('a', 40)), listOf(t('b', 40)))
        assertEquals(groups, FolderOfferFormat.allocate(groups, budget = 80))
        assertEquals(listOf(listOf(t('a', 40)), emptyList<String>()), FolderOfferFormat.allocate(groups, budget = 79))
    }

    @Test
    fun `characters are code points - an emoji counts once`() {
        val e = "😀".repeat(10)
        assertEquals(listOf(listOf(e)), FolderOfferFormat.allocate(listOf(listOf(e)), budget = 10))
        assertEquals(listOf(emptyList<String>()), FolderOfferFormat.allocate(listOf(listOf(e)), budget = 9))
    }

    @Test
    fun `ten full groups at the real budget - names all sent, examples stop at 1000`() {
        // 10 groups x 5 titles x 40 chars = 2000: only the first 25 titles fit.
        val ids = (0 until 10).map { "g$it" }
        val names = ids.map { "\"$it\"" }
        val recent = ids.associateWith { id -> Recent(1, (1..5).map { r -> (id + "-" + r).padEnd(40, '.') }) }
        val (out, n) = FolderOfferFormat.lines(ids, names, recent)
        assertEquals(10, out.size)
        assertEquals(10, n)
        out.forEachIndexed { i, line -> assertEquals("\"g$i\" (e.g. ", line.substring(0, line.indexOf("(e.g. ") + 6)) }
        val sent = out.sumOf { line -> Regex("\"([^\"]{40})\"").findAll(line).count() }
        assertEquals(25, sent)
        val chars = out.sumOf { line -> Regex("\"([^\"]{40})\"").findAll(line).sumOf { it.groupValues[1].length } }
        assertEquals(1000, chars)
        // Round robin: ranks 1 and 2 everywhere, rank 3 for the first five groups.
        out.forEachIndexed { i, line ->
            val count = Regex("\"([^\"]{40})\"").findAll(line).count()
            assertEquals("group $i", if (i < 5) 3 else 2, count)
        }
    }

    @Test
    fun `an empty group is sent as its name only`() {
        val (out, n) = FolderOfferFormat.lines(listOf("e", "f"), listOf("\"Empty\"", "\"Full\""), mapOf("f" to Recent(1, listOf("x"))))
        assertEquals(listOf("\"Empty\"", "\"Full\" (e.g. \"x\")"), out)
        assertEquals(1, n)
    }

    @Test
    fun `budget zero - names only`() {
        val plain = listOf("\"A\"", "\"B\"")
        assertEquals(
            plain to 0,
            FolderOfferFormat.lines(listOf("a", "b"), plain, mapOf("a" to Recent(1, listOf("x")), "b" to Recent(1, listOf("y"))), budget = 0),
        )
    }
}
