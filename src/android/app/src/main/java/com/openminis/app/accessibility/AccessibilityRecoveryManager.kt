package com.openminis.app.accessibility

import android.content.Context
import android.os.SystemClock
import android.provider.Settings
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import com.openminis.app.logging.AppLogger
import com.openminis.app.offload.ShizukuManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.Continuation
import kotlin.coroutines.resume

/**
 * [T-android-a11y-force-stop-recovery] Detects a revoked accessibility grant
 * and offers to repair it.
 *
 * ## Why this exists
 *
 * `adb shell am force-stop` — and the equivalent "force stop" button in system
 * Settings, plus the aggressive "clear" action on several OEM ROMs — makes the
 * framework REMOVE our component from `Settings.Secure`
 * .ENABLED_ACCESSIBILITY_SERVICES. Verified empirically on Pixel 4a / Android
 * 13: after a force-stop the key is emptied, `accessibility_enabled` drops to
 * 0, and it never self-heals — waiting does nothing and relaunching the app
 * does nothing. The user has to walk back into Settings → Accessibility.
 *
 * This is deliberate AOSP behaviour, not a Minis defect: the same test against
 * Google's own TalkBack, Bitwarden and AutoX reproduced it identically. With
 * two services enabled and only one force-stopped, the framework surgically
 * removes just the stopped one — i.e. it is a security decision (a
 * force-stopped app must not keep the ability to read the screen).
 *
 * Note that ordinary "swipe away from recents" does NOT do this: an
 * accessibility service pins its host process at adj=100 (bound by `system`),
 * so the process survives and the grant is untouched. Only force-stop-class
 * kills matter here.
 *
 * ## Why an app normally cannot fix this
 *
 * Writing ENABLED_ACCESSIBILITY_SERVICES requires WRITE_SECURE_SETTINGS, which
 * is not grantable to a normal app. That is why none of the apps surveyed even
 * *detect* the loss. Minis is in a better position because it already ships a
 * Shizuku client: with Shizuku authorized we can run `settings put secure`
 * with shell privilege and repair the grant in place, which was verified to
 * take effect immediately (the service rebinds without a relaunch).
 *
 * So there are two tiers:
 *  - Shizuku READY  → one-tap repair, no trip to Settings.
 *  - otherwise      → explain the situation and deep-link to Settings.
 */
object AccessibilityRecoveryManager {

    private const val TAG = "A11yRecovery"

    /**
     * How long the in-chat repair prompt waits for the user before giving up.
     * Spec'd at 60s: long enough to notice a dialog, short enough that an
     * unattended agent run is not blocked indefinitely. Exposed (not private)
     * so tests can assert the contract without reaching into internals.
     */
    const val PROMPT_TIMEOUT_MS: Long = 60_000L

    /**
     * After the user declines (or the prompt times out, or a repair fails), how
     * long tool calls fail at once instead of asking again. A turn can issue
     * dozens of a11y calls; without this each one would raise the same dialog.
     * Cleared as soon as the service connects.
     */
    const val PROMPT_COOLDOWN_MS: Long = 5 * 60_000L

    /** A listed service that is not connected may just be binding; give it this long. */
    private const val BIND_GRACE_MS: Long = 3_000L

    /**
     * After a Shizuku write, how long to wait for the framework to actually
     * rebind the service. The write returns before `onServiceConnected` runs,
     * so a naive "did it work" check immediately after would report false.
     */
    private const val REBIND_TIMEOUT_MS: Long = 5_000L
    private const val REBIND_POLL_MS: Long = 250L

    /**
     * Debounce for [isGrantRevoked]'s Settings.Secure read. The check sits on
     * the a11y tool-invocation path, which a single agent turn can hit dozens
     * of times in a row, and each call is a ContentProvider round-trip. A
     * short TTL keeps the common case (grant intact) essentially free while
     * still noticing a revocation within a quarter second.
     *
     * Deliberately NOT a long-lived cache: a stale "grant is fine" answer
     * would suppress the very prompt this class exists to raise.
     */
    private const val CHECK_CACHE_TTL_MS: Long = 250L

    @Volatile private var cachedRevoked: Boolean? = null
    @Volatile private var cachedAtMs: Long = 0L

    /** What the user chose in the repair prompt. */
    enum class Decision { REPAIR, OPEN_SETTINGS, CANCEL }

    /**
     * A pending repair prompt. Collected by MainActivity, which renders it as
     * an AlertDialog and calls [respond].
     *
     * @param shizukuAvailable when true the dialog offers in-place repair;
     *   when false it can only offer a trip to Settings.
     * @param stuck the service is listed but not running, as opposed to gone
     *   from the list.
     */
    data class RepairPrompt(
        val shizukuAvailable: Boolean,
        val stuck: Boolean = false,
    )

    private val _pendingPrompt = MutableStateFlow<RepairPrompt?>(null)
    val pendingPrompt: StateFlow<RepairPrompt?> = _pendingPrompt.asStateFlow()

    private var continuation: Continuation<Decision>? = null

    /**
     * One prompt at a time. [continuation] holds a single waiter, so a second
     * concurrent call must wait its turn rather than replace the first one's.
     */
    private val promptLock = Mutex()
    private val restartLock = Mutex()
    @Volatile private var promptCooldownUntilMs: Long = 0L

    /**
     * Observable "the grant is currently missing" flag for Settings UI, so the
     * repair row can appear without the screen polling Settings.Secure itself.
     * Refreshed by [refreshRevokedState], which Settings calls on entry /
     * resume.
     */
    private val _revoked = MutableStateFlow(false)
    val revoked: StateFlow<Boolean> = _revoked.asStateFlow()

    /** The `pkg/cls` string the framework expects in ENABLED_ACCESSIBILITY_SERVICES. */
    private fun componentId(context: Context): String =
        "${context.packageName}/${MinisAccessibilityService::class.java.name}"

    private const val PREFS = "a11y_recovery"
    private const val KEY_EVER_GRANTED = "ever_granted"
    private const val KEY_LOSS_KIND = "last_loss_kind"
    private const val KEY_LOSS_AT_MS = "last_loss_at_ms"

    private const val KEY_USER_DISABLED = "user_disabled"

    /**
     * True when the user switched the service off themselves. Minis then stops
     * offering to repair it: the service stays off until they turn it back on,
     * and [MinisAccessibilityService.onServiceConnected] clears this when they
     * do, by whichever route.
     */
    fun isUserDisabled(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_USER_DISABLED, false)

    fun setUserDisabled(context: Context, disabled: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_USER_DISABLED, disabled)
            .apply()
    }

    /** The most recent loss the startup check found. */
    data class LossRecord(val loss: A11yLoss, val atMs: Long)

    fun recordLoss(context: Context, loss: A11yLoss) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_LOSS_KIND, loss.name)
            .putLong(KEY_LOSS_AT_MS, System.currentTimeMillis())
            .apply()
    }

    fun lastLoss(context: Context): LossRecord? {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return parseLoss(p.getString(KEY_LOSS_KIND, null), p.getLong(KEY_LOSS_AT_MS, 0L))
    }

    /** Null for an unset or unknown kind: a value from a newer build is not a record. */
    internal fun parseLoss(kind: String?, atMs: Long): LossRecord? =
        A11yLoss.entries.firstOrNull { it.name == kind }?.let { LossRecord(it, atMs) }

    /**
     * True once the user has enabled the service at least once on this install.
     *
     * Needed to tell "revoked" apart from "never set up". Both look identical
     * in Settings.Secure — our component simply isn't listed — but only the
     * first is a fault worth surfacing a repair affordance for. Without this a
     * fresh install would greet the user with a "permission was revoked" banner
     * for a permission they had never granted.
     *
     * Latched by [markGranted], which the service calls on connect.
     */
    fun hasEverBeenGranted(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_EVER_GRANTED, false)

    /**
     * Latch that the grant has existed. Called from
     * [MinisAccessibilityService.onServiceConnected] — the one moment we know
     * for certain the user granted it, whichever route they took (Settings
     * toggle, Shizuku repair, or a restore).
     */
    fun markGranted(context: Context) {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!p.getBoolean(KEY_EVER_GRANTED, false)) {
            p.edit().putBoolean(KEY_EVER_GRANTED, true).apply()
            AppLogger.info(TAG, "grant latched (first successful connect)")
        }
        clearPromptCooldown()
        if (isUserDisabled(context)) setUserDisabled(context, false)
    }

    /**
     * True when our component is absent from ENABLED_ACCESSIBILITY_SERVICES,
     * i.e. the grant itself is gone and only a Settings write can restore it.
     *
     * This asks Settings.Secure rather than checking
     * `MinisAccessibilityService.getInstance() != null`, because the two mean
     * different things and only one of them is repairable:
     *  - instance == null but grant present → the service is mid-(re)bind, or
     *    the framework is not running it. Writing the same value back changes
     *    nothing; [restartNow] handles this case.
     *  - grant absent → the framework has forgotten us entirely. This is the
     *    force-stop case, and it takes adding the entry back.
     *
     * Matching is case-insensitive and also accepts the abbreviated
     * `pkg/.Class` form, because the framework normalizes entries it rewrites
     * (observed: TalkBack's entry came back as `pkg/.TalkBackService` after we
     * wrote the fully-qualified form).
     */
    fun isGrantRevoked(context: Context): Boolean {
        val now = System.currentTimeMillis()
        cachedRevoked?.let { if (now - cachedAtMs < CHECK_CACHE_TTL_MS) return it }

        val revoked = try {
            val enabled = Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
            isRevokedIn(
                enabledValue = enabled,
                pkg = context.packageName,
                serviceClass = MinisAccessibilityService::class.java.name,
            )
        } catch (t: Throwable) {
            // A read failure is not evidence of revocation — do not prompt on it.
            AppLogger.warning(TAG, "isGrantRevoked read failed: ${t.message}")
            false
        }

        cachedRevoked = revoked
        cachedAtMs = now
        return revoked
    }

    /**
     * Pure entry-matching half of [isGrantRevoked], split out so the parsing
     * rules can be exercised on the JVM without a Context.
     *
     * Returns true when [enabledValue] — the raw colon-separated
     * ENABLED_ACCESSIBILITY_SERVICES string — does not contain our component.
     *
     * Accepts both the fully-qualified `pkg/pkg.Class` form we write and the
     * abbreviated `pkg/.Class` form the framework may normalize to. Observed on
     * Pixel 4a / Android 13: after writing TalkBack's fully-qualified name the
     * framework rewrote the value as `…talkback/.TalkBackService`. Matching only
     * the long form would then read as "revoked" while the grant was healthy,
     * producing a repair prompt in a loop.
     */
    fun isRevokedIn(enabledValue: String?, pkg: String, serviceClass: String): Boolean {
        if (enabledValue.isNullOrBlank()) return true
        val fq = "$pkg/$serviceClass"
        val short = "$pkg/.${serviceClass.removePrefix("$pkg.")}"
        return enabledValue.split(':').none { entry ->
            val e = entry.trim()
            e.equals(fq, ignoreCase = true) || e.equals(short, ignoreCase = true)
        }
    }

    /**
     * Result of reading ENABLED_ACCESSIBILITY_SERVICES. A null [Value.raw] is a
     * real answer (the key is unset, so no service is enabled); [Failed] means
     * the list is unknown. Only the first may be used to rebuild the list.
     */
    sealed interface EnabledRead {
        data class Value(val raw: String?) : EnabledRead
        data object Failed : EnabledRead
    }

    /** Runs [read], turning any failure into [EnabledRead.Failed]. */
    internal inline fun readEnabledServices(read: () -> String?): EnabledRead = try {
        EnabledRead.Value(read())
    } catch (t: Throwable) {
        AppLogger.warning(TAG, "enabled service list read failed: ${t.javaClass.simpleName}")
        EnabledRead.Failed
    }

    /** [raw] with [target] appended; every entry already there is kept, in order. */
    internal fun mergedEnabledList(raw: String?, target: String): String =
        ((raw ?: "").split(':').map { it.trim() }.filter { it.isNotEmpty() } + target)
            .distinct()
            .joinToString(":")

    /**
     * True when our component is in ENABLED_ACCESSIBILITY_SERVICES, in either
     * the fully-qualified or the abbreviated form. A fresh read, for UI that
     * must not lag behind a change; a failed read counts as not listed.
     */
    fun isListed(context: Context): Boolean = readListed(context) == true

    /** Like [isListed], with null for a failed read. */
    fun readListed(context: Context): Boolean? {
        val read = readEnabledServices {
            Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
        }
        return (read as? EnabledRead.Value)?.let {
            !isRevokedIn(
                enabledValue = it.raw,
                pkg = context.packageName,
                serviceClass = MinisAccessibilityService::class.java.name,
            )
        }
    }

    /** Drop the debounce so the next [isGrantRevoked] re-reads Settings. */
    fun invalidateCache() {
        cachedRevoked = null
        cachedAtMs = 0L
    }

    /** Re-read the grant and publish it to [revoked] for Settings UI. */
    fun refreshRevokedState(context: Context) {
        invalidateCache()
        _revoked.value = isGrantRevoked(context)
    }

    /**
     * Repair the grant with Shizuku shell privilege.
     *
     * Appends our component to the existing ENABLED_ACCESSIBILITY_SERVICES
     * value rather than overwriting it — a blind overwrite would disable every
     * OTHER accessibility service the user relies on (TalkBack, a password
     * manager's autofill, an OEM gesture tool). Then sets
     * `accessibility_enabled=1`, which force-stop also clears and without
     * which the framework ignores the service list entirely.
     *
     * Runs `settings put secure` through [ShizukuManager.runProcess] — the
     * same privileged path `android-shizuku-cli settings set` uses, so there
     * is one implementation of the write.
     *
     * Main-safe: the Settings UI calls this from its composition scope, and
     * each `runProcess` blocks its thread for as long as the shell command
     * runs (up to its 5 s timeout).
     *
     * @return true once the service has actually rebound.
     */
    suspend fun repairWithShizuku(context: Context): Boolean = withContext(Dispatchers.IO) {
        repairWithShizukuBlocking(context)
    }

    private suspend fun repairWithShizukuBlocking(context: Context): Boolean {
        if (!ShizukuManager.isReady()) {
            AppLogger.info(TAG, "repair skipped: Shizuku not ready")
            return false
        }
        val target = componentId(context)

        val current = readEnabledServices {
            Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
        }
        val merged = when (current) {
            is EnabledRead.Value -> mergedEnabledList(current.raw, target)
            // The write below replaces the whole list, so an unknown list must
            // never reach it: it would disable every other enabled service.
            EnabledRead.Failed -> {
                AppLogger.warning(TAG, "repair aborted: could not read the enabled service list")
                return false
            }
        }

        val r1 = ShizukuManager.runProcess(
            arrayOf("settings", "put", "secure", Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, merged)
        )
        if (r1.exitCode != 0) {
            // Exit code only: the output can echo the list, which names other apps.
            AppLogger.warning(TAG, "repair failed writing service list: exit=${r1.exitCode}")
            return false
        }
        val r2 = ShizukuManager.runProcess(
            arrayOf("settings", "put", "secure", Settings.Secure.ACCESSIBILITY_ENABLED, "1")
        )
        if (r2.exitCode != 0) {
            AppLogger.warning(TAG, "repair failed writing accessibility_enabled: exit=${r2.exitCode}")
            return false
        }

        // The write is async from the framework's perspective; wait for the
        // real signal (our service instance appearing) rather than assuming.
        val bound = withTimeoutOrNull(REBIND_TIMEOUT_MS) {
            while (MinisAccessibilityService.getInstance() == null) delay(REBIND_POLL_MS)
            true
        } == true

        invalidateCache()
        _revoked.value = isGrantRevoked(context)
        AppLogger.info(TAG, "repair via Shizuku wrote grant; rebound=$bound")
        // Report on the write succeeding: on a slow device the rebind can land
        // just after our window, and the grant itself is what we were asked to
        // restore. `bound` is logged for diagnosis.
        return true
    }

    /**
     * Show the repair prompt and wait for a decision, for at most
     * [PROMPT_TIMEOUT_MS].
     *
     * Times out to [Decision.CANCEL] so an unattended run (screen off, user
     * away, or the dialog dismissed by something else) degrades to the normal
     * "service not running" error instead of hanging the agent loop. The
     * pending prompt is always cleared, including on coroutine cancellation,
     * so a stale dialog can never outlive its caller.
     */
    internal suspend fun awaitDecision(prompt: RepairPrompt): Decision {
        val decision = withTimeoutOrNull(PROMPT_TIMEOUT_MS) {
            suspendCancellableCoroutine<Decision> { cont ->
                continuation = cont
                _pendingPrompt.value = prompt
                cont.invokeOnCancellation {
                    _pendingPrompt.value = null
                    continuation = null
                }
            }
        }
        if (decision == null) {
            // Timed out: clearing the state is what closes the dialog, because
            // MainActivity's collector dismisses it when the state goes null.
            _pendingPrompt.value = null
            continuation = null
            AppLogger.info(TAG, "repair prompt timed out after ${PROMPT_TIMEOUT_MS}ms — treating as cancel")
        }
        return decision ?: Decision.CANCEL
    }

    /** Called by the UI once the dialog closes. Safe to call spuriously. */
    fun respond(decision: Decision) {
        _pendingPrompt.value = null
        val c = continuation
        continuation = null
        c?.resume(decision)
    }

    /** True once the service connects, false if [timeoutMs] passes first. */
    internal suspend fun awaitConnected(timeoutMs: Long): Boolean =
        withTimeoutOrNull(timeoutMs) {
            AccessibilityStateMonitor.state.first { it == A11yServiceState.ON }
        } != null

    /** The enabled list through Shizuku's shell. Blocking: call off the main thread. */
    private fun shizukuListAccess(context: Context) = object : EnabledListAccess {
        override fun read(): EnabledRead = readEnabledServices {
            Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
        }

        override fun write(list: String): Boolean {
            val key = Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            val listWrite =
                if (list.isEmpty()) arrayOf("settings", "delete", "secure", key)
                else arrayOf("settings", "put", "secure", key, list)
            val master = if (list.isEmpty()) "0" else "1"
            val wrote = ShizukuManager.runProcess(listWrite).exitCode == 0 &&
                ShizukuManager.runProcess(
                    arrayOf("settings", "put", "secure", Settings.Secure.ACCESSIBILITY_ENABLED, master),
                ).exitCode == 0
            AppLogger.info(TAG, "shizuku write: entries=${list.split(':').count { it.isNotBlank() }} ok=$wrote")
            return wrote
        }
    }

    /** How a repair can reach the setting right now. Screens word themselves after this. */
    enum class RepairRoute { DIRECT, SHIZUKU, MANUAL }

    internal fun repairRouteFor(canWriteDirectly: Boolean, shizukuReady: Boolean): RepairRoute = when {
        canWriteDirectly -> RepairRoute.DIRECT
        shizukuReady -> RepairRoute.SHIZUKU
        else -> RepairRoute.MANUAL
    }

    /** Our own permission when the user allowed it, otherwise Shizuku, otherwise nothing. */
    private fun privilegedAccess(context: Context): EnabledListAccess? = when {
        AccessibilityKeepOnline.canWriteDirectly(context) ->
            AccessibilityKeepOnline.directAccess(context)
        ShizukuManager.isReady() -> shizukuListAccess(context)
        else -> null
    }

    /**
     * Get the service running: adds our entry if it is missing, or takes it out
     * and puts it back if it is listed but not running. Main-safe.
     *
     * One at a time, and a no-op once the service is connected: a second run
     * would unbind a service the first one just got working.
     *
     * @return true once the service has connected.
     */
    suspend fun restartNow(context: Context): Boolean = withContext(Dispatchers.IO) {
        restartLock.withLock {
            if (MinisAccessibilityService.getInstance() != null) return@withLock true
            val access = privilegedAccess(context)
            if (access == null) {
                AppLogger.info(TAG, "restart skipped: no privileged route")
                return@withLock false
            }
            val restarted = AccessibilityStateMonitor.duringOwnWrite {
                EnabledListRewriter.restart(
                    access = access,
                    pkg = context.packageName,
                    serviceClass = MinisAccessibilityService::class.java.name,
                    awaitConnected = ::awaitConnected,
                )
            }
            AppLogger.info(TAG, "restart finished; connected=$restarted")
            invalidateCache()
            restarted
        }
    }

    /** Restore a removed grant by the best route available. Main-safe. */
    suspend fun repairNow(context: Context): Boolean =
        if (AccessibilityKeepOnline.canWriteDirectly(context)) restartNow(context)
        else repairWithShizuku(context)

    /** Outcome of [serializedPrompt]. */
    internal sealed interface PromptResult {
        /** The grant came back while this call waited for its turn. */
        data object NotNeeded : PromptResult

        /** Nobody can answer right now, so no prompt was raised. */
        data object Skipped : PromptResult
        data class Answered(val decision: Decision) : PromptResult
    }

    /**
     * Whether raising a prompt can be answered at all. Without a visible app or
     * a mounted dialog host the call would only burn [PROMPT_TIMEOUT_MS], once
     * per tool call, on a run nobody is watching.
     */
    internal fun shouldPrompt(
        foreground: Boolean,
        hostAttached: Boolean,
        nowMs: Long,
        cooldownUntilMs: Long,
    ): Boolean = foreground && hostAttached && nowMs >= cooldownUntilMs

    internal suspend fun serializedPrompt(
        prompt: RepairPrompt,
        stillNeeded: () -> Boolean,
        foreground: () -> Boolean,
        nowMs: () -> Long,
    ): PromptResult = promptLock.withLock {
        if (!stillNeeded()) return@withLock PromptResult.NotNeeded
        val allowed = shouldPrompt(
            foreground = foreground(),
            hostAttached = _pendingPrompt.subscriptionCount.value > 0,
            nowMs = nowMs(),
            cooldownUntilMs = promptCooldownUntilMs,
        )
        if (!allowed) return@withLock PromptResult.Skipped
        val decision = awaitDecision(prompt)
        if (decision != Decision.REPAIR) startPromptCooldown(nowMs())
        PromptResult.Answered(decision)
    }

    internal fun startPromptCooldown(nowMs: Long) {
        promptCooldownUntilMs = nowMs + PROMPT_COOLDOWN_MS
    }

    internal fun clearPromptCooldown() {
        promptCooldownUntilMs = 0L
    }

    /** Whether a tool call may use the service, and if not, why. */
    enum class GrantCheck {
        USABLE,

        /** Never enabled on this install: nothing was lost, so nothing to repair. */
        NEVER_ENABLED,

        /** It was enabled once and the grant is gone. */
        REVOKED,

        /** The user switched it off themselves. Not a fault, so no repair is offered. */
        USER_DISABLED,

        /** Listed, but Android is not running it. */
        STUCK,

        /** The repair was written, and the service has not connected yet. */
        REPAIR_PENDING,
    }

    /**
     * The message a failed tool call hands back to the Agent. A flagged install
     * comes before every "enable it" case, which would send the user to a
     * greyed-out toggle.
     */
    fun failureMessage(check: GrantCheck, restricted: Boolean): String = when {
        check == GrantCheck.STUCK ->
            "The accessibility service is enabled, but Android is not running it. " +
                "Turn Minis off and on again under Settings → Accessibility. With " +
                "Shizuku, Settings → Permissions → System Permissions can restart it. " +
                "Some phones also need autostart allowed and no battery restriction."
        check == GrantCheck.REPAIR_PENDING ->
            "Accessibility permission was restored, but the service has not " +
                "connected yet. Try again in a few seconds."
        restricted ->
            "Android is blocking the accessibility toggle for this install " +
                "(\"Restricted setting\" — applies to apps installed from a " +
                "downloaded APK). Allow it from Android's prompt, or find \"Allow " +
                "restricted settings\" on the app info page (it may be under the ⋮ " +
                "menu), then enable Minis under Settings → Accessibility. " +
                "Settings → Permissions → System Permissions has a one-tap fix " +
                "when Shizuku is available."
        check == GrantCheck.NEVER_ENABLED ->
            "The accessibility service has not been enabled yet. Enable Minis " +
                "under Settings → Accessibility."
        check == GrantCheck.USER_DISABLED ->
            "Accessibility for Minis was turned off in system Settings. Minis " +
                "leaves that choice alone; turn it back on under Settings → " +
                "Accessibility to use this command."
        else ->
            "Accessibility permission was revoked (this happens after a force-stop). " +
                "Re-enable Minis under Settings → Accessibility, or use Settings → " +
                "Permissions → Integrations to repair it with Shizuku."
    }

    /**
     * Entry point for the a11y tool path: if the service is unusable, offer to
     * fix it, wait for the outcome, and report whether the caller may proceed.
     *
     * A user who never enabled the service gets no prompt: the prompt explains
     * a loss that did not happen, and "Repair" would turn on a screen-control
     * grant they were never asked about.
     */
    suspend fun ensureGrantOrPrompt(context: Context): GrantCheck {
        if (!isGrantRevoked(context)) {
            return if (MinisAccessibilityService.getInstance() != null) GrantCheck.USABLE
            else ensureStuckResolved(context)
        }
        if (!hasEverBeenGranted(context)) return GrantCheck.NEVER_ENABLED
        if (isUserDisabled(context)) return GrantCheck.USER_DISABLED
        // The switch is the user's standing answer, so no prompt. If this
        // fails, the prompt below is still the way out.
        if (AccessibilityKeepOnline.autoRepair(context)) return GrantCheck.USABLE

        val shizuku = ShizukuManager.isReady()
        _revoked.value = true

        val result = serializedPrompt(
            prompt = RepairPrompt(shizukuAvailable = shizuku),
            stillNeeded = {
                invalidateCache()
                isGrantRevoked(context)
            },
            foreground = ::appInForeground,
            nowMs = SystemClock::elapsedRealtime,
        )
        AppLogger.info(TAG, "grant revoked (shizukuReady=$shizuku): $result")
        return when (result) {
            PromptResult.NotNeeded -> GrantCheck.USABLE
            PromptResult.Skipped -> GrantCheck.REVOKED
            is PromptResult.Answered -> when (result.decision) {
                Decision.REPAIR -> when {
                    !repairWithShizuku(context) -> {
                        startPromptCooldown(SystemClock.elapsedRealtime())
                        GrantCheck.REVOKED
                    }
                    MinisAccessibilityService.getInstance() != null -> GrantCheck.USABLE
                    else -> GrantCheck.REPAIR_PENDING
                }
                // The user was sent to Settings; they may or may not finish.
                // Don't block the turn waiting — report unusable and let them
                // retry.
                Decision.OPEN_SETTINGS -> GrantCheck.REVOKED
                Decision.CANCEL -> GrantCheck.REVOKED
            }
        }
    }

    /**
     * The user asked for a repair (the failure notification), so a recent
     * "not now" does not stand in the way.
     */
    suspend fun promptFromUser(context: Context) {
        clearPromptCooldown()
        val check = ensureGrantOrPrompt(context)
        AppLogger.info(TAG, "repair requested by the user: $check")
    }

    private suspend fun ensureStuckResolved(context: Context): GrantCheck {
        if (awaitConnected(BIND_GRACE_MS)) return GrantCheck.USABLE
        if (AccessibilityKeepOnline.autoRepair(context)) return GrantCheck.USABLE
        if (!ShizukuManager.isReady()) return GrantCheck.STUCK
        val result = serializedPrompt(
            prompt = RepairPrompt(shizukuAvailable = true, stuck = true),
            stillNeeded = { MinisAccessibilityService.getInstance() == null },
            foreground = ::appInForeground,
            nowMs = SystemClock::elapsedRealtime,
        )
        AppLogger.info(TAG, "service stuck: $result")
        return when (result) {
            PromptResult.NotNeeded -> GrantCheck.USABLE
            PromptResult.Skipped -> GrantCheck.STUCK
            is PromptResult.Answered -> when {
                result.decision != Decision.REPAIR -> GrantCheck.STUCK
                restartNow(context) -> GrantCheck.USABLE
                else -> {
                    startPromptCooldown(SystemClock.elapsedRealtime())
                    GrantCheck.STUCK
                }
            }
        }
    }

    private fun appInForeground(): Boolean =
        ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
}
