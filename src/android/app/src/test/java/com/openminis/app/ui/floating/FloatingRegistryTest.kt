package com.openminis.app.ui.floating

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FEAT-261111-08] Registry: per-chat lists, cap, LRU, migration, unseen. */
class FloatingRegistryTest {
    @Test fun capReplacesLeastRecentlyUsed() {
        val r = FloatingRegistry<Int>()
        assertNull(r.add(1, "A", true))
        r.add(2, "A", true)
        r.add(3, "A", true)
        r.touch(1)
        assertEquals(2, r.add(4, "A", true))
        assertEquals(listOf(3, 1, 4), r.visibleIds("A"))
    }

    @Test fun otherChatsAreIndependent() {
        val r = FloatingRegistry<Int>()
        r.add(1, "A", true)
        r.add(2, "B", false)
        assertEquals(listOf(1), r.visibleIds("A"))
        assertEquals(emptyList<Int>(), r.visibleIds(null))
        assertEquals(setOf("B"), r.unseenSessionKeys)
        r.markSeen("B")
        assertTrue(r.unseenSessionKeys.isEmpty())
    }

    @Test fun migrateMergesAndTrims() {
        val r = FloatingRegistry<Int>()
        r.add(1, "real", true)
        r.add(2, "real", true)
        r.add(3, "draft", true)
        r.add(4, "draft", true)
        val evicted = r.migrate("draft", "real")
        assertEquals(listOf(1), evicted)
        assertEquals(listOf(2, 3, 4), r.visibleIds("real"))
        assertTrue(r.entries("draft").isEmpty())
    }

    @Test fun removeSessionReturnsItsItems() {
        val r = FloatingRegistry<Int>()
        r.add(1, "A", true)
        r.add(2, "A", true)
        assertEquals(listOf(1, 2), r.removeSession("A"))
        assertTrue(r.isEmpty)
    }

    @Test fun visibilityDiff() {
        val (hidden, shown) = FloatingVisibilityDiff.diff(listOf(1, 2), listOf(2, 3))
        assertEquals(listOf(1), hidden)
        assertEquals(listOf(3), shown)
    }
}
