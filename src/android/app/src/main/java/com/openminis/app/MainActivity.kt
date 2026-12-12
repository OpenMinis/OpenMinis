package com.openminis.app

import android.app.LocaleManager
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.LocaleList
import android.provider.Settings
import androidx.lifecycle.withStarted
import com.openminis.app.accessibility.AccessibilityRecoveryManager
import com.openminis.app.accessibility.KeepOnlineNotifier
import android.graphics.Color
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.core.view.WindowCompat
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import android.app.AlertDialog
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.openminis.app.offload.OffloadPermissionManager
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import androidx.navigation.NavHostController
import androidx.navigation.compose.rememberNavController
import com.openminis.app.deeplink.DeepLinkAction
import com.openminis.app.deeplink.DeepLinkCoordinator
import com.openminis.app.deeplink.DeepLinkHandler
import com.openminis.app.logging.AppLogger
import com.openminis.app.service.SessionActivityTracker
import com.openminis.app.ui.navigation.AppNavigation
import com.openminis.app.ui.navigation.Routes
import com.openminis.app.ui.navigation.safeNavigate
import com.openminis.app.ui.NewerDatabaseGuidanceScreen
import com.openminis.app.ui.settings.KEY_FONT_APP_BASE
import com.openminis.app.ui.settings.KEY_KEEP_SCREEN_AWAKE
import com.openminis.app.ui.settings.KEY_LANGUAGE
import com.openminis.app.ui.settings.KEY_LAUNCH_SESSION
import com.openminis.app.ui.settings.KEY_THEME_MODE
import com.openminis.app.ui.settings.PREF_APPEARANCE
import com.openminis.app.ui.settings.getAppearancePrefs
import com.openminis.app.ui.settings.fontScaleForLevel
import com.openminis.app.ui.settings.keepScreenAwakeEnabled
import com.openminis.app.ui.theme.MinisTheme

private const val KEY_CURRENT_CHAT_SESSION_ID = "minis.current_chat_session_id"

class MainActivity : ComponentActivity() {

    private var navController: NavHostController? = null

    /**
     * T166: id of the chat the user is currently inside, mirrored from
     * the nav back-stack so [onSaveInstanceState] can persist it across
     * process death. Restored value is fed into [AppNavigation] as the
     * initial deep-link so the user lands back where they were.
     */
    private var currentChatSessionId: String? = null

    /** [FIX-261114-43] Between onStop and the next onStart: nothing is on screen. */
    private var windowStopped = false

    /**
     * [FIX-261114-43] Presence for [currentChatSessionId] was not registered
     * because the window was stopped; [onStart] registers it.
     */
    private var presenceWithheld = false

    /**
     * T166: id of the chat to re-open on first composition after a
     * process-death restart. Set in [onCreate] from the saved state
     * bundle, consumed exactly once by [AppNavigation] via the
     * synthesised deep-link.
     */
    private var restoredChatSessionId: String? = null

    /**
     * [FIX-261114-49] The link the first composition opens. A field, not a
     * local of onCreate: a link can still arrive through [onNewIntent] between
     * onCreate and the first composition, and has to replace it (see
     * [handleDeepLink]).
     */
    private var launchDeepLink: DeepLinkAction = DeepLinkAction.Unknown

    /**
     * T293 / issue #10: tracks whether [onStart] has fired at least once, so
     * that the very first ON_START (the cold-start one — already covered by
     * [com.openminis.app.ui.navigation.AppNavigation]'s LaunchedEffect that
     * resolves [KEY_LAUNCH_SESSION]) is skipped here. Subsequent ON_STARTs
     * are background → foreground transitions, where the launch-session
     * preference must be honoured again so "New Chat on launch" actually
     * does what it says when the user resumes from the recents tray.
     */
    private var hasResumedFromBackground = false

    /**
     * Bridges [OffloadPermissionManager.requestAndroidPermission] to the system
     * runtime-permission dialog. Background offload handlers suspend while
     * this launcher's callback resolves the request.
     */
    private lateinit var permissionLauncher: ActivityResultLauncher<Array<String>>

    /**
     * Used by the "go to settings" gate to open e.g. the app-details or
     * Notification Access settings page. We don't rely on the result —
     * [OffloadPermissionManager.requestSettingsGate] polls until the
     * permission actually changes (or times out).
     */
    private lateinit var settingsLauncher: ActivityResultLauncher<Intent>

    /**
     * State shuttled between the "Save to..." path of the safe-mode
     * crash-share dialog and the `crashSaveLauncher` registered in
     * [onCreate]. The lambda fires after the launcher's result callback
     * completes so the caller (which passes `finish()` for safe-mode)
     * can tear down the Activity once the file is on disk and the
     * follow-on ACTION_VIEW has been dispatched.
     */
    private var pendingCrashZip: java.io.File? = null
    private var pendingCrashSaveOnClosed: (() -> Unit)? = null

    // T-n01-andmenu-l10n: on Android 12 and below `LocaleManager.applicationLocales`
    // does not exist, so the saved language pick has no effect on framework
    // strings — including the labels of the system text-selection ActionMode
    // ("Cut" / "Copy" / "Paste"). Override the base Configuration so the
    // framework picks the right locale on those devices. No-op on 13+.
    override fun attachBaseContext(newBase: android.content.Context) {
        super.attachBaseContext(com.openminis.app.i18n.LocaleWrap.wrap(newBase))
    }

    /**
     * T-android-safemode-lateinit-crash: escape hatch for a process whose
     * [MinisApp.onCreate] early-returned under safe-mode.
     *
     * That early return is irreversible within the process — the
     * repositories stay unassigned no matter what the safe-mode flag says
     * afterwards — so there is nothing this Activity can do to become
     * usable. Killing the process is the recovery: the next launch runs
     * Application.onCreate from the top, and by then the burst detector's
     * 24h suppress window (set by the dismiss the user just performed)
     * keeps safe-mode from tripping again, so init completes normally.
     *
     * We deliberately do NOT auto-relaunch an Activity here. Doing so from
     * a dying process races the system's own task restart on some OEM
     * builds (MIUI included) and can produce two tasks. Exiting cleanly
     * and letting the user's next tap start the app is predictable.
     */
    private fun finishAndRestartProcess() {
        try {
            android.widget.Toast.makeText(
                this,
                getString(R.string.crash_safe_mode_restart_needed),
                android.widget.Toast.LENGTH_LONG,
            ).show()
        } catch (t: Throwable) {
            android.util.Log.w("MainActivity", "restart toast failed: ${t.message}")
        }
        finish()
        // Let the toast render before tearing the process down. The delay
        // runs on the main looper of a process we are about to kill, which
        // is fine — nothing else is scheduled on it at this point.
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            android.os.Process.killProcess(android.os.Process.myPid())
        }, 1200L)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Register the crash-share "Save to..." launcher BEFORE the
        // safe-mode early-return below — ActivityResultLauncher must be
        // registered before STARTED, and the safe-mode path needs it.
        // The launcher pairs with `pendingCrashZip` to copy the zip into
        // whatever URI the user picked in the system file picker, then
        // opens that URI with ACTION_VIEW so they see it land.
        val crashSaveLauncher = registerForActivityResult(
            ActivityResultContracts.StartActivityForResult()
        ) { result ->
            val targetUri = result.data?.data
            val zip = pendingCrashZip
            pendingCrashZip = null
            if (result.resultCode != android.app.Activity.RESULT_OK || targetUri == null || zip == null) {
                pendingCrashSaveOnClosed?.invoke()
                pendingCrashSaveOnClosed = null
                return@registerForActivityResult
            }
            try {
                contentResolver.openOutputStream(targetUri)?.use { out ->
                    java.io.FileInputStream(zip).use { input -> input.copyTo(out) }
                } ?: throw java.io.IOException("openOutputStream returned null")
                // Auto-open the saved file so the user sees where it
                // landed. ACTION_VIEW with the SAF URI hands control to
                // whatever app the system associates with .zip /
                // application/zip (file managers, archive viewers).
                try {
                    val view = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(targetUri, "application/zip")
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    startActivity(view)
                } catch (t: Throwable) {
                    android.util.Log.w("MainActivity", "ACTION_VIEW after save failed: ${t.message}")
                }
            } catch (t: Throwable) {
                android.util.Log.w("MainActivity", "crash zip save failed: ${t.message}")
            } finally {
                pendingCrashSaveOnClosed?.invoke()
                pendingCrashSaveOnClosed = null
            }
        }

        // Safe-mode short-circuit: if CrashFrequencyDetector tripped in
        // MinisApp.onCreate (≥THRESHOLD recent crash files), the
        // Application skipped all heavy init — no DB, no repos, no
        // offload server. We must NOT call setContent() / ChatViewModel /
        // any code that touches MinisApp's lateinit deps; doing so would
        // throw UninitializedPropertyAccessException and overwrite the
        // very crash logs we're trying to ship.
        //
        // Pop the share/dismiss dialog directly and finish() on close so
        // the user's next launch starts fresh. The dialog UI uses
        // AlertDialog (system-level) which doesn't touch MinisApp state.
        // T-android-safemode-lateinit-crash: gate on the Application's own
        // "did init actually run" flag, NOT on isSafeMode(). The two are
        // not equivalent, and the difference was a hard crash loop:
        // finishClose() sets safe-mode back to false as soon as the user
        // dismisses the share dialog, but MinisApp.onCreate already
        // early-returned and never re-runs for the life of the process.
        // Any MainActivity created after that dismissal (launcher icon —
        // including the MainActivityIconDark alias — notification tap, or
        // MIUI restoring the task) therefore sailed past the old
        // isSafeMode() check and hit `app.chatRepository` inside
        // setContent(), throwing UninitializedPropertyAccessException on
        // the first Compose frame (onAttachedToWindow →
        // setOnViewTreeOwnersAvailable). That crash wrote another
        // crash-*.log, which re-tripped the burst detector on the next
        // launch — a self-sustaining loop the user could not escape.
        //
        // `subsystemsInitialized` only goes true after every repository is
        // assigned, so it stays false for exactly as long as composing is
        // genuinely unsafe.
        val minisApp = application as? MinisApp

        // [T-android-downgrade-compat] A database written by a NEWER build is
        // not a crash — it is a recoverable state with a specific remedy, and
        // the file has deliberately been left untouched. Handle it before the
        // generic crash-share path below, which would otherwise ask the user to
        // send a bug report for something that is not a bug and offer no way
        // out.
        if (minisApp != null &&
            minisApp.dbVersionDecision ==
            com.openminis.app.data.db.DatabaseVersionGuard.Decision.SHOW_NEWER_DB_GUIDANCE
        ) {
            android.util.Log.w("MainActivity", "showing newer-database guidance screen")
            setContent { NewerDatabaseGuidanceScreen(onExit = { finishAndRemoveTask() }) }
            return
        }

        if (minisApp == null || !minisApp.subsystemsInitialized) {
            android.util.Log.w(
                "MainActivity",
                "app subsystems not initialized (safeMode=" +
                    "${com.openminis.app.crash.CrashFrequencyDetector.isSafeMode()}) — " +
                    "showing crash share dialog and finishing",
            )
            com.openminis.app.crash.CrashFrequencyDetector.maybeShowOnActivity(
                activity = this,
                // T-android-safemode-lateinit-crash: plain finish() here is a
                // dead end on the second launch. maybeShowOnActivity invokes
                // onClosed immediately when pendingShareFiles is null, which
                // is exactly the state after the user dismissed the dialog on
                // the previous launch — the app would close the instant it was
                // tapped, reading as "Minis won't open at all". The process
                // still holds a permanently uninitialized Application, so the
                // only real recovery is a fresh process: tell the user, then
                // exit hard so the next tap gets a clean init.
                onClosed = { finishAndRestartProcess() },
                saveLauncher = { zip, onSaveDone ->
                    pendingCrashZip = zip
                    pendingCrashSaveOnClosed = onSaveDone
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "application/zip"
                        putExtra(Intent.EXTRA_TITLE, zip.name)
                    }
                    try {
                        crashSaveLauncher.launch(intent)
                    } catch (t: Throwable) {
                        android.util.Log.w("MainActivity", "CREATE_DOCUMENT launch failed: ${t.message}")
                        pendingCrashZip = null
                        pendingCrashSaveOnClosed = null
                        onSaveDone()
                    }
                },
            )
            return
        }

        // T166: if we were killed by LMK while the user was inside a
        // chat, restore the sessionId now so the synthesised deep-link
        // re-opens it before any composable is composed. ChatViewModel
        // rehydrates messages from SQLite via session id, so the user
        // lands in the same chat with the same history rendered.
        // Process death loses streamJob coroutine state — any in-flight
        // stream is treated as cancelled and the user can tap Retry.
        // Honour the crash-frequency force-home grace: when the previous
        // boot tripped the burst detector we don't want LMK-restore to
        // drop the user straight back into the chat that may have been
        // the crash trigger. AppNavigation also reads this flag for its
        // own launch-mode resolution; gating restoredChatSessionId here
        // covers the path where saved-state would override the
        // launch-mode dispatch entirely.
        restoredChatSessionId = savedInstanceState?.getString(KEY_CURRENT_CHAT_SESSION_ID)
            ?.takeUnless {
                com.openminis.app.crash.CrashFrequencyDetector.shouldForceHomeOnLaunch(this)
            }

        // [PAR-261102-03] Weak: the manager outlives this Activity.
        val rationaleOwner = java.lang.ref.WeakReference(this)
        OffloadPermissionManager.rationaleProbe = { permission ->
            rationaleOwner.get()?.let { ActivityCompat.shouldShowRequestPermissionRationale(it, permission) } == true
        }

        permissionLauncher = registerForActivityResult(
            ActivityResultContracts.RequestMultiplePermissions()
        ) { results ->
            val allGranted = results.isNotEmpty() && results.values.all { it }
            OffloadPermissionManager.respondToAndroidPermission(allGranted)
        }
        settingsLauncher = registerForActivityResult(
            ActivityResultContracts.StartActivityForResult()
        ) { /* polled by OffloadPermissionManager.requestSettingsGate */ }

        // Bridge: system permission dialog (first ask / can-ask-again).
        // If the permission has already been permanently denied (dialog
        // would no-op), report DENIED so the handler can fall back to the
        // in-app settings gate.
        lifecycleScope.launch {
            OffloadPermissionManager.pendingAndroidPermission
                .filterNotNull()
                .collect { req ->
                    val permanentlyDenied = req.permissions.any { permission ->
                        ContextCompat.checkSelfPermission(this@MainActivity, permission) !=
                            android.content.pm.PackageManager.PERMISSION_GRANTED &&
                            !ActivityCompat.shouldShowRequestPermissionRationale(
                                this@MainActivity, permission
                            ) &&
                            OffloadPermissionManager.hasAskedForPermission(this@MainActivity, permission)
                    }
                    if (permanentlyDenied) {
                        OffloadPermissionManager.respondToAndroidPermission(
                            OffloadPermissionManager.AndroidPermissionResult.DENIED
                        )
                    } else {
                        for (p in req.permissions) {
                            OffloadPermissionManager.markPermissionAsked(this@MainActivity, p)
                        }
                        permissionLauncher.launch(req.permissions.toTypedArray())
                    }
                }
        }

        // Bridge: in-app "open settings" dialog. Used for already-denied
        // runtime permissions AND for special-access capabilities like
        // Notification Access.
        //
        // [T-settings-gate-stale-dialog] The dialog lives exactly as long as its
        // request: when the request times out (5 min) or another one takes
        // its place, the shown dialog is dismissed, and an answer is only
        // taken for the request it was shown for.
        lifecycleScope.launch {
            var shown: AlertDialog? = null
            OffloadPermissionManager.pendingSettingsGate
                .collect { gate ->
                    shown?.dismiss()
                    shown = null
                    if (gate == null) return@collect
                    shown = AlertDialog.Builder(this@MainActivity)
                        .setTitle(gate.title)
                        .setMessage(gate.message)
                        .setCancelable(false)
                        .setPositiveButton(gate.positiveLabel) { d, _ ->
                            d.dismiss()
                            if (!OffloadPermissionManager.respondToSettingsGate(
                                    gate, OffloadPermissionManager.SettingsGateDecision.OPEN,
                                )
                            ) return@setPositiveButton
                            val intent = Intent(gate.settingsAction).apply {
                                if (gate.requiresPackageUri) {
                                    data = Uri.fromParts("package", packageName, null)
                                }
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            try {
                                settingsLauncher.launch(intent)
                            } catch (_: Throwable) {
                                // Some OEMs don't expose every settings panel.
                                // Fall through — the polling loop will time out.
                            }
                        }
                        .setNegativeButton(gate.negativeLabel) { d, _ ->
                            d.dismiss()
                            OffloadPermissionManager.respondToSettingsGate(
                                gate, OffloadPermissionManager.SettingsGateDecision.CANCEL,
                            )
                        }
                        .show()
                }
        }

        // [T-android-a11y-force-stop-recovery] Bridge: the accessibility-grant
        // repair prompt. Raised from the a11y tool path when the framework has
        // stripped our component out of ENABLED_ACCESSIBILITY_SERVICES (the
        // force-stop case). Two shapes depending on whether Shizuku can do the
        // privileged write for us.
        //
        // setCancelable(true) + setOnCancelListener, unlike the settings gate
        // above: the spec requires that an interrupted dialog counts as a
        // cancel and does not wedge the waiting agent turn. Every exit path —
        // button, back press, outside tap — resolves the continuation exactly
        // once (respond() no-ops if already resolved, e.g. after a timeout).
        //
        // The dialog follows pendingPrompt in both directions: when the state
        // clears (the prompt timed out, or its caller was cancelled) the dialog
        // closes too, so no button is left on screen that answers nobody.
        lifecycleScope.launch {
            var dialog: android.app.Dialog? = null
            try {
                AccessibilityRecoveryManager.pendingPrompt.collect { prompt ->
                    dialog?.dismiss()
                    dialog = prompt?.let(::showA11yRepairDialog)
                }
            } finally {
                dialog?.dismiss()
            }
        }

        raiseA11yRepairPrompt(intent)

        // Apply saved language before composing UI
        applySavedLanguage()

        // T51: ShareReceiverActivity re-launches MainActivity with the
        // `shared_content=true` extra after persisting a PendingShare to
        // share_prefs. Process it now so ShareCoordinator's in-memory
        // buffer is populated before any ChatScreen composes.
        //
        // [T-android-share-launch-crash] Deliberately UNCONDITIONAL, matching
        // iOS `checkForPendingShare()` which runs on every launch
        // (MinisApp.swift:279) rather than keying off a launch parameter.
        // Gating on the extra made the share unrecoverable in exactly the case
        // the OEM-crash fallback creates: when ShareReceiverActivity cannot
        // start MainActivity at all, the extra is never delivered, so a user
        // who then opens the app from the launcher had their already-persisted
        // share sit unread — the toast tells them to open the app, and opening
        // it did nothing. Reading it here is the safety net that makes that
        // advice true.
        //
        // Safe to call on every launch: processPendingShare returns
        // immediately when share_prefs holds no record (the overwhelmingly
        // common case), and consumes-and-clears the record when it does, so a
        // share is never injected twice. Staleness is still enforced inside
        // (LAUNCH_MAX_AGE_MS), so an abandoned record cannot resurface later.
        com.openminis.app.share.ShareCoordinator.processPendingShare(this)

        // Wire FLAG_KEEP_SCREEN_ON to (Appearance → Keep Screen Awake) AND
        // SessionActivityTracker.activeSessions. Lock held iff toggle is on
        // AND at least one session is currently running a task. Mirrors iOS
        // KeepScreenAwakeController (AIChatViewModel.swift:320), which holds
        // UIApplication.isIdleTimerDisabled under the same conditions.
        // Re-evaluates on every prefs change (the existing prefs listener
        // below covers the toggle) and on every activeSessions transition.
        lifecycleScope.launch {
            SessionActivityTracker.activeSessions.collect { active ->
                applyKeepScreenAwakeFlag(active.isNotEmpty())
            }
        }

        // Register for debug screenshot capture (debug builds only)
        if (BuildConfig.DEV_TOOLS) {
            com.openminis.app.debug.DebugRPCHandler.currentActivity = java.lang.ref.WeakReference(this)
        }

        // Non-null and fully initialized — proven by the guard above.
        val app = requireNotNull(application as? MinisApp)

        // Parse deep link from launch intent. A real deep-link in the
        // launch intent always wins over a saved-state restore (the
        // user explicitly tapped a link). Otherwise, if we were killed
        // while inside a chat, synthesise an OpenSession deep-link so
        // the navigation stack lands on that chat instead of the
        // sessions list. T166.
        val explicitDeepLink = DeepLinkHandler.parse(intent?.data)
        // [FIX-261126-03] A cold start from a link to a chat that is not
        // stored still lands on that (empty) chat - the start destination is
        // decided before the database can be asked - but says why it is empty.
        (explicitDeepLink as? DeepLinkAction.OpenSession)?.let { link ->
            if (savedInstanceState == null) ifSessionExists(link.sessionId) {}
        }
        launchDeepLink = if (explicitDeepLink !is DeepLinkAction.Unknown) {
            explicitDeepLink
        } else {
            restoredChatSessionId
                ?.let { DeepLinkAction.OpenSession(it) }
                ?: DeepLinkAction.Unknown
        }

        setContent {
            val prefs = remember { getAppearancePrefs(this) }
            var themeMode by remember { mutableIntStateOf(prefs.getInt(KEY_THEME_MODE, 0)) }
            var appBaseLevel by remember { mutableIntStateOf(prefs.getInt(KEY_FONT_APP_BASE, 0)) }

            DisposableEffect(prefs) {
                val listener = SharedPreferences.OnSharedPreferenceChangeListener { sp, key ->
                    when (key) {
                        KEY_THEME_MODE -> themeMode = sp.getInt(KEY_THEME_MODE, 0)
                        KEY_FONT_APP_BASE -> appBaseLevel = sp.getInt(KEY_FONT_APP_BASE, 0)
                        KEY_KEEP_SCREEN_AWAKE -> applyKeepScreenAwakeFlag(
                            SessionActivityTracker.activeSessions.value.isNotEmpty()
                        )
                    }
                }
                prefs.registerOnSharedPreferenceChangeListener(listener)
                onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
            }

            val darkTheme = when (themeMode) {
                1 -> false
                2 -> true
                else -> isSystemInDarkTheme()
            }
            val fontScale = fontScaleForLevel(appBaseLevel)

            SideEffect {
                val barStyle = if (darkTheme) {
                    SystemBarStyle.dark(Color.TRANSPARENT)
                } else {
                    // T205: SystemBarStyle.light(...) auto-applies a ~30% black
                    // scrim behind the status bar on Android 13+ for icon
                    // legibility, which leaks through as a grey strip even
                    // when the activity paints its own surface color
                    // edge-to-edge. SystemBarStyle.auto with both scrim args
                    // TRANSPARENT lets the system pick light/dark icons by
                    // luminance but suppresses the auto-scrim, so the screen's
                    // own background color paints all the way to the top/bottom
                    // edges. Per-screen `isAppearanceLightStatusBars` overrides
                    // (e.g. FilePreviewScreen DisposableEffect) still control
                    // icon contrast.
                    SystemBarStyle.auto(Color.TRANSPARENT, Color.TRANSPARENT)
                }
                enableEdgeToEdge(statusBarStyle = barStyle, navigationBarStyle = barStyle)
                // [UI-261106-02] SystemBarStyle.auto picks the icon colour from
                // the SYSTEM night mode, not from Minis's own theme setting. With
                // the phone in dark mode and Minis set to Light, the status bar
                // kept white icons on the white page and looked blank. Set the
                // icon colour from the theme actually in use, after
                // enableEdgeToEdge so it is not overwritten.
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !darkTheme
                    isAppearanceLightNavigationBars = !darkTheme
                }
            }

            MinisTheme(darkTheme = darkTheme, fontScale = fontScale) {
                val navController = rememberNavController().also { this.navController = it }

                // T166: drive `SessionActivityTracker.setPresent` /
                // `setAbsent` from the nav back-stack so the foreground
                // service runs the entire time the user is inside a
                // chat, not only while a stream is in flight. Without
                // this hook the process drops from adj=200 to adj=700
                // the moment Home is pressed and a Pixel 4a will
                // reclaim within a couple of minutes (see
                // docs/parity/android-keep-alive-audit.md).
                DisposableEffect(navController) {
                    val routeSessions = navController.currentBackStackEntryFlow
                        .onEach { entry ->
                            // [T-android-hang-caller-attribution] Let a stall
                            // sample name the screen it happened on.
                            com.openminis.app.diagnostics.HangDetector.noteScreen(entry.destination.route)
                            com.openminis.app.diagnostics.JankDiag.setScreen(entry.destination.route)
                        }
                        .map { entry ->
                            val isChatRoute = entry.destination.route == Routes.CHAT
                            entry.arguments?.getString("sessionId").takeIf { isChatRoute }
                        }
                    val job = lifecycleScope.launch {
                        // [FIX-261030-51] The route alone is not what the user
                        // sees: Back from a chat only pops the scaffold's pane,
                        // so `chat/{id}` stays while the list is on screen and
                        // presence (with the ongoing notification) never ended.
                        // The scaffold reports what it shows; see ChatPresence.
                        kotlinx.coroutines.flow.combine(
                            routeSessions,
                            com.openminis.app.service.ChatPresence.visible,
                        ) { routeSid, visible ->
                            com.openminis.app.service.ChatPresence.presentSession(routeSid, visible)
                        }.collect { sid ->
                            val previous = currentChatSessionId
                            if (sid != previous) {
                                val handover = previous != null && !presenceWithheld
                                if (previous != null) {
                                    SessionActivityTracker.setAbsent(previous)
                                }
                                presenceWithheld = false
                                // [FIX-261113-12] Not on the way out: a
                                // finishing Activity reported presence and
                                // cleared it in onDestroy 8-33 ms later - a
                                // service started only to be stopped.
                                if (sid != null && !isFinishing && !isDestroyed) {
                                    // [FIX-261114-43] Nor from nothing while
                                    // the window is stopped; see mayRegister.
                                    if (com.openminis.app.service.ChatPresence.mayRegister(windowStopped, handover)) {
                                        SessionActivityTracker.setPresent(sid)
                                    } else {
                                        presenceWithheld = true
                                        // Greppable in a field log: the
                                        // phantom presence of #575, refused.
                                        AppLogger.info(
                                            "SessionTracker",
                                            "[PresenceGate] presence withheld for $sid: the window is stopped",
                                        )
                                    }
                                }
                                currentChatSessionId = sid
                            }
                        }
                    }
                    onDispose { job.cancel() }
                }

                AppNavigation(
                    chatRepository = app.chatRepository,
                    providerRepository = app.providerRepository,
                    envVarRepository = app.envVarRepository,
                    skillRepository = app.skillRepository,
                    mcpRepository = app.mcpRepository,
                    memoryRepository = app.memoryRepository,
                    navController = navController,
                    initialDeepLink = launchDeepLink,
                )

                // T-config: root-level minis-config confirm dialog.
                // Bound to ConfigConfirmationGate.pending — the gate
                // fires whenever a CLI write is awaiting user OK. The
                // dialog is rendered on top of any active screen, so
                // it works regardless of where the user is when the
                // agent triggers a change. Mirrors iOS MinisApp.swift
                // root-level `.sheet(item: gate.pending)`.
                com.openminis.app.ui.settings.ConfigConfirmDialogHost()

                // [FEAT-261121-06] A shell command is about to delete or replace
                // files in a protected folder: asked here, over any screen (the
                // command may belong to a chat that is not on screen).
                com.openminis.app.ui.fileguard.FileGuardPromptHost()
                // [FEAT-261121-07] `trash empty` / `trash purge` wait for a yes here.
                com.openminis.app.ui.fileguard.TrashConfirmHost()
                // [FEAT-261121-08] A long copy into the Trash: a card at the
                // top with Cancel, over every screen and under no dialog.
                com.openminis.app.ui.fileguard.TrashCopyBannerHost()

                // [FEAT-261021-05] A proxy or Tailscale that keeps failing:
                // a floating banner over every screen (iOS ContentView).
                com.openminis.app.ui.settings.NetworkAlertBannerHost(navController)

                // [PAR-261101-17] A question waiting in a chat that is not on
                // screen. Last, so it draws over the alert banner.
                com.openminis.app.ui.chat.UserAskBannerHost(
                    onOpenSession = { handleDeepLink(Uri.parse("minis://session/$it")) },
                )

                // [FEAT-261115-03] Notices another module registered to show at
                // start (com.openminis.app.ext.StartupNotices). None in this
                // repository: draws nothing.
                com.openminis.app.ui.ext.StartupNoticeHost()
            }
        }
    }

    /**
     * T166: persist the current chat sessionId so an LMK kill while in
     * chat restarts back to the same session (see `restoredChatSessionId`
     * in [onCreate]). Called by the OS in the same lifecycle phase that
     * Activity Recreation uses, so a configuration change also goes
     * through this path — which is exactly what we want; the state is
     * cheap and re-read is idempotent.
     */
    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        currentChatSessionId?.let {
            outState.putString(KEY_CURRENT_CHAT_SESSION_ID, it)
        }
    }

    /**
     * T293 / issue #10: re-honour the "Launch Session" preference when the
     * app comes back to the foreground from the recents tray. Cold start
     * is already covered by [com.openminis.app.ui.navigation.AppNavigation]
     * resolving [KEY_LAUNCH_SESSION] in its `LaunchedEffect(Unit)` —
     * skipped here via [hasResumedFromBackground] so we don't double-fire
     * on the first start.
     *
     * Scoped to mode 2 (New Chat). Modes 0 (Auto) / 1 (Last Session) /
     * 3 (Home) are intentionally NOT re-evaluated on resume — bouncing
     * the user out of whatever screen they were on every time they
     * returned from the recents tray would be jarring. "New Chat" is the
     * only mode whose semantics genuinely demand a fresh chat on every
     * activation (cold or warm) — that's exactly the user expectation
     * the issue is reporting on.
     */
    override fun onStart() {
        super.onStart()
        // [FIX-261114-43] The window is coming back: the chat it shows may
        // hold presence again, including one withheld while it was stopped.
        windowStopped = false
        if (presenceWithheld) {
            presenceWithheld = false
            currentChatSessionId?.let { SessionActivityTracker.setPresent(it) }
        }
        if (!hasResumedFromBackground) {
            hasResumedFromBackground = true
            return
        }
        val mode = getAppearancePrefs(this).getInt(KEY_LAUNCH_SESSION, 0)
        if (mode != 2) return
        val nav = navController ?: return
        val newRoute = Routes.chat("__new__${java.util.UUID.randomUUID()}")
        AppLogger.info("LaunchSession", "resume → mode=NewChat, navigating to $newRoute")
        nav.safeNavigate(newRoute) {
            popUpTo(Routes.SESSION_LIST) { inclusive = false }
        }
    }

    /**
     * T166: when the Activity is genuinely torn down (not just paused),
     * release any presence we held. Pause / Home / lock-screen do NOT
     * trigger this — those are exactly the cases the FG service exists
     * to bias OOM through.
     */
    /**
     * [FIX-261114-43] Home, Back at the root, another app on top. Presence
     * already held is kept (that is what it is for); see [windowStopped].
     */
    override fun onStop() {
        windowStopped = true
        super.onStop()
    }

    override fun onDestroy() {
        currentChatSessionId?.let { SessionActivityTracker.setAbsent(it) }
        currentChatSessionId = null
        super.onDestroy()
    }

    /**
     * Apply (or release) the activity window's `FLAG_KEEP_SCREEN_ON` based on
     * the user's "Keep Screen Awake" toggle and whether any session has an
     * active task right now.
     *
     * [T-android-orientation-user] (OpenMinis#401) Touch the window only when
     * the flag actually changes. `Window.addFlags` / `clearFlags` are NOT
     * no-ops when the flag is already in that state: both go through
     * `setFlags`, which always dispatches a window-attributes change — a
     * relayout round trip to the WindowManager. This runs on every
     * activeSessions emission (each task start and stop, per session), and
     * each of those redundant updates was a chance for the system to
     * re-evaluate rotation; on OnePlus / Android 16 that rotated the screen
     * against a portrait lock.
     */
    private fun applyKeepScreenAwakeFlag(hasActiveSession: Boolean) {
        val want = keepScreenAwakeEnabled(this) && hasActiveSession
        if (!keepScreenOnNeedsChange(window.attributes.flags, want)) return
        if (want) {
            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            AppLogger.info("KeepScreenAwake", "screen-on lock acquired (active sessions present)")
        } else {
            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            AppLogger.info(
                "KeepScreenAwake",
                "screen-on lock released (toggle=${keepScreenAwakeEnabled(this)}, active=$hasActiveSession)",
            )
        }
    }

    private fun applySavedLanguage() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val code = getSharedPreferences(PREF_APPEARANCE, MODE_PRIVATE).getString(KEY_LANGUAGE, "") ?: ""
        val localeManager = getSystemService(LocaleManager::class.java) ?: return
        val desired = if (code.isEmpty()) LocaleList.getEmptyLocaleList() else LocaleList.forLanguageTags(code)
        if (localeManager.applicationLocales.toLanguageTags() != desired.toLanguageTags()) {
            localeManager.applicationLocales = desired
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // T51: warm-start share — ShareReceiverActivity re-launches with
        // FLAG_ACTIVITY_CLEAR_TOP, which delivers the new intent here when
        // MainActivity is already alive. Process the buffered share before
        // touching the deep-link path so the share coordinator sees it.
        if (intent.getBooleanExtra("shared_content", false)) {
            com.openminis.app.share.ShareCoordinator.processPendingShare(this)
        }
        handleDeepLink(intent.data)
        raiseA11yRepairPrompt(intent)
    }

    /** The failure notification's tap. Waits for STARTED: the prompt needs a visible app. */
    private fun raiseA11yRepairPrompt(intent: Intent?) {
        if (intent?.getBooleanExtra(KeepOnlineNotifier.EXTRA_PROMPT_REPAIR, false) != true) return
        intent.removeExtra(KeepOnlineNotifier.EXTRA_PROMPT_REPAIR)
        lifecycleScope.launch {
            lifecycle.withStarted {}
            AccessibilityRecoveryManager.promptFromUser(applicationContext)
        }
    }

    private fun showA11yRepairDialog(
        prompt: AccessibilityRecoveryManager.RepairPrompt,
    ): android.app.Dialog {
        val b = AlertDialog.Builder(this)
            .setTitle(
                getString(
                    if (prompt.stuck) R.string.a11y_stuck_dialog_title
                    else R.string.a11y_repair_dialog_title
                )
            )
            .setCancelable(true)
            .setOnCancelListener {
                AccessibilityRecoveryManager.respond(
                    AccessibilityRecoveryManager.Decision.CANCEL
                )
            }
            .setNegativeButton(R.string.a11y_repair_cancel) { d, _ ->
                d.dismiss()
                AccessibilityRecoveryManager.respond(
                    AccessibilityRecoveryManager.Decision.CANCEL
                )
            }
        if (prompt.shizukuAvailable) {
            b.setMessage(
                getString(
                    if (prompt.stuck) R.string.a11y_stuck_dialog_message
                    else R.string.a11y_repair_dialog_message_shizuku
                )
            )
                .setPositiveButton(R.string.a11y_repair_action_repair) { d, _ ->
                    d.dismiss()
                    AccessibilityRecoveryManager.respond(
                        AccessibilityRecoveryManager.Decision.REPAIR
                    )
                }
        } else {
            b.setMessage(getString(R.string.a11y_repair_dialog_message_manual))
                .setPositiveButton(R.string.a11y_repair_action_open_settings) { d, _ ->
                    d.dismiss()
                    try {
                        startActivity(
                            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                        )
                    } catch (_: Throwable) {
                        // Some OEMs hide this panel; the user can
                        // still reach it from Settings manually.
                    }
                    AccessibilityRecoveryManager.respond(
                        AccessibilityRecoveryManager.Decision.OPEN_SETTINGS
                    )
                }
        }
        return b.show()
    }

    /**
     * [FIX-261126-03] Open a chat a link names only when it is stored. A link
     * in a reply can name a chat that was deleted (or never existed here);
     * navigating anyway showed an empty chat under that id, with nothing
     * saying the link was dead. Now a toast says so and the screen stays.
     */
    private fun ifSessionExists(sessionId: String, open: () -> Unit) {
        lifecycleScope.launch {
            val missing = com.openminis.app.deeplink.SessionLinkGuard.isMissing(sessionId) { id ->
                (application as? MinisApp)?.chatRepository?.getSession(id)
            }
            if (missing) {
                com.openminis.app.logging.AppLogger.info("DeepLink", "chat link names no stored chat; not opened")
                android.widget.Toast.makeText(
                    this@MainActivity, getString(R.string.chat_link_session_missing), android.widget.Toast.LENGTH_LONG,
                ).show()
            } else {
                open()
            }
        }
    }

    private fun handleDeepLink(uri: Uri?) {
        val action = DeepLinkHandler.parse(uri)
        val nav = navController ?: run {
            // [FIX-261114-49] No nav host yet. This is the activity being
            // re-created for a task that outlived its process: the system
            // starts it with the task's ORIGINAL intent and hands the link
            // that was just tapped (a widget row, a notification) to
            // onNewIntent, before the first composition. Returning here lost
            // the link and the app opened whatever the launch setting said.
            // Keep it as the launch link instead: the first composition reads
            // the field and takes the cold-start path, which also skips the
            // launch setting.
            if (action !is DeepLinkAction.Unknown) {
                launchDeepLink = action
                com.openminis.app.logging.AppLogger.info(
                    "DeepLink", "link arrived before the nav host; kept for the first composition",
                )
            }
            return
        }
        when (action) {
            is DeepLinkAction.OpenTerminal -> {
                nav.navigate(Routes.terminal(action.initCommand))
            }
            is DeepLinkAction.OpenSession -> ifSessionExists(action.sessionId) {
                // T-double-chat-fix (secondary): mirror AppNavigation's
                // OpenSession options so a runtime deep-link (notification /
                // shortcut / onNewIntent) can't stack a duplicate chat on
                // top of the same chat that's already showing.
                //
                // [PAR-261101-17] No saveState / restoreState here, unlike the
                // cold-start path: at runtime they restored the stack just
                // saved, with Settings on top, so the open went nowhere.
                nav.navigate(Routes.chat(action.sessionId)) {
                    popUpTo(Routes.SESSION_LIST) { inclusive = false }
                    launchSingleTop = true
                }
            }
            is DeepLinkAction.CreateEnvironmentVariable -> {
                DeepLinkCoordinator.setPendingEnvVarCreate(action.key, action.value, action.note)
                nav.navigate(Routes.ENV_VARS)
            }
            // T183: any settings screen reachable by route string.
            is DeepLinkAction.OpenSettingsScreen -> {
                nav.navigate(action.route)
            }
            is DeepLinkAction.OpenPermissionSettings -> {
                nav.navigate(Routes.PERMISSIONS)
            }
            is DeepLinkAction.OpenHtmlPreview -> ifSessionExists(action.sessionId) {
                DeepLinkCoordinator.setPendingHtmlPreview(
                    action.sessionId,
                    action.resourcePath,
                    action.title,
                )
                nav.navigate(Routes.chat(action.sessionId))
            }
            // App-icon quick actions (mirrors iOS QuickActionRouter). All
            // three open a fresh draft chat; voice/camera additionally seed
            // DeepLinkCoordinator.pendingChatAction so ChatScreen auto-fires
            // the corresponding UI on first compose.
            is DeepLinkAction.NewChat,
            is DeepLinkAction.NewVoiceChat,
            is DeepLinkAction.NewCameraChat -> {
                when (action) {
                    is DeepLinkAction.NewVoiceChat -> DeepLinkCoordinator
                        .setPendingChatAction(DeepLinkCoordinator.ChatAction.START_VOICE)
                    is DeepLinkAction.NewCameraChat -> DeepLinkCoordinator
                        .setPendingChatAction(DeepLinkCoordinator.ChatAction.OPEN_CAMERA)
                    else -> {}
                }
                val newRoute = Routes.chat("__new__${java.util.UUID.randomUUID()}")
                nav.navigate(newRoute) {
                    popUpTo(Routes.SESSION_LIST) { inclusive = false }
                    launchSingleTop = true
                }
            }
            is DeepLinkAction.OpenAlarmList -> {
                // T297: minis://views/alarm now opens the system Clock app
                // directly via AlarmClock.ACTION_SHOW_ALARMS — the in-app
                // AlarmListScreen was a one-button passthrough that did the
                // exact same thing. The android-alarm tool envelope still
                // emits this view_url so existing chat cards keep working.
                val showAlarms = Intent(android.provider.AlarmClock.ACTION_SHOW_ALARMS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                try {
                    startActivity(showAlarms)
                } catch (_: android.content.ActivityNotFoundException) {
                    AppLogger.warning("DeepLink", "OpenAlarmList: no Clock app handles SHOW_ALARMS")
                }
            }
            else -> {}
        }
    }
}

/**
 * [T-android-orientation-user] (OpenMinis#401) Whether the window's current
 * [flags] differ from the wanted `FLAG_KEEP_SCREEN_ON` state, i.e. whether
 * applyKeepScreenAwakeFlag has anything to do.
 */
internal fun keepScreenOnNeedsChange(flags: Int, want: Boolean): Boolean {
    val on = (flags and android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) != 0
    return on != want
}
