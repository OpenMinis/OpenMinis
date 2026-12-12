package com.openminis.app.ui.settings

import com.openminis.app.R
import com.openminis.app.ui.components.DialogTextField
import com.openminis.app.ui.components.MenuItemIcon
import com.openminis.app.ui.components.MinisMenu
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.safeLaunchPicker

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.FileOpen
import androidx.compose.material.icons.filled.FileUpload
import androidx.compose.material.icons.filled.FileDownload
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.outlined.Block
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalMinimumInteractiveComponentSize
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import com.openminis.app.data.EnvVarImport
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import com.openminis.app.data.repository.EnvVarRepository
import com.openminis.app.deeplink.DeepLinkCoordinator

/**
 * Environment Variables \u2014 adopts the SettingsScaffold/SettingsSection
 * toolkit (T80). One section stringResource(R.string.env_var_section_header) carrying every defined key/
 * value pair as a SettingsRow, with the visibility/copy/delete actions
 * in each row's trailing slot. Add affordance lives in the top-bar
 * `actions` slot (T75-part1 already moved it off the FAB).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EnvironmentVariablesScreen(
    envVarRepository: EnvVarRepository,
    onBack: () -> Unit,
) {
    val entries by envVarRepository.entries.collectAsState()
    var showAddSheet by remember { mutableStateOf(false) }
    var editEntryId by remember { mutableStateOf<String?>(null) }
    var deleteEntryId by remember { mutableStateOf<String?>(null) }
    // iOS parity (AIChatView.swift L1410-1411): when a deep link arrives
    // with `create_key`, the env screen should open with a prefilled Add
    // sheet so the user only has to paste the value.
    var prefill by remember { mutableStateOf<DeepLinkCoordinator.EnvVarCreate?>(null) }
    // [T-envvar-disable] Set when a deep link names a variable that exists but
    // is disabled: the edit sheet then highlights its Enabled switch.
    var highlightEnabled by remember { mutableStateOf(false) }
    val visibleKeys = remember { mutableStateOf(setOf<String>()) }
    val clipboardManager = LocalClipboardManager.current
    val context = LocalContext.current
    // [#548] Import: the menu offers paste or a file; both end in the preview sheet.
    var showImportMenu by remember { mutableStateOf(false) }
    var pasteText by remember { mutableStateOf<String?>(null) }
    var importResult by remember { mutableStateOf<EnvVarImport.ParseResult?>(null) }
    // [#548] Export sheet (EnvVarExportSheet.kt): mode, confirm, file or clipboard.
    var showExport by remember { mutableStateOf(false) }
    fun preview(text: String, fileName: String?) {
        val format = EnvVarImport.detectFormat(text, fileName)
        importResult = EnvVarImport.parse(text, format) { envVarRepository.getValue(it) }
    }
    val fileLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        val name = ProviderImportZip.queryDisplayName(context, uri)
        // Read at most one byte past the limit, so an oversized file is
        // rejected without loading it whole (spec section 5).
        val bytes = runCatching {
            context.contentResolver.openInputStream(uri)?.use { readAtMost(it, EnvVarImport.MAX_BYTES + 1) }
        }.getOrNull()
        when {
            bytes == null -> android.widget.Toast.makeText(
                context, context.getString(R.string.env_var_import_read_failed), android.widget.Toast.LENGTH_SHORT,
            ).show()
            bytes.size > EnvVarImport.MAX_BYTES ->
                importResult = EnvVarImport.ParseResult(emptyList(), EnvVarImport.FileError.TOO_LARGE)
            else -> preview(String(bytes, Charsets.UTF_8), name)
        }
    }

    LaunchedEffect(Unit) {
        DeepLinkCoordinator.consumePendingEnvVarCreate()?.let { link ->
            prefill = link
            // [T-envvar-disable] A link for a name that already exists opens that
            // variable instead of an Add form that could only say "duplicate".
            // It stays as it is - a disabled one is NOT switched on by the link;
            // the sheet highlights the switch so the user can decide.
            val existing = envVarRepository.entries.value
                .firstOrNull { it.key.equals(link.key.trim(), ignoreCase = true) }
            if (existing != null) {
                editEntryId = existing.id
                highlightEnabled = !existing.enabled
            } else {
                showAddSheet = true
            }
        }
    }

    val privacyEnabled by com.openminis.app.data.EnvVarPrivacyStore.enabled.collectAsState()
    val duplicateKeys = remember(entries) { envVarRepository.duplicateKeys() }

    SettingsScaffold(
        title = stringResource(R.string.env_var_title),
        onBack = onBack,
        // T75-part1 moved Add off a FAB onto the top-bar action slot;
        // kept here for visual continuity.
        actions = {
            // [UI-261113-10] In a box of its own, so the app's menu opens under
            // this button, its right edge on the button's.
            Box {
            IconButton(onClick = { showImportMenu = true }) {
                Icon(Icons.Default.FileUpload, contentDescription = stringResource(R.string.env_var_import))
            }
            MinisMenu(expanded = showImportMenu, onDismissRequest = { showImportMenu = false }, alignEnd = true) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.env_var_import_paste)) },
                    leadingIcon = { MenuItemIcon(Icons.Default.ContentPaste) },
                    onClick = {
                        showImportMenu = false
                        pasteText = clipboardManager.getText()?.text.orEmpty()
                    },
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.env_var_import_file)) },
                    leadingIcon = { MenuItemIcon(Icons.Default.FileOpen) },
                    onClick = {
                        showImportMenu = false
                        fileLauncher.safeLaunchPicker(
                            arrayOf("text/*", "application/json", "application/octet-stream"),
                            context,
                            "EnvVarImport",
                        )
                    },
                )
            }
            }
            IconButton(onClick = { showExport = true }) {
                Icon(Icons.Default.FileDownload, contentDescription = stringResource(R.string.env_var_export))
            }
            IconButton(onClick = { showAddSheet = true }) {
                Icon(Icons.Default.Add, contentDescription = stringResource(R.string.env_var_add))
            }
        },
    ) {
        SettingsSection(
            header = stringResource(R.string.env_var_privacy_header),
            footer = stringResource(R.string.env_var_privacy_footer),
        ) {
            SettingsSwitchRow(
                title = stringResource(R.string.env_var_privacy_toggle),
                checked = privacyEnabled,
                onCheckedChange = { com.openminis.app.data.EnvVarPrivacyStore.setEnabled(it) },
                showDivider = false,
            )
        }

        SettingsSection(
            header = stringResource(R.string.env_var_section_header),
            footer = stringResource(R.string.env_var_section_footer),
        ) {
            if (entries.isEmpty()) {
                // Centred empty-state message inside the same card so the
                // section visually owns it (instead of an empty card +
                // separately-positioned text block).
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 24.dp),
                    horizontalAlignment = androidx.compose.ui.Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        stringResource(R.string.env_var_empty_title),
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    Text(
                        stringResource(R.string.env_var_empty_action),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            } else {
                entries.forEachIndexed { index, entry ->
                    val isVisible = entry.key in visibleKeys.value
                    val displayValue = if (isVisible) {
                        envVarRepository.getValue(entry.key) ?: ""
                    } else {
                        "\u2022\u2022\u2022\u2022\u2022\u2022\u2022\u2022"
                    }
                    // iOS parity (EnvironmentVariablesView.swift:139-151): show
                    // value on one line and the optional note on a second.
                    // SettingsRow only has one subtitle slot, so concatenate
                    // with a newline; both render in the same secondary style.
                    // [T-envvar-disable] A first line of tags: disabled, and a name
                    // shared with another entry (only an older build, a restore or
                    // a merged file can produce one; the form refuses it).
                    val tags = listOfNotNull(
                        if (!entry.enabled) stringResource(R.string.env_var_status_disabled) else null,
                        if (entry.key.uppercase() in duplicateKeys) "⚠ " + stringResource(R.string.env_var_status_duplicate) else null,
                    ).joinToString(" · ").ifEmpty { null }
                    val subtitleText = listOfNotNull(tags, displayValue, entry.note.ifEmpty { null }).joinToString("\n")
                    SettingsRow(
                        title = entry.key,
                        subtitle = subtitleText,
                        titleColor = if (entry.enabled) MaterialTheme.colorScheme.onSurface
                        else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.45f),
                        showChevron = false,
                        showDivider = index < entries.size - 1,
                        onClick = { editEntryId = entry.id },
                        trailing = {
                            EnvVarRowActions(
                                valueShown = isVisible,
                                enabled = entry.enabled,
                                onToggleShown = {
                                    visibleKeys.value = if (isVisible) visibleKeys.value - entry.key
                                    else visibleKeys.value + entry.key
                                },
                                onCopy = {
                                    val v = envVarRepository.getValue(entry.key) ?: ""
                                    clipboardManager.setText(AnnotatedString("${entry.key}=$v"))
                                },
                                onToggleEnabled = { envVarRepository.setEnabled(entry.id, !entry.enabled) },
                                onDelete = { deleteEntryId = entry.id },
                            )
                        },
                    )
                }
            }
        }

        Spacer(Modifier.height(24.dp))
    }

    // Add/Edit sheet
    if (showAddSheet || editEntryId != null) {
        val editing = editEntryId?.let { id -> entries.find { it.id == id } }
        EnvVarFormSheet(
            editEntry = editing,
            prefillKey = prefill?.key.orEmpty(),
            prefillValue = prefill?.value.orEmpty(),
            prefillNote = prefill?.note.orEmpty(),
            highlightEnabled = highlightEnabled,
            envVarRepository = envVarRepository,
            onDismiss = {
                showAddSheet = false
                editEntryId = null
                prefill = null
                highlightEnabled = false
            },
        )
    }

    // [#548] Paste box, prefilled from the clipboard so a copied .env needs one tap.
    pasteText?.let { text ->
        EnvVarPasteSheet(
            text = text,
            onTextChange = { pasteText = it },
            onPasteClipboard = { pasteText = clipboardManager.getText()?.text.orEmpty() },
            onPreview = {
                pasteText = null
                preview(text, null)
            },
            onDismiss = { pasteText = null },
        )
    }

    EnvVarExportHost(
        envVarRepository = envVarRepository,
        show = showExport,
        onDismiss = { showExport = false },
    )

    importResult?.let { result ->
        EnvVarImportSheet(
            result = result,
            envVarRepository = envVarRepository,
            onDismiss = { importResult = null },
        )
    }

    // Delete confirmation
    if (deleteEntryId != null) {
        val entry = entries.find { it.id == deleteEntryId }
        AlertDialog(
            onDismissRequest = { deleteEntryId = null },
            title = { Text("Delete ${entry?.key ?: "variable"}?") },
            text = { Text(stringResource(R.string.env_var_delete_confirm_text)) },
            confirmButton = {
                MinisTextButton(onClick = {
                    deleteEntryId?.let { envVarRepository.delete(it) }
                    deleteEntryId = null
                }) {
                    Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                MinisTextButton(onClick = { deleteEntryId = null }) {
                    Text(stringResource(R.string.common_cancel))
                }
            },
        )
    }
}

/** [UI-261113-10] The side of a row's action buttons; their glyphs are 20dp. */
private val ROW_ACTION_SIZE = 34.dp

/**
 * [UI-261113-10] A variable row's actions. They were four 48dp icon buttons
 * in a row - 192dp, close to half a phone's width, with wide gaps between the
 * 20dp glyphs - so a name like ANTHROPIC_API_KEY wrapped. Now show / hide and
 * copy sit side by side at [ROW_ACTION_SIZE] and the two rarer, state-changing
 * actions (disable / enable, delete) are in a menu: 102dp in all.
 */
@Composable
private fun EnvVarRowActions(
    valueShown: Boolean,
    enabled: Boolean,
    onToggleShown: () -> Unit,
    onCopy: () -> Unit,
    onToggleEnabled: () -> Unit,
    onDelete: () -> Unit,
) {
    var menu by remember { mutableStateOf(false) }
    // Without this each IconButton is laid out at 48dp whatever its size says.
    // Touches still reach past the 34dp box: Compose extends a small target.
    CompositionLocalProvider(LocalMinimumInteractiveComponentSize provides 0.dp) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onToggleShown, modifier = Modifier.size(ROW_ACTION_SIZE)) {
                Icon(
                    if (valueShown) Icons.Default.Visibility else Icons.Default.VisibilityOff,
                    contentDescription = stringResource(R.string.env_var_toggle_visibility),
                    modifier = Modifier.size(20.dp),
                )
            }
            IconButton(onClick = onCopy, modifier = Modifier.size(ROW_ACTION_SIZE)) {
                Icon(
                    Icons.Default.ContentCopy,
                    contentDescription = stringResource(R.string.common_copy),
                    modifier = Modifier.size(20.dp),
                )
            }
            Box {
                IconButton(onClick = { menu = true }, modifier = Modifier.size(ROW_ACTION_SIZE)) {
                    Icon(
                        Icons.Default.MoreVert,
                        contentDescription = stringResource(R.string.webpreview_more),
                        modifier = Modifier.size(20.dp),
                    )
                }
                MinisMenu(expanded = menu, onDismissRequest = { menu = false }, alignEnd = true) {
                    // [T-envvar-disable] The row's own on / off action, next to
                    // Delete (iOS has the two side by side in the swipe actions).
                    DropdownMenuItem(
                        text = {
                            Text(stringResource(if (enabled) R.string.env_var_action_disable else R.string.env_var_action_enable))
                        },
                        leadingIcon = { MenuItemIcon(if (enabled) Icons.Outlined.Block else Icons.Outlined.CheckCircle) },
                        onClick = {
                            menu = false
                            onToggleEnabled()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error) },
                        leadingIcon = { MenuItemIcon(Icons.Default.Delete, tint = MaterialTheme.colorScheme.error) },
                        onClick = {
                            menu = false
                            onDelete()
                        },
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun EnvVarFormSheet(
    editEntry: EnvVarRepository.EnvVarEntry?,
    envVarRepository: EnvVarRepository,
    onDismiss: () -> Unit,
    prefillKey: String = "",
    prefillValue: String = "",
    prefillNote: String = "",
    highlightEnabled: Boolean = false,
) {
    // Fully expanded: half-expanded, the Enabled switch and Save sat below the
    // screen edge on a 6" phone.
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    var keyText by remember { mutableStateOf(editEntry?.key ?: prefillKey) }
    // A deep link that opened an existing variable with a value / note fills
    // those in; an empty one leaves what is stored.
    var valueText by remember {
        mutableStateOf(
            prefillValue.takeIf { editEntry != null && it.isNotEmpty() }
                ?: editEntry?.let { envVarRepository.getValue(it.key) }
                ?: prefillValue
        )
    }
    var noteText by remember {
        mutableStateOf(prefillNote.takeIf { editEntry != null && it.isNotEmpty() } ?: editEntry?.note ?: prefillNote)
    }
    var enabled by remember { mutableStateOf(editEntry?.enabled ?: true) }

    val isEditing = editEntry != null
    val normalizedKey = keyText.trim().uppercase()
    val isValid = envVarRepository.isValidKey(normalizedKey)
    val isDuplicate = envVarRepository.isDuplicateKey(normalizedKey, excludeId = editEntry?.id)
    val canSave = isValid && !isDuplicate && keyText.isNotBlank()

    val errorText = when {
        keyText.isNotBlank() && !isValid -> stringResource(R.string.env_var_error_invalid_key)
        isDuplicate -> stringResource(R.string.env_var_error_duplicate)
        else -> null
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 8.dp)
                .padding(bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = if (isEditing) stringResource(R.string.env_var_form_edit_title) else stringResource(R.string.env_var_form_add_title),
                style = MaterialTheme.typography.titleMedium,
            )

            Text(
                text = stringResource(R.string.env_var_field_name),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(6.dp))
            DialogTextField(
                value = keyText,
                onValueChange = { keyText = it.uppercase() },
                singleLine = true,
                isError = errorText != null,
                textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
            )
            if (errorText != null) {
                Spacer(Modifier.height(4.dp))
                Text(
                    text = errorText,
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }

            Text(
                text = stringResource(R.string.env_var_field_value),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(6.dp))
            // [PAR-261101-07] Typed into a password field, with an eye to show
            // it as plain text (iOS 1a3ff8a8c): a value is usually a key. The
            // keyboard stays a password one while shown, so nothing is learned.
            var valueShown by remember { mutableStateOf(false) }
            DialogTextField(
                value = valueText,
                onValueChange = { valueText = it },
                singleLine = false,
                maxLines = 3,
                keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                    keyboardType = androidx.compose.ui.text.input.KeyboardType.Password,
                    autoCorrectEnabled = false,
                ),
                visualTransformation = if (valueShown) {
                    androidx.compose.ui.text.input.VisualTransformation.None
                } else {
                    androidx.compose.ui.text.input.PasswordVisualTransformation()
                },
                trailingIcon = {
                    IconButton(onClick = { valueShown = !valueShown }) {
                        Icon(
                            if (valueShown) Icons.Default.Visibility else Icons.Default.VisibilityOff,
                            contentDescription = stringResource(R.string.env_var_toggle_visibility),
                            modifier = Modifier.size(20.dp),
                        )
                    }
                },
                textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
            )

            // iOS parity: optional human-readable note explaining what the
            // variable is for. Stored alongside the metadata, surfaced in the
            // list row below the value.
            Text(
                text = stringResource(R.string.env_var_field_note),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(6.dp))
            DialogTextField(
                value = noteText,
                onValueChange = { noteText = it },
                placeholder = stringResource(R.string.env_var_field_note_placeholder),
                singleLine = true,
            )

            // [T-envvar-disable] On / off, editing only (a new variable starts on).
            if (isEditing) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .then(
                            if (highlightEnabled && !enabled) Modifier.background(
                                MaterialTheme.colorScheme.primaryContainer,
                                RoundedCornerShape(12.dp),
                            ) else Modifier
                        )
                        .padding(horizontal = 4.dp, vertical = 4.dp),
                ) {
                    if (highlightEnabled && !enabled) {
                        Text(
                            text = stringResource(R.string.env_var_disabled_highlight),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onPrimaryContainer,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                        )
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(R.string.env_var_enabled_toggle),
                            style = MaterialTheme.typography.bodyLarge,
                            modifier = Modifier.weight(1f),
                        )
                        Switch(checked = enabled, onCheckedChange = { enabled = it })
                    }
                    Text(
                        text = stringResource(R.string.env_var_enabled_footer),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End,
            ) {
                MinisTextButton(onClick = onDismiss) {
                    Text(stringResource(R.string.common_cancel))
                }
                MinisTextButton(
                    onClick = {
                        val success = if (isEditing) {
                            // update() never touches the enabled state; the switch
                            // is applied on its own, only when it changed.
                            envVarRepository.update(editEntry!!.id, keyText, valueText, noteText) &&
                                (enabled == editEntry.enabled || envVarRepository.setEnabled(editEntry.id, enabled))
                        } else {
                            envVarRepository.add(keyText, valueText, noteText)
                        }
                        if (success) onDismiss()
                    },
                    enabled = canSave,
                ) {
                    Text(if (isEditing) stringResource(R.string.common_save) else stringResource(R.string.env_var_add))
                }
            }
        }
    }
}

/** Reads up to [limit] bytes; InputStream.readNBytes needs API 33. */
private fun readAtMost(input: java.io.InputStream, limit: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buf = ByteArray(8192)
    while (out.size() < limit) {
        val n = input.read(buf, 0, minOf(buf.size, limit - out.size()))
        if (n < 0) break
        out.write(buf, 0, n)
    }
    return out.toByteArray()
}
