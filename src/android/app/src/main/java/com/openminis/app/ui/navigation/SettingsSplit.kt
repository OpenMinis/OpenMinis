package com.openminis.app.ui.navigation

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.navigation.NavBackStackEntry
import androidx.navigation.NavController
import com.openminis.app.R
import com.openminis.app.ui.settings.SettingsScreen

/**
 * [FEAT-261103-01] Settings on a pad: the list on the left, the page it opened
 * on the right, as iPad Settings. The list stays while the right side goes
 * deeper (Providers -> a provider -> a model); choosing another row replaces
 * the right side instead of stacking on it.
 *
 * Done around the one NavHost rather than with a second one: every settings
 * page keeps its route, its callbacks and its back behaviour, and a page
 * reached from elsewhere (a chat's model picker opening a provider) is shown
 * full width as before, since Settings is not under it.
 */
internal object SettingsSplit {
    /** Each list row (SettingsScreen's callback name without "on"/"Click") and the page it opens. */
    val ROW_ROUTES: Map<String, String> = linkedMapOf(
        "Providers" to Routes.PROVIDER_LIST,
        "ModelGroups" to Routes.MODEL_GROUPS,
        "Usage" to Routes.USAGE_STATS,
        "Appearance" to Routes.APPEARANCE,
        "AgentTools" to Routes.AGENT_TOOLS,
        "Agents" to Routes.AGENTS,
        "Skills" to Routes.SKILLS,
        "Soul" to Routes.SOUL,
        "Memory" to Routes.MEMORY,
        "Mcp" to Routes.MCP,
        "EnvVars" to Routes.ENV_VARS,
        "Rootfs" to Routes.STORAGE,
        "MountedFolders" to Routes.MOUNTED_FOLDERS,
        "SharedFolders" to Routes.SHARED_FOLDERS,
        "Backup" to Routes.BACKUP,
        "Network" to Routes.NETWORK,
        "Tailscale" to Routes.NETWORK_TAILSCALE,
        "Proxies" to Routes.NETWORK_PROXIES,
        "ContainerDns" to Routes.CONTAINER_DNS,
        "Permissions" to Routes.PERMISSIONS,
        "Background" to Routes.BACKGROUND,
        "Logs" to Routes.LOGS,
        "About" to Routes.ABOUT,
        // [UI-261115-24] The page of a registered extension section; its row
        // sits in the About section. One name for all of them: the route
        // pattern does not carry the section id.
        "Extension" to Routes.SETTINGS_EXTENSION,
    )

    private val ROW_BY_ROUTE: Map<String, String> = ROW_ROUTES.entries.associate { (row, route) -> route to row }

    /** Pages that take the whole window even under Settings: they are not settings pages. */
    private val FULL_WIDTH_PREFIXES = listOf("terminal", "chat", "sessions", "agent_transcript")

    /**
     * With the back stack's routes, bottom first: null when the list is not
     * shown beside the page (Settings is not in the stack, or the page on top
     * is not a settings page), else the selected row, "" for none (Settings
     * itself, or a page the list has no row for).
     */
    fun selectedRow(routes: List<String?>): String? {
        val root = routes.indexOf(Routes.SETTINGS)
        if (root < 0) return null
        val top = routes.lastOrNull() ?: return null
        if (FULL_WIDTH_PREFIXES.any { top.startsWith(it) }) return null
        val page = routes.getOrNull(root + 1) ?: return ""
        return ROW_BY_ROUTE[page] ?: ""
    }

    /** Where in the back stack the page beside the list is: right above Settings. Null when the list is not shown. */
    fun pageIndex(routes: List<String?>): Int? {
        if (selectedRow(routes) == null) return null
        return (routes.indexOf(Routes.SETTINGS) + 1).takeIf { it < routes.size }
    }

    /**
     * [FEAT-261103-01] The back stack entry of the page beside the list, set
     * by AppNavigation. That page shows no back arrow: the list beside it is
     * the way out. Pages opened from it keep theirs.
     */
    var pageEntryId by mutableStateOf<String?>(null)
}

/**
 * The settings list. [split]: beside its page on a pad, where a row replaces
 * the page on the right instead of pushing on top of it.
 */
@Composable
internal fun SettingsListPane(
    navController: NavController,
    split: Boolean,
    selectedRow: String? = null,
) {
    fun open(route: String) {
        if (split) {
            navController.safeNavigate(route) {
                popUpTo(Routes.SETTINGS)
                launchSingleTop = true
            }
        } else {
            navController.safeNavigate(route)
        }
    }
    fun row(name: String): () -> Unit = { open(SettingsSplit.ROW_ROUTES.getValue(name)) }
    SettingsScreen(
        onBack = {
            if (split) navController.safePopBackStack(Routes.SETTINGS, inclusive = true) else navController.safePopBackStack()
        },
        onProvidersClick = row("Providers"),
        onModelGroupsClick = row("ModelGroups"),
        onRootfsClick = row("Rootfs"),
        onBackupClick = row("Backup"),
        onEnvVarsClick = row("EnvVars"),
        onNetworkClick = row("Network"),
        onTailscaleClick = row("Tailscale"),
        onProxiesClick = row("Proxies"),
        onContainerDnsClick = row("ContainerDns"),
        onSkillsClick = row("Skills"),
        onTerminalClick = { navController.safeNavigate(Routes.terminal()) },
        onMemoryClick = row("Memory"),
        onAgentsClick = row("Agents"),
        onAgentToolsClick = row("AgentTools"),
        onMcpClick = row("Mcp"),
        onSoulClick = row("Soul"),
        onPermissionsClick = row("Permissions"),
        onUsageClick = row("Usage"),
        onAppearanceClick = row("Appearance"),
        onBackgroundClick = row("Background"),
        onLogsClick = row("Logs"),
        onAboutClick = row("About"),
        onExtensionClick = { id -> open(Routes.settingsExtension(id)) },
        onMountedFoldersClick = row("MountedFolders"),
        onSharedFoldersClick = row("SharedFolders"),
        selectedRow = selectedRow,
    )
}

/**
 * [FEAT-261103-01] Settings itself on a pad. Opening Settings opens its first
 * page beside the list, as iPad Settings does. Coming back to it later means
 * the user went back from a page, and on a pad that leaves Settings: the
 * list is still on screen, so an empty right side would be a dead stop. A
 * flag on this entry tells the two apart.
 */
@Composable
internal fun SettingsSplitRoot(navController: NavController, entry: NavBackStackEntry) {
    LaunchedEffect(entry) {
        val handle = entry.savedStateHandle
        if (handle.get<Boolean>(FIRST_PAGE_OPENED) != true) {
            handle[FIRST_PAGE_OPENED] = true
            navController.navigate(SettingsSplit.ROW_ROUTES.values.first()) {
                launchSingleTop = true
            }
        } else {
            navController.popBackStack(Routes.SETTINGS, inclusive = true)
        }
    }
    SettingsSplitPlaceholder()
}

private const val FIRST_PAGE_OPENED = "settings_split_first_page_opened"

/**
 * [FEAT-261103-01] Whether a settings page's top bar shows its back arrow:
 * false only for the page beside the list on a pad (the second level); the
 * third level and everything on a phone keep it. Read from the NavHost's
 * entry the page is composed in.
 */
@Composable
internal fun settingsBackShown(): Boolean {
    val pageId = SettingsSplit.pageEntryId ?: return true
    val entry = LocalLifecycleOwner.current as? NavBackStackEntry ?: return true
    return entry.id != pageId
}

/** The right side while Settings itself is on top: nothing chosen yet. */
@Composable
internal fun SettingsSplitPlaceholder() {
    Box(
        Modifier
            .fillMaxSize()
            .padding(32.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(
                Icons.Outlined.Settings,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f),
                modifier = Modifier.size(48.dp),
            )
            Text(
                stringResource(R.string.settings_split_placeholder),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )
        }
    }
}
