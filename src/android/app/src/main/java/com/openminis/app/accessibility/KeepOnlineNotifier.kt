package com.openminis.app.accessibility

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.openminis.app.MainActivity
import com.openminis.app.R
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/**
 * Tells the user every time the service was restored without a tap, or could
 * not be. Screen control coming back on its own must never go unnoticed, so this
 * ignores the task-notification preference. Low importance: it is a record, not
 * an interruption.
 */
object KeepOnlineNotifier {

    private const val TAG = "A11yKeepOnline"
    private const val CHANNEL_ID = "a11y_keep_online"
    private const val NOTIFICATION_ID = 0x4131_4B4F
    private const val SETTINGS_LINK = "minis://settings/system-permissions"

    /** MainActivity raises the repair prompt when it starts with this extra. */
    const val EXTRA_PROMPT_REPAIR = "com.openminis.app.a11y.PROMPT_REPAIR"
    const val ACTION_STOP = "com.openminis.app.a11y.STOP_KEEP_ONLINE"

    internal fun restored(context: Context) {
        val stop = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, KeepOnlineActionReceiver::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        post(
            context,
            builder(
                context,
                R.string.a11y_keep_online_restored,
                R.string.a11y_keep_online_restored_body,
                settingsIntent(context, prompt = false),
            )
                .addAction(0, context.getString(R.string.a11y_keep_online_action_view), settingsIntent(context, prompt = false))
                .addAction(0, context.getString(R.string.a11y_keep_online_action_stop), stop),
        )
    }

    /**
     * The grant outlives the switch until Shizuku is back. This action happens
     * in the shade, away from the settings page, so the user is told here.
     */
    internal fun revokePending(context: Context) {
        post(
            context,
            builder(
                context,
                R.string.a11y_keep_online_stopped,
                R.string.a11y_keep_online_revoke_pending,
                settingsIntent(context, prompt = false),
            ),
        )
    }

    internal fun failed(context: Context) {
        post(
            context,
            builder(
                context,
                R.string.a11y_keep_online_failed,
                R.string.a11y_keep_online_failed_body,
                settingsIntent(context, prompt = true),
            ),
        )
    }

    internal fun cancel(context: Context) {
        NotificationManagerCompat.from(context).cancel(NOTIFICATION_ID)
    }

    private fun settingsIntent(context: Context, prompt: Boolean): PendingIntent {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(SETTINGS_LINK), context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        if (prompt) intent.putExtra(EXTRA_PROMPT_REPAIR, true)
        return PendingIntent.getActivity(
            context,
            if (prompt) 1 else 0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun builder(
        context: Context,
        titleRes: Int,
        bodyRes: Int,
        tap: PendingIntent,
    ): NotificationCompat.Builder {
        val body = context.getString(bodyRes)
        return NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(context.getString(titleRes))
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setContentIntent(tap)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
    }

    private fun post(context: Context, builder: NotificationCompat.Builder) {
        ensureChannel(context)
        try {
            NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, builder.build())
        } catch (se: SecurityException) {
            AppLogger.warning(TAG, "notification blocked: no permission")
        }
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = ContextCompat.getSystemService(context, NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.a11y_keep_online_channel),
                NotificationManager.IMPORTANCE_LOW,
            ),
        )
    }
}

/** The notification's "Stop restoring automatically". Not exported. */
class KeepOnlineActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != KeepOnlineNotifier.ACTION_STOP) return
        val pending = goAsync()
        val app = context.applicationContext
        CoroutineScope(Dispatchers.IO).launch {
            try {
                KeepOnlineNotifier.cancel(app)
                val result = AccessibilityKeepOnline.disable(app)
                if (result == AccessibilityKeepOnline.DisableResult.REVOKE_PENDING) {
                    KeepOnlineNotifier.revokePending(app)
                }
            } finally {
                pending.finish()
            }
        }
    }
}
