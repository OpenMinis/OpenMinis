package com.openminis.app.provider

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ModelRequestConcurrencySchedulerTest {

    @Test
    fun `permits cap active requests and release after completion`() = runBlocking {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 2)
        val release = CompletableDeferred<Unit>()
        val started = mutableListOf<Int>()
        val jobs = (1..3).map { id ->
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("legacy-test", RequestOrigin.HELPER) {
                    started += id
                    if (id == 3) return@withPermit
                    release.await()
                }
            }
        }

        assertEquals(listOf(1, 2), started)
        release.complete(Unit)
        jobs.forEach { it.join() }
        assertEquals(listOf(1, 2, 3), started)
    }

    @Test
    fun `cancelled FIFO waiter is removed and next waiter proceeds`() = runBlocking {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 2)
        val release = CompletableDeferred<Unit>()
        val firstStarted = CompletableDeferred<Unit>()
        val secondStarted = CompletableDeferred<Unit>()
        val thirdStarted = CompletableDeferred<Unit>()
        val holders = (1..2).map {
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { release.await() }
            }
        }
        val firstWaiter = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { firstStarted.complete(Unit) }
        }
        val secondWaiter = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { secondStarted.complete(Unit) }
        }
        val thirdWaiter = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { thirdStarted.complete(Unit) }
        }

        firstWaiter.cancelAndJoin()
        assertFalse(secondStarted.isCompleted)
        release.complete(Unit)
        holders.forEach { it.join() }
        secondWaiter.join()
        thirdWaiter.join()

        assertFalse(firstStarted.isCompleted)
        assertTrue(secondStarted.isCompleted)
        assertTrue(thirdStarted.isCompleted)
    }

    @Test
    fun `raising limit wakes queued requests in FIFO order`() = runBlocking {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 2)
        val release = CompletableDeferred<Unit>()
        val order = mutableListOf<Int>()
        val holders = (1..2).map {
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { release.await() }
            }
        }
        val waiters = (1..3).map { id ->
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { order += id }
            }
        }

        scheduler.updateLimit("legacy-test", 4)
        waiters.forEach { it.join() }
        assertEquals(listOf(1, 2), order.take(2))
        release.complete(Unit)
        holders.forEach { it.join() }
        assertEquals(listOf(1, 2, 3), order)
    }

    @Test
    fun `lowering limit waits for active requests before granting more`() = runBlocking {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 3)
        val releases = List(3) { CompletableDeferred<Unit>() }
        val holders = releases.map { release ->
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { release.await() }
            }
        }
        val waiterStarted = CompletableDeferred<Unit>()
        val waiter = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("legacy-test", RequestOrigin.HELPER) { waiterStarted.complete(Unit) }
        }

        scheduler.updateLimit("legacy-test", 2)
        releases.first().complete(Unit)
        holders.first().join()
        assertFalse(waiterStarted.isCompleted)
        releases[1].complete(Unit)
        holders[1].join()
        waiter.join()
        assertTrue(waiterStarted.isCompleted)
        releases[2].complete(Unit)
        holders[2].join()
    }

    @Test
    fun `main requests bypass a full gate but remain counted and gates are instance independent`() = runBlocking {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 2)
        val release = CompletableDeferred<Unit>()
        val helperStarted = CompletableDeferred<Unit>()
        val mainStarted = CompletableDeferred<Unit>()
        val holders = (1..2).map {
            launch(start = CoroutineStart.UNDISPATCHED) {
                scheduler.withPermit("one", RequestOrigin.HELPER) { release.await() }
            }
        }
        val helper = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("one", RequestOrigin.HELPER) { helperStarted.complete(Unit) }
        }
        val main = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("one", RequestOrigin.MAIN) { mainStarted.complete(Unit) }
        }
        val otherInstance = launch(start = CoroutineStart.UNDISPATCHED) {
            scheduler.withPermit("two", RequestOrigin.HELPER) { }
        }
        main.join()
        otherInstance.join()
        assertTrue(mainStarted.isCompleted)
        assertFalse(helperStarted.isCompleted)
        release.complete(Unit)
        holders.forEach { it.join() }
        helper.join()
        assertTrue(helperStarted.isCompleted)
    }

    @Test
    fun `limit updates clamp to supported bounds`() {
        val scheduler = ModelRequestConcurrencyScheduler(initialLimit = 1)
        assertEquals(2, scheduler.currentLimit("legacy-test"))
        scheduler.updateLimit("legacy-test", 1_000)
        assertEquals(999, scheduler.currentLimit("legacy-test"))
    }
}
