package com.openminis.app.stats

import android.app.Application
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import com.openminis.app.ext.AppEventSink
import com.openminis.app.ext.SettingsExtensions
import com.openminis.app.ext.TopBanners
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * [FEAT-261115-06] Usage statistics on Android: wires [StatsEngine] to the
 * app through the extension points (AppEventSink for foreground / background,
 * SettingsExtensions for the Settings section, TopBanners for the notice).
 *
 * [install] does nothing unless the build injected both the endpoint and the
 * version key ([StatsSettings.configured]): no file, no install id, no
 * Settings section, no notice, no request. That is every build from this
 * repository unless the official build sets them.
 */
object StatsModule {
    /** Id of the Settings section; minis://settings/ext/stats opens it. */
    const val SECTION_ID = "stats"

    @Volatile
    internal var engine: StatsEngine? = null
        private set

    /** One background lane for everything the module does: ordered, never the main thread. */
    internal val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.IO.limitedParallelism(1) +
            // [FIX-261115-10] Nothing statistics does may end the process: an
            // exception here is logged and dropped.
            CoroutineExceptionHandler { _, t ->
                com.openminis.app.logging.AppLogger.info("Stats", "dropped ${t.javaClass.simpleName}")
            },
    )
    private val syncing = AtomicBoolean(false)
    private var tickerJob: Job? = null
    private var foregroundSinceMs = 0L

    fun install(app: Application) {
        val settings = StatsSettings.fromBuild()
        if (!settings.configured) return
        install(app, settings)
    }

    internal fun install(app: Application, settings: StatsSettings) {
        if (engine != null || !settings.configured) return
        val e = environment(app)
        val created = StatsEngine(
            versionKey = settings.versionKey!!,
            store = StatsStore(java.io.File(app.filesDir, "stats")),
            client = StatsClient(settings.endpoint, e.appVer),
            env = { e.copy(locale = StatsLogic.localeTag(Locale.getDefault())) },
            // [FEAT-261115-12] Dev builds only: today sent early, shorter rounds.
            dev = StatsDevMode.forChannel(e.channel, com.openminis.app.BuildConfig.STATS_NEXT_AFTER),
            log = { com.openminis.app.logging.AppLogger.info("Stats", it) },
        )
        engine = created
        scope.launch { created.onProcessStart() }
        installCrashMarker(created)
        AppEventSink.current = StatsEventSink
        SettingsExtensions.register(statsSettingsSection(created))
        scope.launch {
            if (created.ensureConfig()) offerNotice(created)
            scheduleSync(created)
        }
    }

    /**
     * Registers the notice banner once the server config (opt-out or consent
     * wording) is known. Called again on each return to the foreground, which
     * brings back a banner the user only swiped away.
     */
    internal fun offerNotice(e: StatsEngine) {
        if (e.noticePending()) TopBanners.register(StatsTopBanner(e))
    }

    /** A round after a random 5-60 s, if one is due and none is running. */
    internal fun scheduleSync(e: StatsEngine) {
        if (!e.isDue() || !syncing.compareAndSet(false, true)) return
        scope.launch {
            try {
                delay((5_000L..60_000L).random())
                e.sync()
            } finally {
                syncing.set(false)
            }
        }
    }

    /** After a choice in the notice or Settings: a round soon. */
    internal fun choiceMade(e: StatsEngine) = scheduleSync(e)

    private object StatsEventSink : AppEventSink {
        override fun onForeground() {
            val e = engine ?: return
            scope.launch {
                e.onForeground()
                foregroundSinceMs = SystemClock.elapsedRealtime()
                tickerJob?.cancel()
                tickerJob = scope.launch {
                    while (isActive) {
                        delay(60_000)
                        e.addForegroundSeconds(takeForegroundSeconds())
                        // A round falls due while the app stays open too
                        // (hourly; sooner only in a dev build with a short interval).
                        scheduleSync(e)
                    }
                }
                // The notice needs the server config; fetch it now if the first try failed.
                if (e.state.value.config == null) {
                    if (e.ensureConfig()) offerNotice(e)
                } else {
                    offerNotice(e)
                }
                scheduleSync(e)
            }
        }

        override fun onBackground() {
            val e = engine ?: return
            scope.launch {
                tickerJob?.cancel()
                tickerJob = null
                e.onBackground(takeForegroundSeconds())
            }
        }

        // This version counts no individual feature.
        override fun onFeatureUsed(name: String) = Unit
    }

    /** Seconds in the foreground since the last checkpoint; resets the checkpoint. */
    private fun takeForegroundSeconds(): Int {
        if (foregroundSinceMs == 0L) return 0
        val now = SystemClock.elapsedRealtime()
        val sec = ((now - foregroundSinceMs) / 1000).toInt()
        foregroundSinceMs += sec * 1000L
        return sec.coerceIn(0, 86400)
    }

    /**
     * Counts an uncaught exception, then hands it to the handler that was
     * there before (ACRA, and the app's own), which then does exactly what it
     * did without this.
     */
    private var priorHandler: Thread.UncaughtExceptionHandler? = null

    private fun installCrashMarker(e: StatsEngine) {
        val prior = Thread.getDefaultUncaughtExceptionHandler()
        priorHandler = prior
        Thread.setDefaultUncaughtExceptionHandler { t, ex ->
            try {
                e.onCrash()
            } catch (_: Throwable) {
            }
            prior?.uncaughtException(t, ex)
        }
    }

    /** Tests only: undo [install] (the singleton outlives a test). */
    internal fun resetForTest() {
        engine = null
        AppEventSink.current = com.openminis.app.ext.NoopAppEventSink
        SettingsExtensions.unregister(SECTION_ID)
        Thread.setDefaultUncaughtExceptionHandler(priorHandler)
        priorHandler = null
    }

    private fun environment(app: Application): StatsEnvironment = StatsEnvironment(
        appVer = com.openminis.app.BuildConfig.VERSION_NAME,
        os = "Android ${Build.VERSION.RELEASE.substringBefore('.')}",
        channel = com.openminis.app.BuildConfig.STATS_CHANNEL,
        locale = StatsLogic.localeTag(Locale.getDefault()),
        sigFp = signingFingerprint(app),
    )

    /** SHA-256 of this APK's signing certificate, lower-case hex ("" if unreadable). */
    @Suppress("DEPRECATION")
    private fun signingFingerprint(app: Application): String = try {
        val pm = app.packageManager
        val cert = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pm.getPackageInfo(app.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
                .signingInfo?.apkContentsSigners?.firstOrNull()
        } else {
            pm.getPackageInfo(app.packageName, PackageManager.GET_SIGNATURES).signatures?.firstOrNull()
        }
        cert?.let { StatsCrypto.sha256Hex(it.toByteArray()) }.orEmpty()
    } catch (_: Exception) {
        ""
    }
}

/**
 * [FEAT-261115-06] What app code reports about chats. Every call is a no-op
 * unless statistics are configured and on; never blocks the caller.
 */
object StatsRecorder {
    private val scope get() = StatsModule.scope

    /** A new chat (a draft became a saved chat). */
    fun onChatCreated() {
        val e = StatsModule.engine ?: return
        scope.launch { e.onChatCreated() }
    }

    /** The user sent a message in [chatId]: one turn, and the chat counts as active today. */
    fun onChatTurn(chatId: String) {
        val e = StatsModule.engine ?: return
        scope.launch { e.onChatTurn(chatId) }
    }

    /** A draft's id was replaced by the saved chat's id. */
    fun onChatRenamed(oldId: String, newId: String) {
        val e = StatsModule.engine ?: return
        scope.launch { e.onChatRenamed(oldId, newId) }
    }
}
