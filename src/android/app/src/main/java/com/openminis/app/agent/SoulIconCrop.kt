package com.openminis.app.agent

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import androidx.exifinterface.media.ExifInterface
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * [FIX-261123-AVATAR-ANDROID] Pure geometry of the avatar crop screen (no UI,
 * no bitmap), the Android twin of iOS `SoulIconCropMath`.
 *
 * The screen shows a square frame `frame` px wide. The picture is drawn
 * filling that frame at zoom 1 (its short edge equals the frame edge), scaled
 * by `zoom` around the frame centre and moved by (`offsetX`, `offsetY`) px.
 * Everything here keeps the frame covered by the picture: no zoom below 1,
 * no offset that would pull an edge of the picture inside the frame.
 */
object SoulIconCropMath {
    /** Deepest zoom: an eighth of the short edge across the frame. */
    const val MAX_ZOOM = 8f

    /** A square of the picture in whole pixels, origin top-left. */
    data class CropRect(val x: Int, val y: Int, val side: Int)

    /** Screen px per image pixel at zoom 1 (the picture fills the frame). */
    fun baseScale(imageW: Float, imageH: Float, frame: Float): Float {
        val short = min(imageW, imageH)
        if (!(short > 0f) || !(frame > 0f)) return 1f
        return frame / short
    }

    fun clampZoom(zoom: Float): Float {
        if (!zoom.isFinite()) return 1f
        return zoom.coerceIn(1f, MAX_ZOOM)
    }

    /** The offset nearest to the given one that keeps the frame inside the picture. */
    fun clampOffset(
        offsetX: Float,
        offsetY: Float,
        imageW: Float,
        imageH: Float,
        frame: Float,
        zoom: Float,
    ): Pair<Float, Float> {
        if (!(imageW > 0f) || !(imageH > 0f) || !(frame > 0f)) return 0f to 0f
        val scale = baseScale(imageW, imageH, frame) * clampZoom(zoom)
        val maxX = max(0f, (imageW * scale - frame) / 2f)
        val maxY = max(0f, (imageH * scale - frame) / 2f)
        val x = if (offsetX.isFinite()) offsetX else 0f
        val y = if (offsetY.isFinite()) offsetY else 0f
        // + 0f turns -0 into 0, so an untouched axis compares equal to zero.
        return (x.coerceIn(-maxX, maxX) + 0f) to (y.coerceIn(-maxY, maxY) + 0f)
    }

    /**
     * The square of the picture, in its pixels, that the frame shows. Whole
     * pixels, at least 1, never outside the picture; null for an empty
     * picture or frame.
     */
    fun cropRect(
        imageW: Int,
        imageH: Int,
        frame: Float,
        zoom: Float,
        offsetX: Float,
        offsetY: Float,
    ): CropRect? {
        if (imageW < 1 || imageH < 1 || !(frame > 0f)) return null
        val w = imageW.toFloat()
        val h = imageH.toFloat()
        val z = clampZoom(zoom)
        val (ox, oy) = clampOffset(offsetX, offsetY, w, h, frame, z)
        val scale = baseScale(w, h, frame) * z
        val short = min(imageW, imageH)
        val side = (frame / scale).roundToInt().coerceIn(1, short)
        // Moving the picture right shows more of its left side.
        val centerX = w / 2f - ox / scale
        val centerY = h / 2f - oy / scale
        val x = (centerX - side / 2f).roundToInt().coerceIn(0, imageW - side)
        val y = (centerY - side / 2f).roundToInt().coerceIn(0, imageH - side)
        return CropRect(x, y, side)
    }

    /** Edge in pixels of the stored picture: the crop's own size, capped at [maxSide], at least 1. */
    fun outputSide(cropSide: Int, maxSide: Int): Int = max(1, min(cropSide, maxSide))

    /**
     * The power-of-two `inSampleSize` that brings the long edge of a
     * `width` x `height` picture down to at most twice [maxEdge] (the exact
     * fit is a scale after decoding), so a 48 MP photo is never expanded at
     * full size.
     */
    fun sampleSize(width: Int, height: Int, maxEdge: Int): Int {
        var sample = 1
        val long = max(width, height)
        if (long <= 0 || maxEdge <= 0) return 1
        while (long / (sample * 2) >= maxEdge) sample *= 2
        return sample
    }

    /** Size that fits a `width` x `height` picture inside [maxEdge] on its long edge (never larger). */
    fun fitWithin(width: Int, height: Int, maxEdge: Int): Pair<Int, Int> {
        val long = max(width, height)
        if (long <= maxEdge || long <= 0) return width to height
        val f = maxEdge.toFloat() / long
        return max(1, (width * f).roundToInt()) to max(1, (height * f).roundToInt())
    }
}

/**
 * [FIX-261123-AVATAR-ANDROID] Decoding for the crop screen and encoding of
 * the chosen square. Everything here is blocking: call it off the main thread.
 */
object SoulIconCropIO {
    /** Long edge of the picture the crop screen works on. */
    const val CROP_SOURCE_MAX_EDGE = 2048

    /**
     * Decode a picked image for cropping: downsampled while decoding to at
     * most [maxEdge] on the long edge, EXIF orientation applied, first frame
     * of an animation, software bitmap (so it can be cropped and compressed).
     */
    fun loadForCropping(context: Context, uri: Uri, maxEdge: Int = CROP_SOURCE_MAX_EDGE): Bitmap? =
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // ImageDecoder applies EXIF orientation and returns the first
                // frame of a GIF / animated WebP / HEIF sequence.
                val source = ImageDecoder.createSource(context.contentResolver, uri)
                ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    val (w, h) = SoulIconCropMath.fitWithin(info.size.width, info.size.height, maxEdge)
                    decoder.setTargetSize(w, h)
                }
            } else {
                loadLegacy(context, uri, maxEdge)
            }
        }.getOrNull()

    private fun loadLegacy(context: Context, uri: Uri, maxEdge: Int): Bitmap? {
        val resolver = context.contentResolver
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        val opts = BitmapFactory.Options().apply {
            inSampleSize = SoulIconCropMath.sampleSize(bounds.outWidth, bounds.outHeight, maxEdge)
        }
        val decoded = resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
            ?: return null
        val orientation = runCatching {
            resolver.openInputStream(uri)?.use {
                ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
            }
        }.getOrNull() ?: ExifInterface.ORIENTATION_NORMAL
        val (w, h) = SoulIconCropMath.fitWithin(decoded.width, decoded.height, maxEdge)
        val m = Matrix()
        if (w != decoded.width) m.postScale(w.toFloat() / decoded.width, h.toFloat() / decoded.height)
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> m.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> m.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> m.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> m.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> m.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> { m.postRotate(90f); m.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_TRANSVERSE -> { m.postRotate(270f); m.postScale(-1f, 1f) }
        }
        if (m.isIdentity) return decoded
        return Bitmap.createBitmap(decoded, 0, 0, decoded.width, decoded.height, m, true)
    }

    /**
     * Cut [rect] out of [image] and encode it in the stored form - the same
     * <= 96 px PNG data URI [SoulIcon.encode] writes, so the sidecar, sync and
     * backup cannot tell the two apart.
     */
    fun encodeCropped(image: Bitmap, rect: SoulIconCropMath.CropRect): SoulIcon.EncodeResult {
        if (rect.side < 1 || rect.x < 0 || rect.y < 0 ||
            rect.x + rect.side > image.width || rect.y + rect.side > image.height
        ) {
            return SoulIcon.EncodeResult.Failure(SoulIcon.Rejection.UNREADABLE)
        }
        val square = runCatching { Bitmap.createBitmap(image, rect.x, rect.y, rect.side, rect.side) }
            .getOrElse { return SoulIcon.EncodeResult.Failure(SoulIcon.Rejection.UNREADABLE) }
        return SoulIcon.encode(square)
    }
}
