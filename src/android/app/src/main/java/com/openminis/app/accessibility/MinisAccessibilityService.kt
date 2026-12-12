package com.openminis.app.accessibility

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.Path
import android.hardware.HardwareBuffer
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import androidx.annotation.RequiresApi
import com.openminis.app.logging.AppLogger
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * MinisAccessibilityService — host-side AccessibilityService backing the
 * `android-a11y-cli` offload command. The user must enable it manually
 * under Settings → Accessibility; we never start it programmatically.
 */
class MinisAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "MinisA11y"
        const val SERVICE_ID = "com.openminis.app/.accessibility.MinisAccessibilityService"
        private const val EVENT_RING_CAP = 1024

        @Volatile
        private var _instance: MinisAccessibilityService? = null

        fun getInstance(): MinisAccessibilityService? = _instance
    }

    data class RecordedEvent(
        val type: String,
        val packageName: String?,
        val className: String?,
        val text: String?,
        val timestamp: Long,
    )

    private val eventRing = ConcurrentLinkedQueue<RecordedEvent>()
    private val eventListeners = CopyOnWriteArrayList<(RecordedEvent) -> Unit>()

    val nodeRegistry: NodeRegistry = NodeRegistry()

    override fun onCreate() {
        super.onCreate()
        AppLogger.info(TAG, "service created")
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        // Published here, not in onCreate: until now the framework has not
        // bound us, so window and gesture calls would silently do nothing.
        _instance = this
        AccessibilityStateMonitor.onConnected()
        // [T-android-a11y-miui-service-failure] Breadcrumb on (re)bind. On OEM
        // ROMs (MIUI etc.) the system kills + rebinds this service repeatedly,
        // surfacing "此服务出现故障"; a connect log lets us correlate a degraded
        // window in stall/diag logs with a kill/rebind. No self-restart logic —
        // remediation is the user whitelisting autostart + battery (see
        // Settings > Background & notifications).
        AppLogger.info(TAG, "service connected (manufacturer=${android.os.Build.MANUFACTURER})")
        // [T-android-a11y-force-stop-recovery] Latch that the grant existed, so
        // a later absence can be recognized as a revocation rather than a
        // never-configured service. This is the one callback that only fires
        // when the user has genuinely granted it.
        try {
            AccessibilityRecoveryManager.markGranted(this)
            AccessibilityRecoveryManager.refreshRevokedState(this)
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "markGranted failed: ${t.message}")
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val rec = RecordedEvent(
            type = AccessibilityEvent.eventTypeToString(event.eventType),
            packageName = event.packageName?.toString(),
            className = event.className?.toString(),
            text = event.text?.joinToString(" ") { it?.toString() ?: "" }?.takeIf { it.isNotBlank() },
            timestamp = System.currentTimeMillis(),
        )
        eventRing.offer(rec)
        while (eventRing.size > EVENT_RING_CAP) eventRing.poll()
        for (listener in eventListeners) {
            try { listener(rec) } catch (_: Throwable) {}
        }
    }

    override fun onInterrupt() {
        AppLogger.info(TAG, "service interrupted")
    }

    override fun onUnbind(intent: Intent?): Boolean {
        AppLogger.info(TAG, "service unbound")
        detach()
        return super.onUnbind(intent)
    }

    private fun detach() {
        if (_instance === this) {
            _instance = null
            AccessibilityStateMonitor.onDisconnected()
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        detach()
        eventRing.clear()
        nodeRegistry.clear()
        eventListeners.clear()
        AppLogger.info(TAG, "service destroyed")
    }

    fun snapshotEvents(): List<RecordedEvent> = eventRing.toList()

    fun addEventListener(listener: (RecordedEvent) -> Unit) {
        eventListeners.add(listener)
    }

    fun removeEventListener(listener: (RecordedEvent) -> Unit) {
        eventListeners.remove(listener)
    }

    fun rootNodes(): List<AccessibilityNodeInfo> {
        val out = ArrayList<AccessibilityNodeInfo>()
        try {
            for (w in windows ?: emptyList()) {
                w.root?.let { out.add(it) }
            }
        } catch (_: Throwable) {}
        if (out.isEmpty()) {
            try { rootInActiveWindow?.let { out.add(it) } } catch (_: Throwable) {}
        }
        return out
    }

    // ── [FEAT-261111-04] per-display access (`--display`, API 30+) ─────────
    //
    // Each takes `displayId: Int?`; null runs the original no-argument code
    // unchanged. A non-null id is only passed after A11yDisplay.select has
    // checked the API level and that the display is reported.

    /** Windows per display, as accessibility reports them; empty below API 30. */
    fun windowsByDisplay(): Map<Int, List<android.view.accessibility.AccessibilityWindowInfo>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyMap()
        return try {
            val all = windowsOnAllDisplays
            val out = LinkedHashMap<Int, List<android.view.accessibility.AccessibilityWindowInfo>>()
            for (i in 0 until all.size()) out[all.keyAt(i)] = all.valueAt(i)
            out
        } catch (_: Throwable) { emptyMap() }
    }

    private fun windowsOn(displayId: Int) = windowsByDisplay()[displayId].orEmpty()

    fun rootNodes(displayId: Int?): List<AccessibilityNodeInfo> {
        if (displayId == null) return rootNodes()
        val out = ArrayList<AccessibilityNodeInfo>()
        try { for (w in windowsOn(displayId)) w.root?.let { out.add(it) } } catch (_: Throwable) {}
        return out
    }

    fun windowInfos(displayId: Int?): List<Map<String, Any?>> {
        if (displayId == null) return windowInfos()
        val out = ArrayList<Map<String, Any?>>()
        try { for (w in windowsOn(displayId)) out.add(windowInfo(w)) } catch (_: Throwable) {}
        return out
    }

    /**
     * Package / root class of the focused window on [displayId] (else the
     * active one, else its first application window): that display's
     * counterpart of rootInActiveWindow, which is default-display only.
     */
    fun foregroundPackage(displayId: Int?): Pair<String?, String?> {
        if (displayId == null) return foregroundPackage()
        return try {
            val ws = windowsOn(displayId)
            val w = ws.firstOrNull { it.isFocused } ?: ws.firstOrNull { it.isActive }
                ?: ws.firstOrNull { it.type == android.view.accessibility.AccessibilityWindowInfo.TYPE_APPLICATION }
            val r = w?.root
            (r?.packageName?.toString()) to (r?.className?.toString())
        } catch (_: Throwable) { null to null }
    }

    private fun windowInfo(w: android.view.accessibility.AccessibilityWindowInfo): Map<String, Any?> {
        val m = linkedMapOf<String, Any?>(
            "windowId" to w.id,
            "type" to when (w.type) {
                android.view.accessibility.AccessibilityWindowInfo.TYPE_APPLICATION -> "application"
                android.view.accessibility.AccessibilityWindowInfo.TYPE_SYSTEM -> "system"
                android.view.accessibility.AccessibilityWindowInfo.TYPE_INPUT_METHOD -> "input_method"
                android.view.accessibility.AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY -> "overlay"
                else -> "other"
            },
            "title" to (w.title?.toString() ?: ""),
            "focused" to w.isFocused,
            "active" to w.isActive,
        )
        // [FEAT-261111-04] Additive, API 30+ only (the getter does not exist below).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) m["displayId"] = w.displayId
        return m
    }

    fun windowInfos(): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        try {
            for (w in windows ?: emptyList()) {
                // [FEAT-261111-04] Same fields in the same order as before,
                // plus the additive `displayId` on API 30+.
                out.add(windowInfo(w))
            }
        } catch (_: Throwable) {}
        return out
    }

    fun foregroundPackage(): Pair<String?, String?> {
        return try {
            val r = rootInActiveWindow
            (r?.packageName?.toString()) to (r?.className?.toString())
        } catch (_: Throwable) { null to null }
    }

    /**
     * [FEAT-261111-04] [displayId] null builds exactly the old gesture; an id
     * sends it to that display (setDisplayId, API 30+).
     */
    fun dispatchSimpleGesture(
        path: Path,
        startTime: Long,
        durationMs: Long,
        // [FEAT-261119-02] A fixed 5 s reported a longer gesture as failed while it was still running.
        timeoutMs: Long = maxOf(5000L, startTime + durationMs + 2000L),
        displayId: Int? = null,
    ): Boolean {
        val stroke = GestureDescription.StrokeDescription(path, startTime, durationMs)
        val gesture = GestureDescription.Builder().addStroke(stroke).onDisplay(displayId).build()
        val done = java.util.concurrent.CountDownLatch(1)
        val ok = booleanArrayOf(false)
        val callback = object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { ok[0] = true; done.countDown() }
            override fun onCancelled(g: GestureDescription?) { ok[0] = false; done.countDown() }
        }
        Handler(Looper.getMainLooper()).post { dispatchGesture(gesture, callback, null) }
        return done.await(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS) && ok[0]
    }

    /**
     * [FEAT-261119-02] One finger through [segments] without lifting
     * (OpenMinis#582). Each segment is its own stroke: all but the last are
     * marked to be continued, and the next one is sent from the completion
     * callback with continueStroke, so the pointer stays down in between and
     * a hold really is motionless. A single segment is the plain stroke
     * [dispatchSimpleGesture] sends. False when any part is cancelled, is
     * refused, or does not finish in time.
     *
     * The platform reports a stroke as completed when its last motion event
     * is sent, and a motionless stroke that will be continued has only its
     * DOWN: it "completes" at once (seen on a Pixel 6, Android 16 - a
     * 1500 ms hold returned in a few ms). So the time each segment is owed
     * is kept here: the next one is sent only after the rest of it passed,
     * with the finger still down.
     */
    internal fun dispatchSegments(segments: List<com.openminis.app.sandbox.offload.A11yGesture.Segment>, displayId: Int? = null): Boolean {
        if (segments.isEmpty()) return false
        val done = java.util.concurrent.CountDownLatch(1)
        val ok = booleanArrayOf(false)
        val main = Handler(Looper.getMainLooper())
        fun send(index: Int, previous: GestureDescription.StrokeDescription?) {
            try {
                val segment = segments[index]
                val first = segment.points.first()
                val path = Path().apply {
                    moveTo(first.first, first.second)
                    // A hold repeats its point: a zero-length path the platform plays as a press in place.
                    if (segment.points.size == 1) lineTo(first.first, first.second)
                    for (i in 1 until segment.points.size) lineTo(segment.points[i].first, segment.points[i].second)
                }
                val more = index < segments.lastIndex
                val stroke = previous?.continueStroke(path, 0L, segment.durationMs, more)
                    ?: GestureDescription.StrokeDescription(path, 0L, segment.durationMs, more)
                val gesture = GestureDescription.Builder().addStroke(stroke).onDisplay(displayId).build()
                val sentAt = android.os.SystemClock.uptimeMillis()
                val accepted = dispatchGesture(gesture, object : GestureResultCallback() {
                    override fun onCompleted(g: GestureDescription?) {
                        if (!more) { ok[0] = true; done.countDown(); return }
                        val owed = segment.durationMs - (android.os.SystemClock.uptimeMillis() - sentAt)
                        if (owed > 0) main.postDelayed({ send(index + 1, stroke) }, owed) else send(index + 1, stroke)
                    }
                    override fun onCancelled(g: GestureDescription?) { done.countDown() }
                }, null)
                if (!accepted) done.countDown()
            } catch (t: Throwable) {
                AppLogger.warning(TAG, "dispatchSegments: segment $index failed: ${t.message}")
                done.countDown()
            }
        }
        main.post { send(0, null) }
        val total = com.openminis.app.sandbox.offload.A11yGesture.totalMs(segments)
        return done.await(total + 2000L + 500L * segments.size, java.util.concurrent.TimeUnit.MILLISECONDS) && ok[0]
    }

    fun dispatchPinch(cx: Float, cy: Float, scale: Float, durationMs: Long, displayId: Int? = null): Boolean {
        val initialOffset = 200f
        val finalOffset = (initialOffset * scale).coerceAtLeast(20f)
        val (s0, e0) = if (scale > 1f) {
            (cx - finalOffset to cy) to (cx - initialOffset to cy)
        } else {
            (cx - initialOffset to cy) to (cx - finalOffset to cy)
        }
        val (s1, e1) = if (scale > 1f) {
            (cx + finalOffset to cy) to (cx + initialOffset to cy)
        } else {
            (cx + initialOffset to cy) to (cx + finalOffset to cy)
        }
        val p0 = Path().apply { moveTo(s0.first, s0.second); lineTo(e0.first, e0.second) }
        val p1 = Path().apply { moveTo(s1.first, s1.second); lineTo(e1.first, e1.second) }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(p0, 0, durationMs))
            .addStroke(GestureDescription.StrokeDescription(p1, 0, durationMs))
            .onDisplay(displayId)
            .build()
        val done = java.util.concurrent.CountDownLatch(1)
        val ok = booleanArrayOf(false)
        Handler(Looper.getMainLooper()).post {
            dispatchGesture(gesture, object : GestureResultCallback() {
                override fun onCompleted(g: GestureDescription?) { ok[0] = true; done.countDown() }
                override fun onCancelled(g: GestureDescription?) { ok[0] = false; done.countDown() }
            }, null)
        }
        return done.await(durationMs + 2000, java.util.concurrent.TimeUnit.MILLISECONDS) && ok[0]
    }

    /** [FEAT-261111-04] setDisplayId only when an id was asked for; untouched otherwise. */
    private fun GestureDescription.Builder.onDisplay(displayId: Int?): GestureDescription.Builder {
        if (displayId != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setDisplayId(displayId)
        return this
    }

    /**
     * Result of [captureScreenshot]. On success [bitmap] is non-null and
     * caller is responsible for `bitmap.recycle()`.
     */
    data class ShotResult(
        val bitmap: Bitmap?,
        val errorCode: String? = null,
        val errorMessage: String? = null,
    )

    /**
     * Synchronously captures a system-wide screenshot via
     * `AccessibilityService.takeScreenshot` (API 30+). Blocks the calling
     * thread up to [timeoutMs]. Caller must check `Build.VERSION.SDK_INT`
     * before invoking — annotated `@RequiresApi(R)`.
     */
    @RequiresApi(Build.VERSION_CODES.R)
    fun captureScreenshot(displayId: Int = Display.DEFAULT_DISPLAY, timeoutMs: Long = 5_000): ShotResult {
        val done = CountDownLatch(1)
        val resultRef = java.util.concurrent.atomic.AtomicReference(
            ShotResult(null, "TIMEOUT", "takeScreenshot timed out")
        )
        val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            takeScreenshot(displayId, executor, object : TakeScreenshotCallback {
                override fun onSuccess(screenshot: ScreenshotResult) {
                    try {
                        val hwBuffer: HardwareBuffer = screenshot.hardwareBuffer
                        val cs: ColorSpace? = screenshot.colorSpace
                        val bmp = Bitmap.wrapHardwareBuffer(hwBuffer, cs)
                        try { hwBuffer.close() } catch (_: Throwable) {}
                        if (bmp == null) {
                            resultRef.set(ShotResult(null, "DECODE_FAILED", "wrapHardwareBuffer returned null"))
                        } else {
                            // Copy to a software bitmap so we can encode + scale freely.
                            val sw = bmp.copy(Bitmap.Config.ARGB_8888, false)
                            bmp.recycle()
                            resultRef.set(ShotResult(sw))
                        }
                    } catch (t: Throwable) {
                        resultRef.set(ShotResult(null, "DECODE_FAILED", "${t.javaClass.simpleName}: ${t.message ?: ""}"))
                    } finally {
                        done.countDown()
                    }
                }

                override fun onFailure(errorCode: Int) {
                    resultRef.set(ShotResult(null, "TAKE_SCREENSHOT_FAILED", "takeScreenshot error code=$errorCode"))
                    done.countDown()
                }
            })
            if (!done.await(timeoutMs, TimeUnit.MILLISECONDS)) {
                AppLogger.warning(TAG, "takeScreenshot timed out after ${timeoutMs}ms")
            }
        } catch (t: Throwable) {
            resultRef.set(ShotResult(null, "INTERNAL", "${t.javaClass.simpleName}: ${t.message ?: ""}"))
        } finally {
            executor.shutdown()
        }
        return resultRef.get()
    }

    fun setNodeText(node: AccessibilityNodeInfo, text: String): Boolean {
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        return node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
    }
}
