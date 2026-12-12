package com.openminis.app.ui.floating

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** [FEAT-261111-08] Ownership, visibility, cap and replacement, draft migration. */
class FloatingStoreTest {
    private class Fake(val tag: String, val same: String = tag) : FloatingContent() {
        override val kind = FloatingKind.WEB
        override val title = tag
        var resumed = 0
        var suspended = 0
        var closed = 0
        override fun isSameItem(other: FloatingContent) = other is Fake && other.same == same
        override fun resume() { resumed++ }
        override fun suspend() { suspended++ }
        override fun close() { closed++ }
        var requestedAgain = 0
        override fun sourceRequestedAgain() { requestedAgain++ }
        @androidx.compose.runtime.Composable
        override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {}
    }

    private val aliases = HashMap<String, String>()

    @Before fun setUp() {
        FloatingStore.resetForTest()
        FloatingStore.keyResolver = { aliases[it] ?: it }
        FloatingStore.post = { it() }
    }

    @After fun tearDown() { FloatingStore.resetForTest() }

    @Test fun showsOnlyInOwningChat() {
        val a = Fake("a")
        FloatingStore.chatAppeared("A")
        FloatingStore.open(a, "A")
        assertEquals(1, FloatingStore.visibleItems.size)
        assertEquals(1, a.resumed)
        FloatingStore.chatDisappeared("A")
        FloatingStore.chatAppeared("B")
        assertTrue(FloatingStore.visibleItems.isEmpty())
        assertEquals(1, a.suspended)
        assertEquals(0, a.closed)
        FloatingStore.chatAppeared("A")
        assertEquals(listOf(a), FloatingStore.visibleItems.map { it.content })
    }

    @Test fun listShowsNothing() {
        FloatingStore.chatAppeared("A")
        FloatingStore.open(Fake("a"), "A")
        FloatingStore.chatDisappeared("A")
        assertNull(FloatingStore.activeKey)
        assertTrue(FloatingStore.visibleItems.isEmpty())
    }

    @Test fun disappearOfAnOlderPageKeepsTheNewOne() {
        FloatingStore.chatAppeared("B")
        FloatingStore.chatDisappeared("A")
        assertEquals("B", FloatingStore.activeKey)
    }

    @Test fun backgroundChatRegistersUnseenThenSeen() {
        FloatingStore.chatAppeared("A")
        val bg = Fake("bg")
        FloatingStore.open(bg, "B")
        assertEquals(setOf("B"), FloatingStore.unseenKeys.value)
        assertTrue(FloatingStore.visibleItems.isEmpty())
        assertEquals(0, bg.resumed)
        FloatingStore.chatAppeared("B")
        assertTrue(FloatingStore.unseenKeys.value.isEmpty())
        assertEquals(1, bg.resumed)
    }

    @Test fun capOfThreeReplacesLeastRecentlyUsed() {
        FloatingStore.chatAppeared("A")
        val items = List(3) { Fake("i$it") }
        val ids = items.map { FloatingStore.open(it, "A")!! }
        FloatingStore.touch(ids[0])
        val fourth = Fake("i3")
        FloatingStore.open(fourth, "A")
        assertEquals(1, items[1].closed)
        assertEquals(0, items[0].closed)
        assertEquals(3, FloatingStore.visibleItems.size)
        assertTrue(FloatingStore.visibleItems.any { it.content === fourth })
    }

    @Test fun deleteDestroysTheChatsItems() {
        val a = Fake("a")
        FloatingStore.open(a, "A")
        FloatingStore.destroySession("A", "deleted")
        assertEquals(1, a.closed)
        assertEquals(0, FloatingStore.count("A"))
    }

    @Test fun draftMigratesToRealId() {
        FloatingStore.chatAppeared("__new__1")
        val a = Fake("a")
        FloatingStore.open(a, "__new__1")
        aliases["__new__1"] = "real"
        FloatingStore.chatKeyChanged("__new__1", "real")
        assertEquals("real", FloatingStore.activeKey)
        assertEquals(1, FloatingStore.count("real"))
        // The page still renders with the draft route: it resolves to the same chat.
        assertEquals(1, FloatingStore.count("__new__1"))
        assertEquals(1, FloatingStore.visibleItems.size)
        assertEquals(0, a.closed)
    }

    @Test fun switchOffClosesEverything() {
        val a = Fake("a")
        val b = Fake("b")
        FloatingStore.open(a, "A")
        FloatingStore.open(b, "B")
        FloatingStore.updateEnabled(false)
        assertEquals(1, a.closed)
        assertEquals(1, b.closed)
        assertNull(FloatingStore.open(Fake("c"), "A"))
        assertFalse(FloatingStore.canFloatInActiveChat)
        FloatingStore.updateEnabled(true)
    }

    @Test fun expandHidesIconsAndFloatingTheSameItemGoesBack() {
        FloatingStore.chatAppeared("A")
        val first = Fake("x")
        val other = Fake("y")
        FloatingStore.open(first, "A")
        FloatingStore.open(other, "A")
        val item = FloatingStore.visibleItems.first { it.content === first }
        FloatingStore.expand(item)
        assertEquals(FloatingMode.PRESENTED, item.mode)
        assertTrue(FloatingStore.iconsOnScreen.isEmpty())
        // The reopened preview's own Float action builds a new content for the same item.
        assertTrue(FloatingStore.openInActiveChat(Fake("again", same = "x")))
        assertEquals(FloatingMode.MINIMIZED, item.mode)
        assertEquals(2, FloatingStore.visibleItems.size)
        assertEquals(2, FloatingStore.iconsOnScreen.size)
    }

    // [PAR-261120-02] The preview's close button, a swipe and Back close the item.
    @Test fun dismissedPreviewClosesTheItem() {
        FloatingStore.chatAppeared("A")
        val x = Fake("x")
        FloatingStore.open(x, "A")
        val item = FloatingStore.visibleItems.single()
        FloatingStore.expand(item)
        FloatingStore.previewDismissed(item)
        assertEquals(0, FloatingStore.count("A"))
        assertTrue(FloatingStore.visibleItems.isEmpty())
        assertEquals(1, x.closed)
    }

    @Test fun aDismissalReportedAfterTheFloatButtonKeepsTheIcon() {
        FloatingStore.chatAppeared("A")
        val x = Fake("x")
        FloatingStore.open(x, "A")
        val item = FloatingStore.visibleItems.single()
        FloatingStore.expand(item)
        FloatingStore.returnToIcon(item, null) // the Floating Window button
        FloatingStore.previewDismissed(item) // the sheet then reports it went away
        assertEquals(1, FloatingStore.count("A"))
        assertEquals(FloatingMode.MINIMIZED, item.mode)
        assertEquals(0, x.closed)
        // An icon that was never opened is not closed by a stray dismissal either.
        FloatingStore.previewDismissed(item)
        assertEquals(1, FloatingStore.count("A"))
    }

    @Test fun theSameSourceAskedAgainKeepsOneItem() {
        FloatingStore.chatAppeared("A")
        val first = Fake("a")
        val id = FloatingStore.open(first, "A", FloatingReuse.fileKey("/var/minis/workspace/a.html"))
        repeat(3) {
            assertEquals(id, FloatingStore.reuse(FloatingReuse.fileKey("/var/minis/workspace/./a.html"), "A"))
        }
        assertEquals(1, FloatingStore.count("A"))
        assertEquals(3, first.requestedAgain)
        assertEquals(0, first.closed)
        // Another file, another chat, no key: no match.
        assertNull(FloatingStore.reuse(FloatingReuse.fileKey("/var/minis/workspace/b.html"), "A"))
        assertNull(FloatingStore.reuse(FloatingReuse.fileKey("/var/minis/workspace/a.html"), "B"))
        assertNull(FloatingStore.reuse(null, "A"))
        // An item floated from a preview has no key and is never taken for a request.
        FloatingStore.open(Fake("p"), "A")
        assertNull(FloatingStore.reuse(FloatingReuse.urlKey("https://example.com/"), "A"))
    }

    @Test fun duplicatesNoLongerPushOtherItemsOut() {
        FloatingStore.chatAppeared("A")
        val others = listOf(Fake("x"), Fake("y"))
        others.forEach { FloatingStore.open(it, "A") }
        val key = FloatingReuse.urlKey("https://example.com/page")
        FloatingStore.open(Fake("page"), "A", key)
        repeat(4) { if (FloatingStore.reuse(key, "A") == null) FloatingStore.open(Fake("page"), "A", key) }
        assertEquals(3, FloatingStore.count("A"))
        assertTrue(others.all { it.closed == 0 })
    }

    @Test fun aReusedItemIsTheNewestAndUnseenAgainWhenItsChatIsAway() {
        val key = FloatingReuse.fileKey("/var/minis/workspace/a.md")
        FloatingStore.chatAppeared("A")
        val id = FloatingStore.open(Fake("a"), "A", key)
        FloatingStore.open(Fake("b"), "A")
        FloatingStore.reuse(key, "A")
        assertEquals(id, FloatingStore.visibleItems.last().id)
        assertTrue(FloatingStore.unseenKeys.value.isEmpty())
        FloatingStore.chatDisappeared("A")
        FloatingStore.reuse(key, "A")
        assertEquals(setOf("A"), FloatingStore.unseenKeys.value)
        FloatingStore.chatAppeared("A")
        assertTrue(FloatingStore.unseenKeys.value.isEmpty())
    }

    @Test fun reuseKeys() {
        assertEquals(FloatingReuse.fileKey("/a/b/../c.html"), FloatingReuse.fileKey("/a/c.html"))
        assertEquals("url:https://e.com/x", FloatingReuse.urlKey("  https://e.com/x "))
        assertNull(FloatingReuse.urlKey("   "))
        assertFalse(FloatingReuse.fileKey("/a/c.html") == FloatingReuse.urlKey("/a/c.html"))
        assertNull(FloatingReuse.find(null, listOf(1 to null)))
        assertEquals(2, FloatingReuse.find("k", listOf(1 to null, 2 to "k", 3 to "k")))
    }

    @Test fun switchedOffNothingIsReused() {
        FloatingStore.chatAppeared("A")
        val key = FloatingReuse.urlKey("https://example.com/")
        FloatingStore.open(Fake("a"), "A", key)
        FloatingStore.updateEnabled(false)
        assertNull(FloatingStore.reuse(key, "A"))
    }

    @Test fun leavingTheChatCollapsesItsOpenPreview() {
        FloatingStore.chatAppeared("A")
        FloatingStore.open(Fake("x"), "A")
        val item = FloatingStore.visibleItems.single()
        FloatingStore.expand(item)
        FloatingStore.chatDisappeared("A")
        assertEquals(FloatingMode.MINIMIZED, item.mode)
    }

    @Test fun movedIconIsUserPlacedAndCollapseKeepsIt() {
        FloatingStore.chatAppeared("A")
        FloatingStore.open(Fake("x"), "A")
        val item = FloatingStore.visibleItems.single()
        FloatingStore.iconMoved(item, FloatingEdge.TRAILING, 0.4f)
        FloatingStore.expand(item)
        FloatingStore.returnToIcon(item, null)
        assertEquals(FloatingEdge.TRAILING, item.edge)
        assertEquals(0.4f, item.yFraction, 0.0001f)
        assertTrue(item.userPlaced)
    }

    @Test fun placementOrderPutsUserPlacedFirst() {
        FloatingStore.chatAppeared("A")
        FloatingStore.open(Fake("1"), "A")
        FloatingStore.open(Fake("2"), "A")
        val second = FloatingStore.visibleItems.last()
        FloatingStore.iconMoved(second, FloatingEdge.LEADING, 0.2f)
        assertEquals(second, FloatingStore.placementOrder(FloatingStore.iconsOnScreen).first())
    }
}
