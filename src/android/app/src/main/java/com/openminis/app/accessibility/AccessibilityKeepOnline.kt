package com.openminis.app.accessibility

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.UserManager
import android.provider.Settings
import com.openminis.app.accessibility.AccessibilityRecoveryManager.EnabledRead
import androidx.core.content.ContextCompat
import com.openminis.app.crash.CrashFrequencyDetector
import com.openminis.app.logging.AppLogger
import com.openminis.app.offload.ShizukuManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * The "Keep accessibility online" switch, off by default. Turning it on grants
 * Minis WRITE_SECURE_SETTINGS once through Shizuku, so Minis can restore its own
 * accessibility entry later even when Shizuku is gone. Turning it off takes the
 * grant back.
 *
 * The switch is what authorises any write without a tap, so the permission is
 * never used while it is off, even if it has not been revoked yet.
 *
 * There is deliberately no CLI or offload route to anything here: an Agent must
 * not be able to give itself lasting control of the screen.
 */
object AccessibilityKeepOnline {

    private const val TAG = "A11yKeepOnline"

    /**
     * [FIX-261104-07] Whether the switch is offered at all: to a user who has
     * Shizuku and has used the service, and, once on or while a revoke is
     * pending, regardless of Shizuku, so it can still be turned off. Shared by
     * System permissions (the switch) and Settings > Permissions (the row that
     * leads to it), so the two never disagree.
     */
    fun offered(on: Boolean, revokePending: Boolean, shizukuReady: Boolean, everGranted: Boolean): Boolean =
        on || revokePending || (shizukuReady && everGranted)

    private const val PREFS = "a11y_recovery"
    private const val KEY_ON = "keep_online"
    private const val KEY_REVOKE_PENDING = "keep_online_revoke_pending"
    private const val KEY_LAST_RUN_AT_MS = "keep_online_last_run_at_ms"
    private const val KEY_LAST_RUN_OK = "keep_online_last_run_ok"
    private const val KEY_BLOCKED_UNTIL_MS = "keep_online_blocked_until_ms"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val _on = MutableStateFlow(false)
    val on: StateFlow<Boolean> = _on.asStateFlow()

    /** The switch is off and the permission is still waiting for Shizuku to take it back. */
    private val _revokePending = MutableStateFlow(false)
    val revokePending: StateFlow<Boolean> = _revokePending.asStateFlow()

    sealed interface EnableResult {
        data object On : EnableResult
        data object ShizukuUnavailable : EnableResult

        /** `pm grant` ran and the permission is still not held. */
        data object Refused : EnableResult
    }

    enum class DisableResult {
        REVOKED,

        /** Shizuku is not available: revoked the next time it is. */
        REVOKE_PENDING,
    }

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** Call once from Application.onCreate. */
    fun start(context: Context) {
        val app = context.applicationContext
        scope.launch {
            _on.value = prefs(app).getBoolean(KEY_ON, false)
            finishPendingRevoke(app)
            ShizukuManager.snapshot.collect { snap ->
                if (snap.state == ShizukuManager.State.READY) finishPendingRevoke(app)
            }
        }
        scope.launch {
            // A process that just started has not had time to bind; acting now
            // would tear down a connection that is about to arrive.
            AccessibilityStateMonitor.settled.first { it }
            KeepOnlineWatchdog(
                state = AccessibilityStateMonitor.state,
                unlocked = userUnlocked(app),
                switchOn = on,
                allowed = { mayAutoRepair(app) },
                repair = { autoRepair(app) },
            ).watch()
        }
    }

    /**
     * The credential-encrypted user state: before the first unlock the service
     * cannot bind, whatever the settings say, and nothing is wrong.
     */
    private fun userUnlocked(app: Context): StateFlow<Boolean> {
        fun read() = app.getSystemService(UserManager::class.java)?.isUserUnlocked != false
        val unlocked = MutableStateFlow(read())
        ContextCompat.registerReceiver(
            app,
            object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    unlocked.value = read()
                }
            },
            IntentFilter(Intent.ACTION_USER_UNLOCKED),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        unlocked.value = read()
        return unlocked
    }

    /**
     * Every condition for a repair nobody tapped. [everGranted] and
     * [userDisabled] keep it to restoring what the user had on; [safeMode]
     * keeps it out of a crash loop it may be feeding.
     */
    internal fun autoRepairPermitted(
        canWrite: Boolean,
        everGranted: Boolean,
        userDisabled: Boolean,
        safeMode: Boolean,
        blocked: Boolean,
    ): Boolean = canWrite && everGranted && !userDisabled && !safeMode && !blocked

    private fun mayAutoRepair(context: Context): Boolean = autoRepairPermitted(
        canWrite = canWriteDirectly(context),
        everGranted = AccessibilityRecoveryManager.hasEverBeenGranted(context),
        userDisabled = AccessibilityRecoveryManager.isUserDisabled(context),
        safeMode = CrashFrequencyDetector.isSafeMode(),
        blocked = AutoRepairLimit.isBlocked(
            nowMs = System.currentTimeMillis(),
            blockedUntilMs = prefs(context).getLong(KEY_BLOCKED_UNTIL_MS, 0L),
        ),
    )

    /**
     * One unattended repair, within the limits. Both the watchdog and the tool
     * path come through here, so they share one budget.
     *
     * @return true when the service is connected afterwards.
     */
    internal suspend fun autoRepair(context: Context): Boolean {
        if (!mayAutoRepair(context)) return false
        // Connected already (a concurrent caller finished first): nothing to report.
        if (MinisAccessibilityService.getInstance() != null) return true
        val ok = AccessibilityRecoveryManager.restartNow(context)
        val now = System.currentTimeMillis()
        val p = prefs(context)
        p.edit()
            .putLong(
                KEY_BLOCKED_UNTIL_MS,
                AutoRepairLimit.blockedUntil(now, p.getLong(KEY_LAST_RUN_AT_MS, 0L), ok),
            )
            .putLong(KEY_LAST_RUN_AT_MS, now)
            .putBoolean(KEY_LAST_RUN_OK, ok)
            .apply()
        AppLogger.info(TAG, "auto repair finished; connected=$ok")
        if (ok) KeepOnlineNotifier.restored(context) else KeepOnlineNotifier.failed(context)
        return ok
    }

    internal fun setSwitchForTest(on: Boolean) {
        _on.value = on
    }

    fun holdsPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) ==
            PackageManager.PERMISSION_GRANTED

    /** The only gate in front of a write: the user's switch and the live permission. */
    internal fun mayWrite(switchOn: Boolean, holdsPermission: Boolean): Boolean =
        switchOn && holdsPermission

    fun canWriteDirectly(context: Context): Boolean =
        mayWrite(_on.value, holdsPermission(context))

    /**
     * The enabled list through our own permission. Checks the switch and the
     * permission on every write, since either can change between two writes,
     * and refuses rather than throws. The log carries only a count: the names
     * in this list are other apps' services.
     */
    internal fun directAccess(context: Context) = object : EnabledListAccess {
        private val resolver = context.applicationContext.contentResolver

        override fun read(): EnabledRead = AccessibilityRecoveryManager.readEnabledServices {
            Settings.Secure.getString(resolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
        }

        override fun write(list: String): Boolean {
            if (!canWriteDirectly(context)) {
                AppLogger.warning(TAG, "direct write refused: switch off or permission gone")
                return false
            }
            return try {
                val wrote = Settings.Secure.putString(
                    resolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                    list.ifEmpty { null },
                ) && Settings.Secure.putInt(
                    resolver,
                    Settings.Secure.ACCESSIBILITY_ENABLED,
                    if (list.isEmpty()) 0 else 1,
                )
                val entries = list.split(':').count { it.isNotBlank() }
                AppLogger.info(TAG, "direct write: entries=$entries ok=$wrote")
                wrote
            } catch (t: Throwable) {
                AppLogger.warning(TAG, "direct write failed: ${t.javaClass.simpleName}")
                false
            }
        }
    }

    /** How the last unattended repair ended. */
    data class LastRepair(val ok: Boolean, val atMs: Long)

    fun lastRepair(context: Context): LastRepair? {
        val p = prefs(context)
        val at = p.getLong(KEY_LAST_RUN_AT_MS, 0L)
        return if (at == 0L) null else LastRepair(p.getBoolean(KEY_LAST_RUN_OK, false), at)
    }

    /** One line for a bug report. Facts about Minis only: no other service is named. */
    fun diagnostics(context: Context): String = diagnosticsLine(
        state = AccessibilityStateMonitor.state.value,
        switchOn = _on.value,
        permissionHeld = holdsPermission(context),
        lastRepair = lastRepair(context),
        lastLoss = AccessibilityRecoveryManager.lastLoss(context),
    )

    internal fun diagnosticsLine(
        state: A11yServiceState,
        switchOn: Boolean,
        permissionHeld: Boolean,
        lastRepair: LastRepair?,
        lastLoss: AccessibilityRecoveryManager.LossRecord?,
    ): String {
        val repair = lastRepair?.let { "${if (it.ok) "ok" else "failed"}@${it.atMs}" } ?: "none"
        val loss = lastLoss?.let { "${it.loss}@${it.atMs}" } ?: "none"
        return "$state, keepOnline=$switchOn, permission=$permissionHeld, " +
            "lastAutoRepair=$repair, lastLoss=$loss"
    }

    /** Main-safe. The caller has shown the confirmation; this does the grant. */
    suspend fun enable(context: Context): EnableResult = withContext(Dispatchers.IO) {
        // A grant still waiting to be revoked can simply be kept: turning the
        // switch back on must not depend on Shizuku having returned.
        if (!holdsPermission(context)) {
            if (!ShizukuManager.isReady()) return@withContext EnableResult.ShizukuUnavailable
            val grant = ShizukuManager.runProcess(
                arrayOf("pm", "grant", context.packageName, Manifest.permission.WRITE_SECURE_SETTINGS),
            )
            // Read the result back: some ROMs need an extra developer option
            // for this and may fail without a useful exit code.
            if (!holdsPermission(context)) {
                AppLogger.warning(TAG, "grant refused: exit=${grant.exitCode}")
                return@withContext EnableResult.Refused
            }
        }
        prefs(context).edit()
            .putBoolean(KEY_ON, true)
            .putBoolean(KEY_REVOKE_PENDING, false)
            .commit()
        _on.value = true
        _revokePending.value = false
        AppLogger.info(TAG, "switch on: permission held")
        EnableResult.On
    }

    /**
     * Main-safe. The switch is off from the first line, whatever happens to the
     * revoke. The state is committed before `pm revoke` because revoking a
     * permission can kill the holder's process.
     */
    suspend fun disable(context: Context): DisableResult = withContext(Dispatchers.IO) {
        _on.value = false
        prefs(context).edit()
            .putBoolean(KEY_ON, false)
            .putBoolean(KEY_REVOKE_PENDING, true)
            .commit()
        finishPendingRevoke(context)
        AppLogger.info(TAG, "switch off: permission held=${holdsPermission(context)}")
        if (holdsPermission(context)) DisableResult.REVOKE_PENDING else DisableResult.REVOKED
    }

    @Synchronized
    private fun finishPendingRevoke(context: Context) {
        if (!prefs(context).getBoolean(KEY_REVOKE_PENDING, false)) return
        if (holdsPermission(context) && ShizukuManager.isReady()) {
            ShizukuManager.runProcess(
                arrayOf("pm", "revoke", context.packageName, Manifest.permission.WRITE_SECURE_SETTINGS),
            )
        }
        val stillHeld = holdsPermission(context)
        _revokePending.value = stillHeld
        if (!stillHeld) prefs(context).edit().putBoolean(KEY_REVOKE_PENDING, false).apply()
    }
}
