package com.openminis.app.ui

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

/**
 * [FIX-261121-02] (OpenMinis/OpenMinis#593) The still frame shown on a video
 * card in a chat.
 *
 * Both markdown renderers took it with `getFrameAtTime(0, …)`, which returns
 * the frame at the video's own size: 33 MB of native memory for one 4K frame
 * (3840x2160 ARGB_8888), held for as long as the card stays composed. Bitmap
 * pixels live in the native heap, so several 4K videos in one chat ended in a
 * native abort, not in an exception anything could catch.
 *
 * The frame is now asked for at card size ([MAX_EDGE_PX] on its longer edge;
 * the card is at most 280 dp tall). On API 27+ the retriever scales it; on
 * API 26, which has no such call, the full frame is scaled here and released
 * straight away. At most [MAX_CONCURRENT] frames are extracted at a time, so
 * a chat with many videos does not hold that many decoders and full frames at
 * once.
 */
object VideoThumbnails {
    /** Longer edge of a thumbnail, in pixels. */
    const val MAX_EDGE_PX = 480

    /** Frame extractions allowed to run at the same time. */
    const val MAX_CONCURRENT = 2

    private val permits = Semaphore(MAX_CONCURRENT)

    /**
     * The size [width]x[height] takes when its longer edge is brought down to
     * [maxEdge], keeping the aspect ratio. Null when it already fits or the
     * size is not known (nothing to scale).
     */
    fun scaledSize(width: Int, height: Int, maxEdge: Int = MAX_EDGE_PX): Pair<Int, Int>? {
        if (width <= 0 || height <= 0 || maxEdge <= 0) return null
        val longest = maxOf(width, height)
        if (longest <= maxEdge) return null
        val scale = maxEdge.toDouble() / longest
        return Pair(
            maxOf(1, Math.round(width * scale).toInt()),
            maxOf(1, Math.round(height * scale).toInt()),
        )
    }

    /**
     * The first sync frame of the video at [path], no larger than
     * [MAX_EDGE_PX] on its longer edge. Null when there is none or it cannot
     * be read (an OutOfMemoryError included). Call it off the main thread.
     */
    suspend fun firstFrame(path: String): Bitmap? = permits.withPermit { extract(path) }

    private fun extract(path: String): Bitmap? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            val frame = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                // Fits the frame inside the box, keeping its aspect ratio.
                retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, MAX_EDGE_PX, MAX_EDGE_PX)
            } else {
                retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
            frame?.let { shrink(it) }
        } catch (t: Throwable) {
            android.util.Log.w("VideoThumb", "frame failed: ${t.javaClass.simpleName} ${t.message}")
            null
        } finally {
            try { retriever.release() } catch (_: Throwable) {}
        }
    }

    /** [frame] itself when it fits, else a scaled copy with [frame] released. */
    private fun shrink(frame: Bitmap): Bitmap {
        val (w, h) = scaledSize(frame.width, frame.height) ?: return frame
        val small = Bitmap.createScaledBitmap(frame, w, h, true)
        if (small !== frame) frame.recycle()
        return small
    }
}
