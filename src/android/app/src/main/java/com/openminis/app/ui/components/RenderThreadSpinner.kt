package com.openminis.app.ui.components

import android.content.Context
import android.graphics.Canvas
import android.graphics.PorterDuff
import android.graphics.PorterDuffColorFilter
import android.graphics.drawable.AnimatedVectorDrawable
import android.view.View
import androidx.annotation.DrawableRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.viewinterop.AndroidView
import com.openminis.app.R

/**
 * [PERF-261108-01] How the rotating-arc spinners animate. A switch while the
 * three ways are measured against each other (debug.anim); the winner
 * becomes the only path.
 *
 *  - [Mode.CLOCK]: the shared [DecorativeClock] (UI thread, one tick per
 *    interval) rotating a Compose layer, as since T-android-decorative-anim-perf.
 *  - [Mode.RENDER_THREAD]: an [AnimatedVectorDrawable], whose rotation runs on
 *    RenderThread (API 25+): the UI thread is not woken per frame at all, so
 *    the arc can turn at the panel's full rate. RenderThread still draws each
 *    frame (the damaged area), but no Choreographer / Compose frame runs.
 */
object DecorativeAnimMode {
    enum class Mode { CLOCK, RENDER_THREAD }

    var mode by mutableStateOf(Mode.CLOCK)
}

/**
 * One rotating arc drawn by an [AnimatedVectorDrawable]. Started when attached
 * and stopped when detached, so a view that leaves the screen holds nothing.
 * Colour is a tint (a colour filter RenderThread applies), so changing it never
 * restarts or re-records the animation.
 */
internal class ArcSpinnerView(context: Context) : View(context) {
    private var avd: AnimatedVectorDrawable? = null
    @DrawableRes private var res = 0
    private var color = 0
    private var strokePx = 0f
    private var sweep = 0.75f

    /** The arc is chosen once the view knows its size: stroke / size picks the nearest generated one. */
    fun bind(strokeWidthPx: Float, sweepFraction: Float, argb: Int) {
        strokePx = strokeWidthPx
        sweep = sweepFraction
        if (width > 0) load(arcDrawable(strokePx / width, sweep), argb) else color = argb
    }

    private fun load(@DrawableRes drawable: Int, argb: Int) {
        if (drawable != res) {
            avd?.stop()
            res = drawable
            avd = (context.getDrawable(drawable)?.mutate() as? AnimatedVectorDrawable)?.also {
                it.callback = this
                it.setBounds(0, 0, width, height)
                it.colorFilter = PorterDuffColorFilter(argb, PorterDuff.Mode.SRC_IN)
                if (isAttachedToWindow) it.start()
            }
            color = argb
            invalidate()
        } else if (argb != color) {
            color = argb
            avd?.colorFilter = PorterDuffColorFilter(argb, PorterDuff.Mode.SRC_IN)
            invalidate()
        }
    }

    override fun verifyDrawable(who: android.graphics.drawable.Drawable): Boolean = who === avd || super.verifyDrawable(who)

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        if (w > 0) load(arcDrawable(strokePx / w, sweep), color)
        avd?.setBounds(0, 0, w, h)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        avd?.start()
    }

    override fun onDetachedFromWindow() {
        avd?.stop()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        avd?.draw(canvas)
    }
}

/** Picks the generated arc (res/drawable/deco_arc_*) closest to the stroke ratio and sweep. */
@DrawableRes
internal fun arcDrawable(strokeToSize: Float, sweepFraction: Float): Int {
    val short = sweepFraction < 0.5f
    return when {
        strokeToSize < 0.085f -> if (short) R.drawable.deco_arc_s30_w07 else R.drawable.deco_arc_s75_w07
        strokeToSize < 0.12f -> if (short) R.drawable.deco_arc_s30_w10 else R.drawable.deco_arc_s75_w10
        else -> if (short) R.drawable.deco_arc_s30_w14 else R.drawable.deco_arc_s75_w14
    }
}

/**
 * [PERF-261108-01] A rotating arc animated on RenderThread. The size comes
 * from [modifier]; stroke / size picks the nearest generated arc (stroke 7 /
 * 10 / 14 % of the size); [sweepFraction] below one half picks the short arc
 * (30 %), else 75 %.
 */
@Composable
fun RenderThreadArc(
    color: Color,
    strokeWidth: Dp,
    sweepFraction: Float,
    modifier: Modifier = Modifier,
) {
    val strokePx = with(androidx.compose.ui.platform.LocalDensity.current) { strokeWidth.toPx() }
    val argb = color.toArgb()
    AndroidView(
        factory = { ArcSpinnerView(it) },
        modifier = modifier,
        update = { it.bind(strokePx, sweepFraction, argb) },
    )
}
