package com.openminis.app.widget

import android.content.ComponentCallbacks
import android.content.Context
import android.content.SharedPreferences
import android.content.res.Configuration
import android.os.SystemClock
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.settings.KEY_LANGUAGE
import com.openminis.app.ui.settings.PREF_APPEARANCE
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/**
 * [FEAT-WIDGET-V1-ANDROID] Decides when the widgets are redrawn. It owns no
 * drawing: [redraw] does that.
 *
 * Changes arrive through [requestRefresh] (a session row changed, a reply
 * started or ended) and are drawn after the wait [WidgetRefreshTiming] gives.
 * [refreshNow] skips the wait, for the moments a person is looking: the app
 * coming to the front, a setting changed, the language or theme changed.
 */
class WidgetRefreshScheduler(
    private val scope: CoroutineScope,
    private val timing: WidgetRefreshTiming = WidgetRefreshTiming(),
    private val now: () -> Long = { SystemClock.elapsedRealtime() },
    private val isStreaming: () -> Boolean = { false },
    private val redraw: suspend () -> Unit,
) {
    private val lock = Any()
    private var pending: Job? = null
    private var firstPendingAt: Long? = null
    private var lastRefreshAt: Long? = null

    fun requestRefresh() {
        synchronized(lock) {
            val t = now()
            val first = firstPendingAt ?: t.also { firstPendingAt = it }
            val wait = (timing.dueAt(t, first, lastRefreshAt, isStreaming()) - t).coerceAtLeast(0L)
            pending?.cancel()
            pending = scope.launch {
                delay(wait)
                run()
            }
        }
    }

    fun refreshNow() {
        synchronized(lock) {
            pending?.cancel()
            pending = scope.launch { run() }
        }
    }

    private suspend fun run() {
        synchronized(lock) {
            firstPendingAt = null
            lastRefreshAt = now()
        }
        try {
            redraw()
        } catch (c: kotlinx.coroutines.CancellationException) {
            throw c
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "widget redraw failed: ${t.javaClass.simpleName}")
        }
    }

    private companion object {
        const val TAG = "WidgetRefresh"
    }
}

/**
 * [FIX-261115-10] Follows [changes] only while a widget is on the home
 * screen. The session table's flow is a Room query (every row, run again on
 * each write to the table); it used to be collected for the whole life of the
 * process, widget or not, only to learn that something changed.
 *
 * [placed] is told the number of widgets after every redraw: the first
 * widget starts the collection and the last one going ends it.
 */
class WidgetSessionWatch(
    private val scope: CoroutineScope,
    private val changes: Flow<*>,
    private val onChange: () -> Unit,
) {
    private var job: Job? = null

    val active: Boolean get() = synchronized(this) { job != null }

    fun placed(count: Int) {
        synchronized(this) {
            if (count > 0 && job == null) {
                // The first emission is the table as it is now, which the
                // redraw that reported the count has just drawn.
                job = scope.launch { changes.drop(1).collect { onChange() } }
            } else if (count <= 0 && job != null) {
                job?.cancel()
                job = null
            }
        }
    }
}

/**
 * [FEAT-WIDGET-V1-ANDROID] The app-wide refresher: started once from
 * MinisApp, it follows the session table and the set of running chats.
 *
 * Nothing here wakes the process. The widgets change only when the app's own
 * data does, and that only happens while the process is alive.
 */
object WidgetRefresher {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @Volatile
    private var scheduler: WidgetRefreshScheduler? = null

    @Volatile
    private var streaming: Boolean = false

    @Volatile
    private var sessionWatch: WidgetSessionWatch? = null

    /** Called by WidgetUpdater.redrawAll with the number of widgets it found. */
    internal fun widgetsPlaced(count: Int) {
        sessionWatch?.placed(count)
    }

    /** Held here: SharedPreferences keeps its listeners weakly. */
    private var languageListener: SharedPreferences.OnSharedPreferenceChangeListener? = null

    /**
     * @param sessionChanges emits whenever a session row is written
     *   (ChatRepository.observeSessions).
     * @param runningSessions the chats working right now
     *   (SessionActivityTracker.spinningSessions; a chat only waiting for its
     *   scheduled task is not running, FIX-261124-06).
     */
    fun start(context: Context, sessionChanges: Flow<*>, runningSessions: Flow<Set<String>>) {
        if (scheduler != null) return
        val app = context.applicationContext
        val s = WidgetRefreshScheduler(
            scope = scope,
            isStreaming = { streaming },
            redraw = { WidgetUpdater.redrawAll(app) },
        )
        scheduler = s
        // The first emission is the table as it is at launch: what the
        // widgets already show, unless the process was dead while they sat on
        // the home screen. One immediate redraw covers that.
        // [FIX-261115-10] Set before the redraw below, which reports how many
        // widgets there are; with none, the session table is not followed.
        sessionWatch = WidgetSessionWatch(scope, sessionChanges) { s.requestRefresh() }
        s.refreshNow()
        // [FEAT-WIDGET-V2-ANDROID] The states a row shows or "Unfinished"
        // lists: a question waiting, an interrupted reply, the unread dot.
        // (Running chats are followed above.) All are in-process flows.
        scope.launch { com.openminis.app.agent.userask.UserAskCenter.awaitingSessionIds.drop(1).collect { s.requestRefresh() } }
        scope.launch { com.openminis.app.service.SessionBadgeStore.byId.drop(1).collect { s.requestRefresh() } }
        scope.launch { com.openminis.app.service.SessionUnreadStore.ids.drop(1).collect { s.requestRefresh() } }
        // [FEAT-WIDGET-V1.5-ANDROID] A balance the app has just loaded (it
        // only does that while a person is looking at it) reaches the usage
        // widget through the same debounce. Reading the flow starts nothing.
        scope.launch { com.openminis.app.quota.QuotaStore.state.drop(1).collect { s.requestRefresh() } }
        // System font size, language, light / dark: the launcher re-inflates
        // the layout by itself, but what was computed here from the old
        // configuration (texts, preview lines, whether the bar's labels fit)
        // has to be sent again.
        app.registerComponentCallbacks(object : ComponentCallbacks {
            override fun onConfigurationChanged(newConfig: Configuration) = s.refreshNow()
            override fun onLowMemory() = Unit
        })
        // The app's own language choice on Android 12 and older is a
        // preference, not a configuration change (see LocaleWrap).
        val appearance = app.getSharedPreferences(PREF_APPEARANCE, Context.MODE_PRIVATE)
        languageListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == KEY_LANGUAGE) s.refreshNow()
        }.also { appearance.registerOnSharedPreferenceChangeListener(it) }
        scope.launch {
            runningSessions.collect { running ->
                val was = streaming
                streaming = running.isNotEmpty()
                // A reply starting or ending is when the token count moves.
                WidgetUsageStore.markDirty()
                // A reply that just ended is drawn after the plain debounce.
                if (was != streaming) s.requestRefresh()
            }
        }
    }

    /** Redraw at once: the app came to the front, or a widget setting changed. */
    fun refreshNow(context: Context) {
        WidgetUsageStore.markDirty()
        scheduler?.refreshNow() ?: scope.launch { WidgetUpdater.redrawAll(context.applicationContext) }
    }
}
