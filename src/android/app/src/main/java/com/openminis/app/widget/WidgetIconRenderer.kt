package com.openminis.app.widget

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.util.LruCache
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.asAndroidPath
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.graphics.vector.VectorGroup
import androidx.compose.ui.graphics.vector.VectorPath
import com.openminis.app.ui.sessions.categoryStyle
import kotlin.math.roundToInt

/**
 * [FEAT-WIDGET-V1-ANDROID] A session's icon as a bitmap, for RemoteViews.
 *
 * The icon and its colour come from the app's own mapping
 * ([categoryStyle], the one the home list draws), so a new category shows up
 * in the widget without a second table to keep in step. That mapping holds
 * Compose vectors, which RemoteViews cannot show, so the vector's paths are
 * drawn onto a canvas here: a tinted disc with the glyph on it, as the home
 * list's row does.
 */
object WidgetIconRenderer {
    private const val DISC_DP = 28f
    private const val GLYPH_DP = 15f

    /** Same tint strength as the home list's icon disc. */
    private const val DISC_ALPHA = 0.18f

    private val cache = LruCache<String, Bitmap>(48)

    fun sessionIcon(context: Context, category: String?): Bitmap {
        val density = context.resources.displayMetrics.density
        val key = "${category?.lowercase().orEmpty()}@$density"
        cache.get(key)?.let { return it }
        val style = categoryStyle(category)
        val bitmap = render(
            vector = style.icon,
            argb = style.color.toArgb(),
            sizePx = (DISC_DP * density).roundToInt().coerceAtLeast(1),
            glyphPx = GLYPH_DP * density,
        )
        cache.put(key, bitmap)
        return bitmap
    }

    /**
     * [FEAT-WIDGET-USAGE-POLISH-ANDROID] A provider's icon: a white glyph on a
     * rounded tile of the provider's colour - the Settings row badge the
     * picker shows for the same provider, not the tinted disc of a session.
     */
    fun providerIcon(context: Context, style: WidgetProviderIcons.Style, sizeDp: Float = 18f): Bitmap {
        val density = context.resources.displayMetrics.density
        val argb = style.color.toArgb()
        val key = "provider:${style.icon.name}:$argb:$sizeDp@$density"
        cache.get(key)?.let { return it }
        val sizePx = (sizeDp * density).roundToInt().coerceAtLeast(1)
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        paint.style = Paint.Style.FILL
        paint.color = argb
        // A rounded tile, as the provider's row in the picker and in Settings.
        val corner = sizePx * 0.28f
        canvas.drawRoundRect(android.graphics.RectF(0f, 0f, sizePx.toFloat(), sizePx.toFloat()), corner, corner, paint)
        paint.color = android.graphics.Color.WHITE
        val glyphPx = sizePx * 0.6f
        val scale = glyphPx / maxOf(style.icon.viewportWidth, style.icon.viewportHeight)
        val inset = (sizePx - glyphPx) / 2f
        canvas.translate(inset, inset)
        canvas.scale(scale, scale)
        drawGroup(canvas, style.icon.root, paint)
        cache.put(key, bitmap)
        return bitmap
    }

    internal fun render(vector: ImageVector, argb: Int, sizePx: Int, glyphPx: Float): Bitmap {
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }

        paint.color = argb
        paint.alpha = (DISC_ALPHA * 255).roundToInt()
        canvas.drawCircle(sizePx / 2f, sizePx / 2f, sizePx / 2f, paint)

        paint.color = argb
        paint.alpha = 255
        val scale = glyphPx / maxOf(vector.viewportWidth, vector.viewportHeight)
        val inset = (sizePx - glyphPx) / 2f
        canvas.translate(inset, inset)
        canvas.scale(scale, scale)
        drawGroup(canvas, vector.root, paint)
        return bitmap
    }

    /** Material icons are flat: untransformed groups of filled paths. */
    private fun drawGroup(canvas: Canvas, group: VectorGroup, paint: Paint) {
        for (node in group) {
            when (node) {
                is VectorGroup -> drawGroup(canvas, node, paint)
                is VectorPath -> {
                    val path: Path = PathParser().addPathNodes(node.pathData).toPath().asAndroidPath()
                    path.fillType = if (node.pathFillType == PathFillType.EvenOdd) {
                        Path.FillType.EVEN_ODD
                    } else {
                        Path.FillType.WINDING
                    }
                    canvas.drawPath(path, paint)
                }
            }
        }
    }
}
