package com.openminis.app.ui.sandbox

import com.openminis.app.R
import com.openminis.app.ui.components.MinisTextButton

import android.text.format.Formatter
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Archive
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Restore
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.viewmodel.compose.viewModel
import com.openminis.app.ui.settings.SettingsCardBlock
import com.openminis.app.ui.settings.SettingsRow
import com.openminis.app.ui.settings.SettingsScaffold
import com.openminis.app.ui.settings.SettingsSection

@Composable
fun RootfsManagementScreen(
    onBack: () -> Unit,
    onBrowseFiles: () -> Unit,
    onMirrorCategoryClick: (MirrorCategory) -> Unit = {},
    viewModel: RootfsManagementViewModel = viewModel(),
) {
    val state by viewModel.uiState.collectAsState()
    val context = LocalContext.current

    var showResetDialog by remember { mutableStateOf(false) }
    var showResetBackupDialog by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        viewModel.refresh(context)
    }
    // [PAR-261120-01] Leaving the page stops a count in progress.
    DisposableEffect(Unit) {
        onDispose { viewModel.cancelSizeCalculation() }
    }

    // [UI-261113-17] The standard settings page: SettingsScaffold, grey
    // section headers, cards a step off the page colour, one divider style
    // and coloured icon tiles - as Appearance and the Settings root. The page
    // used its own colours (page and card both near white, so no card edge
    // showed) and Material ListItems with three different divider styles.
    val processing = state.isProcessing
    SettingsScaffold(title = stringResource(R.string.rootfs_management_title), onBack = onBack) {
        // --- Status ---
        SettingsSection(header = stringResource(R.string.rootfs_status_section)) {
            SettingsRow(
                title = stringResource(R.string.rootfs_installed_label),
                showDivider = state.isInstalled,
                trailing = {
                    Icon(
                        if (state.isInstalled) Icons.Filled.CheckCircle else Icons.Filled.Cancel,
                        contentDescription = null,
                        tint = if (state.isInstalled) ROOTFS_GREEN else MaterialTheme.colorScheme.error,
                        modifier = Modifier.size(22.dp),
                    )
                },
            )
            if (state.isInstalled) {
                SettingsRow(
                    title = stringResource(R.string.rootfs_size_label),
                    trailing = {
                        // [PAR-261120-01] Counted only when asked: the count
                        // walks every file of the rootfs.
                        when (state.sizeState) {
                            RootfsSizeState.UNKNOWN ->
                                MinisTextButton(onClick = { viewModel.calculateSize(context) }) {
                                    Text(stringResource(R.string.rootfs_size_calculate))
                                }
                            RootfsSizeState.CALCULATING -> Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(
                                    stringResource(R.string.rootfs_size_calculating),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                Spacer(Modifier.width(8.dp))
                                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                                IconButton(onClick = { viewModel.cancelSizeCalculation() }) {
                                    Icon(
                                        Icons.Filled.Cancel,
                                        contentDescription = stringResource(R.string.cancel),
                                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.size(20.dp),
                                    )
                                }
                            }
                            RootfsSizeState.KNOWN -> Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(
                                    Formatter.formatFileSize(context, state.rootfsSize),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                IconButton(onClick = { viewModel.calculateSize(context) }) {
                                    Icon(
                                        Icons.Filled.Refresh,
                                        contentDescription = stringResource(R.string.rootfs_size_calculate),
                                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.size(20.dp),
                                    )
                                }
                            }
                        }
                    },
                )
                SettingsRow(
                    title = stringResource(R.string.rootfs_path_label),
                    showDivider = false,
                    below = {
                        Text(
                            state.rootfsPath,
                            style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    },
                )
            }
        }

        if (state.isInstalled) {
            // --- Browse ---
            SettingsSection(header = stringResource(R.string.rootfs_browse_section)) {
                SettingsRow(
                    title = stringResource(R.string.rootfs_browse_files_label),
                    icon = Icons.Filled.Folder,
                    iconColor = ROOTFS_BLUE,
                    onClick = onBrowseFiles,
                    showDivider = false,
                )
            }

            // --- Mirrors ---
            SettingsSection(header = stringResource(R.string.rootfs_mirrors_section)) {
                MirrorsSectionView(onNavigate = onMirrorCategoryClick)
            }
        }

        // --- Container Network ---
        // [T-container-network-dns] (OpenMinis#396) Shown before install too:
        // the install itself writes resolv.conf through the same setting.
        ContainerNetworkSection()

        // --- Actions ---
        SettingsSection(
            header = stringResource(R.string.rootfs_actions_section),
            footer = stringResource(R.string.rootfs_about_description),
        ) {
            if (!state.isInstalled) {
                RootfsActionRow(
                    title = stringResource(R.string.rootfs_install_label),
                    subtitle = null,
                    icon = Icons.Filled.Download,
                    iconColor = ROOTFS_BLUE,
                    enabled = !processing,
                    showDivider = state.hasBackup,
                    onClick = { viewModel.install(context) },
                )
            } else {
                RootfsActionRow(
                    title = stringResource(R.string.rootfs_reset_label),
                    subtitle = stringResource(R.string.rootfs_reset_description),
                    icon = Icons.Filled.Refresh,
                    iconColor = ROOTFS_RED,
                    enabled = !processing,
                    onClick = { showResetDialog = true },
                )
                RootfsActionRow(
                    title = stringResource(R.string.rootfs_reset_backup_label),
                    subtitle = stringResource(R.string.rootfs_reset_backup_description),
                    icon = Icons.Filled.Archive,
                    iconColor = ROOTFS_ORANGE,
                    enabled = !processing,
                    showDivider = state.hasBackup,
                    onClick = { showResetBackupDialog = true },
                )
            }
            if (state.hasBackup) {
                RootfsActionRow(
                    title = stringResource(R.string.rootfs_restore_label),
                    subtitle = stringResource(R.string.rootfs_restore_description),
                    icon = Icons.Filled.Restore,
                    iconColor = ROOTFS_GREEN,
                    enabled = !processing && state.isInstalled,
                    showDivider = false,
                    onClick = { viewModel.restoreBackup(context) },
                )
            }
        }

        // --- Progress / Result ---
        if (processing) {
            SettingsSection(header = stringResource(R.string.rootfs_progress_section)) {
                SettingsRow(
                    title = state.statusMessage,
                    showDivider = false,
                    trailing = { CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp) },
                    below = state.installProgress?.let { p ->
                        {
                            LinearProgressIndicator(
                                progress = { p },
                                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                            )
                        }
                    },
                )
            }
        }

        state.resultMessage?.let { msg ->
            SettingsSection(header = stringResource(R.string.rootfs_result_section)) {
                SettingsCardBlock {
                    Text(
                        text = msg,
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (state.lastOperationSuccess) ROOTFS_GREEN else MaterialTheme.colorScheme.error,
                    )
                }
            }
        }

        Spacer(modifier = Modifier.height(24.dp))
    }

    // --- Dialogs ---
    if (showResetDialog) {
        AlertDialog(
            onDismissRequest = { showResetDialog = false },
            title = { Text(stringResource(R.string.rootfs_reset_confirm_title)) },
            text = { Text(stringResource(R.string.rootfs_reset_confirm_message)) },
            confirmButton = {
                MinisTextButton(onClick = {
                    showResetDialog = false
                    viewModel.resetRootfs(context, keepUserData = false)
                }) {
                    Text("Reset", color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                MinisTextButton(onClick = { showResetDialog = false }) {
                    Text(stringResource(R.string.common_cancel))
                }
            },
        )
    }

    if (showResetBackupDialog) {
        AlertDialog(
            onDismissRequest = { showResetBackupDialog = false },
            title = { Text(stringResource(R.string.rootfs_reset_backup_confirm_title)) },
            text = {
                Text(stringResource(R.string.rootfs_reset_backup_confirm_message))
            },
            confirmButton = {
                MinisTextButton(onClick = {
                    showResetBackupDialog = false
                    viewModel.resetRootfs(context, keepUserData = true)
                }) {
                    Text(stringResource(R.string.rootfs_reset_backup_confirm_button), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                MinisTextButton(onClick = { showResetBackupDialog = false }) {
                    Text(stringResource(R.string.common_cancel))
                }
            },
        )
    }
}

private val ROOTFS_BLUE = Color(0xFF007AFF)
private val ROOTFS_GREEN = Color(0xFF34C759)
private val ROOTFS_ORANGE = Color(0xFFFF9500)
private val ROOTFS_RED = Color(0xFFFF3B30)

/** An action of the page. Disabled (another one is running) it is dimmed and takes no tap. */
@Composable
private fun RootfsActionRow(
    title: String,
    subtitle: String?,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    iconColor: Color,
    enabled: Boolean,
    showDivider: Boolean = true,
    onClick: () -> Unit,
) {
    Box(Modifier.alpha(if (enabled) 1f else 0.45f)) {
        SettingsRow(
            title = title,
            subtitle = subtitle,
            icon = icon,
            iconColor = iconColor,
            onClick = if (enabled) onClick else null,
            showChevron = false,
            showDivider = showDivider,
        )
    }
}
