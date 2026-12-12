package com.openminis.app.browser

import kotlin.math.floor
import kotlin.math.sqrt

/**
 * [FIX-261114-22] How large the bitmap of a full-page screenshot may be.
 *
 * A full-page capture stretches the WebView to the whole document and draws
 * it into one ARGB_8888 bitmap at the SCREEN's density. The only limit was a
 * height of 32768 px, so the size followed the page: a 1440 CSS px wide page
 * 2600 CSS px tall on a 2.75x phone is 3960 x 7150 px = 113 MB, and the 32768
 * cap itself allows 3960 x 32768 = 519 MB. That is one allocation on the Java
 * heap of a process that also holds the WebView, and the JPEG encoder and the
 * base64 copy come on top.
 *
 * The budget is 16 million pixels = 64 MB (4 bytes each), the figure iOS uses
 * (BrowserUseManager.swift ScreenshotPixelBudget): the bitmap, its encoder and
 * a copy stay within a few hundred MB together, and it is still far more than
 * a model reads from one image.
 *
 * Over the budget the capture is first drawn at a lower scale, down to one
 * image pixel per CSS pixel (text stays readable and image coordinates are
 * page coordinates). Only when that still does not fit is the height cut.
 * A normal viewport screenshot never goes through this.
 */
internal object ScreenshotPixelBudget {

    const val MAX_PIXELS = 16_000_000L
    const val BYTES_PER_PIXEL = 4

    data class Plan(
        /** Image pixels per physical (view) pixel; 1 = the screen's own density. */
        val scale: Float,
        /** How much of the page is captured, in physical pixels of the stretched view. */
        val captureHeightPx: Int,
        val bitmapWidth: Int,
        val bitmapHeight: Int,
        val downsampled: Boolean,
        val truncated: Boolean,
    ) {
        /** Image pixels per CSS pixel, for the note ("rendered at 1.52x"). */
        fun imageDensity(screenDensity: Float): Float = scale * screenDensity
    }

    /**
     * @param widthPx / heightPx the stretched view in physical pixels
     * @param density physical pixels per CSS pixel
     */
    fun plan(widthPx: Int, heightPx: Int, density: Float): Plan {
        val w = widthPx.coerceAtLeast(1)
        val h = heightPx.coerceAtLeast(1)
        if (w.toLong() * h <= MAX_PIXELS) return Plan(1f, h, w, h, downsampled = false, truncated = false)

        // Never below one image pixel per CSS pixel (and never above the screen's).
        val minScale = if (density > 1f) 1f / density else 1f
        val fit = sqrt(MAX_PIXELS.toDouble() / (w.toDouble() * h)).toFloat()
        if (fit >= minScale) {
            val bw = floor(w * fit).toInt().coerceAtLeast(1)
            val bh = floor(h * fit).toInt().coerceAtLeast(1)
            return Plan(fit, h, bw, bh, downsampled = true, truncated = false)
        }
        // Even at 1x the page is too tall: keep the width, cut the height.
        val bw = floor(w * minScale).toInt().coerceAtLeast(1)
        val bh = (MAX_PIXELS / bw).toInt().coerceAtLeast(1)
        val captured = floor(bh / minScale).toInt().coerceIn(1, h)
        return Plan(minScale, captured, bw, bh, downsampled = minScale < 1f, truncated = true)
    }

    fun megabytes(widthPx: Int, heightPx: Int): Long =
        widthPx.toLong() * heightPx * BYTES_PER_PIXEL / (1024 * 1024)

    /** The lines a full-page result adds when the budget changed the capture. */
    fun notes(plan: Plan, widthPx: Int, heightPx: Int, density: Float): List<String> = buildList {
        if (plan.downsampled) {
            add(
                "Downsampled: true (rendered at ${fmt(plan.imageDensity(density))}x instead of the screen's ${fmt(density)}x: " +
                    "the full-size image would be ${megabytes(widthPx, heightPx)}MB, over the 16MP / 64MB pixel budget)",
            )
        }
        if (plan.truncated) {
            add(
                "Truncated: true (original height ${heightPx}px capped at ${plan.captureHeightPx}px by the 16MP / 64MB pixel budget; " +
                    "scroll and capture again for the rest)",
            )
        }
    }

    private fun fmt(v: Float): String = String.format(java.util.Locale.US, "%.2f", v).trimEnd('0').trimEnd('.')
}
