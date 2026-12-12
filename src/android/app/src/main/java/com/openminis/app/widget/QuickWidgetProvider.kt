package com.openminis.app.widget

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context

/**
 * [FEAT-WIDGET-V1-ANDROID] The "Quick Actions" widget: a row of buttons - new
 * chat, voice, camera - of which the user picks at least one.
 */
class QuickWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(context: Context, manager: AppWidgetManager, appWidgetIds: IntArray) {
        appWidgetIds.forEach { manager.updateAppWidget(it, WidgetUpdater.quickViews(context, it)) }
    }

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        WidgetPrefs.forget(context, appWidgetIds)
    }
}
