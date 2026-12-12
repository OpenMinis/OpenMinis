package com.openminis.app.ui.chat

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Lightbulb
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.R
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.ui.theme.ChatColors

/**
 * [PAR-261118-01] The tip in the middle of the very first New Chat: how the
 * folders under /var/minis are laid out, and a way into the chat's files.
 * Port of iOS `EmptyChatDirectoryTimeline`, which Android never had - a
 * tester's side-by-side recording of a fresh install showed the card on iOS
 * and an empty page here.
 */
object EmptyChatHintRule {
    /**
     * A first-launch hint, as on iOS: only on a draft that has not been
     * saved, with nothing in it, while this device holds no chat at all.
     * [totalSessions] null (not counted yet) shows nothing, so the card never
     * flashes for someone who has chats.
     */
    fun shown(isUnsavedDraft: Boolean, messagesEmpty: Boolean, totalSessions: Int?): Boolean =
        isUnsavedDraft && messagesEmpty && totalSessions == 0

    /** "a **b** c" with the marked words in semibold; an unmatched marker is kept as text. */
    fun emphasized(text: String): AnnotatedString = buildAnnotatedString {
        var i = 0
        while (i < text.length) {
            val open = text.indexOf("**", i)
            val close = if (open < 0) -1 else text.indexOf("**", open + 2)
            if (open < 0 || close < 0) {
                append(text.substring(i))
                break
            }
            append(text.substring(i, open))
            withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(text.substring(open + 2, close)) }
            i = close + 2
        }
    }
}

/** Counts the chats once and shows the card when [EmptyChatHintRule] says so. */
@Composable
internal fun EmptyChatWorkspaceHint(
    sessionId: String,
    messagesEmpty: Boolean,
    chatRepository: ChatRepository,
    onBrowse: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var total by remember(sessionId) { mutableStateOf<Int?>(null) }
    LaunchedEffect(sessionId) { total = chatRepository.dao.sessionCount() }
    // A draft keeps its "__new__" route id; it is unsaved until that id resolves to a real one.
    val unsaved = ChatViewModelStore.rememberPersistedId(sessionId).startsWith(NEW_CHAT_PREFIX)
    if (!EmptyChatHintRule.shown(unsaved, messagesEmpty, total)) return
    WorkspaceHintCard(
        title = stringResource(R.string.empty_chat_hint_title),
        perChat = stringResource(R.string.empty_chat_hint_per_chat),
        shared = stringResource(R.string.empty_chat_hint_shared),
        browse = stringResource(R.string.chat_menu_browse_chat_files),
        onBrowse = onBrowse,
        modifier = modifier,
    )
}

private const val NEW_CHAT_PREFIX = "__new__"

/** The card itself; its texts are given, so it can be drawn on its own. */
@Composable
internal fun WorkspaceHintCard(
    title: String,
    perChat: String,
    shared: String,
    browse: String,
    onBrowse: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(16.dp)
    Column(
        verticalArrangement = Arrangement.spacedBy(8.dp),
        modifier = modifier
            .padding(horizontal = 24.dp)
            .widthIn(max = 460.dp)
            .fillMaxWidth()
            .clip(shape)
            .background(ChatColors.secondaryBg.copy(alpha = 0.6f))
            .border(0.5.dp, ChatColors.toolBorder, shape)
            .padding(horizontal = 12.dp, vertical = 10.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(Icons.Outlined.Lightbulb, contentDescription = null, tint = ChatColors.secondaryText, modifier = Modifier.size(13.dp))
            Text(
                title,
                fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.SemiBold, color = ChatColors.secondaryText,
            )
        }
        Text(
            EmptyChatHintRule.emphasized(perChat),
            fontSize = 12.sp, lineHeight = 17.sp, color = ChatColors.primaryText,
        )
        Text(
            EmptyChatHintRule.emphasized(shared),
            fontSize = 12.sp, lineHeight = 17.sp, color = ChatColors.primaryText,
        )
        Row(modifier = Modifier.fillMaxWidth().padding(top = 2.dp), horizontalArrangement = Arrangement.End) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                modifier = Modifier
                    .clip(CircleShape)
                    .background(ChatColors.secondaryBg)
                    .border(0.5.dp, ChatColors.toolBorder, CircleShape)
                    .clickable(role = Role.Button, onClick = onBrowse)
                    .padding(horizontal = 10.dp, vertical = 5.dp),
            ) {
                Icon(Icons.Outlined.Folder, contentDescription = null, tint = ChatColors.primaryText, modifier = Modifier.size(12.dp))
                Text(
                    browse,
                    fontSize = 11.sp, lineHeight = 15.sp, fontWeight = FontWeight.SemiBold, color = ChatColors.primaryText,
                )
            }
        }
    }
}
