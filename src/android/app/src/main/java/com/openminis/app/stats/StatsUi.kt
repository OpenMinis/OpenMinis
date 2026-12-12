package com.openminis.app.stats

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Shield
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringArrayResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.R
import com.openminis.app.ext.SettingsExtension
import com.openminis.app.ext.TopBanner
import com.openminis.app.ui.settings.SettingsRow
import com.openminis.app.ui.settings.SettingsSwitch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * [FEAT-261115-06] The first-run notice, wording as in the privacy draft,
 * section 3. Where consent is required nothing is counted or sent before
 * "Agree and turn on".
 *
 * [FEAT-261115-11] A banner under the chat title bar, not a dialog: the chat
 * stays usable and nothing waits for an answer. Three text buttons of the
 * same weight, wrapping to more lines when they do not fit:
 * - "Got it" / "Go to turn off" (opt-out) record that the notice was shown
 *   and take the banner away; the second also opens Settings > Privacy.
 *   [FIX-261119-18] They decide nothing else: where no consent is required
 *   reporting is on unless the Settings switch is off, tapped or not.
 * - "Agree and turn on" / "Don't turn on" (consent) record the answer.
 * - "Learn more" opens a short summary; the banner stays and nothing is
 *   recorded (in consent regions it is not consent).
 * Swiping the banner sideways only hides it until the app next comes to the
 * foreground: it is not an answer, so the notice is not recorded as shown
 * and, where consent is required, nothing is sent.
 */
internal class StatsTopBanner(private val engine: StatsEngine) : TopBanner {
    override val id = "stats-notice"

    @OptIn(ExperimentalLayoutApi::class)
    @Composable
    override fun Content(onDone: () -> Unit) {
        val context = LocalContext.current
        val consent = remember { engine.state.value.consentRequired }
        val scope = rememberCoroutineScope()
        var learnMore by remember { mutableStateOf(false) }
        fun act(block: () -> Unit) {
            onDone()
            scope.launch {
                withContext(Dispatchers.IO) { block() }
                StatsModule.choiceMade(engine)
            }
        }
        val swipe = rememberSwipeToDismissBoxState()
        LaunchedEffect(swipe.currentValue) {
            if (swipe.currentValue != SwipeToDismissBoxValue.Settled) onDone()
        }

        SwipeToDismissBox(state = swipe, backgroundContent = {}) {
            Surface(
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                shape = RoundedCornerShape(16.dp),
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
            ) {
                Column(Modifier.padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 4.dp)) {
                    Text(
                        stringResource(R.string.stats_notice_title),
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.padding(end = 8.dp),
                    )
                    Spacer(Modifier.height(4.dp))
                    Text(
                        stringResource(if (consent) R.string.stats_banner_body_consent else R.string.stats_banner_body),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(end = 8.dp),
                    )
                    FlowRow(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
                        TextButton(onClick = { learnMore = true }) {
                            Text(stringResource(R.string.stats_notice_learn_more))
                        }
                        if (consent) {
                            TextButton(onClick = { act { engine.answerConsent(false) } }) {
                                Text(stringResource(R.string.stats_notice_decline))
                            }
                            TextButton(onClick = { act { engine.answerConsent(true) } }) {
                                Text(stringResource(R.string.stats_notice_agree))
                            }
                        } else {
                            TextButton(onClick = {
                                act { engine.acknowledgeNotice() }
                                // To the switch, through the app's own settings link.
                                context.startActivity(
                                    Intent(Intent.ACTION_VIEW, Uri.parse("minis://settings/ext/${StatsModule.SECTION_ID}"))
                                        .setPackage(context.packageName)
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                                )
                            }) {
                                Text(stringResource(R.string.stats_notice_go_to_turn_off))
                            }
                            TextButton(onClick = { act { engine.acknowledgeNotice() } }) {
                                Text(stringResource(R.string.stats_notice_got_it))
                            }
                        }
                    }
                }
            }
        }
        if (learnMore) StatsLearnMoreDialog(onClose = { learnMore = false })
    }
}

/**
 * [FEAT-261115-11] "Learn more": what is and is not collected, how long it
 * is kept, where to change it, and the privacy policy link (a placeholder
 * line until the official build injects MINIS_STATS_PRIVACY_URL).
 */
@Composable
private fun StatsLearnMoreDialog(onClose: () -> Unit) {
    val context = LocalContext.current
    val url = StatsSettings.privacyUrl
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.stats_notice_title)) },
        text = {
            Column(Modifier.heightIn(max = 440.dp).verticalScroll(rememberScrollState())) {
                Text(stringResource(R.string.stats_learn_more_body))
                Spacer(Modifier.padding(top = 12.dp))
                if (url != null) {
                    TextButton(
                        onClick = {
                            runCatching {
                                context.startActivity(
                                    Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                                )
                            }
                        },
                    ) { Text(stringResource(R.string.stats_privacy_policy)) }
                } else {
                    Text(
                        stringResource(R.string.stats_privacy_policy_pending),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(android.R.string.ok)) } },
    )
}

/**
 * [FEAT-261115-06] Settings > Privacy: the switch and the three actions.
 * [UI-261115-24] Settings shows a "Privacy" row under About; these rows are
 * on the page it opens.
 */
internal fun statsSettingsSection(engine: StatsEngine) = SettingsExtension(
    id = StatsModule.SECTION_ID,
    title = { stringResource(R.string.stats_section_title) },
    icon = Icons.Outlined.Shield,
    content = { StatsSettingsRows(engine) },
)

@Composable
private fun StatsSettingsRows(engine: StatsEngine) {
    val state by engine.state.collectAsState()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var preview by remember { mutableStateOf<StatsPreview?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    val on = StatsLogic.collecting(state)

    val setEnabled: (Boolean) -> Unit = { checked ->
        scope.launch {
            withContext(Dispatchers.IO) { engine.setEnabled(checked) }
            StatsModule.choiceMade(engine)
        }
    }
    // [FEAT-261115-14] The privacy draft's sentence about the opt-out record
    // sits under the description. [FIX-261115-17] In the row's own slot: as
    // part of the subtitle it was cut after three lines ("... we send o...").
    SettingsRow(
        title = stringResource(R.string.stats_switch_title),
        subtitle = stringResource(R.string.stats_switch_subtitle),
        onClick = { setEnabled(!on) },
        showChevron = false,
        trailing = { SettingsSwitch(checked = on, onCheckedChange = setEnabled) },
        below = {
            Text(
                text = stringResource(R.string.stats_switch_optout_note),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        },
    )
    SettingsRow(
        title = stringResource(R.string.stats_view_data),
        onClick = { scope.launch { preview = withContext(Dispatchers.IO) { engine.preview() } } },
    )
    SettingsRow(
        title = stringResource(R.string.stats_reset_id),
        onClick = {
            scope.launch {
                withContext(Dispatchers.IO) { engine.resetIdentity() }
                Toast.makeText(context, R.string.stats_reset_done, Toast.LENGTH_SHORT).show()
            }
        },
    )
    SettingsRow(
        title = stringResource(R.string.stats_delete),
        titleColor = MaterialTheme.colorScheme.error,
        onClick = { if (!deleting) confirmDelete = true },
        showDivider = false,
    )

    preview?.let { p -> StatsPreviewDialog(p, onClose = { preview = null }) }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text(stringResource(R.string.stats_delete)) },
            text = { Text(stringResource(R.string.stats_delete_confirm)) },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = false
                    deleting = true
                    scope.launch {
                        val ok = withContext(Dispatchers.IO) { engine.deleteServerData() }
                        deleting = false
                        Toast.makeText(
                            context,
                            if (ok) R.string.stats_delete_done else R.string.stats_delete_failed,
                            Toast.LENGTH_LONG,
                        ).show()
                    }
                }) { Text(stringResource(R.string.stats_delete_action)) }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = false }) { Text(stringResource(android.R.string.cancel)) }
            },
        )
    }
}

/**
 * [FEAT-261115-11] "View data to be sent": one field per line, name on the
 * left, a readable value on the right - counts shown as the server's ranges
 * (privacy draft, section 4), never as tier codes. The raw JSON is one tap
 * away ("View raw data"), not the default view.
 */
@Composable
private fun StatsPreviewDialog(p: StatsPreview, onClose: () -> Unit) {
    var raw by remember { mutableStateOf(false) }
    val launches = stringArrayResource(R.array.stats_tier_launches)
    val usage = stringArrayResource(R.array.stats_tier_usage_time)
    val chats = stringArrayResource(R.array.stats_tier_chats)
    val turns = stringArrayResource(R.array.stats_tier_turns)
    val labels = listOf(
        R.string.stats_field_date, R.string.stats_field_launches, R.string.stats_field_usage_time,
        R.string.stats_field_new_chats, R.string.stats_field_active_chats, R.string.stats_field_chat_turns,
        R.string.stats_field_crashes, R.string.stats_field_app_version, R.string.stats_field_channel,
        R.string.stats_field_os, R.string.stats_field_language,
    ).map { stringResource(it) }

    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.stats_preview_title)) },
        text = {
            Column(Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState())) {
                when {
                    raw -> SelectionContainer {
                        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
                            Text(p.json, fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                        }
                    }
                    p.items.isEmpty() -> Text(stringResource(R.string.stats_preview_empty))
                    else -> p.items.forEachIndexed { i, r ->
                        if (i > 0) HorizontalDivider(Modifier.padding(vertical = 8.dp))
                        val values = listOf(
                            r.day,
                            launches[StatsLogic.sessionsTier(r.sessions)],
                            usage[StatsLogic.fgTier(r.fgSec)],
                            chats[StatsLogic.chatsTier(r.chatsCreated)],
                            chats[StatsLogic.chatsTier(r.activeChats)],
                            turns[StatsLogic.turnsTier(r.chatTurns)],
                            r.crashes.toString(),
                            p.env.appVer,
                            StatsLogic.channelLabel(p.env.channel),
                            p.env.os,
                            p.env.locale,
                        )
                        labels.zip(values).forEach { (k, v) -> StatsFieldRow(k, v) }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(android.R.string.ok)) } },
        dismissButton = {
            TextButton(onClick = { raw = !raw }) {
                Text(stringResource(if (raw) R.string.stats_preview_list else R.string.stats_preview_raw))
            }
        },
    )
}

/** Two aligned columns; either side wraps when long. */
@Composable
private fun StatsFieldRow(name: String, value: String) {
    Row(Modifier.fillMaxWidth().padding(vertical = 5.dp)) {
        Text(
            name,
            modifier = Modifier.weight(0.45f),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.width(12.dp))
        Text(
            value,
            modifier = Modifier.weight(0.55f),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurface,
            textAlign = TextAlign.End,
        )
    }
}
