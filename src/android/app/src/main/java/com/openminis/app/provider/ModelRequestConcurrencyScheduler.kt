package com.openminis.app.provider

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.util.ArrayDeque

/** FIFO helper-request gates, independently scoped to a provider instance. */
class ModelRequestConcurrencyScheduler(initialLimit: Int = DEFAULT_LIMIT) {
    private val defaultLimit = initialLimit.coerceIn(MIN_LIMIT, MAX_LIMIT)
    private val lock = Any()
    private val gates = mutableMapOf<String, Gate>()

    fun currentLimit(instanceId: String): Int = synchronized(lock) {
        gate(instanceId).limit
    }

    @Deprecated("Specify provider instance id")
    val currentLimit: Int get() = currentLimit(LEGACY_INSTANCE)
    @Deprecated("Specify provider instance id")
    fun updateLimit(newLimit: Int) = updateLimit(LEGACY_INSTANCE, newLimit)
    @Deprecated("Specify provider instance id and origin")
    suspend fun <T> withPermit(block: suspend () -> T): T = withPermit(LEGACY_INSTANCE, RequestOrigin.MAIN, block)

    fun updateLimit(instanceId: String, newLimit: Int) {
        val ready = synchronized(lock) {
            val gate = gate(instanceId)
            gate.limit = newLimit.coerceIn(MIN_LIMIT, MAX_LIMIT)
            grantAvailableLocked(gate)
        }
        ready.forEach { it.ready.complete(Unit) }
    }

    /** Main-session traffic is admitted immediately, but remains counted against helpers. */
    suspend fun <T> withPermit(
        instanceId: String,
        origin: RequestOrigin = RequestOrigin.MAIN,
        block: suspend () -> T,
    ): T {
        val permit = acquire(instanceId, origin)
        try {
            return block()
        } finally {
            permit.release()
        }
    }

    private suspend fun acquire(instanceId: String, origin: RequestOrigin): Permit {
        currentCoroutineContext().ensureActive()
        val waiter = Waiter()
        val acquiredImmediately = synchronized(lock) {
            val gate = gate(instanceId)
            if (origin == RequestOrigin.MAIN || (gate.active < gate.limit && gate.waiters.isEmpty())) {
                gate.active += 1
                true
            } else {
                gate.waiters.addLast(waiter)
                false
            }
        }
        if (acquiredImmediately) return Permit { releasePermit(instanceId) }

        var acquired = false
        try {
            waiter.ready.await()
            currentCoroutineContext().ensureActive()
            acquired = true
            return Permit { releasePermit(instanceId) }
        } finally {
            if (!acquired) cancelWaiter(instanceId, waiter)
        }
    }

    private fun cancelWaiter(instanceId: String, waiter: Waiter) {
        val ready = synchronized(lock) {
            val gate = gate(instanceId)
            if (waiter.granted) {
                waiter.granted = false
                gate.active -= 1
                grantAvailableLocked(gate)
            } else {
                gate.waiters.remove(waiter)
                emptyList()
            }
        }
        ready.forEach { it.ready.complete(Unit) }
    }

    private fun releasePermit(instanceId: String) {
        val ready = synchronized(lock) {
            val gate = gate(instanceId)
            gate.active -= 1
            grantAvailableLocked(gate)
        }
        ready.forEach { it.ready.complete(Unit) }
    }

    private fun grantAvailableLocked(gate: Gate): List<Waiter> {
        val ready = mutableListOf<Waiter>()
        while (gate.active < gate.limit && gate.waiters.isNotEmpty()) {
            val waiter = gate.waiters.removeFirst()
            waiter.granted = true
            gate.active += 1
            ready += waiter
        }
        return ready
    }

    private fun gate(instanceId: String): Gate = gates.getOrPut(instanceId) { Gate(defaultLimit) }
    private class Gate(var limit: Int, var active: Int = 0, val waiters: ArrayDeque<Waiter> = ArrayDeque())
    private class Waiter(val ready: CompletableDeferred<Unit> = CompletableDeferred(), var granted: Boolean = false)
    private class Permit(private val onRelease: () -> Unit) {
        private val released = java.util.concurrent.atomic.AtomicBoolean(false)
        fun release() { if (released.compareAndSet(false, true)) onRelease() }
    }

    companion object {
        const val DEFAULT_LIMIT = 3
        const val MIN_LIMIT = 2
        const val MAX_LIMIT = 999
        private const val LEGACY_INSTANCE = "__legacy__"
    }
}

enum class RequestOrigin { MAIN, HELPER }

object ModelRequestConcurrency {
    val scheduler = ModelRequestConcurrencyScheduler()
}
