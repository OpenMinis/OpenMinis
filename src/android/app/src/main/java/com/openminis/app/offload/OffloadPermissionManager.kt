package com.openminis.app.offload

import android.content.Context
import android.content.SharedPreferences
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

/**
 * Manages offload permissions for privacy-sensitive agent tools.
 * Three levels: BYPASS (auto-allow), ASK_ONCE (per-session), NOT_ALLOWED.
 *
 * Mirrors iOS OffloadPermissionManager behavior.
 */
object OffloadPermissionManager {

    enum class PermissionLevel {
        BYPASS,      // Always allowed
        ASK_ONCE,    // Ask once per session
        NOT_ALLOWED, // Always denied
    }

    data class PermissionRequest(
        val toolName: String,
        val toolTitle: String,
        val description: String,
        val sessionId: String,
    )

    enum class PermissionCategory(val displayName: String) {
        PRIVACY("Privacy"),
        MEDIA("Media"),
        SYSTEM("System"),
        // T330: privileged automation CLIs (Shizuku binder / Accessibility
        // service). These run via the offload bridge as shell tools, not as
        // named LLM tool calls, so the gate happens inside the
        // NativeOffloadHandler entry point rather than ChatViewModel.
        INTEGRATIONS("Integrations"),
    }

    data class ToolPermissionInfo(
        val toolName: String,
        val displayName: String,
        val category: PermissionCategory,
        val defaultLevel: PermissionLevel,
        /**
         * Mirrors iOS `OffloadCommandInfo.showInSettings`. When false the tool
         * is registered (so the dialog/check pipeline still recognises its
         * name) but hidden from the Permissions settings page — Media + System
         * tools carry no personal data and have no reason to clutter the UI.
         */
        val showInSettings: Boolean = true,
    )

    /**
     * Registry of all tools and their permission categories. Defaults are
     * BYPASS across the board to mirror iOS — the user opted into running an
     * agent app, so background access is permitted unless they explicitly
     * downgrade an entry to ASK_ONCE / NOT_ALLOWED. Tools omitted from this
     * registry (e.g. the former `open_url` and `model_use` entries) fall
     * through to BYPASS via [getLevel]'s unknown-tool branch — no separate
     * "always permit" carve-out needed.
     */
    val toolRegistry: List<ToolPermissionInfo> = listOf(
        // Privacy — user-configurable, visible in Settings.
        ToolPermissionInfo("calendar", "Calendar", PermissionCategory.PRIVACY, PermissionLevel.BYPASS),
        ToolPermissionInfo("location", "Location", PermissionCategory.PRIVACY, PermissionLevel.BYPASS),
        ToolPermissionInfo("clipboard", "Clipboard", PermissionCategory.PRIVACY, PermissionLevel.BYPASS),
        ToolPermissionInfo("contacts", "Contacts", PermissionCategory.PRIVACY, PermissionLevel.BYPASS),
        ToolPermissionInfo("photos", "Photos", PermissionCategory.PRIVACY, PermissionLevel.BYPASS),
        // Media — no personal data, hidden from Settings.
        ToolPermissionInfo("speak", "Text-to-Speech", PermissionCategory.MEDIA, PermissionLevel.BYPASS, showInSettings = false),
        ToolPermissionInfo("media_player", "Media Player", PermissionCategory.MEDIA, PermissionLevel.BYPASS, showInSettings = false),
        ToolPermissionInfo("speech_recognition", "Speech Recognition", PermissionCategory.MEDIA, PermissionLevel.BYPASS, showInSettings = false),
        // System — no personal data, hidden from Settings.
        ToolPermissionInfo("alarm", "Alarms & Timers", PermissionCategory.SYSTEM, PermissionLevel.BYPASS, showInSettings = false),
        ToolPermissionInfo("weather", "Weather", PermissionCategory.SYSTEM, PermissionLevel.BYPASS, showInSettings = false),
        ToolPermissionInfo("notification", "Notifications", PermissionCategory.SYSTEM, PermissionLevel.BYPASS, showInSettings = false),
        ToolPermissionInfo("device_info", "Device Info", PermissionCategory.SYSTEM, PermissionLevel.BYPASS, showInSettings = false),
        // T330: integrations — opt-in by default. These tools can drive
        // other apps and read on-screen content, so the safer posture is
        // NOT_ALLOWED until the user picks otherwise even when the
        // underlying system layer (Shizuku binder / Accessibility service)
        // is already authorized.
        ToolPermissionInfo("a11y_cli", "android-a11y-cli", PermissionCategory.INTEGRATIONS, PermissionLevel.NOT_ALLOWED),
        ToolPermissionInfo("shizuku_cli", "android-shizuku-cli", PermissionCategory.INTEGRATIONS, PermissionLevel.NOT_ALLOWED),
    )

    /** Stable session-id used by NativeOffloadHandlers when calling
     *  [checkPermission] from the offload IPC thread. The shell-CLI gate
     *  (T330) lives outside ChatViewModel.executeTool, so there's no
     *  per-chat-session id available to scope ASK_ONCE grants. We use
     *  one process-lifetime grant slot instead — the user "Always Allow"
     *  upgrades naturally to BYPASS via [respondToRequest]. */
    const val OFFLOAD_GLOBAL_SESSION_ID = "offload-global"

    private lateinit var prefs: SharedPreferences

    /** Session-scoped grants for ASK_ONCE tools. Populated by the
     *  "Allow in this session" dialog response. Cleared when the
     *  session is deleted (SessionDeleter), when the tool's level changes
     *  ([setLevel] / [resetAll]), or at process death — see
     *  OFFLOAD_GLOBAL_SESSION_ID for offload-CLI-backed tools, which
     *  share one process-lifetime slot.
     *
     *  [FIX-261111-02] Concurrent: offload worker threads (several at once)
     *  read and write it, and the Settings screen clears it. A session gets
     *  an entry only when something is recorded for it, and loses the entry
     *  when its last tool is removed. */
    private val sessionGrants = java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>() // sessionId -> set of toolNames

    /** T338: session-scoped denials. Populated by the "Deny in this
     *  session" dialog response. Once a tool is in here for a given
     *  session, [checkPermission] returns false without re-prompting
     *  — prevents the agent from spamming the user with the same
     *  request after they already said no. Cleared with
     *  [clearSessionGrants]. */
    private val sessionDenials = java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>() // sessionId -> set of toolNames

    /** [FIX-261111-02] Whether [map] holds [toolName] for [sessionId], without creating an entry. */
    private fun has(map: java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>, sessionId: String, toolName: String) =
        map[sessionId]?.contains(toolName) == true

    /** [FIX-261111-02] Record [toolName] for [sessionId], atomically with [forget]. */
    private fun record(map: java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>, sessionId: String, toolName: String) {
        map.compute(sessionId) { _, set -> (set ?: java.util.concurrent.ConcurrentHashMap.newKeySet()).apply { add(toolName) } }
    }

    /** [FIX-261111-02] Drop [toolName] from every session in [map]; an emptied session's entry goes too. */
    private fun forget(map: java.util.concurrent.ConcurrentHashMap<String, MutableSet<String>>, toolName: String) {
        for (sid in map.keys) {
            map.computeIfPresent(sid) { _, set -> set.remove(toolName); if (set.isEmpty()) null else set }
        }
    }

    /** Active permission request waiting for user response. */
    private val _pendingRequest = MutableStateFlow<PermissionRequest?>(null)
    val pendingRequest: StateFlow<PermissionRequest?> = _pendingRequest.asStateFlow()

    @Volatile private var pendingContinuation: kotlin.coroutines.Continuation<Response>? = null

    /**
     * [GH #453] Longest a caller waits for the user to answer one of the
     * in-app dialogs below (the tool-permission dialog and the settings
     * gate's dialog), and, separately, for its turn when another request is
     * already showing.
     *
     * These waits had no bound, and their callers are often an offload
     * worker thread blocked in runBlocking: the offload protocol has no
     * cancel message, so a call whose dialog nobody answers - the app is in
     * the background, the dialog only renders on one screen, or a second
     * request replaced the first one's single continuation slot - kept its
     * thread forever. An agent retrying `android-notification list` without
     * Notification Access while backgrounded leaked one thread per call. Five
     * minutes leaves a person who stepped away time to come back to the
     * dialog; a timed-out call answers like a denial, but without recording a
     * session denial.
     */
    const val DECISION_TIMEOUT_MS: Long = 5 * 60_000L

    /**
     * [GH #453] One dialog of each kind at a time. Both were single-slot: a
     * second request overwrote the first one's continuation, which then never
     * resumed. Queued callers now wait (bounded by [DECISION_TIMEOUT_MS]).
     */
    private val permissionDialogTurn = Mutex()
    private val settingsGateTurn = Mutex()

    private const val TAG = "OffloadPermission"

    // ── Android system runtime permission request (for location etc.) ──────────

    /** Result of a runtime permission or settings-gate flow. */
    enum class AndroidPermissionResult { GRANTED, DENIED, TIMEOUT }

    /** Timeout for a single system permission dialog round-trip. */
    const val SYSTEM_DIALOG_TIMEOUT_MS: Long = 120_000L

    /** Timeout for the "bounce the user to a settings page" flow. */
    const val SETTINGS_GATE_TIMEOUT_MS: Long = 120_000L

    data class AndroidPermissionRequest(val permissions: List<String>)

    private val _pendingAndroidPermission = MutableStateFlow<AndroidPermissionRequest?>(null)
    val pendingAndroidPermission: StateFlow<AndroidPermissionRequest?> = _pendingAndroidPermission.asStateFlow()

    private var androidPermissionContinuation: kotlin.coroutines.Continuation<AndroidPermissionResult>? = null

    /**
     * Ask the UI layer to drive the system runtime-permission flow for the
     * given permissions. The UI is responsible for:
     *
     *  - Detecting whether the permission has already been permanently denied
     *    (so the system dialog would be a no-op). If so, responding with
     *    [AndroidPermissionResult.DENIED] so the caller can fall back to the
     *    in-app "go to settings" flow via [requestSettingsGate].
     *  - Otherwise launching the `RequestMultiplePermissions` contract and
     *    returning the result.
     *
     * The call is suspended until the UI responds or [SYSTEM_DIALOG_TIMEOUT_MS]
     * elapses.
     */
    suspend fun requestAndroidPermission(permissions: List<String>): AndroidPermissionResult {
        val timed = withTimeoutOrNull(SYSTEM_DIALOG_TIMEOUT_MS) {
            suspendCancellableCoroutine<AndroidPermissionResult> { cont ->
                androidPermissionContinuation = cont
                _pendingAndroidPermission.value = AndroidPermissionRequest(permissions)
                cont.invokeOnCancellation {
                    _pendingAndroidPermission.value = null
                    androidPermissionContinuation = null
                }
            }
        }
        if (timed == null) {
            // Timed out — clear the pending request so the UI doesn't fire a
            // stale permission dialog later.
            _pendingAndroidPermission.value = null
            androidPermissionContinuation = null
            return AndroidPermissionResult.TIMEOUT
        }
        return timed
    }

    /** Called from UI after the system permission dialog returns. */
    fun respondToAndroidPermission(result: AndroidPermissionResult) {
        _pendingAndroidPermission.value = null
        androidPermissionContinuation?.resume(result)
        androidPermissionContinuation = null
    }

    /** Overload kept for callers that only have a granted/denied bool. */
    fun respondToAndroidPermission(granted: Boolean) =
        respondToAndroidPermission(
            if (granted) AndroidPermissionResult.GRANTED else AndroidPermissionResult.DENIED
        )

    // ── In-app "go to settings" gate ───────────────────────────────────────────

    /**
     * Describes a gate we can't resolve with the standard permission dialog:
     * either the user has already permanently denied the runtime permission,
     * or the capability (e.g. Notification Access) requires a trip to a
     * system settings page.
     */
    data class SettingsGateRequest(
        /** Stable id for the gate (e.g. "POST_NOTIFICATIONS" or "notification_access"). */
        val id: String,
        /** Title shown in the in-app AlertDialog. */
        val title: String,
        /** Body shown in the in-app AlertDialog. */
        val message: String,
        /** Intent action used to open the appropriate settings page. */
        val settingsAction: String,
        /**
         * Set when the target settings page is "Application details" and the
         * Intent must include a `package:<pkg>` data URI.
         */
        val requiresPackageUri: Boolean,
        /** "Allow" button label for the in-app dialog. */
        val positiveLabel: String = "Open Settings",
        /** "Cancel" button label for the in-app dialog. */
        val negativeLabel: String = "Cancel",
    )

    /** What the UI actor decided after the dialog closed. */
    enum class SettingsGateDecision { OPEN, CANCEL }

    private val _pendingSettingsGate = MutableStateFlow<SettingsGateRequest?>(null)
    val pendingSettingsGate: StateFlow<SettingsGateRequest?> = _pendingSettingsGate.asStateFlow()

    @Volatile private var settingsGateContinuation: kotlin.coroutines.Continuation<SettingsGateDecision>? = null
    private val settingsGateLock = Any()

    /** Acquire [turn] within [DECISION_TIMEOUT_MS]; false when the wait ran out. */
    private suspend fun lockWithin(turn: Mutex): Boolean =
        withTimeoutOrNull(DECISION_TIMEOUT_MS) { turn.lock(); true } == true

    private fun timedOut(what: String) {
        runCatching {
            com.openminis.app.logging.AppLogger.warning(TAG, "[GH453] $what within ${DECISION_TIMEOUT_MS / 1000}s; answering as not granted")
        }
    }

    /**
     * Show an in-app dialog explaining why a settings trip is needed, then
     * (if the user accepts) wait up to [SETTINGS_GATE_TIMEOUT_MS] polling
     * [check] for success.
     *
     * Returns:
     *  - [AndroidPermissionResult.GRANTED] if [check] succeeds within the
     *    polling window.
     *  - [AndroidPermissionResult.DENIED] if the user cancels the dialog.
     *  - [AndroidPermissionResult.TIMEOUT] if the user accepts but doesn't
     *    complete the grant within the window.
     */
    suspend fun requestSettingsGate(
        request: SettingsGateRequest,
        check: () -> Boolean,
    ): AndroidPermissionResult {
        if (!lockWithin(settingsGateTurn)) {
            timedOut("settings gate '${request.id}': no turn")
            return AndroidPermissionResult.TIMEOUT
        }
        // Held through the settings trip below, so a queued request for the
        // same capability sees the grant instead of a second dialog.
        try {
            if (check()) return AndroidPermissionResult.GRANTED
            return settingsGateLocked(request, check)
        } finally {
            settingsGateTurn.unlock()
        }
    }

    private suspend fun settingsGateLocked(
        request: SettingsGateRequest,
        check: () -> Boolean,
    ): AndroidPermissionResult {
        val decision = withTimeoutOrNull(DECISION_TIMEOUT_MS) {
            suspendCancellableCoroutine<SettingsGateDecision> { cont ->
                synchronized(settingsGateLock) {
                    settingsGateContinuation = cont
                    _pendingSettingsGate.value = request
                }
                // [T-settings-gate-stale-dialog] Clears only its own request:
                // the next queued gate may already be showing.
                cont.invokeOnCancellation {
                    synchronized(settingsGateLock) {
                        if (_pendingSettingsGate.value === request) {
                            _pendingSettingsGate.value = null
                            settingsGateContinuation = null
                        }
                    }
                }
            }
        }
        if (decision == null) {
            timedOut("settings gate '${request.id}': not answered")
            return AndroidPermissionResult.TIMEOUT
        }
        if (decision == SettingsGateDecision.CANCEL) return AndroidPermissionResult.DENIED

        val granted = withTimeoutOrNull(SETTINGS_GATE_TIMEOUT_MS) {
            while (true) {
                if (check()) return@withTimeoutOrNull true
                delay(500L)
            }
            @Suppress("UNREACHABLE_CODE") false
        }
        return when (granted) {
            true -> AndroidPermissionResult.GRANTED
            else -> AndroidPermissionResult.TIMEOUT
        }
    }

    /**
     * [PAR-261102-03] How long a missing notification permission is waited for
     * after asking, and how often it is looked at. Long enough for a trip to
     * the system's settings page, which reports nothing back to the app.
     */
    const val NOTIF_PERMISSION_WAIT_MS: Long = 60_000L
    const val NOTIF_PERMISSION_POLL_MS: Long = 2_000L

    /** Only the grant propagation race: see [pollForGrantRace]. */
    const val GRANT_RACE_WAIT_MS: Long = 5_000L
    const val GRANT_RACE_POLL_MS: Long = 500L

    /**
     * Poll [check] every [intervalMs] for up to [timeoutMs] after a DENIED
     * result from [requestAndroidPermission]. Catches the "grant propagation
     * race" — the system dialog returned before the PackageManager fully
     * committed the grant, or the user was still mid-tap when DENIED fired —
     * and, at the default length, a grant made in system settings.
     */
    suspend fun pollForPermissionGrant(
        check: () -> Boolean,
        timeoutMs: Long = NOTIF_PERMISSION_WAIT_MS,
        intervalMs: Long = NOTIF_PERMISSION_POLL_MS,
    ): Boolean {
        val granted = withTimeoutOrNull(timeoutMs) {
            while (true) {
                if (check()) return@withTimeoutOrNull true
                delay(intervalMs)
            }
            @Suppress("UNREACHABLE_CODE") false
        }
        return granted == true
    }

    /**
     * The short poll, for a caller holding a person's action open: a microphone
     * tap or a tool call for contacts, location, photos or calendar. After a
     * real refusal they go straight to the settings gate, and the long wait
     * would show that person 60 s of nothing first.
     */
    suspend fun pollForGrantRace(check: () -> Boolean): Boolean =
        pollForPermissionGrant(check, GRANT_RACE_WAIT_MS, GRANT_RACE_POLL_MS)

    /**
     * Called from UI after the in-app "go to settings" dialog for [request]
     * closes. Returns false, and does nothing, when [request] is no longer the
     * pending gate.
     *
     * [T-settings-gate-stale-dialog] Since the 5-minute decision timeout
     * (43b53fc9d) a dialog can outlive its request. Its answer used to resume
     * whatever gate was pending by then - one the user never saw - and the
     * slot was cleared after resume(), which could wipe the continuation the
     * next queued gate had just stored. The answer is now matched by identity
     * and the slot is taken atomically before resuming.
     */
    fun respondToSettingsGate(request: SettingsGateRequest, decision: SettingsGateDecision): Boolean {
        val cont = synchronized(settingsGateLock) {
            if (_pendingSettingsGate.value !== request) return false
            _pendingSettingsGate.value = null
            settingsGateContinuation.also { settingsGateContinuation = null }
        }
        cont?.resume(decision)
        return true
    }

    /**
     * Android's `shouldShowRequestPermissionRationale` returns false in two
     * cases: (a) the app has never asked, and (b) the user permanently
     * denied. We track (a) ourselves so the UI can distinguish them.
     */
    fun hasAskedForPermission(context: Context, permission: String): Boolean {
        val p = context.getSharedPreferences("offload_permissions_asked", Context.MODE_PRIVATE)
        return p.getBoolean(permission, false)
    }

    /**
     * [PAR-261102-03] `shouldShowRequestPermissionRationale`, which needs an
     * Activity. MainActivity sets it; false with none, as the system answers
     * when there is nothing to explain.
     */
    @Volatile var rationaleProbe: ((String) -> Boolean)? = null

    fun markPermissionAsked(context: Context, permission: String) {
        context.getSharedPreferences("offload_permissions_asked", Context.MODE_PRIVATE)
            .edit().putBoolean(permission, true).apply()
    }

    fun init(context: Context) {
        prefs = context.getSharedPreferences("offload_permissions", Context.MODE_PRIVATE)
    }

    fun getLevel(toolName: String): PermissionLevel {
        val info = toolRegistry.find { it.toolName == toolName }
            ?: return PermissionLevel.BYPASS // Unknown tools are bypassed

        val stored = prefs.getString("level_$toolName", null)
        return if (stored != null) {
            try { PermissionLevel.valueOf(stored) } catch (_: Exception) { info.defaultLevel }
        } else {
            info.defaultLevel
        }
    }

    /**
     * [FIX-261111-02] A level change also drops the tool's session grants and
     * denials in every session (ref OpenMinis/OpenMinis#540): the choice the
     * user just made in Settings applies at once, instead of a stale "allowed
     * in this session" outliving a downgrade, or a stale "denied in this
     * session" outliving a reset.
     */
    fun setLevel(toolName: String, level: PermissionLevel) {
        prefs.edit().putString("level_$toolName", level.name).apply()
        forget(sessionGrants, toolName)
        forget(sessionDenials, toolName)
    }

    /** Reset every tool to its default level, and drop every session grant and denial. */
    fun resetAll() {
        val editor = prefs.edit()
        for (tool in toolRegistry) {
            editor.remove("level_${tool.toolName}")
        }
        editor.apply()
        sessionGrants.clear()
        sessionDenials.clear()
    }

    /**
     * T338: dialog response shape. Replaces the older
     * `(allowed: Boolean, alwaysAllow: Boolean)` pair, which encoded
     * "Always Allow" as a persistent BYPASS upgrade. The new model is
     * strictly session-scoped — the user goes to Settings → Permissions
     * to make a permanent change.
     *
     *   ALLOW_SESSION  — grant for the rest of this session, no more
     *                    prompts for this tool until session ends.
     *   ALLOW_ONCE     — grant just this call; next call re-prompts.
     *   DENY_SESSION   — deny + remember the deny so the agent can't
     *                    keep nagging. Cleared with the session. Only the
     *                    explicit "Deny in this session" button sends it.
     *   DENY_ONCE      — [FIX-261111-02, #540] deny just this call and
     *                    remember nothing; the next call asks again. What a
     *                    dismissed dialog (tap outside, Back) answers: a
     *                    dismissal is not a decision about the session.
     */
    enum class Response { ALLOW_SESSION, ALLOW_ONCE, DENY_SESSION, DENY_ONCE }

    /**
     * [FEAT-261111-01] Why a call was refused, as carried in the
     * PERMISSION_DENIED reply's additive `error.reason` field
     * (ref OpenMinis/OpenMinis#515). [wire] is the JSON value.
     */
    enum class DenyReason(val wire: String) {
        /** Settings → Permissions has the tool at Not Allowed. */
        LEVEL_NOT_ALLOWED("level_not_allowed"),
        /** An earlier "Deny in this session" for this session. */
        DENIED_BY_SESSION_CACHE("denied_by_session_cache"),
        /** The user refused in the dialog just shown. */
        DIALOG_DENIED("dialog_denied"),
        /** The dialog was shown but not answered within [DECISION_TIMEOUT_MS]. */
        TIMEOUT("timeout"),
        /** Another dialog held the screen for all of [DECISION_TIMEOUT_MS]. */
        NO_TURN("no_turn"),
    }

    /**
     * [FEAT-261111-01] The outcome of [checkPermissionDetailed]. [source]
     * names what decided, for the log (`bypass`, `level_not_allowed`,
     * `session_grant`, `denied_by_session_cache`, `dialog:<Response>`,
     * `timeout`, `no_turn`); [reason] is set exactly when [allowed] is false.
     */
    data class Decision(val allowed: Boolean, val source: String, val reason: DenyReason? = null) {
        companion object {
            fun allow(source: String) = Decision(true, source)
            fun deny(reason: DenyReason, source: String = reason.wire) = Decision(false, source, reason)
        }
    }

    /**
     * Check permission for a tool in the given session.
     * For ASK_ONCE, suspends until user responds via the dialog.
     * Returns true if allowed. See [checkPermissionDetailed] for the reason.
     */
    suspend fun checkPermission(toolName: String, toolTitle: String, sessionId: String): Boolean =
        checkPermissionDetailed(toolName, toolTitle, sessionId).allowed

    /**
     * [FEAT-261111-01] [checkPermission] with the reason, and the one place
     * every gate decision is logged: one INFO line per call, except BYPASS,
     * which is every call of an unrestricted tool and would only add noise.
     */
    suspend fun checkPermissionDetailed(toolName: String, toolTitle: String, sessionId: String): Decision {
        val level = getLevel(toolName)
        if (level == PermissionLevel.BYPASS) return Decision.allow("bypass")
        val decision = decide(toolName, toolTitle, sessionId, level)
        runCatching {
            com.openminis.app.logging.AppLogger.info(
                TAG,
                "decision tool=$toolName sid=${sessionId.take(8)} level=$level " +
                    "allowed=${decision.allowed} source=${decision.source}",
            )
        }
        return decision
    }

    /** Only for tests: sessions with any grant or denial entry (no empty-entry leak). */
    internal fun sessionEntryCountForTest(): Int = sessionGrants.size + sessionDenials.size

    /** Only for tests: record a grant (or a denial) as the dialog would. */
    internal fun recordForTest(sessionId: String, toolName: String, deny: Boolean = false) =
        record(if (deny) sessionDenials else sessionGrants, sessionId, toolName)

    /** Only for tests: lets a test hold the dialog turn to reach [DenyReason.NO_TURN]. */
    internal val permissionDialogTurnForTest: Mutex get() = permissionDialogTurn

    private suspend fun decide(
        toolName: String,
        toolTitle: String,
        sessionId: String,
        level: PermissionLevel,
    ): Decision {
        return when (level) {
            PermissionLevel.BYPASS -> Decision.allow("bypass")
            PermissionLevel.NOT_ALLOWED -> Decision.deny(DenyReason.LEVEL_NOT_ALLOWED)
            PermissionLevel.ASK_ONCE -> {
                // T338: a prior "Deny in this session" short-circuits
                // before any grants check or dialog so the agent can't
                // spam the user.
                if (has(sessionDenials, sessionId, toolName)) return Decision.deny(DenyReason.DENIED_BY_SESSION_CACHE)
                if (has(sessionGrants, sessionId, toolName)) return Decision.allow("session_grant")

                // Show dialog and wait for response.
                val info = toolRegistry.find { it.toolName == toolName }
                if (!lockWithin(permissionDialogTurn)) {
                    timedOut("permission dialog for '$toolName': no turn")
                    return Decision.deny(DenyReason.NO_TURN)
                }
                // The answer is recorded before the turn is released, so a queued
                // call for the same tool sees it instead of showing a second dialog.
                try {
                    // A dialog answered while this call queued may already have decided for it.
                    if (has(sessionDenials, sessionId, toolName)) return Decision.deny(DenyReason.DENIED_BY_SESSION_CACHE)
                    if (has(sessionGrants, sessionId, toolName)) return Decision.allow("session_grant")
                    val response = withTimeoutOrNull(DECISION_TIMEOUT_MS) {
                        suspendCancellableCoroutine<Response> { cont ->
                            pendingContinuation = cont
                            _pendingRequest.value = PermissionRequest(
                                toolName = toolName,
                                toolTitle = toolTitle,
                                description = "Allow ${info?.displayName ?: toolName} access?",
                                sessionId = sessionId,
                            )
                            cont.invokeOnCancellation {
                                _pendingRequest.value = null
                                pendingContinuation = null
                            }
                        }
                    }
                    when (response) {
                        null -> {
                            timedOut("permission dialog for '$toolName': not answered")
                            Decision.deny(DenyReason.TIMEOUT)
                        }
                        Response.ALLOW_SESSION -> {
                            record(sessionGrants, sessionId, toolName)
                            Decision.allow("dialog:$response")
                        }
                        // no caching; next call re-prompts
                        Response.ALLOW_ONCE -> Decision.allow("dialog:$response")
                        Response.DENY_SESSION -> {
                            record(sessionDenials, sessionId, toolName)
                            Decision.deny(DenyReason.DIALOG_DENIED, "dialog:$response")
                        }
                        // Nothing recorded: the next call shows the dialog again.
                        Response.DENY_ONCE -> Decision.deny(DenyReason.DIALOG_DENIED, "dialog:$response")
                    }
                } finally {
                    permissionDialogTurn.unlock()
                }
            }
        }
    }

    /** Called from UI when user responds to the permission dialog. */
    fun respondToRequest(response: Response) {
        _pendingRequest.value = null
        pendingContinuation?.resume(response)
        pendingContinuation = null
    }

    /**
     * Clear session grants AND denials. [FIX-261111-02] Called by
     * SessionDeleter.deleteTree for every deleted session. Not on view-model
     * release: that is not the end of the session.
     */
    fun clearSessionGrants(sessionId: String) {
        sessionGrants.remove(sessionId)
        sessionDenials.remove(sessionId)
    }
}
