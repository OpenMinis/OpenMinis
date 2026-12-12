package com.openminis.app.widget

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.os.Bundle
import com.openminis.app.MinisApp
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.logging.AppLogger
import com.openminis.app.quota.QuotaState
import com.openminis.app.quota.QuotaStore
import com.openminis.app.usage.LiveInstance
import com.openminis.app.usage.UsageCountingPrefs
import com.openminis.app.usage.UsageReportLoader.toUsageRow
import com.openminis.app.usage.UsageRow
import kotlinx.coroutines.runBlocking
import java.time.Instant
import java.time.ZoneId

/**
 * [FEAT-WIDGET-V1.5-ANDROID] The "Usage & Balance" widget: Minis's own token
 * count for a period, or one provider's balance as the provider last
 * reported it. Several can sit on one home screen, each with its own choice.
 *
 * Like the other widgets it is redrawn by [WidgetRefresher]; the provider
 * only answers the system's own calls.
 */
class UsageWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(context: Context, manager: AppWidgetManager, appWidgetIds: IntArray) {
        // The redraw reads the database: not on the broadcast's main thread.
        val pending = goAsync()
        Thread {
            try {
                WidgetUpdater.redrawAll(context)
            } finally {
                pending.finish()
            }
        }.start()
    }

    /** The chart is shown only when the widget is wide enough for it. */
    override fun onAppWidgetOptionsChanged(
        context: Context, manager: AppWidgetManager, appWidgetId: Int, newOptions: Bundle?,
    ) {
        WidgetRefresher.refreshNow(context)
    }

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        WidgetPrefs.forget(context, appWidgetIds)
    }
}

/**
 * [FEAT-WIDGET-V1.5-ANDROID] What the usage widgets read: the last 30 days of
 * usage rows, the provider list and the quota cache. Everything is local;
 * nothing here can start a network request.
 */
object WidgetUsageStore {
    private const val TAG = "WidgetUsage"

    /** A provider instance as the widget and its configuration screen name it. */
    data class Provider(
        val id: String,
        val name: String,
        val type: String,
        /** [FEAT-WIDGET-USAGE-POLISH-ANDROID] For the icon; null when it could not be worked out. */
        val vendor: com.openminis.app.quota.QuotaVendor? = null,
        val providerType: com.openminis.app.data.model.ProviderType? = null,
    ) {
        val icon: WidgetProviderIcons.Style get() = WidgetProviderIcons.style(vendor, providerType)
    }

    class Snapshot(
        val rows: List<UsageRow>,
        val providers: List<Provider>,
        val quota: QuotaState,
        val countFromMs: Long?,
        val hideRemovedInstances: Boolean,
        val loadedAt: Long,
    ) {
        val liveInstances: List<LiveInstance> get() = providers.map { LiveInstance(it.id, it.type, it.name) }

        fun figures(instanceId: String?, zone: ZoneId = ZoneId.systemDefault()): WidgetUsageData.Figures =
            WidgetUsageData.figures(
                rows, loadedAt, zone, instanceId, countFromMs, hideRemovedInstances, liveInstances,
            )

        fun balance(instanceId: String): WidgetUsageData.Balance? =
            WidgetUsageData.balance(quota, instanceId, loadedAt)

        fun poolLines(instanceId: String): List<WidgetUsageData.PoolLine> =
            WidgetUsageData.poolLines(quota, instanceId, loadedAt)

        fun provider(instanceId: String?): Provider? = providers.firstOrNull { it.id == instanceId }
    }

    @Volatile
    var snapshot: Snapshot? = null
        private set

    fun providers(context: Context): List<Provider> =
        (context.applicationContext as? MinisApp)?.providerRepositoryOrNull?.config?.value?.instances
            ?.map { instance ->
                Provider(
                    id = instance.id, name = instance.label, type = instance.providerType.name,
                    // Host and credential kind only: nothing is fetched.
                    vendor = runCatching {
                        com.openminis.app.quota.QuotaVendorDetector.vendor(QuotaStore.descriptor(instance))
                    }.getOrNull(),
                    providerType = instance.providerType,
                )
            }.orEmpty()

    /** How long usage rows are reused when nothing said they changed. */
    const val ROWS_TTL_MS = 5 * 60_000L

    @Volatile
    private var rowsDirty = true
    private var rowsReadAt = 0L
    private var rowsSince = 0L

    /**
     * Usage changed (a reply started or ended) or a person is looking: the
     * next [reload] reads the rows again. Without this, redraws caused by
     * other things (a chat renamed, a balance loaded) reuse the rows: the
     * read scans the messages table, which has no index on time.
     */
    fun markDirty() {
        rowsDirty = true
    }

    /**
     * Read everything again. A failed read keeps the last snapshot, so the
     * widget goes on showing what it had. Reads the database: not for the
     * main thread.
     */
    @Synchronized
    fun reload(context: Context): Snapshot? {
        val app = context.applicationContext
        val now = System.currentTimeMillis()
        try {
            val counting = UsageCountingPrefs(app)
            val zone = ZoneId.systemDefault()
            // The 30 days and the 30 before them, for "compared with the previous period".
            val since = maxOf(
                Instant.ofEpochMilli(now).atZone(zone).toLocalDate().minusDays(WidgetUsageData.DAYS_NEEDED - 1)
                    .atStartOfDay(zone).toInstant().toEpochMilli(),
                counting.countFromMs ?: 0L,
            )
            val previous = snapshot
            val reuse = previous != null && !rowsDirty && since == rowsSince && now - rowsReadAt in 0 until ROWS_TTL_MS
            val rows = if (reuse) previous!!.rows else {
                rowsDirty = false
                runBlocking { AppDatabase.getInstance(app).chatDao().usageRowsSince(since) }
                    .map { it.toUsageRow() }
                    .also { rowsReadAt = now; rowsSince = since }
            }
            snapshot = Snapshot(
                rows = rows,
                providers = providers(app),
                quota = QuotaStore.state.value,
                countFromMs = counting.countFromMs,
                hideRemovedInstances = counting.hideRemovedInstances,
                loadedAt = now,
            )
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "could not read usage: ${t.javaClass.simpleName}")
        }
        return snapshot
    }
}
