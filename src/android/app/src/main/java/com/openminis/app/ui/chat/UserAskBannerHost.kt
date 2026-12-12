package com.openminis.app.ui.chat

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.QuestionMark
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import com.openminis.app.R
import com.openminis.app.agent.userask.PendingAsk
import com.openminis.app.agent.userask.UserAskAnswerSource
import com.openminis.app.agent.userask.UserAskBannerQueue
import com.openminis.app.agent.userask.UserAskCenter
import com.openminis.app.agent.userask.UserAskNotificationPlan
import com.openminis.app.service.SessionUnreadStore
import kotlinx.coroutines.delay

private const val POLL_MS = 250L

/**
 * [PAR-261101-17] A question waiting in another chat, over every screen: tap
 * opens the chat, long press answers it here, a swipe up puts it away. The ask
 * keeps waiting after the banner goes, and the sidebar badge still shows it.
 * Rules live in [UserAskBannerQueue]; answers take the notification's path, so
 * first come, first served and the stale-question guard hold here as well.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun UserAskBannerHost(onOpenSession: (String) -> Unit) {
    val asks by UserAskCenter.asks.collectAsState()
    val queue = remember { UserAskBannerQueue() }
    var shown by remember { mutableStateOf(queue.shown) }
    val keyboardUp by rememberUpdatedState(WindowInsets.isImeVisible)
    val latestAsks by rememberUpdatedState(asks)
    val anyPending = remember(asks) {
        val now = System.currentTimeMillis()
        asks.values.any { it.isWaiting(now) }
    }
    LaunchedEffect(anyPending) {
        // The chat on screen and the keyboard have no change event to follow,
        // so they are looked at while something is waiting, and only then.
        do {
            val now = System.currentTimeMillis()
            queue.update(
                pending = latestAsks.values.filter { it.isWaiting(now) }
                    .sortedBy { it.createdAtMs }
                    .map { UserAskBannerQueue.Item(it.requestId, it.sessionId) },
                viewing = SessionUnreadStore::isViewing,
                keyboardUp = keyboardUp,
                foreground = ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED),
                nowMs = now,
            )
            shown = queue.shown
            if (anyPending) delay(POLL_MS)
        } while (anyPending)
    }
    val haptics = LocalHapticFeedback.current
    LaunchedEffect(shown.current) {
        if (shown.current != null) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
    }
    val ask = shown.current?.let { asks[it] }
    // Kept through the exit animation, when the queue has already moved on.
    val lastAsk = remember { arrayOfNulls<PendingAsk>(1) }
    if (ask != null) lastAsk[0] = ask
    Box(Modifier.fillMaxWidth().statusBarsPadding(), contentAlignment = Alignment.TopCenter) {
        AnimatedVisibility(
            visible = ask != null,
            enter = slideInVertically { -it } + fadeIn(),
            exit = slideOutVertically { -it } + fadeOut(),
        ) {
            val current = lastAsk[0] ?: return@AnimatedVisibility
            UserAskBanner(
                ask = current,
                expanded = shown.expanded,
                queued = shown.queued,
                onOpen = {
                    queue.dismiss(System.currentTimeMillis())
                    shown = queue.shown
                    onOpenSession(current.sessionId)
                },
                onExpand = {
                    val now = System.currentTimeMillis()
                    if (shown.expanded) queue.collapse(now) else queue.expand(now)
                    shown = queue.shown
                },
                onDismiss = {
                    queue.dismiss(System.currentTimeMillis())
                    shown = queue.shown
                },
            )
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun UserAskBanner(
    ask: PendingAsk,
    expanded: Boolean,
    queued: Int,
    onOpen: () -> Unit,
    onExpand: () -> Unit,
    onDismiss: () -> Unit,
) {
    val content = UserAskNotificationPlan.content(ask) ?: return
    val swipePx = with(LocalDensity.current) { 32.dp.toPx() }
    val currentDismiss by rememberUpdatedState(onDismiss)
    Surface(
        shape = RoundedCornerShape(18.dp),
        tonalElevation = 3.dp,
        shadowElevation = 8.dp,
        modifier = Modifier
            .padding(horizontal = 12.dp, vertical = 8.dp)
            .widthIn(max = 560.dp)
            .fillMaxWidth()
            .pointerInput(Unit) {
                var travelled = 0f
                detectVerticalDragGestures(
                    onDragStart = { travelled = 0f },
                    onVerticalDrag = { _, dy -> travelled += dy },
                    onDragEnd = { if (travelled < -swipePx) currentDismiss() },
                )
            }
            .combinedClickable(onClick = onOpen, onLongClick = onExpand),
    ) {
        Column(Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Default.QuestionMark, contentDescription = null, modifier = Modifier.size(18.dp))
                Text(
                    ask.sessionTitle?.takeIf { it.isNotBlank() }
                        ?: stringResource(R.string.user_ask_notif_channel_name),
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (queued > 0) Text("+$queued", style = MaterialTheme.typography.labelMedium)
            }
            Text(
                content.body,
                style = MaterialTheme.typography.bodyMedium,
                maxLines = if (expanded) 6 else 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = 2.dp),
            )
            if (expanded) BannerAnswers(ask, content, onOpen)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun BannerAnswers(ask: PendingAsk, content: UserAskNotificationPlan.Content, onOpen: () -> Unit) {
    fun answer(actionId: String, text: String? = null) {
        UserAskCenter.answerFromNotification(
            ask.requestId, content.index, actionId, text, UserAskAnswerSource.APP,
        )
    }
    var reply by remember(ask.requestId, content.index) { mutableStateOf("") }
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        modifier = Modifier.padding(top = 4.dp).fillMaxWidth(),
    ) {
        when (content.layout) {
            UserAskNotificationPlan.Layout.CONFIRM -> {
                TextButton(onClick = { answer(UserAskNotificationPlan.ACTION_CANCEL) }) {
                    Text(stringResource(R.string.user_ask_cancel))
                }
                TextButton(onClick = { answer(UserAskNotificationPlan.ACTION_ALLOW) }) {
                    Text(stringResource(R.string.user_ask_allow))
                }
            }
            UserAskNotificationPlan.Layout.OPTIONS -> {
                val options = ask.questions[content.index].options.orEmpty()
                for (i in content.optionButtons) {
                    TextButton(onClick = { answer(UserAskNotificationPlan.optionActionId(i)) }) {
                        Text(options[i].label, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
            UserAskNotificationPlan.Layout.REPLY_ONLY -> Unit
            UserAskNotificationPlan.Layout.OPEN_ONLY -> TextButton(onClick = onOpen) {
                Text(stringResource(R.string.user_ask_notif_open_app))
            }
        }
    }
    if (content.textReply) {
        OutlinedTextField(
            value = reply,
            onValueChange = { reply = it },
            placeholder = { Text(stringResource(R.string.user_ask_other)) },
            singleLine = true,
            trailingIcon = {
                IconButton(enabled = reply.isNotBlank(), onClick = { answer(UserAskNotificationPlan.ACTION_OTHER, reply) }) {
                    Icon(Icons.AutoMirrored.Filled.Send, contentDescription = stringResource(R.string.user_ask_other))
                }
            },
            modifier = Modifier.fillMaxWidth(),
        )
    }
}
