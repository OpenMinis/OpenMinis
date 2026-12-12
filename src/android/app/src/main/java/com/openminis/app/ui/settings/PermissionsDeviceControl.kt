package com.openminis.app.ui.settings

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Accessibility
import androidx.compose.material.icons.outlined.Build
import androidx.compose.material.icons.outlined.RestartAlt
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.openminis.app.R
import com.openminis.app.accessibility.A11yServiceState
import com.openminis.app.accessibility.AccessibilityKeepOnline
import com.openminis.app.accessibility.AccessibilityRecoveryManager
import com.openminis.app.accessibility.AccessibilityStateMonitor
import com.openminis.app.accessibility.RestrictedSettingsManager
import com.openminis.app.offload.ShizukuManager
import com.openminis.app.ui.components.MinisTextButton
import kotlinx.coroutines.launch

/**
 * [FEAT-261104-07] What the accessibility card of Settings > Permissions shows,
 * kept free of Compose so the display rules can be tested directly.
 */
internal object DeviceControlRules {

    /** How the "Keep accessibility online" row is drawn. */
    enum class KeepOnlineRow {
        /** A working switch: [AccessibilityKeepOnline.offered] says yes. */
        SWITCH,

        /** Greyed out: needs Shizuku, which is not ready. */
        NEEDS_SHIZUKU,

        /** Greyed out: Shizuku is ready but the service was never enabled. */
        NEEDS_FIRST_USE,
    }

    /**
     * The row no longer disappears when the switch is not offered: it stays,
     * greyed out, and says why. Whether the switch works is still decided by
     * [AccessibilityKeepOnline.offered] alone, so an on switch or a pending
     * revoke stays operable without Shizuku, exactly as before.
     */
    fun keepOnlineRow(
        on: Boolean,
        revokePending: Boolean,
        shizukuReady: Boolean,
        everGranted: Boolean,
    ): KeepOnlineRow = when {
        AccessibilityKeepOnline.offered(
            on = on,
            revokePending = revokePending,
            shizukuReady = shizukuReady,
            everGranted = everGranted,
        ) -> KeepOnlineRow.SWITCH
        !shizukuReady -> KeepOnlineRow.NEEDS_SHIZUKU
        else -> KeepOnlineRow.NEEDS_FIRST_USE
    }

    /**
     * The grant is gone from Settings.Secure, the force-stop signature. Only
     * claimed once the user has granted it at least once, so a first-run user
     * is not shown a "repair" for something never set up, and never after the
     * user switched the service off themselves.
     */
    fun showRepair(state: A11yServiceState, everGranted: Boolean, userDisabled: Boolean): Boolean =
        state == A11yServiceState.OFF && everGranted && !userDisabled

    /** Listed but not running: a privileged write can make the framework bind it afresh. */
    fun showRestart(state: A11yServiceState, canRepairInPlace: Boolean): Boolean =
        state == A11yServiceState.ENABLED_NOT_RUNNING && canRepairInPlace
}

/**
 * [FEAT-261104-07] The android-a11y-cli card of "Device control": the Agent
 * permission and the system authorization, then, in the same card, everything
 * that used to sit on the separate System permissions page - the repair and
 * restart rows (only while something is wrong), "Keep accessibility online",
 * the restricted-settings guidance (only while the system blocks the toggle)
 * and the way to the system accessibility settings. The functions behind each
 * row are unchanged; only where they are shown moved.
 */
@Composable
internal fun AccessibilityDeviceCard(
    header: String?,
    agentPolicyRow: @Composable () -> Unit,
    toolTitle: String,
    onOpenBackground: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val a11yState by AccessibilityStateMonitor.state.collectAsState()
    val a11yEnabled = a11yState != A11yServiceState.OFF
    val shizukuReady = ShizukuManager.snapshot.collectAsState().value.state == ShizukuManager.State.READY
    val (a11yGuidance, refreshGuidance) = rememberRestrictedGuidance(a11yEnabled)
    val keepOnline by AccessibilityKeepOnline.on.collectAsState()
    val keepOnlineRevokePending by AccessibilityKeepOnline.revokePending.collectAsState()
    val everGranted = AccessibilityRecoveryManager.hasEverBeenGranted(context)

    val keepOnlineRow = DeviceControlRules.keepOnlineRow(
        on = keepOnline,
        revokePending = keepOnlineRevokePending,
        shizukuReady = shizukuReady,
        everGranted = everGranted,
    )
    val repairRoute = AccessibilityRecoveryManager.repairRouteFor(
        canWriteDirectly = keepOnline && AccessibilityKeepOnline.holdsPermission(context),
        shizukuReady = shizukuReady,
    )
    val canRepairInPlace = repairRoute != AccessibilityRecoveryManager.RepairRoute.MANUAL
    val showRepair = DeviceControlRules.showRepair(
        state = a11yState,
        everGranted = everGranted,
        userDisabled = AccessibilityRecoveryManager.isUserDisabled(context),
    )
    val showRestart = DeviceControlRules.showRestart(a11yState, canRepairInPlace)

    var restarting by remember { mutableStateOf(false) }
    var restartFailed by remember { mutableStateOf(false) }
    var repairing by remember { mutableStateOf(false) }
    var repairFailed by remember { mutableStateOf(false) }
    var unrestricting by remember { mutableStateOf(false) }
    var unrestrictFailed by remember { mutableStateOf(false) }
    var keepOnlineBusy by remember { mutableStateOf(false) }
    var keepOnlineNote by remember { mutableStateOf<Int?>(null) }
    var showKeepOnlineConfirm by remember { mutableStateOf(false) }
    var keepOnlineDetails by remember { mutableStateOf(false) }

    if (showKeepOnlineConfirm) {
        AlertDialog(
            onDismissRequest = { showKeepOnlineConfirm = false },
            title = { Text(stringResource(R.string.a11y_keep_online_dialog_title)) },
            text = {
                KeepOnlineDetails(Modifier.verticalScroll(rememberScrollState()))
            },
            confirmButton = {
                MinisTextButton(onClick = {
                    showKeepOnlineConfirm = false
                    keepOnlineBusy = true
                    scope.launch {
                        val result = AccessibilityKeepOnline.enable(context)
                        keepOnlineBusy = false
                        keepOnlineNote = when (result) {
                            AccessibilityKeepOnline.EnableResult.On -> null
                            AccessibilityKeepOnline.EnableResult.ShizukuUnavailable ->
                                R.string.a11y_keep_online_no_shizuku
                            AccessibilityKeepOnline.EnableResult.Refused ->
                                R.string.a11y_keep_online_refused
                        }
                    }
                }) {
                    Text(stringResource(R.string.a11y_keep_online_allow))
                }
            },
            dismissButton = {
                MinisTextButton(onClick = { showKeepOnlineConfirm = false }) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }

    // The explanations that used to be the footers of their own sections now
    // follow the card's own footer, in the order their rows appear.
    val footer = buildList {
        add(stringResource(R.string.perm_a11y_section_footer))
        if (showRepair) {
            add(
                stringResource(
                    when (repairRoute) {
                        AccessibilityRecoveryManager.RepairRoute.DIRECT -> R.string.a11y_repair_footer_direct
                        AccessibilityRecoveryManager.RepairRoute.SHIZUKU -> R.string.a11y_repair_footer_shizuku
                        AccessibilityRecoveryManager.RepairRoute.MANUAL -> R.string.a11y_repair_footer_manual
                    },
                ),
            )
        }
        if (showRestart) {
            add(
                stringResource(
                    if (repairRoute == AccessibilityRecoveryManager.RepairRoute.DIRECT) {
                        R.string.a11y_restart_footer_direct
                    } else {
                        R.string.a11y_restart_footer
                    },
                ),
            )
        }
        if (a11yGuidance != RestrictedSettingsManager.Guidance.NONE) add(restrictedFooter(a11yGuidance))
    }.joinToString("\n\n")

    SettingsSection(header = header, footer = footer) {
        SettingsRow(
            icon = Icons.Outlined.Accessibility,
            iconColor = Color(0xFF34C759),
            title = toolTitle,
            subtitle = stringResource(R.string.perm_a11y_cli_description),
            showChevron = false,
        )

        agentPolicyRow()

        SettingsRow(
            title = stringResource(R.string.perm_system_authorization),
            trailing = {
                Text(
                    text = stringResource(
                        if (a11yEnabled) R.string.perm_a11y_system_ready
                        else R.string.perm_a11y_system_disabled,
                    ),
                    style = MaterialTheme.typography.labelLarge,
                    color = if (a11yEnabled) MaterialTheme.colorScheme.primary
                    else MaterialTheme.colorScheme.error,
                )
            },
        )

        // Needs attention: shown only while the grant was lost or the service
        // is listed but not running, and repaired right here.
        if (showRepair) {
            SettingsRow(
                icon = Icons.Outlined.Build,
                iconColor = Color(0xFFFF3B30),
                title = stringResource(
                    if (canRepairInPlace) R.string.a11y_repair_row_shizuku
                    else R.string.a11y_repair_row_manual,
                ),
                subtitle = when {
                    repairing -> stringResource(R.string.a11y_repair_in_progress)
                    repairFailed -> stringResource(R.string.a11y_repair_failed)
                    else -> stringResource(R.string.a11y_repair_row_sub)
                },
                onClick = {
                    if (!canRepairInPlace) {
                        openAccessibilitySettings(context)
                        return@SettingsRow
                    }
                    if (repairing) return@SettingsRow
                    repairing = true
                    repairFailed = false
                    scope.launch {
                        val ok = AccessibilityRecoveryManager.repairNow(context)
                        repairing = false
                        repairFailed = !ok
                    }
                },
            )
        }
        if (showRestart) {
            SettingsRow(
                icon = Icons.Outlined.RestartAlt,
                iconColor = Color(0xFFFF3B30),
                title = stringResource(R.string.a11y_restart_row),
                subtitle = when {
                    restarting -> stringResource(R.string.a11y_repair_in_progress)
                    restartFailed -> stringResource(R.string.a11y_restart_failed)
                    else -> stringResource(R.string.a11y_restart_row_sub)
                },
                onClick = {
                    if (restarting) return@SettingsRow
                    restarting = true
                    restartFailed = false
                    scope.launch {
                        val ok = AccessibilityRecoveryManager.restartNow(context)
                        restarting = false
                        restartFailed = !ok
                    }
                },
            )
        }

        when (keepOnlineRow) {
            DeviceControlRules.KeepOnlineRow.SWITCH -> {
                SettingsSwitchRow(
                    title = stringResource(R.string.a11y_keep_online_title),
                    subtitle = stringResource(
                        keepOnlineNote
                            ?: if (keepOnlineRevokePending) R.string.a11y_keep_online_revoke_pending
                            else R.string.a11y_keep_online_subtitle,
                    ),
                    checked = keepOnline,
                    enabled = !keepOnlineBusy,
                    onCheckedChange = { turnOn ->
                        keepOnlineNote = null
                        if (turnOn) {
                            showKeepOnlineConfirm = true
                        } else {
                            keepOnlineBusy = true
                            scope.launch {
                                AccessibilityKeepOnline.disable(context)
                                keepOnlineBusy = false
                            }
                        }
                    },
                )
                SettingsRow(
                    title = stringResource(
                        if (keepOnlineDetails) R.string.a11y_keep_online_show_less
                        else R.string.a11y_keep_online_learn_more,
                    ),
                    onClick = { keepOnlineDetails = !keepOnlineDetails },
                )
                if (keepOnlineDetails) {
                    KeepOnlineDetails(Modifier.padding(16.dp))
                }
            }
            DeviceControlRules.KeepOnlineRow.NEEDS_SHIZUKU,
            DeviceControlRules.KeepOnlineRow.NEEDS_FIRST_USE -> {
                val disabled = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f)
                SettingsRow(
                    title = stringResource(R.string.a11y_keep_online_title),
                    titleColor = disabled,
                    subtitle = stringResource(
                        if (keepOnlineRow == DeviceControlRules.KeepOnlineRow.NEEDS_SHIZUKU) {
                            R.string.a11y_keep_online_unavailable_no_shizuku
                        } else {
                            R.string.a11y_keep_online_unavailable_first_use
                        },
                    ),
                    trailing = {
                        SettingsSwitch(checked = false, onCheckedChange = {}, enabled = false)
                    },
                )
            }
        }

        // [T-android-restricted-settings] Shown while the service is off and
        // the OS flagged this install, or, on Android 13 where the flag cannot
        // be read, as a question: the state where the system toggle can refuse
        // to move. We cannot clear the flag ourselves (it needs the signature
        // permission MANAGE_APP_OPS_MODES, deliberately), so the manual route
        // stays visible even when the Shizuku shortcut is offered. The steps
        // are in the card's footer, where they cannot be cut off.
        if (a11yGuidance != RestrictedSettingsManager.Guidance.NONE) {
            if (shizukuReady) {
                SettingsRow(
                    title = stringResource(R.string.system_permissions_a11y_restricted_shizuku),
                    subtitle = when {
                        unrestricting ->
                            stringResource(R.string.system_permissions_a11y_restricted_working)
                        unrestrictFailed ->
                            stringResource(R.string.system_permissions_a11y_restricted_failed)
                        else ->
                            stringResource(R.string.system_permissions_a11y_restricted_shizuku_sub)
                    },
                    onClick = {
                        if (unrestricting) return@SettingsRow
                        unrestricting = true
                        unrestrictFailed = false
                        scope.launch {
                            val ok = RestrictedSettingsManager.clearWithShizuku(context)
                            unrestricting = false
                            unrestrictFailed = !ok
                            refreshGuidance()
                        }
                    },
                )
            }
            SettingsRow(
                title = stringResource(R.string.system_permissions_a11y_restricted_manual),
                subtitle = stringResource(R.string.system_permissions_a11y_restricted_manual_open),
                // Lands on Minis' own App info page, where "Allow restricted
                // settings" is on most devices.
                onClick = { openAppDetailsSettings(context) },
            )
        }

        // Always offered: it is also the way to turn the service off.
        SettingsRow(
            title = stringResource(R.string.perm_a11y_open_settings),
            onClick = { openAccessibilitySettings(context) },
        )

        // [FEAT-261104-07] Battery optimisation and OEM autostart keep the
        // service from being killed. Their full version lives on Background &
        // notifications; this row leads there instead of a second copy.
        SettingsRow(
            title = stringResource(R.string.perm_background_keepalive),
            subtitle = stringResource(R.string.bg_section_subtitle),
            onClick = onOpenBackground,
            showDivider = false,
        )
    }
}

/** What the switch gives and what it costs. Same text in the dialog and under the switch. */
@Composable
internal fun KeepOnlineDetails(modifier: Modifier = Modifier) {
    val benefits = listOf(
        R.string.a11y_keep_online_benefit_shizuku,
        R.string.a11y_keep_online_benefit_no_tap,
        R.string.a11y_keep_online_benefit_interruptions,
        R.string.a11y_keep_online_benefit_only_minis,
        R.string.a11y_keep_online_benefit_turn_off,
    )
    val notes = listOf(
        R.string.a11y_keep_online_note_permission,
        R.string.a11y_keep_online_note_your_choice,
        R.string.a11y_keep_online_note_notified,
    )
    Column(modifier = modifier) {
        Text(
            stringResource(R.string.a11y_keep_online_benefits),
            style = MaterialTheme.typography.titleSmall,
        )
        benefits.forEachIndexed { i, res ->
            Text(
                "${i + 1}. ${stringResource(res)}",
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.padding(top = 4.dp),
            )
        }
        Text(
            stringResource(R.string.a11y_keep_online_notes),
            style = MaterialTheme.typography.titleSmall,
            modifier = Modifier.padding(top = 12.dp),
        )
        notes.forEach { res ->
            Text(
                "• ${stringResource(res)}",
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.padding(top = 4.dp),
            )
        }
    }
}

/**
 * The restricted-settings guidance, plus a way to re-read it.
 * Re-read on every resume, because the usual change happens in system Settings,
 * and off while the service is on: the user is past the gate by then. The
 * Shizuku read spawns a shell process, so this runs per resume, not on a timer.
 */
@Composable
internal fun rememberRestrictedGuidance(
    a11yEnabled: Boolean,
): Pair<RestrictedSettingsManager.Guidance, () -> Unit> {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var guidance by remember { mutableStateOf(RestrictedSettingsManager.Guidance.NONE) }
    fun read() {
        guidance = if (a11yEnabled) RestrictedSettingsManager.Guidance.NONE
            else RestrictedSettingsManager.guidance(context)
    }
    LaunchedEffect(lifecycle, a11yEnabled) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            read()
            if (!a11yEnabled) {
                RestrictedSettingsManager.syncWithShizuku(context)
                read()
            }
        }
    }
    return guidance to ::read
}

/** The restricted-settings explanation, appended to the accessibility card's footer. */
@Composable
internal fun restrictedFooter(guidance: RestrictedSettingsManager.Guidance): String =
    // The steps live here, not in the row: a row's subtitle is capped at three
    // lines, and these would be cut off exactly where they matter.
    if (guidance == RestrictedSettingsManager.Guidance.POSSIBLE) {
        stringResource(R.string.system_permissions_a11y_restricted_possible) + "\n\n" +
            stringResource(R.string.system_permissions_a11y_restricted_manual_steps)
    } else {
        stringResource(R.string.system_permissions_a11y_restricted_footer) + "\n\n" +
            stringResource(R.string.system_permissions_a11y_restricted_manual_steps) + "\n\n" +
            stringResource(R.string.system_permissions_a11y_restricted_already)
    }

internal fun openAccessibilitySettings(context: Context) {
    try {
        context.startActivity(
            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            },
        )
    } catch (_: Throwable) {
        try {
            context.startActivity(
                Intent(Settings.ACTION_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        } catch (_: Throwable) {}
    }
}

/**
 * [T-android-restricted-settings] Open Minis' own App info page - "Allow
 * restricted settings" lives in that page's overflow menu, and there is no
 * public intent that opens the menu item directly.
 */
internal fun openAppDetailsSettings(context: Context) {
    try {
        context.startActivity(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.fromParts("package", context.packageName, null)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            },
        )
    } catch (_: Throwable) {
        try {
            context.startActivity(
                Intent(Settings.ACTION_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        } catch (_: Throwable) {}
    }
}
