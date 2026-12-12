package com.openminis.app.accessibility

import com.openminis.app.accessibility.AccessibilityRecoveryManager.EnabledRead
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class EnabledListRewriterTest {

    private val pkg = "com.openminis.app"
    private val cls = "com.openminis.app.accessibility.MinisAccessibilityService"
    private val ours = "$pkg/$cls"
    private val short = "$pkg/.accessibility.MinisAccessibilityService"

    private class FakeAccess(
        var list: String?,
        val failWrites: Set<Int> = emptySet(),
        val failReads: Set<Int> = emptySet(),
    ) : EnabledListAccess {
        val written = mutableListOf<String>()
        private var reads = 0
        override fun read(): EnabledRead {
            reads++
            return if (reads in failReads) EnabledRead.Failed else EnabledRead.Value(list)
        }
        override fun write(list: String): Boolean {
            written += list
            if (written.size in failWrites) return false
            this.list = list
            return true
        }
    }

    @Test
    fun `other services keep their order through a cycle`() = runTest {
        val access = FakeAccess("a/.A:$ours:b/.B")
        assertTrue(EnabledListRewriter.cycle(access, pkg, cls, 1_000))
        assertEquals(listOf("a/.A:b/.B", "a/.A:b/.B:$ours"), access.written)
    }

    @Test
    fun `the abbreviated form is removed too`() {
        assertEquals("a/.A", EnabledListRewriter.withoutOurs("a/.A:$short", pkg, cls))
    }

    @Test
    fun `the gap passes between taking the entry out and putting it back`() = runTest {
        val access = FakeAccess(ours)
        val job = launch { EnabledListRewriter.cycle(access, pkg, cls, 2_000) }
        advanceTimeBy(1_999)
        runCurrent()
        assertEquals(listOf(""), access.written)
        advanceTimeBy(2)
        runCurrent()
        assertEquals(listOf("", ours), access.written)
        job.join()
    }

    @Test
    fun `a missing entry is added with no removal`() = runTest {
        val access = FakeAccess("a/.A")
        assertTrue(EnabledListRewriter.cycle(access, pkg, cls, 1_000))
        assertEquals(listOf("a/.A:$ours"), access.written)
    }

    @Test
    fun `a failed first read writes nothing`() = runTest {
        val access = FakeAccess("a/.A:$ours", failReads = setOf(1))
        assertFalse(EnabledListRewriter.cycle(access, pkg, cls, 1_000))
        assertTrue(access.written.isEmpty())
    }

    @Test
    fun `a service the user changed during the gap is kept`() = runTest {
        val access = FakeAccess("a/.A:$ours")
        val job = launch { EnabledListRewriter.cycle(access, pkg, cls, 1_000) }
        runCurrent()
        access.list = "a/.A:c/.C"
        advanceUntilIdle()
        job.join()
        assertEquals("a/.A:c/.C:$ours", access.list)
    }

    @Test
    fun `a failed re-add restores the original list`() = runTest {
        val access = FakeAccess("a/.A:$ours", failWrites = setOf(2))
        assertFalse(EnabledListRewriter.cycle(access, pkg, cls, 1_000))
        assertEquals("a/.A:$ours", access.list)
    }

    @Test
    fun `a failed re-read restores the original list`() = runTest {
        val access = FakeAccess("a/.A:$ours", failReads = setOf(2))
        assertFalse(EnabledListRewriter.cycle(access, pkg, cls, 1_000))
        assertEquals("a/.A:$ours", access.list)
    }

    @Test
    fun `cancelling during the gap still puts the entry back`() = runTest {
        val access = FakeAccess(ours)
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            EnabledListRewriter.cycle(access, pkg, cls, 1_000)
        }
        assertEquals("", access.list)
        val cancelling = launch { job.cancelAndJoin() }
        advanceUntilIdle()
        cancelling.join()
        assertEquals(ours, access.list)
    }

    @Test
    fun `restart stops at the first connection`() = runTest {
        val access = FakeAccess(ours)
        assertTrue(EnabledListRewriter.restart(access, pkg, cls) { true })
        assertEquals(2, access.written.size)
    }

    @Test
    fun `restart gives up after two cycles with growing gaps`() = runTest {
        val access = FakeAccess(ours)
        val waits = mutableListOf<Long>()
        val result = async {
            EnabledListRewriter.restart(access, pkg, cls) { waits += it; false }
        }
        advanceUntilIdle()
        assertFalse(result.await())
        assertEquals(4, access.written.size)
        assertEquals(1_000L + 2_000L, testScheduler.currentTime)
        assertEquals(listOf(8_000L, 8_000L), waits)
        assertEquals(ours, access.list)
    }
}
