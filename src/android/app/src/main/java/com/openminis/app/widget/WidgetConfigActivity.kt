package com.openminis.app.widget

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import com.openminis.app.R
import com.openminis.app.i18n.LocaleWrap
import com.openminis.app.ui.settings.SettingsRow
import com.openminis.app.ui.settings.SettingsSection
import com.openminis.app.ui.settings.SettingsSwitchRow
import com.openminis.app.ui.settings.getThemeMode
import com.openminis.app.ui.theme.MinisTheme
import com.openminis.app.widget.WidgetPrefs.QuickAction
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * [FEAT-WIDGET-V1-ANDROID] The screen shown when a widget is placed, and again
 * from "Reconfigure" on Android 12 and later. One screen for all widgets:
 *  - Chats: recent / unfinished / pinned, all chats or one group, and the bar;
 *  - Quick Actions: which buttons are shown (never none);
 *  - Usage & Balance: token usage (period, provider) or one provider's balance.
 *
 * Leaving without Save cancels a new widget, as the platform expects, and
 * leaves an existing one as it was.
 */
class WidgetConfigActivity : ComponentActivity() {

    override fun attachBaseContext(newBase: Context) {
        super.attachBaseContext(LocaleWrap.wrap(newBase))
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setResult(RESULT_CANCELED)

        val appWidgetId = intent?.getIntExtra(
            AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID,
        ) ?: AppWidgetManager.INVALID_APPWIDGET_ID
        val provider = AppWidgetManager.getInstance(this)?.getAppWidgetInfo(appWidgetId)?.provider?.className
        if (appWidgetId == AppWidgetManager.INVALID_APPWIDGET_ID || provider == null) {
            finish()
            return
        }
        val kind = when (provider) {
            QuickWidgetProvider::class.java.name -> Kind.QUICK
            UsageWidgetProvider::class.java.name -> Kind.USAGE
            else -> Kind.CHATS
        }
        // The provider list and the cached balances, read once when the screen opens.
        val providers = WidgetUsageStore.providers(this)
        val quota = com.openminis.app.quota.QuotaStore.state.value
        val now = System.currentTimeMillis()
        val withBalance = providers.filter { WidgetUsageData.balance(quota, it.id, now) != null }.map { it.id }.toSet()

        setContent {
            // Groups for the "Recent" scope. [FIX-261115-10] Loaded after the
            // screen is up: onCreate used to wait for the database on the
            // main thread with no time limit, which on a cold start (this
            // screen opens from the launcher) includes opening and migrating
            // it. The group choice appears when the list arrives.
            var folders by remember { mutableStateOf(emptyList<Pair<String, String>>()) }
            if (kind == Kind.CHATS) {
                LaunchedEffect(Unit) {
                    folders = runCatching {
                        withContext(Dispatchers.IO) {
                            com.openminis.app.data.db.AppDatabase.getInstance(applicationContext).chatDao()
                                .foldersForWidget().map { it.id to it.name }
                        }
                    }.getOrDefault(emptyList())
                }
            }

            // The app's own theme choice (Settings > Appearance), as MainActivity.
            val darkTheme = when (getThemeMode(this)) {
                1 -> false
                2 -> true
                // "Follow the system": read from the configuration, as this
                // is the activity resolving theme_mode, not a component
                // guessing the theme (see InAppThemeSourceGuardTest).
                else -> (LocalConfiguration.current.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
                    Configuration.UI_MODE_NIGHT_YES
            }
            SideEffect {
                // enableEdgeToEdge picks the bar icons from the SYSTEM night
                // mode; follow the theme actually drawn (see UI-261106-02).
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !darkTheme
                    isAppearanceLightNavigationBars = !darkTheme
                }
            }
            MinisTheme(darkTheme = darkTheme) {
                var chats by remember { mutableStateOf(WidgetPrefs.chatsConfig(this, appWidgetId)) }
                var actions by remember { mutableStateOf(WidgetPrefs.quickActions(this, appWidgetId).toSet()) }
                var usage by remember { mutableStateOf(WidgetPrefs.usageConfig(this, appWidgetId)) }
                // A balance needs a provider that has one; until one is chosen there is nothing to save.
                val canSave = kind != Kind.USAGE || !usage.balance || usage.instanceId in withBalance

                Column(
                    Modifier
                        .fillMaxSize()
                        .background(MaterialTheme.colorScheme.background)
                        .safeDrawingPadding()
                        .verticalScroll(rememberScrollState()),
                ) {
                    Row(
                        Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            stringResource(
                                when (kind) {
                                    Kind.QUICK -> R.string.widget_quick_name
                                    Kind.USAGE -> R.string.widget_usage_name
                                    Kind.CHATS -> R.string.widget_chats_name
                                },
                            ),
                            style = MaterialTheme.typography.titleLarge,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.weight(1f),
                        )
                        TextButton(onClick = { finish() }) { Text(stringResource(R.string.cancel)) }
                        TextButton(
                            enabled = canSave,
                            onClick = {
                                val activity = this@WidgetConfigActivity
                                when (kind) {
                                    Kind.QUICK -> WidgetPrefs.setQuickActions(activity, appWidgetId, actions)
                                    Kind.USAGE -> WidgetPrefs.setUsageConfig(activity, appWidgetId, usage)
                                    Kind.CHATS -> WidgetPrefs.setChatsConfig(activity, appWidgetId, chats)
                                }
                                WidgetRefresher.refreshNow(activity)
                                setResult(RESULT_OK, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, appWidgetId))
                                finish()
                            },
                        ) { Text(stringResource(R.string.save), fontWeight = FontWeight.SemiBold) }
                    }

                    when (kind) {
                        Kind.QUICK -> SettingsSection {
                            QuickAction.entries.forEachIndexed { index, action ->
                                SettingsSwitchRow(
                                    title = stringResource(
                                        when (action) {
                                            QuickAction.NEW_CHAT -> R.string.new_chat
                                            QuickAction.VOICE -> R.string.widget_voice
                                            QuickAction.CAMERA -> R.string.widget_camera
                                        },
                                    ),
                                    checked = action in actions,
                                    // The last button left cannot be switched off.
                                    enabled = !(action in actions && actions.size == 1),
                                    onCheckedChange = { on -> actions = if (on) actions + action else actions - action },
                                    showDivider = index != QuickAction.entries.lastIndex,
                                )
                            }
                        }
                        Kind.CHATS -> ChatsOptions(config = chats, folders = folders, onChange = { chats = it })
                        Kind.USAGE -> UsageOptions(
                            config = usage,
                            providers = providers,
                            withBalance = withBalance,
                            onChange = { usage = it },
                            // [PAR-261117-01] What "Items to Show" can list for a provider.
                            itemsOf = { instanceId ->
                                val words = com.openminis.app.ui.quota.QuotaResourceStrings(this@WidgetConfigActivity)
                                WidgetUsageData.poolLines(quota, instanceId, now).take(WidgetUsageData.MAX_ITEMS).map {
                                    WidgetUsageData.itemId(it) to WidgetUpdater.lineName(this@WidgetConfigActivity, it, words)
                                }
                            },
                        )
                    }
                }
            }
        }
    }

    private enum class Kind { CHATS, QUICK, USAGE }
}

/** One choice of a single-select list: a check mark on the chosen row. */
@Composable
private fun ChoiceRow(
    title: String,
    selected: Boolean,
    showDivider: Boolean,
    enabled: Boolean = true,
    subtitle: String? = null,
    /** [FEAT-WIDGET-USAGE-POLISH-ANDROID] A provider's icon; dimmed with the row when it cannot be chosen. */
    icon: WidgetProviderIcons.Style? = null,
    onClick: () -> Unit,
) {
    SettingsRow(
        title = title,
        subtitle = subtitle,
        icon = icon?.icon,
        iconColor = icon?.color?.let { if (enabled) it else it.copy(alpha = 0.4f) } ?: MaterialTheme.colorScheme.primary,
        onClick = if (enabled) onClick else null,
        showChevron = false,
        showDivider = showDivider,
        titleColor = if (enabled) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
        trailing = {
            if (selected) {
                Icon(Icons.Outlined.Check, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            }
        },
    )
}

/**
 * [FEAT-WIDGET-V2-ANDROID] Chats: what the list holds (recent, unfinished,
 * pinned), which chats "Recent" covers (all, or one group), and the bar.
 */
@Composable
private fun ChatsOptions(
    config: WidgetPrefs.ChatsConfig,
    folders: List<Pair<String, String>>,
    onChange: (WidgetPrefs.ChatsConfig) -> Unit,
) {
    SettingsSection {
        val contents = WidgetChatsData.Content.entries
        contents.forEachIndexed { index, content ->
            ChoiceRow(
                title = stringResource(
                    when (content) {
                        WidgetChatsData.Content.RECENT -> R.string.recent_section_title
                        WidgetChatsData.Content.UNFINISHED -> R.string.widget_unfinished
                        WidgetChatsData.Content.PINNED -> R.string.sessionlist_section_pinned
                    },
                ),
                selected = config.content == content,
                showDivider = index != contents.lastIndex,
            ) {
                // A group scope belongs to "Recent" only.
                onChange(config.copy(content = content, folderId = config.folderId.takeIf { content == WidgetChatsData.Content.RECENT }))
            }
        }
    }
    if (config.content == WidgetChatsData.Content.RECENT && folders.isNotEmpty()) {
        // A stored group that has since been deleted shows as "All Chats", which is what the widget lists.
        val current = config.folderId?.takeIf { id -> folders.any { it.first == id } }
        SettingsSection(header = stringResource(R.string.group_section_header)) {
            ChoiceRow(stringResource(R.string.widget_all_chats), selected = current == null, showDivider = true) {
                onChange(config.copy(folderId = null))
            }
            folders.forEachIndexed { index, (id, name) ->
                ChoiceRow(name, selected = current == id, showDivider = index != folders.lastIndex) {
                    onChange(config.copy(folderId = id))
                }
            }
        }
    }
    SettingsSection {
        SettingsSwitchRow(
            title = stringResource(R.string.widget_quick_name),
            checked = config.barShown,
            onCheckedChange = { onChange(config.copy(barShown = it)) },
            showDivider = false,
        )
    }
}

/**
 * [FEAT-WIDGET-V1.5-ANDROID] Usage & Balance: what to show, then the period
 * and provider for usage, or the provider for a balance. Only providers with
 * cached balance figures can be chosen for a balance; the others are listed
 * greyed out, with the reason below the list.
 */
@Composable
private fun UsageOptions(
    config: WidgetPrefs.UsageConfig,
    providers: List<WidgetUsageStore.Provider>,
    withBalance: Set<String>,
    onChange: (WidgetPrefs.UsageConfig) -> Unit,
    /** [PAR-261117-01] A provider's items, id to name, tightest first. */
    itemsOf: (instanceId: String) -> List<Pair<String, String>> = { emptyList() },
) {
    SettingsSection {
        ChoiceRow(stringResource(R.string.settings_token_usage), selected = !config.balance, showDivider = true) {
            // "All providers" is a usage-only choice; a provider chosen for a balance is kept.
            onChange(config.copy(balance = false))
        }
        ChoiceRow(stringResource(R.string.quota_pool_balance), selected = config.balance, showDivider = false) {
            // A balance is always one provider's: drop "all", and a provider without figures.
            onChange(config.copy(balance = true, instanceId = config.instanceId?.takeIf { it in withBalance }))
        }
    }
    if (!config.balance) {
        SettingsSection {
            val periods = WidgetUsageData.Period.entries
            periods.forEachIndexed { index, period ->
                ChoiceRow(
                    title = stringResource(
                        when (period) {
                            WidgetUsageData.Period.TODAY -> R.string.usage_range_today
                            WidgetUsageData.Period.WEEK -> R.string.usage_range_7d
                            WidgetUsageData.Period.MONTH -> R.string.usage_range_30d
                        },
                    ),
                    selected = config.period == period,
                    showDivider = index != periods.lastIndex,
                ) { onChange(config.copy(period = period)) }
            }
        }
        SettingsSection(header = stringResource(R.string.model_entry_provider)) {
            ChoiceRow(
                stringResource(R.string.widget_usage_all_providers),
                selected = config.instanceId == null,
                showDivider = providers.isNotEmpty(),
            ) { onChange(config.copy(instanceId = null)) }
            providers.forEachIndexed { index, p ->
                ChoiceRow(
                    p.name, selected = config.instanceId == p.id, showDivider = index != providers.lastIndex,
                    icon = p.icon,
                ) { onChange(config.copy(instanceId = p.id)) }
            }
        }
    } else {
        SettingsSection(
            header = stringResource(R.string.model_entry_provider),
            footer = stringResource(R.string.widget_usage_no_balance_hint),
        ) {
            // Providers with figures first; the rest stay visible so it is
            // clear why they cannot be picked.
            val ordered = providers.sortedBy { it.id !in withBalance }
            if (ordered.isEmpty()) {
                ChoiceRow(stringResource(R.string.widget_usage_no_balance), selected = false, showDivider = false, enabled = false) {}
            }
            ordered.forEachIndexed { index, p ->
                val has = p.id in withBalance
                ChoiceRow(
                    title = p.name,
                    subtitle = if (has) null else stringResource(R.string.widget_usage_no_balance),
                    selected = has && config.instanceId == p.id,
                    showDivider = index != ordered.lastIndex,
                    enabled = has,
                    icon = p.icon,
                    // Another provider's items mean nothing here: back to automatic.
                ) { onChange(config.copy(instanceId = p.id, items = if (p.id == config.instanceId) config.items else emptyList())) }
            }
        }
        // [PAR-261117-01] Items to Show: only for an account with a choice to make.
        val items = config.instanceId?.takeIf { it in withBalance }?.let(itemsOf).orEmpty()
        if (items.size > 1) {
            SettingsSection(
                header = stringResource(R.string.widget_usage_items),
                footer = stringResource(R.string.widget_usage_items_hint),
            ) {
                items.forEachIndexed { index, (id, name) ->
                    val place = config.items.indexOf(id)
                    SettingsSwitchRow(
                        // The order chosen decides the layout, so it is shown.
                        title = if (place >= 0) "${place + 1}. $name" else name,
                        checked = place >= 0,
                        onCheckedChange = { onChange(config.copy(items = WidgetUsageData.toggledItem(config.items, id))) },
                        showDivider = index != items.lastIndex,
                    )
                }
            }
        }
    }
}
