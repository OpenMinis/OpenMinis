package com.openminis.app.widget

import android.content.Context
import android.content.SharedPreferences

/**
 * [FEAT-WIDGET-V1-ANDROID] What the home-screen widgets remember: one global
 * privacy switch and the choices made in each widget's configuration screen.
 *
 * A file of its own, so removing a widget only ever touches widget state.
 */
object WidgetPrefs {
    const val FILE = "widget_prefs"

    /** Settings > Appearance > "Hide Chat Content in Widgets". Default off. */
    const val KEY_HIDE_CONTENT = "hide_content"

    /** The buttons of the quick widget and of the chats widget's bar. */
    enum class QuickAction(val key: String, val deepLink: String) {
        NEW_CHAT("new_chat", "minis://action/new_chat"),
        VOICE("voice", "minis://action/voice_chat"),
        CAMERA("camera", "minis://action/camera_chat"),
    }

    fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    fun hideContent(context: Context): Boolean = prefs(context).getBoolean(KEY_HIDE_CONTENT, false)

    fun setHideContent(context: Context, hide: Boolean) {
        prefs(context).edit().putBoolean(KEY_HIDE_CONTENT, hide).apply()
    }

    private fun barKey(appWidgetId: Int) = "chats_${appWidgetId}_bar"
    private fun actionsKey(appWidgetId: Int) = "quick_${appWidgetId}_actions"

    /** Chats widget: whether the bar of quick actions is shown. Default on. */
    fun chatsBarShown(context: Context, appWidgetId: Int): Boolean =
        prefs(context).getBoolean(barKey(appWidgetId), true)

    fun setChatsBarShown(context: Context, appWidgetId: Int, shown: Boolean) {
        prefs(context).edit().putBoolean(barKey(appWidgetId), shown).apply()
    }

    /** Quick widget: the chosen buttons, in their fixed order. Default all three. */
    fun quickActions(context: Context, appWidgetId: Int): List<QuickAction> =
        decodeActions(prefs(context).getString(actionsKey(appWidgetId), null))

    fun setQuickActions(context: Context, appWidgetId: Int, actions: Collection<QuickAction>) {
        prefs(context).edit().putString(actionsKey(appWidgetId), encodeActions(actions)).apply()
    }

    // -- Chats widget content and scope [FEAT-WIDGET-V2-ANDROID] --

    /** Everything one "Chats" widget was configured with. */
    data class ChatsConfig(
        val content: WidgetChatsData.Content = WidgetChatsData.Content.RECENT,
        /** "Recent" only: a group id, or null for all chats. */
        val folderId: String? = null,
        val barShown: Boolean = true,
    )

    private fun chatsKey(appWidgetId: Int, field: String) = "chats_${appWidgetId}_$field"

    /** Default: recent, all chats, bar on. */
    fun chatsConfig(context: Context, appWidgetId: Int): ChatsConfig {
        val p = prefs(context)
        val content = WidgetChatsData.Content.fromKey(p.getString(chatsKey(appWidgetId, "content"), null))
        return ChatsConfig(
            content = content,
            folderId = p.getString(chatsKey(appWidgetId, "folder"), null)
                ?.takeIf { it.isNotEmpty() && content == WidgetChatsData.Content.RECENT },
            barShown = chatsBarShown(context, appWidgetId),
        )
    }

    fun setChatsConfig(context: Context, appWidgetId: Int, config: ChatsConfig) {
        prefs(context).edit()
            .putString(chatsKey(appWidgetId, "content"), config.content.key)
            .putString(chatsKey(appWidgetId, "folder"), config.folderId.orEmpty())
            .putBoolean(barKey(appWidgetId), config.barShown)
            .apply()
    }

    // -- Usage & Balance widget [FEAT-WIDGET-V1.5-ANDROID] --

    /** What one usage widget shows. */
    data class UsageConfig(
        /** false = token usage, true = one provider's balance. */
        val balance: Boolean = false,
        val period: WidgetUsageData.Period = WidgetUsageData.Period.TODAY,
        /** Provider instance id; null = all providers (usage only). */
        val instanceId: String? = null,
        /**
         * [PAR-261117-01] "Items to Show" of a balance widget, as
         * [WidgetUsageData.itemId]s in the order chosen: the first is the
         * large figure, the others its rows. Empty = automatic.
         */
        val items: List<String> = emptyList(),
    )

    private fun usageKey(appWidgetId: Int, field: String) = "usage_${appWidgetId}_$field"

    /** Default: token usage, today, all providers. */
    fun usageConfig(context: Context, appWidgetId: Int): UsageConfig {
        val p = prefs(context)
        return UsageConfig(
            balance = p.getString(usageKey(appWidgetId, "content"), null) == "balance",
            period = WidgetUsageData.Period.fromKey(p.getString(usageKey(appWidgetId, "period"), null)),
            instanceId = p.getString(usageKey(appWidgetId, "provider"), null)?.takeIf { it.isNotEmpty() },
            items = p.getString(usageKey(appWidgetId, "items"), null).orEmpty().split('\n').filter { it.isNotEmpty() },
        )
    }

    fun setUsageConfig(context: Context, appWidgetId: Int, config: UsageConfig) {
        prefs(context).edit()
            .putString(usageKey(appWidgetId, "content"), if (config.balance) "balance" else "usage")
            .putString(usageKey(appWidgetId, "period"), config.period.key)
            .putString(usageKey(appWidgetId, "provider"), config.instanceId.orEmpty())
            .putString(usageKey(appWidgetId, "items"), config.items.joinToString("\n"))
            .apply()
    }

    /** Drop what a removed widget stored. */
    fun forget(context: Context, appWidgetIds: IntArray) {
        val editor = prefs(context).edit()
        appWidgetIds.forEach { id ->
            editor.remove(barKey(id)).remove(actionsKey(id))
            listOf("content", "period", "provider").forEach { editor.remove(usageKey(id, it)) }
            listOf("content", "folder").forEach { editor.remove(chatsKey(id, it)) }
        }
        editor.apply()
    }

    fun encodeActions(actions: Collection<QuickAction>): String =
        QuickAction.entries.filter { it in actions }.joinToString(",") { it.key }

    /**
     * A stored choice as buttons. Nothing stored, or nothing readable in it,
     * is the default (all three): the widget must never be left with no button.
     */
    fun decodeActions(stored: String?): List<QuickAction> {
        val keys = stored?.split(',')?.map { it.trim() }.orEmpty()
        val chosen = QuickAction.entries.filter { it.key in keys }
        return chosen.ifEmpty { QuickAction.entries.toList() }
    }
}
