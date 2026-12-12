package com.openminis.app.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.text.format.DateUtils
import android.view.View
import android.widget.RemoteViews
import com.openminis.app.MainActivity
import com.openminis.app.R
import com.openminis.app.i18n.LocaleWrap
import com.openminis.app.logging.AppLogger
import com.openminis.app.widget.WidgetPrefs.QuickAction
import java.util.concurrent.TimeUnit

/**
 * [FEAT-WIDGET-V1-ANDROID] Builds the RemoteViews of both widgets and hands
 * them to the launcher.
 *
 * Every text is set from here, with the app's language ([strings]), instead
 * of from the layout: the launcher inflates the layout with the system
 * language, which is not the app's when the user picked one in Settings.
 * Colours are the opposite - they stay resource references in the layout, so
 * the launcher follows light / dark and the wallpaper on its own.
 */
object WidgetUpdater {
    private const val TAG = "WidgetUpdater"

    /** Redraw every placed widget of both kinds. Reads the database: not for the main thread. */
    fun redrawAll(context: Context) {
        val app = context.applicationContext
        val manager = AppWidgetManager.getInstance(app) ?: return
        val chats = manager.getAppWidgetIds(ComponentName(app, ChatsWidgetProvider::class.java))
        if (chats.isNotEmpty()) {
            chats.forEach {
                WidgetRecentStore.reload(app, it)
                manager.updateAppWidget(it, chatsViews(app, it))
            }
            @Suppress("DEPRECATION")
            manager.notifyAppWidgetViewDataChanged(chats, R.id.widget_list)
        }
        val quick = manager.getAppWidgetIds(ComponentName(app, QuickWidgetProvider::class.java))
        quick.forEach { manager.updateAppWidget(it, quickViews(app, it)) }
        val usage = manager.getAppWidgetIds(ComponentName(app, UsageWidgetProvider::class.java))
        if (usage.isNotEmpty()) {
            // Read once for every usage widget on the home screen.
            WidgetUsageStore.reload(app)
            usage.forEach { manager.updateAppWidget(it, usageViews(app, it, manager.getAppWidgetOptions(it))) }
        }
        // [FIX-261115-10] The session table is followed only while there is a widget.
        WidgetRefresher.widgetsPlaced(chats.size + quick.size + usage.size)
        if (chats.isNotEmpty() || quick.isNotEmpty() || usage.isNotEmpty()) {
            // Counts only: a row's title or preview never goes to the log.
            AppLogger.info(
                TAG,
                "redrawn chats=${chats.size} quick=${quick.size} usage=${usage.size} rows=${chats.sumOf { WidgetRecentStore.snapshot(it).rows.size }}",
            )
        }
    }

    /** A context whose strings are in the app's language (Android 12 and older need the wrap). */
    fun strings(context: Context): Context = LocaleWrap.wrap(context.applicationContext)

    fun chatsViews(context: Context, appWidgetId: Int): RemoteViews {
        val text = strings(context)
        val views = RemoteViews(context.packageName, R.layout.widget_chats)

        // [FEAT-WIDGET-V2-ANDROID] The header names what the list is: the app
        // for "all recent chats", otherwise the group or the content type.
        val config = WidgetPrefs.chatsConfig(context, appWidgetId)
        val title = when (config.content) {
            WidgetChatsData.Content.UNFINISHED -> text.getString(R.string.widget_unfinished)
            WidgetChatsData.Content.PINNED -> text.getString(R.string.sessionlist_section_pinned)
            WidgetChatsData.Content.RECENT -> config.folderId?.let { folderName(context, it) }
                ?: text.getString(R.string.app_name)
        }
        views.setTextViewText(R.id.widget_title, title)
        views.setOnClickPendingIntent(R.id.widget_title, openApp(context))
        views.setContentDescription(R.id.widget_add, text.getString(R.string.new_chat))
        views.setOnClickPendingIntent(R.id.widget_add, deepLink(context, QuickAction.NEW_CHAT.deepLink))

        // The id rides in the data URI too: extras are ignored when the
        // launcher decides whether two adapter intents are the same.
        val adapter = Intent(context, ChatsWidgetService::class.java)
            .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, appWidgetId)
        adapter.data = Uri.parse(adapter.toUri(Intent.URI_INTENT_SCHEME))
        views.setRemoteAdapter(R.id.widget_list, adapter)
        views.setPendingIntentTemplate(R.id.widget_list, rowTemplate(context))

        // The empty line is switched here, from the rows just read, and not
        // with setEmptyView: a remote list counts as empty until its rows
        // have arrived, so "No chats yet" flashed over every first load.
        val snapshot = WidgetRecentStore.snapshot(appWidgetId)
        val empty = snapshot.rows.isEmpty() && !snapshot.stale
        views.setViewVisibility(R.id.widget_empty, if (empty) View.VISIBLE else View.GONE)
        views.setTextViewText(
            R.id.widget_empty,
            text.getString(
                when (config.content) {
                    WidgetChatsData.Content.RECENT -> R.string.widget_empty
                    WidgetChatsData.Content.UNFINISHED -> R.string.widget_unfinished_empty
                    WidgetChatsData.Content.PINNED -> R.string.widget_pinned_empty
                },
            ),
        )
        views.setOnClickPendingIntent(R.id.widget_empty, deepLink(context, QuickAction.NEW_CHAT.deepLink))

        // Shown only when the newest read failed and the rows are older.
        val loadedAt = snapshot.loadedAt
        if (snapshot.stale && loadedAt != null) {
            val ago = DateUtils.getRelativeTimeSpanString(
                loadedAt, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE,
            )
            views.setTextViewText(R.id.widget_status, text.getString(R.string.widget_updated_ago, ago))
            views.setViewVisibility(R.id.widget_status, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_status, View.GONE)
        }

        val bar = config.barShown
        views.setViewVisibility(R.id.widget_bar, if (bar) View.VISIBLE else View.GONE)
        // With the bar's own New Chat button there, the header's "+" would be a second one.
        views.setViewVisibility(R.id.widget_add, if (bar) View.GONE else View.VISIBLE)
        if (bar) {
            bindActions(context, text, views, QuickAction.entries)
            // All three labels or none: a bar with one label cut to "New…" reads worse than icons alone.
            val labels = if (barLabelsFit(context, text, appWidgetId)) View.VISIBLE else View.GONE
            BAR_LABELS.forEach { views.setViewVisibility(it, labels) }
        }
        return views
    }

    fun quickViews(context: Context, appWidgetId: Int): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.widget_quick)
        bindActions(context, strings(context), views, WidgetPrefs.quickActions(context, appWidgetId))
        return views
    }

    private val BAR_LABELS = intArrayOf(
        R.id.widget_action_new_label, R.id.widget_action_voice_label, R.id.widget_action_camera_label,
    )

    /**
     * Whether the bar's three labels fit beside their icons at this widget
     * width, in this language and at this font size. Unknown width (a
     * launcher that reports none) counts as fitting.
     */
    private fun barLabelsFit(context: Context, text: Context, appWidgetId: Int): Boolean {
        val widthDp = AppWidgetManager.getInstance(context)?.getAppWidgetOptions(appWidgetId)
            ?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH) ?: 0
        if (widthDp <= 0) return true
        val metrics = context.resources.displayMetrics
        val widest = android.graphics.Paint().apply {
            textSize = android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP, 11f, metrics)
        }.let { paint ->
            listOf(R.string.new_chat, R.string.widget_voice, R.string.widget_camera)
                .maxOf { paint.measureText(text.getString(it)) }
        }
        return widest <= ChatsWidgetRows.barLabelRoomDp(widthDp) * metrics.density
    }

    // -- Usage & Balance [FEAT-WIDGET-V1.5-ANDROID] --

    /** From this width the week's bars are drawn beside the number (a 2-cell widget shows the number alone). */
    const val USAGE_CHART_MIN_WIDTH_DP = 180

    /** A narrower widget this tall has room for the bars under the figure. */
    const val USAGE_CHART_BELOW_MIN_HEIGHT_DP = 170

    fun usageViews(context: Context, appWidgetId: Int, options: android.os.Bundle?): RemoteViews {
        val text = strings(context)
        val views = RemoteViews(context.packageName, R.layout.widget_usage)
        val config = WidgetPrefs.usageConfig(context, appWidgetId)
        val snapshot = WidgetUsageStore.snapshot
        val density = context.resources.displayMetrics.density
        val widthDp = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH)?.takeIf { it > 0 } ?: 150
        val heightDp = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT)?.takeIf { it > 0 } ?: 110

        if (config.balance) {
            bindBalance(context, text, views, config, snapshot, widthDp, heightDp, density)
        } else {
            bindUsage(context, text, views, config, snapshot, widthDp, heightDp, density)
        }
        return views
    }

    /** The big figure's sizes, largest first (shared spec: 34 for the big number). */
    private val VALUE_SIZES_SP = floatArrayOf(34f, 28f, 24f, 20f, 17f)

    /** The largest of [VALUE_SIZES_SP] at which [value] fits [roomDp]; the smallest if none does. */
    private fun fittingValueSp(context: Context, value: String, roomDp: Int): Float {
        val metrics = context.resources.displayMetrics
        val paint = android.graphics.Paint().apply {
            typeface = android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.NORMAL)
        }
        val room = roomDp * metrics.density
        return VALUE_SIZES_SP.firstOrNull { sp ->
            paint.textSize = android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP, sp, metrics)
            paint.measureText(value) <= room
        } ?: VALUE_SIZES_SP.last()
    }

    private fun periodName(text: Context, period: WidgetUsageData.Period): String = text.getString(
        when (period) {
            WidgetUsageData.Period.TODAY -> R.string.usage_range_today
            WidgetUsageData.Period.WEEK -> R.string.usage_range_7d
            WidgetUsageData.Period.MONTH -> R.string.usage_range_30d
        },
    )

    /**
     * The big figure's colour, set on EVERY redraw. The launcher keeps the
     * inflated view and applies each update on top of it, so a colour set
     * once stays: a widget switched from a used-up balance to token usage
     * showed its token count in red. Amber and red are fixed values; the
     * normal colour is the layout's resource, by reference where the platform
     * allows it (Android 12+) so it keeps following light / dark by itself,
     * and resolved otherwise (the widgets are redrawn when the theme changes).
     */
    private fun setValueColor(context: Context, views: RemoteViews, level: WidgetUsageData.BalanceLevel) {
        when (level) {
            WidgetUsageData.BalanceLevel.DANGER ->
                views.setTextColor(R.id.widget_usage_value, context.getColor(R.color.widget_danger))
            WidgetUsageData.BalanceLevel.WARNING ->
                views.setTextColor(R.id.widget_usage_value, context.getColor(R.color.widget_warning))
            WidgetUsageData.BalanceLevel.NORMAL ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    views.setColor(R.id.widget_usage_value, "setTextColor", R.color.widget_text)
                } else {
                    views.setTextColor(R.id.widget_usage_value, context.getColor(R.color.widget_text))
                }
        }
    }

    /** The provider's icon beside the label, or none. */
    private fun bindProviderIcon(context: Context, views: RemoteViews, provider: WidgetUsageStore.Provider?) {
        if (provider == null) {
            views.setViewVisibility(R.id.widget_usage_icon, View.GONE)
        } else {
            views.setImageViewBitmap(R.id.widget_usage_icon, WidgetIconRenderer.providerIcon(context, provider.icon))
            views.setViewVisibility(R.id.widget_usage_icon, View.VISIBLE)
        }
    }

    /**
     * [FEAT-WIDGET-USAGE-POLISH-ANDROID] "↑ 23% · +12.3k · vs previous period".
     * More or fewer tokens is neither good nor bad, so there is no red and no
     * green: the text is the secondary colour the layout gives it and only
     * the arrow takes the accent. Amber and red stay with the balance.
     */
    fun changeText(
        context: Context, text: Context, change: WidgetUsageData.Change, narrow: Boolean = false,
    ): CharSequence {
        val label = text.getString(R.string.widget_usage_vs_previous)
        // In a narrow column the wording goes on a line of its own, so the
        // figures are never the part that gets cut.
        val gap = if (narrow) "\n" else " · "
        val value = change as? WidgetUsageData.Change.Value ?: return "—$gap$label"
        val arrow = when (value.direction) {
            WidgetUsageData.Direction.UP -> "↑"
            WidgetUsageData.Direction.DOWN -> "↓"
            WidgetUsageData.Direction.SAME -> "→"
        }
        val percent = if (value.capped) ">${WidgetUsageData.MAX_PERCENT}%" else "${value.percent}%"
        val amount = com.openminis.app.usage.UsageDisplay.tokens(Math.abs(value.delta))
        val signed = when (value.direction) {
            WidgetUsageData.Direction.UP -> "+$amount"
            WidgetUsageData.Direction.DOWN -> "−$amount"
            WidgetUsageData.Direction.SAME -> null
        }
        // The absolute difference is the optional part: a narrow column keeps
        // the percent and the wording, each whole.
        val line = listOfNotNull("$arrow $percent", signed.takeIf { !narrow }).joinToString(" · ") + gap + label
        return android.text.SpannableString(line).apply {
            setSpan(
                android.text.style.ForegroundColorSpan(context.getColor(R.color.widget_accent)),
                0, arrow.length, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
            )
        }
    }

    private fun bindUsage(
        context: Context, text: Context, views: RemoteViews, config: WidgetPrefs.UsageConfig,
        snapshot: WidgetUsageStore.Snapshot?, widthDp: Int, heightDp: Int, density: Float,
    ) {
        // A provider that has since been deleted: its rows are still counted
        // under its id, only its name is gone.
        val provider = snapshot?.provider(config.instanceId)
        val figures = snapshot?.figures(config.instanceId) ?: WidgetUsageData.Figures.EMPTY
        val scope = when {
            config.instanceId == null -> text.getString(R.string.widget_usage_all_providers)
            provider != null -> provider.name
            else -> text.getString(R.string.usage_removed_instances)
        }
        bindProviderIcon(context, views, provider)
        views.setTextViewText(R.id.widget_usage_label, text.getString(R.string.settings_token_usage))
        views.setTextViewText(R.id.widget_usage_sub, "${periodName(text, config.period)} · $scope")
        views.setViewVisibility(R.id.widget_usage_sub, View.VISIBLE)
        views.setViewVisibility(R.id.widget_usage_delta, if (snapshot != null) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_usage_bar, View.GONE)
        views.setViewVisibility(R.id.widget_usage_updated, View.GONE)
        views.setViewVisibility(R.id.widget_usage_pools, View.GONE)
        views.setViewVisibility(R.id.widget_usage_pools_below, View.GONE)

        // Wide: bars beside the figure. Narrow but tall (a 2x2 on a dense
        // grid): bars under it. Otherwise the figure alone.
        val accent = context.getColor(R.color.widget_accent)
        val beside = widthDp >= USAGE_CHART_MIN_WIDTH_DP
        val below = !beside && heightDp >= USAGE_CHART_BELOW_MIN_HEIGHT_DP
        // Beside the bars the figure has three fifths of the width (the layout's weights).
        val value = com.openminis.app.usage.UsageDisplay.tokens(figures.of(config.period))
        val valueRoomDp = if (beside) ((widthDp - 28 - 12) * 0.6f).toInt() else widthDp - 28
        views.setTextViewText(R.id.widget_usage_value, value)
        views.setTextViewTextSize(
            R.id.widget_usage_value, android.util.TypedValue.COMPLEX_UNIT_SP, fittingValueSp(context, value, valueRoomDp),
        )
        setValueColor(context, views, WidgetUsageData.BalanceLevel.NORMAL)
        views.setTextViewText(
            R.id.widget_usage_delta,
            changeText(context, text, figures.change(config.period), narrow = valueRoomDp < CHANGE_ONE_LINE_MIN_DP),
        )
        if (beside) {
            val w = ((widthDp - 28 - 12) * 0.4f * density).toInt()
            val h = ((heightDp - 22 - 18) * density).toInt().coerceAtLeast((24 * density).toInt())
            views.setImageViewBitmap(R.id.widget_usage_chart, WidgetChartRenderer.bars(figures.buckets7d, w, h, accent))
        }
        if (below) {
            val w = ((widthDp - 28) * density).toInt()
            val h = ((heightDp - 22 - 112) * density).toInt().coerceAtLeast((24 * density).toInt())
            views.setImageViewBitmap(R.id.widget_usage_chart_below, WidgetChartRenderer.bars(figures.buckets7d, w, h, accent))
        }
        views.setViewVisibility(R.id.widget_usage_side, if (beside) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_usage_chart, if (beside) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_usage_chart_below, if (below) View.VISIBLE else View.GONE)
        views.setOnClickPendingIntent(android.R.id.background, deepLink(context, "minis://settings/usage"))
    }

    /** Below this text width the change's wording moves to a second line. */
    const val CHANGE_ONE_LINE_MIN_DP = 190

    /** How many other pools a wide widget lists beside the figure, and a narrow tall one under it. */
    const val POOL_LINES_SIDE = 3
    const val POOL_LINES_BELOW = 2

    /**
     * A balance's other pools go beside the figure only from this width (four
     * cells): in the two fifths of a three-cell widget a line like
     * "7d · 29% · resets in 1 day" broke into three. Narrower widgets list
     * them under the figure instead.
     */
    const val BALANCE_SIDE_MIN_WIDTH_DP = 250

    /**
     * One pool or window as a line of the list: "5h · 44% · resets in 2 hr.".
     * Only what the provider reported: a share when there is one, else
     * "left / total" or the amount left; no total is ever made up. The share
     * takes amber or red at the widget's thresholds.
     */
    /** "Fable Weekly", or the window alone when the pool is named elsewhere. */
    fun lineName(
        text: Context, line: WidgetUsageData.PoolLine, words: com.openminis.app.quota.QuotaStrings, namePool: Boolean = true,
    ): String {
        val poolName = com.openminis.app.ui.quota.QuotaText.poolName(text, line.pool)
        return line.window?.let { w ->
            val window = com.openminis.app.quota.QuotaFormat.windowLabel(w, words)
            if (namePool) "$poolName $window" else window
        } ?: poolName
    }

    private fun poolLineText(
        context: Context, text: Context, line: WidgetUsageData.PoolLine,
        locale: java.util.Locale, words: com.openminis.app.quota.QuotaStrings, namePool: Boolean,
        resetOnOwnLine: Boolean = false,
    ): CharSequence {
        val name = lineName(text, line, words, namePool)
        fun amount(v: java.math.BigDecimal) = com.openminis.app.quota.QuotaFormat.amount(v, line.pool.unit, locale, words)
        val fraction = line.fractionUsed
        val figure = when {
            fraction != null -> "${Math.round(fraction * 100)}%"
            line.remaining != null && line.total != null -> "${amount(line.remaining)} / ${amount(line.total)}"
            line.remaining != null -> amount(line.remaining)
            else -> null
        }
        val reset = line.resetsAt?.let {
            text.getString(R.string.quota_resets, com.openminis.app.ui.quota.QuotaText.relative(text, it))
        }
        // In the side column the reset goes under its line, so neither is broken mid-phrase.
        val head = listOfNotNull(name, figure).joinToString(" · ")
        val full = if (reset == null) head else head + (if (resetOnOwnLine) "\n" else " · ") + reset
        val color = when (line.level) {
            WidgetUsageData.BalanceLevel.DANGER -> R.color.widget_danger
            WidgetUsageData.BalanceLevel.WARNING -> R.color.widget_warning
            WidgetUsageData.BalanceLevel.NORMAL -> return full
        }
        val start = full.indexOf(figure ?: return full, name.length)
        if (start < 0) return full
        return android.text.SpannableString(full).apply {
            setSpan(
                android.text.style.ForegroundColorSpan(context.getColor(color)),
                start, start + figure.length, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
            )
        }
    }

    private fun bindBalance(
        context: Context, text: Context, views: RemoteViews, config: WidgetPrefs.UsageConfig,
        snapshot: WidgetUsageStore.Snapshot?, widthDp: Int, heightDp: Int, density: Float,
    ) {
        val id = config.instanceId
        val provider = snapshot?.provider(id)
        val balance = if (id != null) snapshot?.balance(id) else null
        views.setViewVisibility(R.id.widget_usage_chart, View.GONE)
        views.setViewVisibility(R.id.widget_usage_chart_below, View.GONE)
        views.setViewVisibility(R.id.widget_usage_delta, View.GONE)
        val name = provider?.name ?: text.getString(R.string.quota_pool_balance)
        bindProviderIcon(context, views, provider)
        val link = if (provider != null) "minis://settings/providers/${provider.id}" else "minis://settings/providers"
        views.setOnClickPendingIntent(android.R.id.background, deepLink(context, link))

        if (balance == null || id == null || snapshot == null) {
            // No cached figures (never loaded, provider deleted, signed out).
            // Say so plainly; nothing here can fetch them.
            views.setTextViewText(R.id.widget_usage_label, name)
            views.setTextViewText(R.id.widget_usage_value, "—")
            views.setTextViewTextSize(R.id.widget_usage_value, android.util.TypedValue.COMPLEX_UNIT_SP, VALUE_SIZES_SP.first())
            setValueColor(context, views, WidgetUsageData.BalanceLevel.NORMAL)
            views.setTextViewText(R.id.widget_usage_sub, text.getString(R.string.widget_usage_no_balance))
            views.setViewVisibility(R.id.widget_usage_sub, View.VISIBLE)
            listOf(
                R.id.widget_usage_bar, R.id.widget_usage_updated, R.id.widget_usage_side,
                R.id.widget_usage_pools, R.id.widget_usage_pools_below,
            ).forEach { views.setViewVisibility(it, View.GONE) }
            return
        }

        val locale = text.resources.configuration.locales[0] ?: java.util.Locale.getDefault()
        val words = com.openminis.app.ui.quota.QuotaResourceStrings(text)
        val lines = snapshot.poolLines(id)
        // [PAR-261117-01] "Items to Show": the first chosen item is the large
        // figure and the others are its rows. Nothing chosen, or nothing
        // chosen that the account still has: the automatic layout below.
        val chosen = WidgetUsageData.chosenLines(lines, config.items)
        val pick = chosen.firstOrNull()
        val figurePool = pick?.pool ?: balance.pool
        fun amount(v: java.math.BigDecimal) = com.openminis.app.quota.QuotaFormat.amount(v, figurePool.unit, locale, words)
        val remaining = (if (pick != null) pick.remaining else WidgetUsageData.remaining(balance))?.let(::amount)
        val fraction = if (pick != null) pick.fractionUsed else balance.fractionUsed
        val level = pick?.level ?: balance.level
        val resetsAt = if (pick != null) pick.resetsAt else balance.resetsAt
        val percent = fraction?.let { "${Math.round(it * 100)}%" }
        val own = pick ?: lines.firstOrNull { WidgetUsageData.isHeadline(it, balance) }
        val others = if (pick != null) chosen.drop(1) else lines.filterNot { WidgetUsageData.isHeadline(it, balance) }

        // Wide: the other pools beside the figure. Narrow but tall: under it.
        val beside = widthDp >= BALANCE_SIDE_MIN_WIDTH_DP && others.isNotEmpty()
        // Not at a large system font: the lines above then take the room,
        // and a list squeezed in under them was cut through by the bar.
        val largeFont = context.resources.configuration.fontScale >= ChatsWidgetRows.LARGE_FONT_SCALE
        val below = !beside && !largeFont && heightDp >= USAGE_CHART_BELOW_MIN_HEIGHT_DP && others.isNotEmpty()

        views.setTextViewText(
            R.id.widget_usage_label,
            // A chosen figure is named: the label alone no longer says which limit it is.
            listOfNotNull(name, balance.planName, pick?.let { lineName(text, it, words) }).joinToString(" · "),
        )
        // The figure a person looks for first: what is left, in its own
        // currency or unit; a provider that gives only a share shows that.
        val value = remaining ?: percent ?: "—"
        views.setTextViewText(R.id.widget_usage_value, value)
        val valueRoomDp = if (beside) ((widthDp - 28 - 12) * 0.6f).toInt() else widthDp - 28
        views.setTextViewTextSize(
            R.id.widget_usage_value, android.util.TypedValue.COMPLEX_UNIT_SP, fittingValueSp(context, value, valueRoomDp),
        )
        // The figure itself turns amber / red too: without a bar (a prepaid
        // balance) it is the only place the level can show.
        setValueColor(context, views, level)

        // Under the figure, only what exists: used (a share, or "x of y"),
        // the reset, then a balance's parts ("Granted ¥10 · Topped up ¥100").
        val first = buildList {
            val used = own?.used
            val total = own?.total
            when {
                remaining != null && used != null && total != null ->
                    add(text.getString(R.string.quota_of_used, amount(used), amount(total)))
                remaining != null && percent != null -> add(text.getString(R.string.quota_used, percent))
                remaining == null && percent != null -> add(text.getString(R.string.quota_used, percent))
            }
            resetsAt?.let {
                add(text.getString(R.string.quota_resets, com.openminis.app.ui.quota.QuotaText.relative(text, it)))
            }
        }.joinToString(" · ")
        // A balance's parts belong to a pool's own figures, not to one of its windows.
        val parts = figurePool.amounts?.takeIf { pick?.window == null }
            ?.let { com.openminis.app.quota.QuotaFormat.breakdown(it, figurePool.unit, locale, words) }
        val sub = listOfNotNull(first.takeIf { it.isNotEmpty() }, parts).joinToString("\n")
        views.setTextViewText(R.id.widget_usage_sub, sub)
        views.setViewVisibility(R.id.widget_usage_sub, if (sub.isEmpty()) View.GONE else View.VISIBLE)

        // The other pools, tightest first.
        fun list(max: Int, side: Boolean = false): CharSequence {
            val shown = others.take(max)
            val namePool = shown.map { it.pool.id }.distinct().size > 1 || shown.any { it.pool.id != figurePool.id }
            val out = android.text.SpannableStringBuilder()
            shown.forEachIndexed { i, line ->
                if (i > 0) out.append("\n")
                out.append(poolLineText(context, text, line, locale, words, namePool, resetOnOwnLine = side))
            }
            return out
        }
        views.setViewVisibility(R.id.widget_usage_side, if (beside) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_usage_pools, if (beside) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_usage_pools_below, if (below) View.VISIBLE else View.GONE)
        if (beside) views.setTextViewText(R.id.widget_usage_pools, list(POOL_LINES_SIDE, side = true))
        if (below) views.setTextViewText(R.id.widget_usage_pools_below, list(POOL_LINES_BELOW))

        if (fraction != null) {
            val fill = when (level) {
                WidgetUsageData.BalanceLevel.DANGER -> R.color.widget_danger
                WidgetUsageData.BalanceLevel.WARNING -> R.color.widget_warning
                WidgetUsageData.BalanceLevel.NORMAL -> R.color.widget_accent
            }
            views.setImageViewBitmap(
                R.id.widget_usage_bar,
                WidgetChartRenderer.progress(
                    fraction, ((widthDp - 28) * density).toInt(), (8 * density).toInt(),
                    context.getColor(R.color.widget_divider), context.getColor(fill),
                ),
            )
            views.setViewVisibility(R.id.widget_usage_bar, View.VISIBLE)
        } else {
            // No total, no bar: a prepaid balance is not a share of anything.
            views.setViewVisibility(R.id.widget_usage_bar, View.GONE)
        }
        views.setTextViewText(
            R.id.widget_usage_updated,
            text.getString(
                R.string.widget_updated_ago,
                com.openminis.app.ui.quota.QuotaText.relative(text, balance.capturedAt),
            ),
        )
        views.setViewVisibility(R.id.widget_usage_updated, View.VISIBLE)
    }

    /** The group's name, or null when it no longer exists (the list then shows all chats). */
    private fun folderName(context: Context, folderId: String): String? = runCatching {
        com.openminis.app.data.db.AppDatabase.getInstance(context.applicationContext).chatDao()
            .foldersForWidget().firstOrNull { it.id == folderId }?.name
    }.getOrNull()

    /** Both layouts carry the same three buttons under the same ids. */
    private fun bindActions(context: Context, text: Context, views: RemoteViews, shown: List<QuickAction>) {
        for (action in QuickAction.entries) {
            val (button, label, title) = when (action) {
                QuickAction.NEW_CHAT -> Triple(R.id.widget_action_new, R.id.widget_action_new_label, R.string.new_chat)
                QuickAction.VOICE -> Triple(R.id.widget_action_voice, R.id.widget_action_voice_label, R.string.widget_voice)
                QuickAction.CAMERA -> Triple(R.id.widget_action_camera, R.id.widget_action_camera_label, R.string.widget_camera)
            }
            views.setViewVisibility(button, if (action in shown) View.VISIBLE else View.GONE)
            views.setTextViewText(label, text.getString(title))
            views.setOnClickPendingIntent(button, deepLink(context, action.deepLink))
        }
    }

    /** `minis://session/<id>`, the form DeepLinkHandler parses on Android. */
    fun sessionUri(sessionId: String): Uri = Uri.parse("minis://session/$sessionId")

    private fun launchIntent(context: Context, uri: Uri?): Intent =
        Intent(Intent.ACTION_VIEW, uri)
            .setClass(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)

    private fun deepLink(context: Context, link: String): PendingIntent =
        PendingIntent.getActivity(
            context, link.hashCode(), launchIntent(context, Uri.parse(link)),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

    private fun openApp(context: Context): PendingIntent {
        val intent = context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return PendingIntent.getActivity(
            context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /**
     * The list's shared click: each row fills in its own `minis://session/<id>`.
     * It has to be mutable for that, and names MainActivity explicitly, so
     * nothing but the data can be filled in from outside.
     */
    private fun rowTemplate(context: Context): PendingIntent {
        val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        return PendingIntent.getActivity(
            context, 1, launchIntent(context, null), PendingIntent.FLAG_UPDATE_CURRENT or mutable,
        )
    }

    /**
     * How long ago, in the home list's own words (its strings and steps), so
     * a row reads the same in both places. Past a week it is a short date.
     */
    fun relativeTime(text: Context, timestamp: Long, now: Long = System.currentTimeMillis()): String {
        val diff = (now - timestamp).coerceAtLeast(0L)
        val minutes = TimeUnit.MILLISECONDS.toMinutes(diff)
        val hours = TimeUnit.MILLISECONDS.toHours(diff)
        return when {
            minutes < 1 -> text.getString(R.string.time_just_now)
            minutes < 60 -> text.getString(R.string.time_minutes_ago, minutes.toInt())
            hours < 24 -> text.getString(R.string.time_hours_ago, hours.toInt())
            hours < 48 -> text.getString(R.string.time_yesterday)
            else -> DateUtils.formatDateTime(
                text, timestamp, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH or DateUtils.FORMAT_NO_YEAR,
            )
        }
    }
}
