package com.openminis.app.accessibility

import com.openminis.app.accessibility.AccessibilityRecoveryManager.EnabledRead
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * Reads and replaces ENABLED_ACCESSIBILITY_SERVICES through some privileged
 * channel. [write] with an empty list means no service is enabled.
 */
internal interface EnabledListAccess {
    fun read(): EnabledRead
    fun write(list: String): Boolean
}

/**
 * Gets a stuck service running again by taking our entry out of the list and
 * putting it back. Rewriting the same value is a no-op for the framework, while
 * a real remove-then-add makes it unbind and bind the service afresh.
 *
 * Only our entry changes. Each step re-reads the list, so a service the user
 * toggled in the meantime keeps its new state.
 */
internal object EnabledListRewriter {

    const val MAX_CYCLES = 2

    /** The gap grows per cycle: writes too close together can reach the framework as one. */
    const val GAP_STEP_MS = 1_000L

    /** How long one cycle waits for the service to connect. */
    const val CONNECT_WAIT_MS = 8_000L

    /** [raw] without our entry, in whichever form it is listed. */
    fun withoutOurs(raw: String?, pkg: String, serviceClass: String): String =
        (raw ?: "").split(':').map { it.trim() }.filter { it.isNotEmpty() }
            .filter { AccessibilityRecoveryManager.isRevokedIn(it, pkg, serviceClass) }
            .joinToString(":")

    /**
     * One remove-then-add. Once the entry is out it always goes back, even if
     * the caller is cancelled: leaving it out would switch the service off. If
     * putting it back fails, the original list is written instead.
     *
     * @return true when the entry was put back by this cycle.
     */
    suspend fun cycle(
        access: EnabledListAccess,
        pkg: String,
        serviceClass: String,
        gapMs: Long,
    ): Boolean {
        val raw = (access.read() as? EnabledRead.Value ?: return false).raw
        val target = "$pkg/$serviceClass"
        if (AccessibilityRecoveryManager.isRevokedIn(raw, pkg, serviceClass)) {
            return access.write(AccessibilityRecoveryManager.mergedEnabledList(raw, target))
        }
        val original = raw.orEmpty()
        if (!access.write(withoutOurs(raw, pkg, serviceClass))) {
            access.write(original)
            return false
        }
        return withContext(NonCancellable) {
            delay(gapMs)
            val now = access.read() as? EnabledRead.Value
            val restored = now != null &&
                access.write(AccessibilityRecoveryManager.mergedEnabledList(now.raw, target))
            if (!restored) access.write(original)
            restored
        }
    }

    /** Up to [MAX_CYCLES] cycles, each followed by a wait for the connection. */
    suspend fun restart(
        access: EnabledListAccess,
        pkg: String,
        serviceClass: String,
        awaitConnected: suspend (timeoutMs: Long) -> Boolean,
    ): Boolean {
        for (attempt in 1..MAX_CYCLES) {
            if (cycle(access, pkg, serviceClass, GAP_STEP_MS * attempt) &&
                awaitConnected(CONNECT_WAIT_MS)
            ) {
                return true
            }
        }
        return false
    }
}
