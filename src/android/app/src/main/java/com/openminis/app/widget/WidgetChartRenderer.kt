package com.openminis.app.widget

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * [FEAT-WIDGET-V1.5-ANDROID] The usage widget's two small drawings, as
 * bitmaps: RemoteViews cannot size a view from data on Android 11 and older,
 * and cannot tint a progress bar there either.
 *
 * Nothing here but shapes: no axes, no grid, no gradient, no shadow.
 */
object WidgetChartRenderer {

    /** Other days are drawn at this share of the accent's alpha; today is full. */
    const val PAST_DAY_ALPHA = 0.40f

    /**
     * Seven bars, oldest first. The tallest fills the height; an empty day
     * still shows a short stub, so the row of seven always reads as a week.
     */
    fun bars(values: List<Long>, widthPx: Int, heightPx: Int, accent: Int): Bitmap {
        val w = widthPx.coerceAtLeast(1)
        val h = heightPx.coerceAtLeast(1)
        val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        if (values.isEmpty()) return bitmap
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val n = values.size
        val gap = w * 0.06f
        val barW = (w - gap * (n - 1)) / n
        val radius = barW * 0.25f
        val peak = max(values.max(), 1L).toFloat()
        val stub = max(h * 0.06f, 2f)
        values.forEachIndexed { i, v ->
            val barH = max(stub, h * (v.coerceAtLeast(0) / peak))
            val left = i * (barW + gap)
            paint.color = accent
            if (i != n - 1) paint.alpha = (Color.alpha(accent) * PAST_DAY_ALPHA).roundToInt()
            canvas.drawRoundRect(RectF(left, h - barH, left + barW, h.toFloat()), radius, radius, paint)
        }
        return bitmap
    }

    /** A rounded track with a rounded fill of [fraction] (0..1) of its width. */
    fun progress(fraction: Double, widthPx: Int, heightPx: Int, track: Int, fill: Int): Bitmap {
        val w = widthPx.coerceAtLeast(1)
        val h = heightPx.coerceAtLeast(1)
        val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        val r = h / 2f
        paint.color = track
        canvas.drawRoundRect(RectF(0f, 0f, w.toFloat(), h.toFloat()), r, r, paint)
        val filled = (w * fraction.coerceIn(0.0, 1.0)).toFloat()
        if (filled > 0f) {
            paint.color = fill
            // Never narrower than the track is tall, so a small share is still a pill.
            canvas.drawRoundRect(RectF(0f, 0f, max(filled, h.toFloat()), h.toFloat()), r, r, paint)
        }
        return bitmap
    }
}
