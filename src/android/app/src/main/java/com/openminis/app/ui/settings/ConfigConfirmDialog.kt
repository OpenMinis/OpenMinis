package com.openminis.app.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.openminis.app.R
import com.openminis.app.config.ConfigRisk
import com.openminis.app.config.confirm.ConfigConfirmationGate
import com.openminis.app.config.confirm.PendingConfigChange
import com.openminis.app.config.confirm.PendingConfigChangeItem
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.ui.components.MinisOutlinedButton

/**
 * Root-level confirmation dialog for every minis-config write.
 * Mirrors iOS `ConfigConfirmSheet`. Mounted in [com.openminis.app.MainActivity]
 * so it shows over any active screen. Bound to
 * [ConfigConfirmationGate.pending].
 *
 * Per-row toggles let the user reject individual items in a `set-batch`;
 * dismissing without buttons is disabled to force an explicit decision.
 *
 * [UI-261114-08] Redesigned. It was a stock AlertDialog: every row put its
 * name and its switch in one unweighted row, so a long setting name ran under
 * the switch or pushed it out of the card, and the old and new values sat side
 * by side on one line and cut each other off. Now:
 *  - a card of its own width (the platform dialog is narrow) with a header
 *    (what is being asked, by which command, how many rows are still on), a
 *    scrolling list and two full-width buttons that never scroll away;
 *  - each change is one card: what kind of change, the setting's name, its
 *    path, then the old value over the new one, each on lines of its own;
 *  - the name takes the width the switch leaves, on up to three lines;
 *  - a single change shows no switch: Apply and Cancel already decide it;
 *  - Apply turns red when a change that is still on is destructive.
 */
@Composable
fun ConfigConfirmDialogHost() {
    val pending by ConfigConfirmationGate.pending.collectAsState()
    val change = pending ?: return
    ConfigConfirmDialog(change)
}

@Composable
private fun ConfigConfirmDialog(change: PendingConfigChange) {
    // Local copy so per-row toggles update immediately even though the
    // underlying [PendingConfigChange] is immutable.
    val workingItems = remember(change.id) {
        mutableStateListOf<PendingConfigChangeItem>().also { it.addAll(change.items) }
    }
    LaunchedEffect(change.id) {
        workingItems.clear()
        workingItems.addAll(change.items)
    }

    Dialog(
        onDismissRequest = { /* force explicit Apply / Cancel */ },
        properties = DialogProperties(
            dismissOnBackPress = false,
            dismissOnClickOutside = false,
            // The platform width (about 280-560dp minus wide margins) left the
            // values too little room on a phone.
            usePlatformDefaultWidth = false,
        ),
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(CONFIRM_MAX_HEIGHT_FRACTION)
                .padding(horizontal = 20.dp),
            contentAlignment = Alignment.Center,
        ) {
            ConfigConfirmCard(
                items = workingItems,
                caption = change.caption,
                onToggle = { id, approved ->
                    val idx = workingItems.indexOfFirst { it.id == id }
                    if (idx >= 0) workingItems[idx] = workingItems[idx].copy(isApproved = approved)
                },
                onApply = { ConfigConfirmationGate.userApprove(workingItems.toList()) },
                onCancel = { ConfigConfirmationGate.userReject() },
            )
        }
    }
}

/**
 * The dialog's own words. A parameter of the card so a test can lay it out
 * without the app's resources; the app always takes [configConfirmStrings].
 */
internal data class ConfigConfirmStrings(
    val title: String,
    val cancel: String,
    val apply: String,
    val rejectAll: String,
    val riskDestructive: String,
    val riskSensitive: String,
    val summaryHeader: String,
)

@Composable
internal fun configConfirmStrings(count: Int): ConfigConfirmStrings = ConfigConfirmStrings(
    // [T-config-confirm-i18n] iOS ConfigConfirmSheet keys "Confirm %lld
    // changes" / "Confirm change"; no plural variants there either.
    title = if (count > 1) {
        stringResource(R.string.config_confirm_title_many, count)
    } else {
        stringResource(R.string.config_confirm_title_one)
    },
    cancel = stringResource(R.string.config_confirm_cancel),
    apply = stringResource(R.string.config_confirm_apply),
    rejectAll = stringResource(R.string.config_confirm_reject_all),
    riskDestructive = stringResource(R.string.config_confirm_risk_destructive),
    riskSensitive = stringResource(R.string.config_confirm_risk_sensitive),
    summaryHeader = stringResource(R.string.config_audit_summary_header),
)

/** Tags the layout tests find the dialog's parts by. */
internal object ConfigConfirmTags {
    const val ROW = "config-confirm-row"
    const val NAME = "config-confirm-name"
    const val SWITCH = "config-confirm-switch"
    const val OLD_VALUE = "config-confirm-old"
    const val NEW_VALUE = "config-confirm-new"
    const val CANCEL = "config-confirm-cancel"
    const val APPLY = "config-confirm-apply"
}

/** The dialog never takes the whole screen: the app behind stays visible. */
private const val CONFIRM_MAX_HEIGHT_FRACTION = 0.86f

/** The dialog's card. Stateless, so tests can render it without a window. */
@Composable
internal fun ConfigConfirmCard(
    items: List<PendingConfigChangeItem>,
    caption: String?,
    onToggle: (id: String, approved: Boolean) -> Unit,
    onApply: () -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
    strings: ConfigConfirmStrings = configConfirmStrings(items.size),
) {
    val isBatch = items.size > 1
    val approved = items.filter { it.isApproved }
    val localize = rememberReadableLocalizer()
    // [T-config-readable] Batch summary: the readable sentences of the rows
    // still switched on, grouped by the record they touch. Updates live as
    // rows are toggled.
    val summaryLines = if (isBatch) configSummaryLines(items, localize) else emptyList()

    Surface(
        modifier = modifier.widthIn(max = 520.dp).fillMaxWidth(),
        shape = RoundedCornerShape(28.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        tonalElevation = 6.dp,
    ) {
        Column(Modifier.padding(top = 20.dp, bottom = 16.dp)) {
            ConfirmHeader(
                title = strings.title,
                caption = caption,
                // Digits only, so it needs no translation.
                count = if (isBatch) "${approved.size}/${items.size}" else null,
            )
            LazyColumn(
                // Takes what the header and the buttons leave, and no more
                // than its rows need.
                modifier = Modifier.weight(1f, fill = false).padding(top = 14.dp),
                contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 16.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                items(items, key = { it.id }) { item ->
                    ConfirmRow(
                        item = item,
                        localize = localize,
                        strings = strings,
                        // One change is decided by Apply / Cancel alone.
                        onToggle = if (isBatch) { value -> onToggle(item.id, value) } else null,
                    )
                }
                if (summaryLines.isNotEmpty()) {
                    item(key = "readable-summary") { ConfirmSummary(strings.summaryHeader, summaryLines) }
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                MinisOutlinedButton(onClick = onCancel, modifier = Modifier.weight(1f).testTag(ConfigConfirmTags.CANCEL)) {
                    Text(strings.cancel, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                val destructive = approved.any { it.risk == ConfigRisk.DESTRUCTIVE }
                MinisButton(
                    onClick = onApply,
                    enabled = items.isNotEmpty(),
                    modifier = Modifier.weight(1f).testTag(ConfigConfirmTags.APPLY),
                    colors = if (destructive) {
                        ButtonDefaults.buttonColors(
                            containerColor = MaterialTheme.colorScheme.error,
                            contentColor = MaterialTheme.colorScheme.onError,
                        )
                    } else {
                        ButtonDefaults.buttonColors()
                    },
                ) {
                    Text(
                        if (approved.isEmpty()) strings.rejectAll else strings.apply,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

@Composable
private fun ConfirmHeader(title: String, caption: String?, count: String?) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .size(40.dp)
                .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.14f), RoundedCornerShape(12.dp)),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = Icons.Outlined.Tune,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(22.dp),
            )
        }
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.SemiBold, lineHeight = 22.sp),
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (!caption.isNullOrEmpty()) {
                // The command that asked, as the agent typed it.
                Text(
                    text = caption,
                    style = MONO_SMALL,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (count != null) {
            Spacer(Modifier.width(12.dp))
            Text(
                text = count,
                style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold, lineHeight = 16.sp),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                modifier = Modifier
                    .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f), RoundedCornerShape(50))
                    .padding(horizontal = 10.dp, vertical = 4.dp),
            )
        }
    }
}

/**
 * One change. [onToggle] null: a change with no switch of its own (the dialog
 * holds only this one).
 */
@Composable
private fun ConfirmRow(
    item: PendingConfigChangeItem,
    localize: (String) -> String?,
    strings: ConfigConfirmStrings,
    onToggle: ((Boolean) -> Unit)?,
) {
    val shape = RoundedCornerShape(16.dp)
    // A switched-off row fades, as on iOS (opacity 0.45). The switch itself
    // stays at full strength: it is what turns the row back on.
    val fade = if (item.isApproved) 1f else 0.45f
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(MaterialTheme.colorScheme.surface)
            .then(
                if (onToggle != null) {
                    // The whole card toggles, so the switch needs no 48dp box
                    // of its own (see SettingsSwitch).
                    Modifier.toggleable(value = item.isApproved, role = Role.Switch, onValueChange = onToggle)
                } else {
                    Modifier
                },
            )
            .testTag(ConfigConfirmTags.ROW)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            // The name takes exactly the width the switch leaves and wraps
            // inside it; it can neither run under the switch nor push it out.
            Column(Modifier.weight(1f).alpha(fade), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                VerbBadge(item.verb)
                Text(
                    text = item.displayName,
                    style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.SemiBold, lineHeight = 22.sp),
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 3,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.testTag(ConfigConfirmTags.NAME),
                )
            }
            if (onToggle != null) {
                Spacer(Modifier.width(12.dp))
                // Display only: the card handles the tap.
                SettingsSwitch(
                    checked = item.isApproved,
                    onCheckedChange = null,
                    modifier = Modifier.testTag(ConfigConfirmTags.SWITCH),
                )
            }
        }
        Column(Modifier.alpha(fade), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                text = item.path,
                style = MONO_SMALL,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (item.oldDisplay.isNotEmpty() || item.newDisplay.isNotEmpty()) {
                ValueChange(old = item.oldDisplay, new = item.newDisplay, newColor = riskColor(item.risk))
            }
            // [T-config-readable] What the raw values above mean, in words.
            val readable = item.readable?.displayText(localize).orEmpty()
            if (readable.isNotEmpty()) {
                Row(verticalAlignment = Alignment.Top) {
                    Icon(
                        imageVector = Icons.Outlined.ChatBubbleOutline,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(top = 3.dp).size(14.dp),
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        text = readable,
                        style = MaterialTheme.typography.bodyMedium.copy(lineHeight = 20.sp),
                        color = MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.weight(1f),
                    )
                }
            }
            when (item.risk) {
                ConfigRisk.DESTRUCTIVE -> RiskHint(
                    text = strings.riskDestructive,
                    color = MaterialTheme.colorScheme.error,
                    icon = Icons.Filled.Warning,
                )
                // iOS: exclamationmark.circle for a sensitive change.
                ConfigRisk.SENSITIVE -> RiskHint(
                    text = strings.riskSensitive,
                    color = SENSITIVE_COLOR,
                    icon = Icons.Outlined.ErrorOutline,
                )
                else -> Unit
            }
        }
    }
}

/**
 * The old value over the new one, each on lines of its own: side by side they
 * shared one line and a long value cut the other off. An added row has only a
 * new value, a removed one only the old.
 */
@Composable
private fun ValueChange(old: String, new: String, newColor: Color) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.05f), RoundedCornerShape(10.dp))
            .padding(horizontal = 10.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        if (old.isNotEmpty()) {
            Text(
                text = old,
                style = MONO_VALUE,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                // Struck through only when something replaces it; a removed
                // row's value is the thing being removed and stays readable.
                textDecoration = if (new.isNotEmpty()) TextDecoration.LineThrough else null,
                maxLines = VALUE_MAX_LINES,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.testTag(ConfigConfirmTags.OLD_VALUE),
            )
        }
        if (new.isNotEmpty()) {
            Row(verticalAlignment = Alignment.Top) {
                Icon(
                    imageVector = Icons.AutoMirrored.Filled.ArrowForward,
                    contentDescription = null,
                    tint = newColor,
                    modifier = Modifier.padding(top = 2.dp).size(14.dp),
                )
                Spacer(Modifier.width(6.dp))
                Text(
                    text = new,
                    style = MONO_VALUE.copy(fontWeight = FontWeight.Medium),
                    color = newColor,
                    maxLines = VALUE_MAX_LINES,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).testTag(ConfigConfirmTags.NEW_VALUE),
                )
            }
        }
    }
}

private const val VALUE_MAX_LINES = 4

@Composable
private fun ConfirmSummary(header: String, lines: List<String>) {
    Column(
        modifier = Modifier.fillMaxWidth().padding(start = 4.dp, end = 4.dp, top = 4.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = header,
            style = MaterialTheme.typography.labelMedium.copy(lineHeight = 16.sp),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        lines.forEach { line ->
            Row(verticalAlignment = Alignment.Top) {
                Text(
                    "•",
                    style = MaterialTheme.typography.bodyMedium.copy(lineHeight = 20.sp),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    text = line,
                    style = MaterialTheme.typography.bodyMedium.copy(lineHeight = 20.sp),
                    color = MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

/** What kind of change the row is, as a tinted label in the verb's colour. */
@Composable
private fun VerbBadge(verb: String) {
    val color = when (verb.lowercase()) {
        "remove", "delete" -> MaterialTheme.colorScheme.error
        "add", "create" -> Color(0xFF388E3C)
        "hide" -> MaterialTheme.colorScheme.outline
        "show" -> Color(0xFF1976D2)
        "revert" -> Color(0xFF8E5CD9)
        else -> MaterialTheme.colorScheme.primary
    }
    Text(
        text = verb.uppercase(),
        style = MaterialTheme.typography.labelSmall.copy(
            fontSize = 10.sp,
            lineHeight = 14.sp,
            fontFamily = FontFamily.Monospace,
            fontWeight = FontWeight.SemiBold,
        ),
        color = color,
        maxLines = 1,
        modifier = Modifier
            .background(color.copy(alpha = 0.14f), RoundedCornerShape(6.dp))
            .padding(horizontal = 6.dp, vertical = 2.dp),
    )
}

@Composable
private fun RiskHint(text: String, color: Color, icon: ImageVector) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(color.copy(alpha = 0.12f), RoundedCornerShape(10.dp))
            .padding(horizontal = 10.dp, vertical = 8.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = color,
            modifier = Modifier.padding(top = 1.dp).size(16.dp),
        )
        Spacer(Modifier.width(8.dp))
        // Weighted: a long translation wraps under itself, not off the card.
        Text(
            text = text,
            style = MaterialTheme.typography.bodySmall.copy(lineHeight = 18.sp),
            color = color,
            modifier = Modifier.weight(1f),
        )
    }
}

private val SENSITIVE_COLOR = Color(0xFFE65100)

// Explicit line heights: small text otherwise inherits the theme's 24sp and
// every row stands far taller than its text.
private val MONO_SMALL = androidx.compose.ui.text.TextStyle(
    fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 16.sp,
)
private val MONO_VALUE = androidx.compose.ui.text.TextStyle(
    fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 18.sp,
)

@Composable
private fun riskColor(risk: ConfigRisk): Color = when (risk) {
    ConfigRisk.DESTRUCTIVE -> MaterialTheme.colorScheme.error
    ConfigRisk.SENSITIVE -> SENSITIVE_COLOR
    ConfigRisk.NORMAL -> MaterialTheme.colorScheme.onSurface
}
