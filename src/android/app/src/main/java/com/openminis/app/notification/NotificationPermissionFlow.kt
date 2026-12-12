package com.openminis.app.notification

import android.Manifest
import android.content.Context
import android.os.Build
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import com.openminis.app.R
import com.openminis.app.logging.AppLogger
import com.openminis.app.offload.OffloadPermissionManager
import com.openminis.app.offload.OffloadPermissionManager.AndroidPermissionResult
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * [PAR-261102-03] Getting the notification permission, in one place for the
 * android-notification CLI, the user_ask notifier and Settings.
 *
 * Asked, it is then waited for: 60 s, looked at every 2 s, because a grant made
 * in system settings reports nothing back. Android shows its dialog a limited
 * number of times, so one that would not appear is never requested and the
 * person goes to the settings gate instead. Everything here suspends; nothing
 * sleeps on the main thread.
 */
internal object NotificationPermissionFlow {
    private const val TAG = "NotifPermission"
    const val PERMISSION = Manifest.permission.POST_NOTIFICATIONS

    enum class Route {
        GRANTED,
        /** The system dialog can still appear. */
        DIALOG,
        /** It cannot (refused for good): the in-app gate to system settings. */
        SETTINGS,
        /** The app is away, where no dialog or gate can be seen: only look. */
        WAIT,
    }

    /** `shouldShowRequestPermissionRationale` is also false before the first ask, hence [asked]. */
    fun route(granted: Boolean, foreground: Boolean, asked: Boolean, rationale: Boolean): Route = when {
        granted -> Route.GRANTED
        !foreground -> Route.WAIT
        asked && !rationale -> Route.SETTINGS
        else -> Route.DIALOG
    }

    fun isGranted(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            NotificationManagerCompat.from(context).areNotificationsEnabled()

    /** One at a time: a queued caller sees the grant instead of a second dialog. */
    private val turn = Mutex()

    suspend fun ensure(
        context: Context,
        foreground: () -> Boolean = ::appInForeground,
    ): AndroidPermissionResult = turn.withLock {
        val check = { isGranted(context) }
        val route = route(
            granted = check(),
            foreground = foreground(),
            asked = OffloadPermissionManager.hasAskedForPermission(context, PERMISSION),
            rationale = OffloadPermissionManager.rationaleProbe?.invoke(PERMISSION) == true,
        )
        AppLogger.info(TAG, "[NotifPermission] ensure route=$route")
        when (route) {
            Route.GRANTED -> AndroidPermissionResult.GRANTED
            Route.WAIT ->
                if (OffloadPermissionManager.pollForPermissionGrant(check)) AndroidPermissionResult.GRANTED
                else AndroidPermissionResult.TIMEOUT
            Route.SETTINGS -> OffloadPermissionManager.requestSettingsGate(gate(context), check)
            Route.DIALOG -> {
                val answer = OffloadPermissionManager.requestAndroidPermission(listOf(PERMISSION))
                when {
                    answer != AndroidPermissionResult.DENIED -> answer
                    OffloadPermissionManager.pollForPermissionGrant(check) -> AndroidPermissionResult.GRANTED
                    else -> OffloadPermissionManager.requestSettingsGate(gate(context), check)
                }
            }
        }
    }

    /** The gate alone, for a person who asked for system settings. */
    suspend fun openSettings(context: Context): AndroidPermissionResult = turn.withLock {
        OffloadPermissionManager.requestSettingsGate(gate(context)) { isGranted(context) }
    }

    private fun gate(context: Context) = OffloadPermissionManager.SettingsGateRequest(
        id = PERMISSION,
        title = context.getString(R.string.notif_permission_title),
        message = context.getString(R.string.notif_permission_message),
        settingsAction = Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        requiresPackageUri = true,
        positiveLabel = context.getString(R.string.mic_permission_open_settings),
        negativeLabel = context.getString(R.string.mic_permission_cancel),
    )

    private fun appInForeground(): Boolean =
        ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)

    /** The latest notification lost to the permission. */
    data class Blocked(val source: String, val id: String, val atMs: Long)

    private val _blocked = MutableStateFlow<Blocked?>(null)
    val blocked: StateFlow<Blocked?> = _blocked.asStateFlow()

    /**
     * For a notifier that posts with the app away and has nothing to retry:
     * says why nothing appeared. A caller asking again for one id logs once.
     */
    fun noteBlocked(source: String, id: String, nowMs: Long = System.currentTimeMillis()) {
        val last = _blocked.value
        _blocked.value = Blocked(source, id, nowMs)
        if (last?.source == source && last.id == id) return
        AppLogger.warning(TAG, "[NotifPermission] not posted source=$source id=$id: notification permission missing")
    }
}
