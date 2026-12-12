package com.openminis.app.notification

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import com.openminis.app.R
import com.openminis.app.fileguard.FileGuardOperation
import com.openminis.app.fileguard.FileGuardPrompt
import com.openminis.app.fileguard.FileGuardWiring
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * [FEAT-261121-06] A delete is waiting for an answer and nobody is looking at
 * the app: a notification that opens it (iOS posts one when the user is
 * away). The dialog itself is FileGuardPromptHost; with no answer the
 * question times out and the delete is refused.
 *
 * One notification, replaced as the question changes and cancelled when the
 * question is gone or the app comes to the front.
 */
object FileGuardNotifier {
    private const val TAG = "FileGuardNotifier"
    const val CHANNEL_ID = "minis_file_guard"
    private const val NOTIFICATION_ID = 0x46470001

    private lateinit var app: Context
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    @Volatile private var installed = false
    private var postedFor: String? = null

    fun install(context: Context) {
        if (installed) return
        installed = true
        app = context.applicationContext
        scope.launch { FileGuardWiring.prompt.collect { update(it) } }
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) = cancel()
            override fun onStop(owner: LifecycleOwner) = update(FileGuardWiring.prompt.value)
        })
    }

    private fun inForeground(): Boolean =
        ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)

    private fun update(prompt: FileGuardPrompt?) {
        if (prompt == null || inForeground()) {
            cancel()
            return
        }
        // The same question, with more files waiting: not announced again.
        if (postedFor == prompt.id) return
        val nm = NotificationManagerCompat.from(app)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
            AppLogger.warning(TAG, "question ${prompt.id.take(8)} not announced: notifications disabled")
            return
        }
        ensureChannel()
        val folder = prompt.folderName ?: prompt.folderGuestPath
        val body = app.getString(
            if (prompt.operation == FileGuardOperation.REPLACE) R.string.file_guard_notif_body_replace
            else R.string.file_guard_notif_body_delete,
            folder,
        )
        val open = app.packageManager.getLaunchIntentForPackage(app.packageName)
            ?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val builder = NotificationCompat.Builder(app, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification_question)
            .setContentTitle(app.getString(R.string.file_guard_notif_title))
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            // The question is refused after two minutes on screen; the
            // notification should not outlive it by long.
            .setTimeoutAfter(5 * 60_000L)
        if (open != null) {
            builder.setContentIntent(
                PendingIntent.getActivity(app, NOTIFICATION_ID, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE),
            )
        }
        try {
            nm.notify(NOTIFICATION_ID, builder.build())
            postedFor = prompt.id
            AppLogger.info(TAG, "question ${prompt.id.take(8)} announced (app in the background)")
        } catch (e: SecurityException) {
            AppLogger.warning(TAG, "notify refused: ${e.message}")
        }
    }

    private fun cancel() {
        if (postedFor == null) return
        postedFor = null
        NotificationManagerCompat.from(app).cancel(NOTIFICATION_ID)
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        // High: the question is refused in two minutes, it should pop up.
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, app.getString(R.string.file_guard_notif_channel), NotificationManager.IMPORTANCE_HIGH),
        )
    }
}
