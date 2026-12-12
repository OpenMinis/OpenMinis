package com.openminis.app.widget

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Bundle
import android.view.View
import android.widget.RemoteViews
import android.widget.RemoteViewsService
import com.openminis.app.R

/**
 * [FEAT-WIDGET-V1-ANDROID] The "Chats" home-screen widget: the newest chats,
 * each opening its own chat, with an optional bar of quick actions.
 *
 * The provider only answers the system's own calls (placed, resized, removed,
 * device restarted). Day to day the widget is redrawn by [WidgetRefresher],
 * when the app's data changes.
 */
class ChatsWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(context: Context, manager: AppWidgetManager, appWidgetIds: IntArray) {
        // goAsync: the redraw reads the database, which must not happen on the
        // main thread a broadcast is delivered on.
        val pending = goAsync()
        Thread {
            try {
                WidgetUpdater.redrawAll(context)
            } finally {
                pending.finish()
            }
        }.start()
    }

    /** A resize changes how many lines a row may take and whether the bar's labels fit. */
    override fun onAppWidgetOptionsChanged(
        context: Context, manager: AppWidgetManager, appWidgetId: Int, newOptions: Bundle?,
    ) {
        WidgetRefresher.refreshNow(context)
    }

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        WidgetPrefs.forget(context, appWidgetIds)
        WidgetRecentStore.forget(appWidgetIds)
    }
}

class ChatsWidgetService : RemoteViewsService() {
    override fun onGetViewFactory(intent: Intent): RemoteViewsFactory = ChatsWidgetFactory(
        applicationContext,
        intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID),
    )
}

/** How a row is laid out; decided apart from the views so it can be tested. */
object ChatsWidgetRows {
    /** From this system font scale up a row keeps one preview line, so the title is never squeezed. */
    const val LARGE_FONT_SCALE = 1.3f

    /** Below this height (a 2-row widget) rows are compact, so about three fit. */
    const val TALL_WIDGET_DP = 250

    /**
     * The width, in dp, one bar label has in a widget [widgetWidthDp] wide:
     * a third of the bar (widget minus its 12dp side padding, plus the bar's
     * 3dp overhang) less the button's margins (6), padding (12), icon (16)
     * and the gap after it (4). Mirrors layout/widget_chats.xml.
     */
    fun barLabelRoomDp(widgetWidthDp: Int): Float = (widgetWidthDp - 24 + 6) / 3f - 6 - 12 - 16 - 4

    /**
     * Lines of preview under the title: 0 with the privacy switch on or
     * nothing to show, 1 in a short widget or at a large font, else 2.
     */
    fun previewLines(preview: String?, hideContent: Boolean, fontScale: Float, heightDp: Int): Int = when {
        hideContent || preview.isNullOrBlank() -> 0
        fontScale >= LARGE_FONT_SCALE -> 1
        heightDp < TALL_WIDGET_DP -> 1
        else -> 2
    }
}

internal class ChatsWidgetFactory(
    private val context: Context,
    private val appWidgetId: Int,
) : RemoteViewsService.RemoteViewsFactory {

    private var rows: List<WidgetChatsData.Row> = emptyList()
    private var hideContent = false
    private var heightDp = 0

    override fun onCreate() = Unit

    /** Runs on a binder thread, so the database read is allowed here. */
    override fun onDataSetChanged() {
        rows = WidgetRecentStore.reload(context, appWidgetId).rows
        hideContent = WidgetPrefs.hideContent(context)
        heightDp = widgetHeightDp()
    }

    private fun widgetHeightDp(): Int {
        val options = AppWidgetManager.getInstance(context)?.getAppWidgetOptions(appWidgetId) ?: return 0
        // The launcher reports the portrait size as min width x max height.
        val portrait = context.resources.configuration.orientation != Configuration.ORIENTATION_LANDSCAPE
        return options.getInt(
            if (portrait) AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT else AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT,
        )
    }

    override fun onDestroy() {
        rows = emptyList()
    }

    override fun getCount(): Int = rows.size

    override fun getViewAt(position: Int): RemoteViews? {
        val row = rows.getOrNull(position) ?: return null
        val text = WidgetUpdater.strings(context)
        val views = RemoteViews(context.packageName, R.layout.widget_chats_row)

        val session = row.session
        views.setTextViewText(R.id.widget_row_title, session.title?.takeIf { it.isNotBlank() } ?: text.getString(R.string.new_chat))
        views.setTextViewText(R.id.widget_row_time, WidgetUpdater.relativeTime(text, session.updatedAt))
        views.setImageViewBitmap(R.id.widget_row_icon, WidgetIconRenderer.sessionIcon(context, session.category))

        // [FEAT-WIDGET-V2-ANDROID] One leading mark at most, and a small pin by the time.
        when (WidgetChatsData.dot(row)) {
            WidgetChatsData.Dot.RUNNING -> {
                views.setImageViewResource(R.id.widget_row_dot, R.drawable.widget_dot_running)
                views.setViewVisibility(R.id.widget_row_dot, View.VISIBLE)
            }
            WidgetChatsData.Dot.UNREAD -> {
                views.setImageViewResource(R.id.widget_row_dot, R.drawable.widget_dot_unread)
                views.setViewVisibility(R.id.widget_row_dot, View.VISIBLE)
            }
            WidgetChatsData.Dot.NONE -> views.setViewVisibility(R.id.widget_row_dot, View.GONE)
        }
        views.setViewVisibility(R.id.widget_row_pin, if (row.pinned) View.VISIBLE else View.GONE)

        // "Unfinished" says WHY under the title. That line is the app's own
        // wording, not chat content, so the privacy switch leaves it.
        val second = when (row.reason) {
            WidgetChatsData.Reason.PENDING_ASK -> text.getString(R.string.user_ask_waiting)
            WidgetChatsData.Reason.INTERRUPTED -> text.getString(R.string.helper_status_interrupted)
            null -> session.lastMessage
        }
        val lines = if (row.reason != null) 1 else ChatsWidgetRows.previewLines(
            session.lastMessage, hideContent, context.resources.configuration.fontScale, heightDp,
        )
        if (lines == 0) {
            views.setViewVisibility(R.id.widget_row_preview, View.GONE)
        } else {
            views.setViewVisibility(R.id.widget_row_preview, View.VISIBLE)
            views.setTextViewText(R.id.widget_row_preview, second)
            views.setInt(R.id.widget_row_preview, "setMaxLines", lines)
        }

        views.setOnClickFillInIntent(R.id.widget_row, Intent().setData(WidgetUpdater.sessionUri(session.id)))
        return views
    }

    // Null: the launcher shows its default while a row is fetched, and the
    // list keeps the rows it already has until the new ones arrive.
    override fun getLoadingView(): RemoteViews? = null

    override fun getViewTypeCount(): Int = 1

    override fun getItemId(position: Int): Long = rows.getOrNull(position)?.session?.id?.hashCode()?.toLong() ?: position.toLong()

    override fun hasStableIds(): Boolean = true
}
