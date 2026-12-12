package com.openminis.app.ui.fileguard

import android.content.Context
import android.content.SharedPreferences
import android.text.format.DateUtils
import android.text.format.Formatter
import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.MinisApp
import com.openminis.app.R
import com.openminis.app.fileguard.FileGuardSettings
import com.openminis.app.fileguard.TrashBatch
import com.openminis.app.fileguard.TrashConfirmGate
import com.openminis.app.fileguard.TrashRestoreReport
import com.openminis.app.fileguard.TrashRuntime
import com.openminis.app.fileguard.TrashSettings
import com.openminis.app.ui.settings.SettingsChoiceRow
import com.openminis.app.ui.settings.SettingsRow
import com.openminis.app.ui.settings.SettingsScaffold
import com.openminis.app.ui.settings.SettingsSection
import com.openminis.app.ui.settings.SettingsSwitchRow
import com.openminis.app.ui.settings.SettingsValueRow
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

// [FEAT-261121-07] The Trash's pages (iOS TrashStorageSection.swift):
// Settings > Storage > Trash (the switch, how long and how much is kept,
// Empty), the page that lists what is in it with Restore, one deletion's
// page, and the confirmation the `trash` command waits for.
//
// The Trash keeps what the assistant deletes in a protected folder - after
// the user has allowed the delete; it does not change which deletes are
// asked about, and the Delete Protection switches do not change it.

internal object FileTrashChoices {
    val retentionDays = listOf(1, 7, 30, 90)
    val sizeMB = listOf(1024, 2048, 5120, 10240)

    /** The choices, with the current value among them when it is another
     *  (set with minis-config). */
    fun including(base: List<Int>, current: Int): List<Int> = if (current in base) base else (base + current).sorted()

    /** A limit as it was chosen: "2 GB", "512 MB". (Formatter would say
     *  "2.15 GB" for 2048 MB: it counts in thousands.) */
    fun megabytes(mb: Int): String = if (mb >= 1024 && mb % 1024 == 0) "${mb / 1024} GB" else "$mb MB"

    /** Where "Restore To Shared Folder" puts a deletion. */
    fun sharedRestoreDir(context: Context, batch: String): String =
        File(context.applicationContext.filesDir, "minis-global/shared/Restored from Trash/$batch").path
}

/** How many files the Trash holds and how much they take, read off the main thread. */
private class TrashTotals(val items: Int, val bytes: Long)

private suspend fun readTotals(): TrashTotals = withContext(Dispatchers.IO) {
    val batches = TrashRuntime.sharedOrNull?.store?.batches().orEmpty()
    TrashTotals(batches.sumOf { it.fileCount }, batches.sumOf { it.size })
}

/** What a restore did, in the user's words. */
internal fun restoreSummary(context: Context, reports: List<TrashRestoreReport>): String {
    val ok = reports.filter { it.error == null }
    val renamed = ok.count { it.renamed }
    val failed = reports.size - ok.size
    val res = context.resources
    val parts = ArrayList<String>()
    parts.add(res.getQuantityString(R.plurals.file_trash_restored, ok.size, ok.size))
    if (renamed > 0) parts.add(res.getQuantityString(R.plurals.file_trash_restored_renamed, renamed, renamed))
    if (failed > 0) parts.add(res.getQuantityString(R.plurals.file_trash_restore_failed, failed, failed))
    return parts.joinToString(" ")
}

@Composable
private fun rememberTrashPrefsRevision(prefs: SharedPreferences): Int {
    var revision by remember { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        // Also changed from outside this page (minis-config), so observed.
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> revision++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return revision
}

/** The Trash's size for the Storage page's overview; 0 while it is not known. */
@Composable
fun rememberTrashBytes(refreshKey: Any? = Unit): Long {
    var bytes by remember { mutableStateOf(0L) }
    LaunchedEffect(refreshKey) { bytes = readTotals().bytes }
    return bytes
}

/**
 * Settings > Storage > Trash. `onOpenTrash` opens the page that lists the
 * deleted files; `onChanged` is called when this section emptied the Trash.
 */
@Composable
fun FileTrashSettingsSection(onOpenTrash: () -> Unit, onChanged: () -> Unit = {}) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { FileGuardSettings.prefs(context) }
    val revision = rememberTrashPrefsRevision(prefs)
    var refresh by remember { mutableIntStateOf(0) }
    var totals by remember { mutableStateOf(TrashTotals(0, 0)) }
    LaunchedEffect(revision, refresh) {
        // A new retention or limit sweeps on the Trash's own thread: look
        // again once it has had the time.
        totals = readTotals()
        delay(800)
        totals = readTotals()
    }
    var askTurnOff by remember { mutableStateOf(false) }
    var askEmpty by remember { mutableStateOf(false) }
    var pickRetention by remember { mutableStateOf(false) }
    var pickSize by remember { mutableStateOf(false) }

    val enabled = TrashSettings.isEnabled(prefs)
    val retention = TrashSettings.retentionDays(prefs)
    val maxTotalMB = prefs.getInt(TrashSettings.KEY_MAX_TOTAL_MB, TrashSettings.MAX_TOTAL_MB_DEFAULT)
    val maxItemMB = (TrashSettings.maxItemBytes(prefs) / 1024 / 1024).toInt()
    val itemsLabel = pluralStringResource(R.plurals.file_trash_items, totals.items, totals.items)
    fun sizeLabel(mb: Int): String =
        if (mb <= 0) context.getString(R.string.file_trash_no_limit) else FileTrashChoices.megabytes(mb)

    fun emptyNow() {
        scope.launch {
            withContext(Dispatchers.IO) { TrashRuntime.sharedOrNull?.store?.empty() }
            refresh++
            onChanged()
        }
    }

    SettingsSection(
        header = stringResource(R.string.file_trash_header),
        footer = stringResource(
            R.string.file_trash_footer,
            if (maxItemMB > 0) FileTrashChoices.megabytes(maxItemMB) else stringResource(R.string.file_trash_any_size),
        ),
        modifier = Modifier.testTag("file_trash_section"),
    ) {
        SettingsSwitchRow(
            title = stringResource(R.string.file_trash_header),
            checked = enabled,
            onCheckedChange = { on ->
                // Turning it off with files inside: say what happens to them.
                if (!on && totals.items > 0) askTurnOff = true
                else prefs.edit().putBoolean(TrashSettings.KEY_ENABLED, on).apply()
            },
        )
        SettingsValueRow(
            title = stringResource(R.string.file_trash_keep_for),
            value = pluralStringResource(R.plurals.file_trash_days, retention, retention),
            onClick = if (enabled) ({ pickRetention = true }) else null,
        )
        SettingsValueRow(
            title = stringResource(R.string.file_trash_size_limit),
            value = sizeLabel(maxTotalMB),
            onClick = if (enabled) ({ pickSize = true }) else null,
        )
        SettingsValueRow(
            title = stringResource(R.string.file_trash_in_trash),
            value = if (totals.items == 0) stringResource(R.string.file_trash_empty_state)
            else stringResource(R.string.file_trash_items_size, itemsLabel, Formatter.formatFileSize(context, totals.bytes)),
            onClick = onOpenTrash,
        )
        SettingsRow(
            title = stringResource(R.string.file_trash_empty_button),
            titleColor = if (totals.items > 0) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
            onClick = if (totals.items > 0) ({ askEmpty = true }) else null,
            showChevron = false,
            showDivider = false,
        )
    }

    if (pickRetention) {
        ChoiceDialog(
            title = stringResource(R.string.file_trash_keep_for),
            choices = FileTrashChoices.including(FileTrashChoices.retentionDays, retention),
            selected = retention,
            label = { pluralStringResource(R.plurals.file_trash_days, it, it) },
            onPick = { prefs.edit().putInt(TrashSettings.KEY_RETENTION_DAYS, it).apply() },
            onDismiss = { pickRetention = false },
        )
    }
    if (pickSize) {
        ChoiceDialog(
            title = stringResource(R.string.file_trash_size_limit),
            choices = FileTrashChoices.including(FileTrashChoices.sizeMB, maxTotalMB),
            selected = maxTotalMB,
            label = { sizeLabel(it) },
            onPick = { prefs.edit().putInt(TrashSettings.KEY_MAX_TOTAL_MB, it).apply() },
            onDismiss = { pickSize = false },
        )
    }
    if (askTurnOff) {
        AlertDialog(
            onDismissRequest = { askTurnOff = false },
            title = { Text(stringResource(R.string.file_trash_turn_off_title)) },
            text = {
                Column {
                    Text(stringResource(R.string.file_trash_turn_off_message, itemsLabel))
                    Spacer(Modifier.height(12.dp))
                    TextButton(
                        onClick = {
                            prefs.edit().putBoolean(TrashSettings.KEY_ENABLED, false).apply()
                            askTurnOff = false
                        },
                        modifier = Modifier.fillMaxWidth().testTag("file_trash_off_keep"),
                    ) { Text(stringResource(R.string.file_trash_turn_off_keep)) }
                    TextButton(
                        onClick = {
                            prefs.edit().putBoolean(TrashSettings.KEY_ENABLED, false).apply()
                            askTurnOff = false
                            emptyNow()
                        },
                        modifier = Modifier.fillMaxWidth().testTag("file_trash_off_empty"),
                    ) { Text(stringResource(R.string.file_trash_turn_off_empty), color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = {},
            dismissButton = { TextButton(onClick = { askTurnOff = false }) { Text(stringResource(R.string.cancel)) } },
        )
    }
    if (askEmpty) {
        AlertDialog(
            onDismissRequest = { askEmpty = false },
            title = { Text(stringResource(R.string.file_trash_empty_title)) },
            text = { Text(stringResource(R.string.file_trash_empty_message, itemsLabel)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        askEmpty = false
                        emptyNow()
                    },
                    modifier = Modifier.testTag("file_trash_empty_confirm"),
                ) { Text(stringResource(R.string.file_trash_delete_permanently), color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { askEmpty = false }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

@Composable
private fun ChoiceDialog(
    title: String,
    choices: List<Int>,
    selected: Int,
    label: @Composable (Int) -> String,
    onPick: (Int) -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            Column {
                choices.forEachIndexed { index, value ->
                    SettingsChoiceRow(
                        title = label(value),
                        selected = value == selected,
                        onSelect = {
                            onPick(value)
                            onDismiss()
                        },
                        showDivider = index < choices.size - 1,
                    )
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) } },
    )
}

// MARK: - What is in the Trash

internal enum class TrashGrouping { TIME, ASKER, FOLDER }

/** The deletions as the page shows them: in one list, or under a heading
 *  per chat or per folder (in the order of their newest deletion). */
internal fun groupTrash(
    batches: List<TrashBatch>,
    grouping: TrashGrouping,
    askerTitle: (String) -> String,
    folderTitle: (String?) -> String,
): List<Pair<String, List<TrashBatch>>> {
    if (batches.isEmpty()) return emptyList()
    if (grouping == TrashGrouping.TIME) return listOf("" to batches)
    val groups = LinkedHashMap<String, MutableList<TrashBatch>>()
    for (batch in batches) {
        val key = if (grouping == TrashGrouping.ASKER) askerTitle(batch.entries.firstOrNull()?.initiator ?: "unknown")
        else folderTitle(batch.entries.firstOrNull()?.root)
        groups.getOrPut(key) { ArrayList() }.add(batch)
    }
    return groups.map { it.key to it.value }
}

/** What a listing amounts to: which deletions, with how many records each. */
private fun signature(batches: List<TrashBatch>): String = batches.joinToString(",") { "${it.id}:${it.entries.size}:${it.orphans.size}" }

@Composable
fun FileTrashScreen(onBack: () -> Unit, onOpenBatch: (String) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var batches by remember { mutableStateOf<List<TrashBatch>>(emptyList()) }
    var titles by remember { mutableStateOf<Map<String, String>>(emptyMap()) }
    var grouping by remember { mutableStateOf(TrashGrouping.TIME) }
    var reload by remember { mutableIntStateOf(0) }

    suspend fun load() {
        val fresh = withContext(Dispatchers.IO) { TrashRuntime.sharedOrNull?.store?.batches().orEmpty().filter { it.hasFiles } }
        if (signature(fresh) != signature(batches) || batches.isEmpty()) batches = fresh
        val sids = fresh.mapNotNull { it.entries.firstOrNull()?.initiator?.takeIf { who -> who.startsWith("session:") }?.removePrefix("session:") }.toSet()
        val repo = (context.applicationContext as? MinisApp)?.chatRepositoryOrNull
        if (repo != null && sids.isNotEmpty()) {
            titles = withContext(Dispatchers.IO) {
                sids.mapNotNull { sid -> runCatching { repo.getSession(sid)?.title }.getOrNull()?.takeIf { it.isNotBlank() }?.let { sid to it } }.toMap()
            }
        }
    }
    // The page stays open while the assistant works, and a delete the user
    // allows meanwhile lands in the Trash (or a sweep empties it): look again.
    LaunchedEffect(reload) {
        while (true) {
            load()
            delay(3000)
        }
    }

    val endedChat = stringResource(R.string.file_trash_ended_chat)
    val terminal = stringResource(R.string.file_guard_asker_terminal)
    val unknown = stringResource(R.string.file_trash_unknown)
    val groups = groupTrash(
        batches, grouping,
        askerTitle = { who ->
            when {
                who.startsWith("session:") -> titles[who.removePrefix("session:")] ?: endedChat
                who == "terminal" -> terminal
                else -> endedChat
            }
        },
        folderTitle = { root -> if (root == null) unknown else TrashRuntime.sharedOrNull?.guestDirectory(root) ?: root },
    )

    SettingsScaffold(title = stringResource(R.string.file_trash_header), onBack = onBack) {
        SettingsSection(header = stringResource(R.string.file_trash_deleted_files)) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                for ((value, label) in listOf(
                    TrashGrouping.TIME to R.string.file_trash_group_time,
                    TrashGrouping.ASKER to R.string.file_trash_group_asker,
                    TrashGrouping.FOLDER to R.string.file_trash_group_folder,
                )) {
                    FilterChip(
                        selected = grouping == value,
                        onClick = { grouping = value },
                        label = { Text(stringResource(label)) },
                        modifier = Modifier.testTag("file_trash_group_${value.name.lowercase()}"),
                    )
                }
            }
            if (batches.isEmpty()) {
                Text(
                    stringResource(R.string.file_trash_is_empty),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(16.dp).testTag("file_trash_is_empty"),
                )
            }
        }
        for ((title, list) in groups) {
            // Not the section's own header: that one is set in capitals, and
            // a group is named by a chat's title or a path.
            if (title.isNotEmpty()) {
                Text(
                    title,
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                    modifier = Modifier.padding(start = 32.dp, end = 32.dp, top = 20.dp),
                )
            }
            SettingsSection(topGap = if (title.isEmpty()) 12.dp else 8.dp) {
                list.forEachIndexed { index, batch ->
                    TrashBatchRow(
                        batch = batch,
                        showDivider = index < list.size - 1,
                        onOpen = { onOpenBatch(batch.id) },
                        onRestore = {
                            scope.launch {
                                val reports = withContext(Dispatchers.IO) { TrashRuntime.sharedOrNull?.restore(batch.id).orEmpty() }
                                Toast.makeText(context, restoreSummary(context, reports), Toast.LENGTH_LONG).show()
                                batches = emptyList()
                                reload++
                            }
                        },
                    )
                }
            }
        }
        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun TrashBatchRow(batch: TrashBatch, showDivider: Boolean, onOpen: () -> Unit, onRestore: () -> Unit) {
    val context = LocalContext.current
    val files = batch.entries.filter { it.type != "dir" }
    val count = batch.fileCount
    val name = files.firstOrNull()?.guest ?: batch.entries.firstOrNull()?.guest ?: batch.id
    val whenText = DateUtils.getRelativeTimeSpanString(
        (batch.deletedAt * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS,
    ).toString()
    Column(modifier = Modifier.testTag("file_trash_batch_row")) {
        Row(
            modifier = Modifier.fillMaxWidth().clickable(onClick = onOpen).padding(start = 16.dp, end = 4.dp, top = 10.dp, bottom = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(name, fontFamily = FontFamily.Monospace, fontSize = 14.sp, lineHeight = 19.sp, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                Text(
                    listOf(whenText, pluralStringResource(R.plurals.file_trash_items, count, count), Formatter.formatFileSize(context, batch.size))
                        .joinToString(" · "),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Spacer(Modifier.width(8.dp))
            TextButton(onClick = onRestore, modifier = Modifier.testTag("file_trash_row_restore")) {
                Text(stringResource(R.string.file_trash_restore))
            }
        }
        if (showDivider) androidx.compose.material3.HorizontalDivider(
            modifier = Modifier.padding(start = 16.dp, end = 14.dp),
            thickness = 0.5.dp,
            color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f),
        )
    }
}

/** One deletion: its files, each restorable; the whole deletion restorable
 *  to where it was or, when that folder is gone, to the shared folder. */
@Composable
fun FileTrashBatchScreen(batchId: String, onBack: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var batch by remember { mutableStateOf<TrashBatch?>(null) }
    var loaded by remember { mutableStateOf(false) }
    var askDelete by remember { mutableStateOf(false) }

    suspend fun reloadBatch() {
        batch = withContext(Dispatchers.IO) { TrashRuntime.sharedOrNull?.store?.batch(batchId) }
        loaded = true
    }
    LaunchedEffect(batchId) { reloadBatch() }

    fun run(work: () -> List<TrashRestoreReport>) {
        scope.launch {
            val reports = withContext(Dispatchers.IO) { work() }
            Toast.makeText(context, restoreSummary(context, reports), Toast.LENGTH_LONG).show()
            reloadBatch()
            // Nothing left of it: the page has nothing to show.
            if (batch?.hasFiles != true) onBack()
        }
    }

    SettingsScaffold(title = stringResource(R.string.file_trash_batch_title), onBack = onBack) {
        val current = batch
        if (current != null) {
            val files = current.entries.filter { it.type != "dir" }
            SettingsSection(header = stringResource(R.string.file_trash_files)) {
                files.forEachIndexed { index, entry ->
                    Column(modifier = Modifier.testTag("file_trash_entry_row")) {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(Modifier.weight(1f)) {
                                Text(entry.guest, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 18.sp)
                                Text(
                                    Formatter.formatFileSize(context, entry.size),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            TextButton(
                                onClick = { run { TrashRuntime.sharedOrNull?.restore(batchId, entryId = entry.id).orEmpty() } },
                                modifier = Modifier.testTag("file_trash_entry_restore"),
                            ) { Text(stringResource(R.string.file_trash_restore)) }
                        }
                        if (index < files.size - 1) androidx.compose.material3.HorizontalDivider(
                            modifier = Modifier.padding(start = 16.dp, end = 14.dp),
                            thickness = 0.5.dp,
                            color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f),
                        )
                    }
                }
                if (current.orphans.isNotEmpty() || current.partialReason != null) {
                    Column(Modifier.padding(horizontal = 16.dp, vertical = 10.dp)) {
                        if (current.orphans.isNotEmpty()) Text(
                            pluralStringResource(R.plurals.file_trash_orphans, current.orphans.size, current.orphans.size),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        if (current.partialReason != null) Text(
                            stringResource(R.string.file_trash_incomplete),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
            SettingsSection(footer = stringResource(R.string.file_trash_batch_footer)) {
                SettingsRow(
                    title = stringResource(R.string.file_trash_restore_all),
                    titleColor = MaterialTheme.colorScheme.primary,
                    onClick = { run { TrashRuntime.sharedOrNull?.restore(batchId).orEmpty() } },
                    showChevron = false,
                )
                SettingsRow(
                    title = stringResource(R.string.file_trash_restore_to_shared),
                    titleColor = MaterialTheme.colorScheme.primary,
                    // For a deletion whose own folder is gone (an unmounted
                    // external folder, a deleted chat): into a folder of its
                    // own under the shared folder.
                    onClick = {
                        run {
                            TrashRuntime.sharedOrNull
                                ?.restore(batchId, toHostDirectory = FileTrashChoices.sharedRestoreDir(context, batchId)).orEmpty()
                        }
                    },
                    showChevron = false,
                )
                SettingsRow(
                    title = stringResource(R.string.file_trash_delete_permanently),
                    titleColor = MaterialTheme.colorScheme.error,
                    onClick = { askDelete = true },
                    showChevron = false,
                    showDivider = false,
                )
            }
        } else if (loaded) {
            Text(
                stringResource(R.string.file_trash_is_empty),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(16.dp),
            )
        }
        Spacer(Modifier.height(24.dp))
    }

    if (askDelete) {
        AlertDialog(
            onDismissRequest = { askDelete = false },
            title = { Text(stringResource(R.string.file_trash_delete_title)) },
            text = { Text(stringResource(R.string.file_trash_cannot_undo)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        askDelete = false
                        scope.launch {
                            withContext(Dispatchers.IO) { TrashRuntime.sharedOrNull?.store?.purgeBatch(batchId) }
                            onBack()
                        }
                    },
                    modifier = Modifier.testTag("file_trash_delete_confirm"),
                ) { Text(stringResource(R.string.file_trash_delete_permanently), color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { askDelete = false }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

// MARK: - The `trash` command asks to delete for good

/** The question `trash empty` / `trash purge` is waiting on, for the host below. */
object TrashConfirmUi {
    private val _question = MutableStateFlow<TrashConfirmGate.Question?>(null)
    val question: StateFlow<TrashConfirmGate.Question?> = _question

    /** Once, at launch. */
    fun install() {
        TrashConfirmGate.shared.onChange = { _question.value = it }
    }
}

/**
 * Mounted once at the root of the activity, next to FileGuardPromptHost: the
 * command that asks may belong to a chat that is not on screen. Dismissing
 * it is a "no".
 */
@Composable
fun TrashConfirmHost() {
    val question by TrashConfirmUi.question.collectAsState()
    val current = question ?: return
    val context = LocalContext.current
    val items = pluralStringResource(R.plurals.file_trash_items, current.itemCount, current.itemCount)
    AlertDialog(
        onDismissRequest = { TrashConfirmGate.shared.respond(current.id, false) },
        title = { Text(stringResource(R.string.file_trash_cli_title)) },
        text = { Text(stringResource(R.string.file_trash_cli_message, items, Formatter.formatFileSize(context, current.byteCount))) },
        confirmButton = {
            TextButton(
                onClick = { TrashConfirmGate.shared.respond(current.id, true) },
                modifier = Modifier.testTag("trash_confirm_yes"),
            ) { Text(stringResource(R.string.file_trash_delete_permanently), color = MaterialTheme.colorScheme.error) }
        },
        dismissButton = {
            TextButton(
                onClick = { TrashConfirmGate.shared.respond(current.id, false) },
                modifier = Modifier.testTag("trash_confirm_no"),
            ) { Text(stringResource(R.string.file_guard_deny)) }
        },
        modifier = Modifier.testTag("trash_confirm_dialog"),
    )
}

// MARK: - A long copy into the Trash  [FEAT-261121-08]

/** Whether anything is being copied into the Trash, for the card below. */
object TrashCopyUi {
    private val _copying = MutableStateFlow(false)
    val copying: StateFlow<Boolean> = _copying

    /** Once, at launch, after TrashRuntime.install. */
    fun install() {
        val runtime = TrashRuntime.sharedOrNull ?: return
        runtime.onProgressChange = { _copying.value = runtime.isCopying }
    }

    /** "3 done · 120 MB · now video.mp4 (40 MB of 300 MB)" (iOS TrashCopyBanner.progressLine). */
    fun progressLine(context: Context, p: com.openminis.app.fileguard.TrashCopyProgress): String {
        val done = Formatter.formatFileSize(context, p.bytesDone + p.currentBytes)
        if (p.currentSize > 0) {
            return context.getString(
                R.string.file_trash_progress_now, p.filesDone, done, p.currentName,
                Formatter.formatFileSize(context, p.currentBytes), Formatter.formatFileSize(context, p.currentSize),
            )
        }
        return context.getString(R.string.file_trash_progress, p.filesDone, done)
    }
}

/**
 * A card at the top of the screen while files from an external folder are
 * being copied into the Trash, with Cancel (iOS TrashCopyBanner). Mounted
 * once at the root of the activity. It is not a dialog: the chat under it
 * stays usable, its Stop button included. A copy is shown only once it has
 * run for a second and a half, so a small file does not flash a card.
 */
@Composable
fun TrashCopyBannerHost() {
    val copying by TrashCopyUi.copying.collectAsState()
    var progress by remember { mutableStateOf<com.openminis.app.fileguard.TrashCopyProgress?>(null) }
    LaunchedEffect(copying) {
        // Nothing calls back at the moment a copy becomes old enough to show:
        // look again while anything is being copied.
        while (copying) {
            progress = TrashRuntime.sharedOrNull?.visibleProgress
            delay(300)
        }
        progress = null
    }
    val p = progress ?: return
    val context = LocalContext.current
    Box(modifier = Modifier.fillMaxSize().statusBarsPadding(), contentAlignment = Alignment.TopCenter) {
        androidx.compose.material3.Surface(
            shape = androidx.compose.foundation.shape.RoundedCornerShape(16.dp),
            color = MaterialTheme.colorScheme.surfaceContainerHigh,
            shadowElevation = 6.dp,
            modifier = Modifier
                .padding(horizontal = 12.dp, vertical = 8.dp)
                .widthIn(max = 520.dp)
                .fillMaxWidth()
                .testTag("trash_copy_banner"),
        ) {
            Row(modifier = Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                androidx.compose.material3.CircularProgressIndicator(modifier = Modifier.width(22.dp).height(22.dp), strokeWidth = 2.5.dp)
                Spacer(Modifier.width(10.dp))
                Column(Modifier.weight(1f)) {
                    Text(stringResource(R.string.file_trash_moving), style = MaterialTheme.typography.titleSmall)
                    Text(
                        TrashCopyUi.progressLine(context, p),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2,
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                }
                Spacer(Modifier.width(4.dp))
                androidx.compose.material3.OutlinedButton(
                    onClick = { TrashRuntime.sharedOrNull?.cancelCopy(p.id) },
                    modifier = Modifier.testTag("trash_copy_cancel"),
                ) { Text(stringResource(R.string.cancel)) }
            }
        }
    }
}
