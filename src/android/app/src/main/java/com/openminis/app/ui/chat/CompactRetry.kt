package com.openminis.app.ui.chat

/**
 * [FEAT-261121-05] What happens to a failed compaction's notice and its
 * Retry when a later compaction attempt ends. Plain values, so the rule is
 * tested without the view model.
 *
 * [superseded]: the notice that offered Retry when the attempt started (null:
 * none did). [offered]: the notice offering it now - the attempt's own
 * failure notice when it failed, still [superseded] when it was cancelled or
 * never left a notice.
 */
internal object CompactRetryRule {
    /** A successful attempt ends every offer; a failed one keeps the offer its notice made. */
    fun offerEnds(succeeded: Boolean): Boolean = succeeded

    /**
     * The old notice's row goes when the attempt succeeded (the error is no
     * longer true) or failed with a notice of its own (one error line, not
     * two). A cancelled attempt leaves it, still offering.
     */
    fun removesSupersededRow(superseded: String?, offered: String?, succeeded: Boolean): Boolean =
        superseded != null && (succeeded || (offered != null && offered != superseded))

    /** Retry does nothing while a turn or a compaction runs. */
    fun canRetry(hasOffer: Boolean, streaming: Boolean, compacting: Boolean): Boolean =
        hasOffer && !streaming && !compacting
}
