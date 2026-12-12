package com.openminis.app.sandbox.offload

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/** [PAR-261117-01] The paging fields device commands share (iOS FIX-261116-13). */
@RunWith(RobolectricTestRunner::class)
class OffloadPagingTest {
    private fun describe(total: Int, offset: Int, returned: Int, limit: Int, requested: Int = limit, max: Int = 0) =
        OffloadPaging.describe(
            JSONObject(), total = total, offset = offset, returned = returned, limit = limit,
            requestedLimit = requested, maxLimit = max, command = "android-x list --q a", file = "x.json",
        )

    @Test fun `a whole number is accepted and anything else says what is`() {
        assertEquals(12, OffloadPaging.countArg("12", "--limit", 50, 0))
        assertEquals(50, OffloadPaging.countArg(null, "--limit", 50, 0))
        for (bad in listOf("12x", "+12", " 12", "1e3", "-1", "")) {
            val e = runCatching { OffloadPaging.countArg(bad, "--offset", 0, 0) }.exceptionOrNull()
            assertTrue(bad, e is OffloadPaging.BadArg && e.message!!.contains("whole number from 0"))
        }
        assertTrue(runCatching { OffloadPaging.countArg("0", "--limit", 20, 1) }.isFailure)
    }

    @Test fun `a value becomes one shell word`() {
        assertEquals("trip", OffloadPaging.shellWord("trip"))
        assertEquals("'two words'", OffloadPaging.shellWord("two words"))
        assertEquals("'it'\\''s'", OffloadPaging.shellWord("it's"))
        assertEquals("'-x'", OffloadPaging.shellWord("-x"))
        assertEquals("''", OffloadPaging.shellWord(""))
        assertEquals(" --name 'a b'", OffloadPaging.option("--name", "a b"))
        assertEquals("", OffloadPaging.option("--name", null))
    }

    @Test fun `a slice is the rows from the offset, the limit at most`() {
        val all = (0 until 10).toList()
        assertEquals(listOf(3, 4), OffloadPaging.slice(all, 3, 2))
        assertEquals(all, OffloadPaging.slice(all, 0, -1))
        assertEquals(listOf(8, 9), OffloadPaging.slice(all, 8, 5))
        assertEquals(emptyList<Int>(), OffloadPaging.slice(all, 99, 5))
        assertEquals(emptyList<Int>(), OffloadPaging.slice(all, 0, 0))
        val json = OffloadPaging.slice(JSONArray(all), 3, 2)
        assertEquals("[3,4]", json.toString())
    }

    @Test fun `rows left - truncated, where to go on, and the command to run`() {
        val d = describe(total = 130, offset = 0, returned = 50, limit = 50)
        assertEquals(130, d.getInt("total"))
        assertTrue(d.getBoolean("truncated"))
        assertEquals(50, d.getInt("next_offset"))
        val hint = d.getString("hint")
        assertTrue(hint, hint.contains("50 of 130 returned, 80 left. Next page: `android-x list --q a --limit 50 --offset 50`."))
        assertTrue(hint.contains("--compact > x.json") && hint.contains("15000"))
    }

    @Test fun `the last page and a complete answer carry no next step`() {
        val last = describe(total = 130, offset = 100, returned = 30, limit = 50)
        assertFalse(last.getBoolean("truncated"))
        assertFalse(last.has("next_offset") || last.has("hint"))
        val whole = describe(total = 3, offset = 0, returned = 3, limit = -1)
        assertFalse(whole.getBoolean("truncated"))
        assertFalse("no limit was applied", whole.has("limit"))
        assertFalse(whole.has("max_limit"))
    }

    @Test fun `a lowered limit, a zero limit and an offset past the end are said`() {
        val lowered = describe(total = 5, offset = 0, returned = 5, limit = 100, requested = 2000, max = 100)
        assertEquals(100, lowered.getInt("max_limit"))
        assertTrue(lowered.getString("hint").contains("--limit 2000 is above the maximum: it was lowered to 100."))
        val zero = describe(total = 5, offset = 0, returned = 0, limit = 0)
        assertTrue(zero.getString("hint").contains("--limit 0 returns no rows; there are 5."))
        assertFalse(zero.has("next_offset"))
        val past = describe(total = 5, offset = 9, returned = 0, limit = 50)
        assertTrue(past.getString("hint").contains("--offset 9 is past the end: there are 5."))
    }

    @Test fun `an existing hint is kept and added to`() {
        val d = OffloadPaging.describe(
            JSONObject().put("hint", "First."), total = 9, offset = 0, returned = 2, limit = 2, command = "c",
        )
        assertTrue(d.getString("hint").startsWith("First. 2 of 9 returned"))
    }

    @Test fun `the list commands use it and say so in their help`() {
        val dir = File("src/main/java/com/openminis/app/sandbox/offload")
        for (name in listOf("Contacts", "Calendar", "Photos", "Notification")) {
            val src = File(dir, "${name}OffloadHandler.kt").readText()
            assertTrue(name, src.contains("OffloadPaging.describe("))
            assertTrue("$name --offset", src.contains("\"--offset\""))
        }
        val contacts = File(dir, "ContactsOffloadHandler.kt").readText()
        assertTrue("a complete, unpaged answer keeps its array", contacts.contains("if (complete && !page.asked) return arr.toString(2)"))
        assertTrue(contacts.contains("PAGING"))
    }
}
