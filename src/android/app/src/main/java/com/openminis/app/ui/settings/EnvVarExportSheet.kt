package com.openminis.app.ui.settings

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Save
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import com.openminis.app.R
import com.openminis.app.data.EnvVarExport
import com.openminis.app.data.ExportMode
import com.openminis.app.data.repository.EnvVarRepository
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.ui.components.MinisOutlinedButton
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.safeLaunchPicker
import com.openminis.app.logging.AppLogger

/**
 * OpenMinis/OpenMinis#548 export (import-spec.md section 8).
 *
 * The sheet picks the mode (base64 by default) and the destination: a file
 * the user picks through SAF `CreateDocument`, or the clipboard marked
 * sensitive and cleared after [SensitiveClipboard.CLEAR_AFTER_MS]. Base64 and
 * plain both carry usable secrets, so both ask once more, naming the count;
 * template carries none and goes straight through. Nothing is ever written
 * into the app's own storage, where the agent's shell could read it.
 *
 * Always composed by the screen, so the SAF launcher outlives the sheet.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EnvVarExportHost(
    envVarRepository: EnvVarRepository,
    show: Boolean,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    var mode by remember { mutableStateOf(ExportMode.DEFAULT) }
    var pendingAction by remember { mutableStateOf<ExportAction?>(null) }
    // The text waiting for the file picker's answer. Held only in memory.
    var pendingFileText by remember { mutableStateOf<String?>(null) }

    val saveLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument(EnvVarExport.MIME_TYPE),
    ) { uri ->
        val text = pendingFileText
        pendingFileText = null
        if (uri == null || text == null) return@rememberLauncherForActivityResult
        val ok = runCatching {
            context.contentResolver.openOutputStream(uri, "wt")?.use { it.write(text.toByteArray(Charsets.UTF_8)) } != null
        }.getOrDefault(false)
        AppLogger.info(TAG, "[EnvExport] file ok=$ok")
        toast(context, if (ok) R.string.env_var_export_saved else R.string.env_var_export_save_failed)
    }

    fun perform(action: ExportAction) {
        // Read at the moment of export, so the file matches the store now.
        val entries = EnvVarExport.entriesFrom(envVarRepository)
        val text = EnvVarExport.serialize(entries, action.mode)
        AppLogger.info(TAG, "[EnvExport] mode=${action.mode.headerValue} dest=${action.dest} n=${entries.size}")
        when (action.dest) {
            Dest.FILE -> {
                pendingFileText = text
                saveLauncher.safeLaunchPicker(EnvVarExport.DEFAULT_FILE_NAME, context, "EnvVarExport")
            }
            Dest.CLIPBOARD -> {
                SensitiveClipboard.copy(context, text)
                toast(context, R.string.env_var_export_copied)
            }
        }
        onDismiss()
    }

    fun request(dest: Dest) {
        val action = ExportAction(mode, dest)
        if (action.mode.carriesSecrets) pendingAction = action else perform(action)
    }

    if (show) {
        val entries = envVarRepository.entries.value
        val count = entries.size
        ModalBottomSheet(
            onDismissRequest = onDismiss,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        ) {
            Column(Modifier.fillMaxWidth().padding(bottom = 24.dp)) {
                Text(
                    stringResource(R.string.env_var_export_title),
                    style = MaterialTheme.typography.titleMedium,
                    modifier = Modifier.padding(horizontal = 20.dp),
                )
                Text(
                    if (count == 0) stringResource(R.string.env_var_export_empty)
                    else stringResource(R.string.env_var_export_count, count),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 4.dp, bottom = 8.dp),
                )
                ModeRow(ExportMode.BASE64, mode, R.string.env_var_export_mode_base64, R.string.env_var_export_mode_base64_desc) { mode = it }
                ModeRow(ExportMode.PLAIN, mode, R.string.env_var_export_mode_plain, R.string.env_var_export_mode_plain_desc) { mode = it }
                ModeRow(ExportMode.TEMPLATE, mode, R.string.env_var_export_mode_template, R.string.env_var_export_mode_template_desc) { mode = it }
                // [UI-261113-10] The two ways out are buttons, as on the other
                // settings pages: they were list rows with primary-coloured
                // text, which read as two more options under the three modes.
                Column(
                    modifier = Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    MinisButton(onClick = { request(Dest.FILE) }, enabled = count > 0, modifier = Modifier.fillMaxWidth()) {
                        ActionLabel(Icons.Default.Save, R.string.env_var_export_save)
                    }
                    MinisOutlinedButton(onClick = { request(Dest.CLIPBOARD) }, enabled = count > 0, modifier = Modifier.fillMaxWidth()) {
                        ActionLabel(Icons.Default.ContentCopy, R.string.env_var_export_copy)
                    }
                }
            }
        }
    }

    pendingAction?.let { action ->
        val secrets = EnvVarExport.entriesFrom(envVarRepository).count { it.value.isNotEmpty() }
        AlertDialog(
            onDismissRequest = { pendingAction = null },
            title = { Text(stringResource(R.string.env_var_export_confirm_title)) },
            text = { Text(stringResource(exportConfirmMessage(action.mode), secrets)) },
            confirmButton = {
                MinisTextButton(onClick = {
                    pendingAction = null
                    perform(action)
                }) { Text(stringResource(R.string.env_var_export_confirm_ok), color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = {
                MinisTextButton(onClick = { pendingAction = null }) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }
}

private const val TAG = "EnvVarExport"

private enum class Dest { FILE, CLIPBOARD }

private data class ExportAction(val mode: ExportMode, val dest: Dest)

private fun toast(context: Context, res: Int) =
    Toast.makeText(context, context.getString(res), Toast.LENGTH_SHORT).show()

@Composable
private fun ModeRow(
    value: ExportMode,
    selected: ExportMode,
    title: Int,
    desc: Int,
    onSelect: (ExportMode) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .selectable(selected = value == selected, role = Role.RadioButton, onClick = { onSelect(value) })
            .padding(horizontal = 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        RadioButton(selected = value == selected, onClick = null)
        Spacer(Modifier.size(12.dp))
        Column(Modifier.weight(1f)) {
            Text(stringResource(title), style = MaterialTheme.typography.bodyLarge)
            Text(
                stringResource(desc),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

/** A button's glyph and label; both take the button's own content colour. */
@Composable
private fun ActionLabel(icon: androidx.compose.ui.graphics.vector.ImageVector, label: Int) {
    Icon(icon, contentDescription = null, modifier = Modifier.size(18.dp))
    Spacer(Modifier.size(8.dp))
    Text(stringResource(label))
}

/**
 * [FEAT-261110-03] The confirm text for an export that carries secrets. Base64
 * and Plain both do, but for different reasons: Base64 looks scrambled and is
 * not, while Plain is readable as it is. One shared message said "base64 is
 * only an encoding" on a Plain export too.
 */
internal fun exportConfirmMessage(mode: ExportMode): Int = when (mode) {
    ExportMode.PLAIN -> R.string.env_var_export_confirm_message_plain
    else -> R.string.env_var_export_confirm_message
}

/**
 * Clipboard copy for an export (section 8: "local-only + expiry"). The clip is
 * flagged sensitive, so the system clipboard preview hides it (API 33+ reads
 * the flag; older releases ignore the extra), and it is cleared after
 * [CLEAR_AFTER_MS] if it is still the clip we put there.
 */
internal object SensitiveClipboard {
    const val CLEAR_AFTER_MS = 120_000L

    /** ClipDescription.EXTRA_IS_SENSITIVE, spelled out: the constant is API 33. */
    private const val EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE"
    private const val LABEL = "minis-env-export"

    private val handler = Handler(Looper.getMainLooper())
    private var pendingClear: Runnable? = null

    fun copy(context: Context, text: String) {
        val cm = context.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        val clip = ClipData.newPlainText(LABEL, text)
        clip.description.extras = PersistableBundle().apply { putBoolean(EXTRA_IS_SENSITIVE, true) }
        cm.setPrimaryClip(clip)
        pendingClear?.let { handler.removeCallbacks(it) }
        val clear = Runnable {
            pendingClear = null
            // Only clear our own clip: the user may have copied something else since.
            val current = runCatching { cm.primaryClip }.getOrNull()
            val ours = current != null && current.description?.label == LABEL &&
                current.itemCount > 0 && current.getItemAt(0).text?.toString() == text
            if (!ours) return@Runnable
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) cm.clearPrimaryClip()
            else cm.setPrimaryClip(ClipData.newPlainText("", ""))
            AppLogger.info(TAG, "[EnvExport] clipboard cleared")
        }
        pendingClear = clear
        handler.postDelayed(clear, CLEAR_AFTER_MS)
    }
}
