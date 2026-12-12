package com.openminis.app.provider

import com.openminis.app.data.RequestTooLargeGuard
import com.openminis.app.provider.ImageBudget.RequestLimits
import com.openminis.app.provider.ImageBudget.SentImages

/**
 * [FIX-261029-04] (OpenMinis#485) The next, smaller image budget after a
 * provider refused a request as too large.
 *
 * Request totals step 25 -> 8 -> 2 -> 0 MB. For "one image too large" the
 * per-image cap steps first (2 MB, then 512 KB), so the oversized image goes
 * and the rest of the conversation's images stay. Steps that would not change
 * the request (an 8 MB cap on 3 MB of images) are skipped - each attempt
 * uploads the whole body again.
 *
 * Only what is SENT changes: the session keeps every image, and the lowered
 * limits live in memory for the session, so Retry and the next message reuse
 * them. No compression is forced; an image is either sent as before or left
 * out with a placeholder naming its path.
 */
object ImageBudgetLadder {

    private const val MB = 1024L * 1024

    val TOTAL_STEPS = listOf(8 * MB, 2 * MB, 0L)
    val PER_IMAGE_STEPS = listOf(2 * MB, 512 * 1024L)

    /**
     * The limits to retry with, or null when nothing smaller can be sent:
     * the request already carried no image bytes.
     */
    fun next(current: RequestLimits, kind: RequestTooLargeGuard.Kind, sent: SentImages): RequestLimits? {
        if (sent.count == 0) return null
        if (kind == RequestTooLargeGuard.Kind.IMAGE) {
            val cap = current.perImageBytes ?: Long.MAX_VALUE
            PER_IMAGE_STEPS.firstOrNull { it < cap && it < sent.largestBytes }
                ?.let { return current.copy(perImageBytes = it) }
        }
        val total = TOTAL_STEPS.firstOrNull { it < current.totalBytes && it < sent.bytes } ?: return null
        return current.copy(totalBytes = total)
    }
}
