package com.openminis.app.ui.fileguard

import android.widget.Toast
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.openminis.app.MinisApp
import com.openminis.app.R
import com.openminis.app.fileguard.FileGuardAnswer
import com.openminis.app.fileguard.FileGuardInitiator
import com.openminis.app.fileguard.FileGuardOperation
import com.openminis.app.fileguard.FileGuardPrompt
import com.openminis.app.fileguard.FileGuardRequestKey
import com.openminis.app.fileguard.FileGuardWiring

/**
 * [FEAT-261121-06] The delete guard's question, over whatever screen is up.
 *
 * Mounted once at the root of the activity (next to ConfigConfirmDialogHost),
 * not in the chat screen: the command that asks may belong to a chat that is
 * not on screen, to a scheduled run, or to the terminal. It cannot be
 * dismissed by Back or a tap outside - the shell that asked stands still
 * until one of the buttons is tapped (or the question times out).
 *
 * Contents and buttons follow iOS FileGuardPromptView. [FEAT-261121-07] With
 * the Trash on the first button is "Move to Trash"; a file the Trash cannot
 * take gets a question of its own, whose first button deletes for good.
 * [FEAT-261121-08] With the Trash off the dialog offers to turn it on
 * ("Turn On Trash and Allow", then this delete already goes there) until the
 * user taps "Don't Suggest Trash Again"; without the offer it is what it was
 * before the Trash existed.
 */
@Composable
fun FileGuardPromptHost() {
    val prompt by FileGuardWiring.prompt.collectAsState()
    val current = prompt ?: return
    FileGuardPromptDialog(current)
}

@Composable
private fun FileGuardPromptDialog(prompt: FileGuardPrompt) {
    val context = LocalContext.current
    val sessionId = prompt.initiator.sessionId
    var chatTitle by remember(sessionId) { mutableStateOf<String?>(null) }
    var titleLooked by remember(sessionId) { mutableStateOf(sessionId == null) }
    LaunchedEffect(sessionId) {
        if (sessionId != null) {
            chatTitle = runCatching {
                (context.applicationContext as? MinisApp)?.chatRepositoryOrNull?.getSession(sessionId)?.title
            }.getOrNull()?.takeIf { it.isNotBlank() }
            titleLooked = true
        }
    }
    val askedBy = when {
        prompt.initiator is FileGuardInitiator.Terminal -> stringResource(R.string.file_guard_asker_terminal)
        chatTitle != null -> chatTitle!!
        titleLooked -> stringResource(R.string.file_guard_asker_untitled_chat)
        else -> ""
    }
    val replace = prompt.operation == FileGuardOperation.REPLACE
    val withoutTrash = prompt.stage == FileGuardRequestKey.Stage.WITHOUT_TRASH
    val toTrash = prompt.trashEnabled && !withoutTrash

    Dialog(
        onDismissRequest = { /* one of the buttons, or the time limit */ },
        properties = DialogProperties(dismissOnBackPress = false, dismissOnClickOutside = false, usePlatformDefaultWidth = false),
    ) {
        Box(modifier = Modifier.fillMaxWidth().padding(horizontal = 24.dp), contentAlignment = Alignment.Center) {
            Surface(
                shape = RoundedCornerShape(24.dp),
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                tonalElevation = 6.dp,
                modifier = Modifier.fillMaxWidth().testTag("file_guard_prompt"),
            ) {
                Column(
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 20.dp).verticalScroll(rememberScrollState()),
                ) {
                    Text(
                        text = stringResource(
                            when {
                                withoutTrash -> R.string.file_trash_title_cannot
                                replace -> R.string.file_guard_title_replace
                                else -> R.string.file_guard_title_delete
                            },
                        ),
                        style = MaterialTheme.typography.titleLarge,
                    )
                    Spacer(Modifier.height(14.dp))
                    PromptRow(stringResource(R.string.file_guard_row_folder), prompt.folderName ?: prompt.folderGuestPath)
                    Spacer(Modifier.height(10.dp))
                    PromptRow(stringResource(R.string.file_guard_row_files), null) {
                        Column {
                            for (path in prompt.samplePaths) {
                                Text(
                                    text = path.removePrefix(prompt.folderGuestPath + "/"),
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 13.sp,
                                    lineHeight = 18.sp,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            val more = prompt.waitingCount - prompt.samplePaths.size
                            if (more > 0) {
                                Text(
                                    text = stringResource(R.string.file_guard_more_waiting, more),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    }
                    Spacer(Modifier.height(10.dp))
                    PromptRow(stringResource(R.string.file_guard_row_asked_by), askedBy)
                    Spacer(Modifier.height(14.dp))
                    // What happens to the files if the user allows.
                    Text(
                        text = when {
                            withoutTrash -> stringResource(R.string.file_trash_consequence_cannot)
                            toTrash -> stringResource(
                                R.string.file_trash_consequence_trash,
                                pluralStringResource(R.plurals.file_trash_days, prompt.trashRetentionDays, prompt.trashRetentionDays),
                            )
                            replace -> stringResource(R.string.file_guard_consequence_replace)
                            else -> stringResource(R.string.file_guard_consequence_delete)
                        },
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (withoutTrash) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.testTag("file_guard_consequence"),
                    )
                    if (toTrash && prompt.crossVolume) {
                        Spacer(Modifier.height(6.dp))
                        Text(
                            text = stringResource(R.string.file_trash_consequence_cross),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (prompt.othersWaiting > 0) {
                        Spacer(Modifier.height(8.dp))
                        Text(
                            text = stringResource(R.string.file_guard_other_requests, prompt.othersWaiting),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    Spacer(Modifier.height(18.dp))
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (prompt.suggestTrash) {
                            // First-time offer: one tap turns the Trash on and
                            // allows this delete, which then already goes there.
                            Button(
                                onClick = {
                                    FileGuardWiring.answerPrompt(prompt.id, FileGuardAnswer.ENABLE_TRASH_AND_ALLOW)
                                    // The only hint of where the Trash is.
                                    Toast.makeText(context, context.getString(R.string.file_trash_now_on), Toast.LENGTH_LONG).show()
                                },
                                colors = ButtonDefaults.filledTonalButtonColors(),
                                modifier = Modifier.fillMaxWidth().testTag("file_guard_enable_trash"),
                            ) { Text(stringResource(R.string.file_trash_turn_on_allow)) }
                            Text(
                                text = stringResource(
                                    R.string.file_trash_suggest_caption,
                                    pluralStringResource(R.plurals.file_trash_days, prompt.trashRetentionDays, prompt.trashRetentionDays),
                                ),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        Button(
                            onClick = { FileGuardWiring.answerPrompt(prompt.id, FileGuardAnswer.ALLOW_ONCE) },
                            // A file that goes to the Trash can be put back:
                            // the button is not the colour of a loss - and not
                            // the colour of "Don't Allow" either, which stays
                            // the one filled button.
                            colors = if (toTrash) ButtonDefaults.filledTonalButtonColors() else ButtonDefaults.buttonColors(
                                containerColor = MaterialTheme.colorScheme.error,
                                contentColor = MaterialTheme.colorScheme.onError,
                            ),
                            modifier = Modifier.fillMaxWidth().testTag("file_guard_allow_once"),
                        ) {
                            Text(
                                stringResource(
                                    when {
                                        withoutTrash -> R.string.file_trash_delete_permanently
                                        toTrash -> R.string.file_trash_move
                                        prompt.suggestTrash -> R.string.file_trash_allow_without
                                        else -> R.string.file_guard_allow_once
                                    },
                                ),
                            )
                        }
                        if (prompt.canAllowForSession) {
                            OutlinedButton(
                                onClick = { FileGuardWiring.answerPrompt(prompt.id, FileGuardAnswer.ALLOW_FOR_SESSION) },
                                modifier = Modifier.fillMaxWidth().testTag("file_guard_allow_session"),
                            ) {
                                Text(
                                    stringResource(
                                        if (prompt.initiator is FileGuardInitiator.Terminal) R.string.file_guard_allow_terminal
                                        else R.string.file_guard_allow_session,
                                    ),
                                )
                            }
                        }
                        Button(
                            onClick = { FileGuardWiring.answerPrompt(prompt.id, FileGuardAnswer.DENY) },
                            modifier = Modifier.fillMaxWidth().testTag("file_guard_deny"),
                        ) { Text(stringResource(R.string.file_guard_deny), fontWeight = FontWeight.SemiBold) }
                        if (prompt.suggestTrash) {
                            TextButton(
                                onClick = { FileGuardWiring.hideTrashSuggestion() },
                                modifier = Modifier.fillMaxWidth().testTag("file_guard_hide_suggestion"),
                            ) {
                                Text(
                                    stringResource(R.string.file_trash_dont_suggest),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                        if (prompt.canStopCommand) {
                            TextButton(
                                onClick = { FileGuardWiring.answerPrompt(prompt.id, FileGuardAnswer.STOP_COMMAND) },
                                modifier = Modifier.fillMaxWidth().testTag("file_guard_stop"),
                            ) { Text(stringResource(R.string.file_guard_stop_command)) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PromptRow(label: String, value: String?, content: (@Composable () -> Unit)? = null) {
    Row(verticalAlignment = Alignment.Top) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.width(84.dp),
        )
        if (content != null) {
            Box(modifier = Modifier.weight(1f)) { content() }
        } else {
            Text(
                text = value.orEmpty(),
                style = MaterialTheme.typography.bodyMedium,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
        }
    }
}
