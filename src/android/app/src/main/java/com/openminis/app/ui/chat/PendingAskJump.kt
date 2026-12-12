package com.openminis.app.ui.chat

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.QuestionMark
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.openminis.app.R
import com.openminis.app.agent.userask.PendingAsk
import com.openminis.app.agent.userask.UserAskCenter
import com.openminis.app.agent.userask.UserAskState
import com.openminis.app.ui.theme.ChatColors

/**
 * [PAR-261101-16] Where the "questions waiting" button goes next. Port of iOS
 * PendingAskJump (FEAT-261030-09, FIX-261030-19).
 *
 * Only asks whose card is in the list count. The number and the jump have to
 * agree: an ask whose message was deleted, rolled back or compacted is still
 * pending but has nowhere to jump to, and iOS showed a "2" that did nothing.
 * The sidebar badge keeps counting every pending ask on purpose: it says an
 * agent is waiting, this says there is a card to reach.
 */
internal object PendingAskJump {
    /** [flat] is the row in the flattened chat: higher is newer. */
    data class Card(val id: String, val flat: Int)

    /** Reachable cards, oldest first. A multi-question ask is one card. */
    fun reachable(pending: List<Pair<String, String>>, rows: Map<String, Int>): List<Card> {
        if (pending.isEmpty()) return emptyList()
        val byBlock = HashMap<String, Int>()
        for ((key, flat) in rows) {
            if (key.startsWith("tool:")) byBlock[key.substringAfterLast(':')] = flat
        }
        return pending.mapNotNull { (requestId, toolCallId) ->
            byBlock[toolCallId]?.let { Card(requestId, it) }
        }.sortedBy { it.flat }
    }

    /**
     * The card a tap goes to. After a landing, the one before it, wrapping from
     * the oldest to the newest; [from] holds its place when that card has been
     * answered, so the walk carries on from there. With no walk yet, the nearest
     * at or above [viewportTop], else the nearest below.
     */
    fun next(cards: List<Card>, from: Card?, viewportTop: Int): Card? {
        if (cards.isEmpty()) return null
        if (from != null) {
            val flat = cards.firstOrNull { it.id == from.id }?.flat ?: from.flat
            return cards.lastOrNull { it.flat < flat } ?: cards.last()
        }
        return cards.lastOrNull { it.flat <= viewportTop } ?: cards.first()
    }

    /** "3" before any tap, "2/3" once one has landed; k counts by age. */
    fun label(cards: List<Card>, landed: Card?): String {
        val k = cards.indexOfFirst { it.id == landed?.id }
        return if (k < 0) "${cards.size}" else "${k + 1}/${cards.size}"
    }
}

internal fun PendingAsk.isWaiting(nowMs: Long): Boolean =
    state == UserAskState.PENDING && (expiresAtMs == null || expiresAtMs > nowMs)

/**
 * Reads [rows] in its own scope: they change on every flatten, and reading
 * them in ChatScreen would recompose the whole screen for each streamed chunk.
 */
@Composable
internal fun PendingAskJumpButton(
    sessionId: String?,
    rows: () -> Map<String, Int>,
    viewportTop: () -> Int,
    onJump: (PendingAskJump.Card) -> Unit,
    modifier: Modifier = Modifier,
) {
    val asks by UserAskCenter.asks.collectAsState()
    val cards by remember(sessionId) {
        derivedStateOf {
            val now = System.currentTimeMillis()
            PendingAskJump.reachable(
                asks.values.filter { it.sessionId == sessionId && it.isWaiting(now) }
                    .map { it.requestId to it.toolCallId },
                rows(),
            )
        }
    }
    var landed by remember(sessionId) { mutableStateOf<PendingAskJump.Card?>(null) }
    // None left: the next tap starts from the viewport again.
    LaunchedEffect(cards.isEmpty()) { if (cards.isEmpty()) landed = null }
    if (cards.isEmpty()) return
    val description = stringResource(R.string.chat_questions_waiting, cards.size)
    Surface(
        shape = CircleShape,
        color = ChatColors.inputBg,
        contentColor = ChatColors.primaryText,
        modifier = modifier
            .shadow(4.dp, CircleShape)
            .semantics { contentDescription = description }
            .clickable {
                PendingAskJump.next(cards, landed, viewportTop())?.let {
                    landed = it
                    onJump(it)
                }
            },
    ) {
        Row(
            modifier = Modifier.heightIn(min = 36.dp).padding(horizontal = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Icon(Icons.Default.QuestionMark, contentDescription = null, modifier = Modifier.size(16.dp))
            Text(PendingAskJump.label(cards, landed), style = MaterialTheme.typography.labelMedium)
        }
    }
}
