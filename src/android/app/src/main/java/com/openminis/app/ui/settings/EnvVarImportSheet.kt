package com.openminis.app.ui.settings

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.openminis.app.R
import com.openminis.app.data.EnvVarImport
import com.openminis.app.data.EnvVarImport.Status
import com.openminis.app.data.EnvVarRedactor
import com.openminis.app.data.repository.EnvVarRepository
import com.openminis.app.data.repository.EnvVarRepository.ConflictPolicy
import com.openminis.app.data.repository.EnvVarRepository.ImportItem
import com.openminis.app.data.repository.EnvVarRepository.ImportOutcome
import com.openminis.app.ui.components.DialogTextField
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.ui.components.MinisOutlinedButton
import com.openminis.app.ui.components.MinisSmallOutlinedButton
import com.openminis.app.ui.components.MinisSmallTextButton

/** Rows that can never be imported, whatever the user taps. */
private fun Status.checkable() =
    this != Status.INVALID_KEY && this != Status.INVALID_VALUE &&
        this != Status.IDENTICAL && this != Status.DUPLICATE_IN_FILE

/** Spec section 6 "default checked"; conflicts follow the conflict policy. */
private fun Status.checkedByDefault(policy: ConflictPolicy) = when (this) {
    Status.NEW -> true
    Status.CONFLICT -> policy == ConflictPolicy.OVERWRITE
    else -> false
}

/**
 * [UI-261113-10] Where a .env or JSON text is pasted and edited before its
 * preview. It was an AlertDialog around a text field that grew from one line
 * to ten: a narrow box with the dialog's text buttons, unlike the bottom
 * sheets every other step of import and export uses, and awkward to edit in.
 * Now a sheet like those: the format in one line, an editor of a steady
 * height that scrolls inside itself, Paste / Clear next to it, and the
 * screen's primary button to go on.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EnvVarPasteSheet(
    text: String,
    onTextChange: (String) -> Unit,
    onPasteClipboard: () -> Unit,
    onPreview: () -> Unit,
    onDismiss: () -> Unit,
) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(stringResource(R.string.env_var_import_paste_title), style = MaterialTheme.typography.titleMedium)
                Text(
                    stringResource(R.string.env_var_import_paste_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            DialogTextField(
                value = text,
                onValueChange = onTextChange,
                placeholder = "API_KEY=value\nBASE_URL=https://example.com",
                singleLine = false,
                // A steady box: tall enough to read a few variables at once,
                // short enough to leave the buttons above the keyboard.
                fieldModifier = Modifier.heightIn(min = PASTE_EDITOR_MIN_HEIGHT, max = PASTE_EDITOR_MAX_HEIGHT),
                keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                    // Names and secrets: nothing to correct or capitalise.
                    keyboardType = androidx.compose.ui.text.input.KeyboardType.Ascii,
                    autoCorrectEnabled = false,
                    capitalization = androidx.compose.ui.text.input.KeyboardCapitalization.None,
                ),
                textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                MinisSmallOutlinedButton(onClick = onPasteClipboard) {
                    Icon(Icons.Default.ContentPaste, contentDescription = null, modifier = Modifier.size(16.dp))
                    Text(stringResource(R.string.env_var_import_paste), modifier = Modifier.padding(start = 6.dp))
                }
                MinisSmallTextButton(onClick = { onTextChange("") }, enabled = text.isNotEmpty()) {
                    Text(stringResource(R.string.mcp_form_env_clear))
                }
            }
            MinisButton(onClick = onPreview, enabled = text.isNotBlank(), modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.env_var_import_preview))
            }
        }
    }
}

internal val PASTE_EDITOR_MIN_HEIGHT = 160.dp
internal val PASTE_EDITOR_MAX_HEIGHT = 260.dp

/**
 * Preview for an environment variable import (OpenMinis/OpenMinis#548):
 * summary, Skip / Overwrite policy, one checkable row per parsed entry, and
 * a single batch write through [EnvVarRepository.importBatch].
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EnvVarImportSheet(
    result: EnvVarImport.ParseResult,
    envVarRepository: EnvVarRepository,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val rows = result.entries
    var policy by remember { mutableStateOf(ConflictPolicy.SKIP) }
    val checked = remember(rows) {
        mutableStateListOf<Boolean>().apply { addAll(rows.map { it.status.checkedByDefault(ConflictPolicy.SKIP) }) }
    }
    val existingNotes = remember(rows) {
        envVarRepository.entries.value.associate { it.key.uppercase() to it.note }
    }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheetState) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(stringResource(R.string.env_var_import_title), style = MaterialTheme.typography.titleMedium)

            result.fileError?.let { err ->
                Text(fileErrorText(err), color = MaterialTheme.colorScheme.error)
                MinisOutlinedButton(onClick = onDismiss, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.common_close))
                }
                return@Column
            }
            if (rows.isEmpty()) {
                Text(stringResource(R.string.env_var_import_nothing))
                MinisOutlinedButton(onClick = onDismiss, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.common_close))
                }
                return@Column
            }

            val conflicts = rows.count { it.status == Status.CONFLICT }
            val invalid = rows.count { it.status == Status.INVALID_KEY || it.status == Status.INVALID_VALUE }
            Text(
                stringResource(
                    R.string.env_var_import_summary,
                    rows.size, rows.count { it.status == Status.NEW }, conflicts, invalid,
                ),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            if (conflicts > 0) {
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    ConflictPolicy.entries.forEachIndexed { i, p ->
                        SegmentedButton(
                            selected = policy == p,
                            onClick = {
                                policy = p
                                // The global switch resets every conflict row;
                                // each row can still be flipped afterwards.
                                rows.forEachIndexed { idx, r -> if (r.status == Status.CONFLICT) checked[idx] = p == ConflictPolicy.OVERWRITE }
                            },
                            shape = SegmentedButtonDefaults.itemShape(index = i, count = 2),
                        ) {
                            Text(stringResource(if (p == ConflictPolicy.SKIP) R.string.env_var_import_policy_skip else R.string.env_var_import_policy_overwrite))
                        }
                    }
                }
            }

            LazyColumn(modifier = Modifier.weight(1f, fill = false)) {
                itemsIndexed(rows) { idx, row ->
                    ImportRow(
                        row = row,
                        checked = checked[idx],
                        onCheckedChange = { checked[idx] = it },
                        existingValue = if (row.status == Status.CONFLICT) envVarRepository.getValue(row.key) else null,
                        note = existingNotes[row.key].orEmpty(),
                    )
                    HorizontalDivider()
                }
            }

            val count = checked.count { it }
            MinisButton(
                onClick = {
                    val items = rows.indices.filter { checked[it] && rows[it].status.checkable() }.map {
                        val r = rows[it]
                        ImportItem(r.key, r.value, overwrite = r.status == Status.CONFLICT)
                    }
                    val results = envVarRepository.importBatch(items, policy)
                    val written = results.count { it.written }
                    val failed = results.count { it.outcome == ImportOutcome.INVALID_KEY || it.outcome == ImportOutcome.DUPLICATE_IN_BATCH }
                    Toast.makeText(
                        context,
                        context.getString(R.string.env_var_import_done, written, results.size - written - failed, failed),
                        Toast.LENGTH_SHORT,
                    ).show()
                    onDismiss()
                },
                enabled = count > 0,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(stringResource(R.string.env_var_import_button, count))
            }
        }
    }
}

@Composable
private fun ImportRow(
    row: EnvVarImport.ParsedEntry,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    existingValue: String?,
    note: String,
) {
    var reveal by remember { mutableStateOf(false) }
    var expanded by remember { mutableStateOf(false) }
    val canCheck = row.status.checkable()
    Row(modifier = Modifier.fillMaxWidth().padding(vertical = 6.dp), verticalAlignment = Alignment.Top) {
        Checkbox(checked = checked && canCheck, onCheckedChange = onCheckedChange, enabled = canCheck)
        Column(modifier = Modifier.weight(1f).padding(top = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    row.key,
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.weight(1f, fill = false),
                )
                StatusBadge(row.status)
            }
            if (row.value.isNotEmpty()) {
                Text(
                    if (reveal) row.value else EnvVarRedactor.mask(row.value),
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            row.warnings.forEach { w ->
                Text(
                    stringResource(if (w == EnvVarImport.Warning.NO_EXPANSION) R.string.env_var_import_warn_no_expansion else R.string.env_var_import_warn_coerced),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.tertiary,
                )
            }
            if (note.isNotEmpty()) {
                Text(note, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (existingValue != null && expanded) {
                // Both sides masked: the preview must not become a way to read
                // a stored secret.
                Text(
                    stringResource(
                        R.string.env_var_import_conflict_detail,
                        EnvVarRedactor.mask(existingValue), EnvVarRedactor.mask(row.value),
                    ),
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }
        if (row.value.isNotEmpty()) {
            IconButton(onClick = { reveal = !reveal }) {
                Icon(
                    if (reveal) Icons.Default.VisibilityOff else Icons.Default.Visibility,
                    contentDescription = stringResource(R.string.env_var_import_reveal),
                    modifier = Modifier.size(18.dp),
                )
            }
        }
        if (existingValue != null) {
            IconButton(onClick = { expanded = !expanded }) {
                Icon(
                    if (expanded) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                    contentDescription = stringResource(R.string.env_var_import_compare),
                )
            }
        }
    }
}

@Composable
private fun StatusBadge(status: Status) {
    val (label, color) = when (status) {
        Status.NEW -> R.string.env_var_import_status_new to MaterialTheme.colorScheme.primary
        Status.CONFLICT -> R.string.env_var_import_status_conflict to MaterialTheme.colorScheme.tertiary
        Status.IDENTICAL -> R.string.env_var_import_status_identical to MaterialTheme.colorScheme.outline
        Status.INVALID_KEY -> R.string.env_var_import_status_invalid_key to MaterialTheme.colorScheme.error
        Status.INVALID_VALUE -> R.string.env_var_import_status_invalid_value to MaterialTheme.colorScheme.error
        Status.SANITIZED -> R.string.env_var_import_status_sanitized to MaterialTheme.colorScheme.tertiary
        Status.EMPTY -> R.string.env_var_import_status_empty to MaterialTheme.colorScheme.outline
        Status.DUPLICATE_IN_FILE -> R.string.env_var_import_status_duplicate to MaterialTheme.colorScheme.outline
    }
    Text(
        stringResource(label),
        style = MaterialTheme.typography.labelSmall,
        color = color,
        modifier = Modifier
            .background(color.copy(alpha = 0.12f), RoundedCornerShape(4.dp))
            .padding(horizontal = 6.dp, vertical = 2.dp),
    )
}

@Composable
private fun fileErrorText(err: EnvVarImport.FileError): String = stringResource(
    when (err) {
        EnvVarImport.FileError.TOO_LARGE -> R.string.env_var_import_error_too_large
        EnvVarImport.FileError.TOO_MANY_ENTRIES -> R.string.env_var_import_error_too_many
        EnvVarImport.FileError.INVALID_JSON -> R.string.env_var_import_error_invalid_json
        EnvVarImport.FileError.TOP_LEVEL_NOT_OBJECT -> R.string.env_var_import_error_not_object
    },
)
