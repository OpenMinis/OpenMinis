package com.openminis.app.ui.preview

import android.annotation.SuppressLint
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollDispatcher
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.unit.Velocity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlin.math.abs

/**
 * [FEAT-261102-02 Android] Who gets a drag that starts on a previewed page:
 * the page, or the sheet (pull down to close). iOS counterpart:
 * `SheetPullRules` in WebPreviewSheet.swift (d73c2aba1).
 *
 * Decided once per gesture, when the finger has moved past the touch slop:
 * a pull is the sheet's only when it goes down (more down than sideways),
 * the page is at its top, and the page said no inner scroller under the
 * finger is away from its own top. Everything else is the page's: mid-page,
 * up, sideways, an inner chat / code block that can still scroll up. No
 * answer from the page yet counts as the page's: a lost pull costs less than
 * a closed sheet.
 */
internal object PreviewSheetPullRules {
    enum class Owner { PAGE, SHEET }

    fun decide(
        dx: Float,
        dy: Float,
        pageAtTop: Boolean,
        innerScrollerAwayFromTop: Boolean?,
    ): Owner {
        val downward = dy > 0f && abs(dy) > abs(dx)
        if (!downward || !pageAtTop) return Owner.PAGE
        return if (innerScrollerAwayFromTop == false) Owner.SHEET else Owner.PAGE
    }

    /**
     * Asks the page whether the element under (x, y) device px sits in an
     * inner scroller that is not at its top. The top document's own scroll is
     * read from the WebView instead (`canScrollVertically`).
     */
    fun innerScrollerScript(xPx: Float, yPx: Float): String = """
(function () {
  try {
    var r = window.devicePixelRatio || 1;
    var el = document.elementFromPoint($xPx / r, $yPx / r);
    var root = document.scrollingElement || document.documentElement;
    while (el && el !== root && el !== document.body) {
      var s = getComputedStyle(el);
      if ((s.overflowY === 'auto' || s.overflowY === 'scroll') &&
          el.scrollHeight > el.clientHeight + 1 && el.scrollTop > 0) return true;
      el = el.parentElement;
    }
    return false;
  } catch (e) { return true; }
})()
""".trimIndent()
}

/**
 * Touch listener for a WebView inside a ModalBottomSheet. Every gesture
 * starts as the page's (ancestors are told not to intercept, as before, so
 * page scrolls never drag the sheet). When [PreviewSheetPullRules] gives a
 * gesture to the sheet, the WebView gets a CANCEL and the rest of the drag is
 * dispatched through [dispatcher] as nested scroll, then a fling: the
 * sheet's own nested-scroll connection drags it with the finger and settles
 * it - hidden past its threshold or on a downward fling (the sheet then
 * calls its onDismissRequest), back up otherwise.
 */
internal class PreviewSheetPullHandler(
    private val webView: WebView,
    private val dispatcher: NestedScrollDispatcher,
    private val scope: CoroutineScope,
    /**
     * [FEAT-261111-08] Called when a pull the sheet owned ends, with how far
     * it went down (px). True: the caller took it (floated the preview), so
     * no fling is sent and the sheet does not settle.
     */
    private val onSheetPullEnd: ((pulledPx: Float) -> Boolean)? = null,
) {
    private val touchSlop = ViewConfiguration.get(webView.context).scaledTouchSlop
    private var owner: PreviewSheetPullRules.Owner? = null
    private var downX = 0f
    private var downY = 0f
    private var lastY = 0f
    private var touchSeq = 0
    private var innerAwayFromTop: Boolean? = null
    private var velocity: VelocityTracker? = null

    @SuppressLint("ClickableViewAccessibility")
    fun onTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                webView.parent?.requestDisallowInterceptTouchEvent(true)
                owner = null
                downX = event.rawX
                downY = event.rawY
                lastY = event.rawY
                innerAwayFromTop = null
                val seq = ++touchSeq
                webView.evaluateJavascript(PreviewSheetPullRules.innerScrollerScript(event.x, event.y)) { value ->
                    if (seq == touchSeq) innerAwayFromTop = value?.trim() != "false"
                }
                velocity?.recycle()
                velocity = VelocityTracker.obtain().also { it.addMovement(event) }
                return false
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                webView.parent?.requestDisallowInterceptTouchEvent(true)
                // A second finger (pinch) is always the page's.
                if (owner == null) owner = PreviewSheetPullRules.Owner.PAGE
            }
            MotionEvent.ACTION_MOVE -> {
                webView.parent?.requestDisallowInterceptTouchEvent(true)
                velocity?.addMovement(event)
                if (owner == null) {
                    val dx = event.rawX - downX
                    val dy = event.rawY - downY
                    if (abs(dx) > touchSlop || abs(dy) > touchSlop) {
                        owner = PreviewSheetPullRules.decide(
                            dx = dx,
                            dy = dy,
                            pageAtTop = !webView.canScrollVertically(-1),
                            innerScrollerAwayFromTop = innerAwayFromTop,
                        )
                        if (owner == PreviewSheetPullRules.Owner.SHEET) {
                            cancelPageGesture(event)
                            lastY = event.rawY
                            return true
                        }
                    }
                }
                if (owner == PreviewSheetPullRules.Owner.SHEET) {
                    val delta = Offset(0f, event.rawY - lastY)
                    lastY = event.rawY
                    val pre = dispatcher.dispatchPreScroll(delta, NestedScrollSource.UserInput)
                    dispatcher.dispatchPostScroll(Offset.Zero, delta - pre, NestedScrollSource.UserInput)
                    return true
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                webView.parent?.requestDisallowInterceptTouchEvent(false)
                val tracker = velocity
                velocity = null
                if (owner == PreviewSheetPullRules.Owner.SHEET) {
                    tracker?.addMovement(event)
                    tracker?.computeCurrentVelocity(1000)
                    val vy = if (event.actionMasked == MotionEvent.ACTION_UP) tracker?.yVelocity ?: 0f else 0f
                    tracker?.recycle()
                    owner = null
                    if (event.actionMasked == MotionEvent.ACTION_UP &&
                        onSheetPullEnd?.invoke(event.rawY - downY) == true
                    ) return true
                    val fling = Velocity(0f, vy)
                    scope.launch {
                        val pre = dispatcher.dispatchPreFling(fling)
                        dispatcher.dispatchPostFling(Velocity.Zero, fling - pre)
                    }
                    return true
                }
                tracker?.recycle()
                owner = null
            }
        }
        return false
    }

    /** The page saw the start of this gesture; tell it the gesture is over. */
    private fun cancelPageGesture(event: MotionEvent) {
        val cancel = MotionEvent.obtain(event)
        cancel.action = MotionEvent.ACTION_CANCEL
        webView.onTouchEvent(cancel)
        cancel.recycle()
    }
}
