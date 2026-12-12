package com.openminis.app.notification

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.openminis.app.R
import com.openminis.app.data.repository.BackgroundSettingsRepository
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * T180-bg-notif: posts task-completion notifications when an agent
 * session finishes while the app is backgrounded. Mirrors iOS
 * `BackgroundKeepAliveManager.postBackgroundTaskNotification` (L274).
 *
 * Trigger contract: this class is hooked into [com.openminis.app.service.SessionActivityTracker]
 * so a session transitioning from active → inactive (i.e. its agent
 * loop completed) deterministically reaches `notifyTaskCompleted`. The
 * tracker itself is the single source of truth for "is this session
 * still streaming" — using its callback avoids invading
 * `ChatViewModel`, whose 4 stream-finally blocks would all need the
 * same hook.
 *
 * Behaviour rules:
 * - Skip silently if the user has disabled Task Notifications
 *   ([BackgroundSettingsRepository.taskNotificationsEnabled] = false).
 * - Skip silently if the app is currently in foreground — the user is
 *   already looking at the chat, no need to interrupt.
 * - Tap on the notification deep-links into the originating chat via
 *   `minis://session/<sessionId>` (existing
 *   `DeepLinkHandler.OpenSession` path).
 *
 * On Android the absence of `responseSummary` from the spec is
 * intentional: extracting plain text from a `parts_json` blob is
 * fragile; the notification's deep-link opens the chat where the
 * full response is rendered, matching the user's likely intent.
 */
class BackgroundTaskNotifier(
    private val context: Context,
    private val chatRepository: ChatRepository,
    private val backgroundSettings: BackgroundSettingsRepository,
    private val isAppForeground: () -> Boolean,
) {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    init {
        ensureChannel()
    }

    /**
     * Called by [com.openminis.app.service.SessionActivityTracker] when a
     * session finishes (active → inactive transition). Looks up the
     * session title via [chatRepository] and posts the notification, off
     * the main thread. No-ops silently if the user has disabled
     * notifications or the app is in foreground.
     */
    fun notifyTaskCompleted(sessionId: String, outcome: BackgroundTurnOutcome = BackgroundTurnOutcome.COMPLETED) {
        if (!backgroundSettings.taskNotificationsEnabled.value) return
        if (isAppForeground()) return

        scope.launch {
            try {
                val session = chatRepository.getSession(sessionId)
                // [T-android-subagent-no-system-notification] A sub agent run
                // is not a task the user is waiting on — it is one step inside
                // the parent's turn, and its result is already delivered into
                // the parent chat as an "代理任务·摘要" card. Posting a system
                // notification for it interrupts the user to tell them about
                // work they did not start, and a parent that delegates several
                // children fires one per child.
                //
                // iOS never did this. Its notification has exactly ONE call
                // site — AIChatViewModel+BackgroundTask, the MAIN chat's
                // background-completion path — and `HelperRunner` (the sub
                // agent runner) posts nothing at all; it only reads
                // SessionActivityTracker for display. Android diverged because
                // the notifier is wired to SessionActivityTracker's completion
                // hook, which fires for EVERY session, child sessions included.
                //
                // Checked here rather than at the tracker hook because the
                // session row is already being loaded for the title, so the
                // parent test is free, and the tracker stays a pure
                // "is this session streaming" signal with no opinion about
                // which sessions deserve a notification.
                if (session?.isChild == true) {
                    AppLogger.info(
                        TAG,
                        "skipping completion notification for sub agent session " +
                            sessionId.take(8),
                    )
                    return@launch
                }
                val rawTitle = session?.title?.takeIf { it.isNotBlank() }
                    ?: context.getString(R.string.notif_task_completed_default_title)
                // [T-bgnotif-outcome] A run that did not finish is not "completed".
                val (title, body) = when (outcome) {
                    BackgroundTurnOutcome.FAILED ->
                        "❌ $rawTitle" to context.getString(R.string.notif_task_failed_body)
                    BackgroundTurnOutcome.INTERRUPTED ->
                        "⏸ $rawTitle" to context.getString(R.string.notif_task_paused_body)
                    BackgroundTurnOutcome.COMPLETED ->
                        rawTitle to context.getString(R.string.notif_task_completed_body)
                }
                // [T-port-sched-notif-single] A run opened by a scheduled fire
                // gets one entry per (chat, task) that each run replaces in
                // place (iOS b0c0c87ea). This is now the ONLY notification a
                // scheduled run posts: ScheduledAgentRunner used to add a
                // second, hard-coded English one that ignored this toggle and
                // the foreground check and was never cleared.
                val taskId = ScheduledRunNotification.taskIdOpeningTurn { offset ->
                    chatRepository.dao.messageHeadNewestFirst(sessionId, offset)
                }
                postNotification(sessionId, title, body, ScheduledRunNotification.tag(taskId))
            } catch (t: Throwable) {
                AppLogger.warning(TAG, "notifyTaskCompleted failed: ${t.message}")
            }
        }
    }

    private fun postNotification(sessionId: String, title: String, body: String, tag: String? = null) {
        // Pre-Tiramisu: we don't need the runtime permission, just post.
        // Tiramisu+: NotificationManagerCompat.areNotificationsEnabled
        // is the right gate — POST_NOTIFICATIONS is requested at toggle-on
        // time in Settings (separate flow). This runs with the app away, where
        // no permission dialog can appear, so a refusal is reported, not asked
        // about (PAR-261102-03).
        val nm = NotificationManagerCompat.from(context)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
            NotificationPermissionFlow.noteBlocked("task-finished", sessionId.take(8))
            return
        }

        val deepLink = Uri.parse("minis://session/$sessionId")
        val launchIntent = Intent(Intent.ACTION_VIEW, deepLink).apply {
            // FLAG_ACTIVITY_NEW_TASK because we're posting from a
            // background scope without an Activity context.
            // FLAG_ACTIVITY_CLEAR_TOP so MainActivity (singleTask) reuses
            // the existing instance and routes the deep-link via
            // onNewIntent rather than spawning a duplicate.
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            sessionId.hashCode(),
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .build()

        try {
            nm.notify(tag, sessionId.hashCode(), notification)
        } catch (se: SecurityException) {
            // POST_NOTIFICATIONS not granted — no notification rather
            // than crashing the agent-completion path.
            NotificationPermissionFlow.noteBlocked("task-finished", sessionId.take(8))
        }
    }

    /**
     * T298: cancel every notification posted on the
     * [CHANNEL_ID] channel. Called from MinisApp's foreground transition
     * (Activity start count 0 → 1) so the user never finds a stale "task
     * completed" entry waiting in the tray when they open the app — they
     * just saw the result, the notification has served its purpose.
     *
     * Implementation: walk [NotificationManager.activeNotifications] (API
     * 23+, lower bound is API 26 for our app) and cancel any whose
     * channelId matches ours. We can't filter by channel directly because
     * each notification id is the session hash — there's no single id to
     * cancel — and `cancelAll()` would also nuke the FG service banner.
     */
    fun cancelAllCompletedNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = ContextCompat.getSystemService(context, NotificationManager::class.java)
            ?: return
        try {
            val active = nm.activeNotifications ?: return
            for (sb in active) {
                if (sb.notification?.channelId == CHANNEL_ID) {
                    nm.cancel(sb.tag, sb.id)
                }
            }
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "cancelAllCompletedNotifications failed: ${t.message}")
        }
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = ContextCompat.getSystemService(context, NotificationManager::class.java)
            ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.notif_task_completed_channel_name),
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = context.getString(R.string.notif_task_completed_channel_description)
            setShowBadge(true)
        }
        manager.createNotificationChannel(channel)
    }

    companion object {
        private const val TAG = "TaskNotifier"
        const val CHANNEL_ID = "minis_task_completed"
    }
}
