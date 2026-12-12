package com.openminis.app.accessibility

import android.content.Context
import android.database.ContentObserver
import android.provider.Settings
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicInteger

/**
 * The accessibility service as the rest of the app should see it.
 *
 * Two independent facts decide it: whether Android lists our component in
 * ENABLED_ACCESSIBILITY_SERVICES, and whether the service is actually
 * connected. They disagree in a state that matters: listed but not connected
 * is a service the framework is not running, which neither "on" nor "off"
 * describes.
 */
enum class A11yServiceState {
    OFF,
    ENABLED_NOT_RUNNING,
    ON,
}

/** What the startup check found wrong with a service the user had enabled. */
enum class A11yLoss {
    /** Gone from the list, the signature of a force-stop. */
    REMOVED,

    /** Still listed, but the framework did not connect it. */
    UNBOUND,
}

/**
 * Follows both facts as they change, so no screen has to poll them. The list
 * is observed through its ContentObserver; the connection is reported by
 * [MinisAccessibilityService].
 */
object AccessibilityStateMonitor {

    private const val TAG = "A11yState"

    /**
     * How long a disappearance must last before it counts. A list change can
     * reach a cached app seconds late, so a single read is not evidence; and a
     * force-stop kills this process within this window, which keeps it from
     * being mistaken for the user's choice.
     */
    internal const val REMOVAL_CONFIRM_MS = 1_500L

    /** A fresh process is normally bound within this long. */
    internal const val START_CHECK_WAIT_MS = 5_000L

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val _state = MutableStateFlow(A11yServiceState.OFF)
    val state: StateFlow<A11yServiceState> = _state.asStateFlow()

    /** Null until the first successful read, so that read is not taken for a change. */
    @Volatile private var listedOrNull: Boolean? = null
    private val listed: Boolean get() = listedOrNull == true
    private val ownWrites = AtomicInteger(0)
    @Volatile private var connected = false
    @Volatile private var appContext: Context? = null
    private var confirmingRemoval = false

    /** True once a fresh process has had its chance to bind. */
    private val _settled = MutableStateFlow(false)
    internal val settled: StateFlow<Boolean> = _settled.asStateFlow()
    private var started = false

    /** A connected service is on whatever the list says: only the framework can connect it. */
    internal fun stateOf(listed: Boolean, connected: Boolean): A11yServiceState = when {
        connected -> A11yServiceState.ON
        listed -> A11yServiceState.ENABLED_NOT_RUNNING
        else -> A11yServiceState.OFF
    }

    /**
     * The startup verdict. A service that was never enabled has nothing to
     * lose, and one that is connected, or connects in time, is fine.
     */
    internal fun classifyLoss(
        everGranted: Boolean,
        listedAtStart: Boolean,
        connectedAtStart: Boolean,
        connectedSoon: Boolean,
    ): A11yLoss? = when {
        !everGranted || connectedAtStart -> null
        !listedAtStart -> A11yLoss.REMOVED
        !connectedSoon -> A11yLoss.UNBOUND
        else -> null
    }

    private suspend fun checkAtStart(app: Context) {
        val listedAtStart = listed
        val connectedAtStart = connected
        val connectedSoon = withTimeoutOrNull(START_CHECK_WAIT_MS) {
            state.first { it == A11yServiceState.ON }
        } != null
        val loss = classifyLoss(
            everGranted = AccessibilityRecoveryManager.hasEverBeenGranted(app),
            listedAtStart = listedAtStart,
            connectedAtStart = connectedAtStart,
            connectedSoon = connectedSoon,
        ) ?: return
        AppLogger.warning(TAG, "startup check: $loss")
        AccessibilityRecoveryManager.recordLoss(app, loss)
    }

    /** Call once from Application.onCreate. The first read leaves the main thread. */
    @Synchronized
    fun start(context: Context) {
        if (started) return
        started = true
        val app = context.applicationContext
        appContext = app
        // A null Handler delivers on a binder thread, where the read is fine.
        val observer = object : ContentObserver(null) {
            override fun onChange(selfChange: Boolean) = refreshListed(app)
        }
        scope.launch {
            app.contentResolver.registerContentObserver(
                Settings.Secure.getUriFor(Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES),
                false,
                observer,
            )
            refreshListed(app)
            checkAtStart(app)
            _settled.value = true
        }
    }

    internal fun onConnected() {
        connected = true
        publish()
    }

    internal fun onDisconnected() {
        connected = false
        // The list may have changed unseen while this process was cached, and a
        // stale value here would report the service as off instead of stuck.
        val app = appContext
        if (app == null) publish() else scope.launch { refreshListed(app) }
    }

    /**
     * Whether this list change is the user switching the service off. A
     * force-stop also empties the list, but it kills this process first, so
     * code that is still running to see the change proves it was no force-stop.
     * Our own rewrite of the list takes the entry out on purpose.
     */
    internal fun isUserRemoval(wasListed: Boolean?, nowListed: Boolean, ownWriteActive: Boolean): Boolean =
        wasListed == true && !nowListed && !ownWriteActive

    /** Runs [block], which rewrites the list itself, without reading it as a user removal. */
    internal suspend fun <T> duringOwnWrite(block: suspend () -> T): T {
        ownWrites.incrementAndGet()
        try {
            return block()
        } finally {
            ownWrites.decrementAndGet()
        }
    }

    /**
     * Whether a seen disappearance holds: re-read after [delayMs], and it counts
     * only if the entry is still gone. A failed read decides nothing.
     */
    internal suspend fun confirmRemoval(
        delayMs: Long,
        reread: () -> Boolean?,
        ownWriteActive: () -> Boolean,
    ): Boolean {
        delay(delayMs)
        return reread() == false && !ownWriteActive()
    }

    @Synchronized
    private fun refreshListed(context: Context) {
        // A failed read says nothing about the list, least of all that the
        // user removed us.
        val now = AccessibilityRecoveryManager.readListed(context) ?: return
        if (isUserRemoval(listedOrNull, now, ownWrites.get() > 0)) {
            // The list reading keeps its old value until this settles, but a
            // connection lost in the meantime still has to show.
            if (!confirmingRemoval) {
                confirmingRemoval = true
                scope.launch { settleRemoval(context) }
            }
            publish()
            return
        }
        listedOrNull = now
        publish()
    }

    private suspend fun settleRemoval(context: Context) {
        val removed = confirmRemoval(
            delayMs = REMOVAL_CONFIRM_MS,
            reread = { AccessibilityRecoveryManager.readListed(context) },
            ownWriteActive = { ownWrites.get() > 0 },
        )
        synchronized(this) {
            confirmingRemoval = false
            if (removed) {
                AppLogger.info(TAG, "removed while the process was alive: treating as the user's choice")
                AccessibilityRecoveryManager.setUserDisabled(context, true)
                listedOrNull = false
                publish()
            }
        }
        if (!removed) refreshListed(context)
    }

    private fun publish() {
        val next = stateOf(listed, connected)
        if (_state.value != next) AppLogger.info(TAG, "state ${_state.value} -> $next")
        _state.value = next
    }
}
