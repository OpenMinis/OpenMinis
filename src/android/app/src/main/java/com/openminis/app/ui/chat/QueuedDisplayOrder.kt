package com.openminis.app.ui.chat

/**
 * [PAR-261117-01] A prompt inserted while a reply runs is shown where it was
 * delivered (iOS UI-261115-2x, 9fca0d3e6). Display only: the view model's
 * messages, what the model is sent and the store keep their order.
 *
 * A queued prompt's dashed bubble is appended to the messages at once, and
 * the reply a delivery starts is appended at the end. With two waiting - a
 * typed message and a scheduled task's card, say - the reply to the first
 * landed under the second, which had not been delivered yet. The store
 * writes a row at delivery, so the same chat read differently once reloaded.
 *
 * The rule: rows never queued keep their place; a delivered row moves DOWN
 * (never up) to just before the first row made or delivered after its
 * delivery; rows still queued go last, in queue order. Pure.
 */
object QueuedDisplayOrder {
    /** What the rule needs of one row. */
    data class Row(
        val id: String,
        /** When the row was first seen; later rows have larger numbers. */
        val createdSeq: Long,
        /** When a queued row was delivered; null for a row never queued or still queued. */
        val deliveredSeq: Long? = null,
        val isQueued: Boolean = false,
    )

    /** The ids in display order; the rows' own order when nothing was ever queued. */
    fun ordered(rows: List<Row>): List<String> {
        if (rows.none { it.isQueued || it.deliveredSeq != null }) return rows.map { it.id }
        // The rows never queued keep their order; each delivered row is put
        // in the gap before the first of them that comes later in the list
        // (so it never moves up) and was made after its delivery.
        val fixed = rows.withIndex().filter { !it.value.isQueued && it.value.deliveredSeq == null }
        val gaps = Array(fixed.size + 1) { ArrayList<Row>() }
        for ((index, row) in rows.withIndex()) {
            val delivered = row.deliveredSeq?.takeIf { !row.isQueued } ?: continue
            val gap = fixed.indexOfFirst { it.index > index && it.value.createdSeq > delivered }
            gaps[if (gap < 0) fixed.size else gap].add(row)
        }
        val out = ArrayList<String>(rows.size)
        for (i in gaps.indices) {
            // Several delivered into one gap: in the order they were delivered.
            gaps[i].sortedBy { it.deliveredSeq }.forEach { out.add(it.id) }
            if (i < fixed.size) out.add(fixed[i].value.id)
        }
        rows.filter { it.isQueued }.forEach { out.add(it.id) }
        return out
    }
}

/**
 * [PAR-261117-01] Stamps the messages of one chat as the list pipeline sees
 * them and returns them in display order. In memory only: a reloaded chat has
 * no stamps and is already in delivery order, so it shows what was shown live.
 *
 * iOS stamps inside ChatMessage; here a message is an immutable value that is
 * copied on every streamed token, so the stamps are kept beside the list, by
 * message id. One pass stamps deliveries before new rows: a bubble that flips
 * to "sent" in the same update that adds its reply was delivered first.
 */
internal class QueuedDisplayOrderTracker {
    private var seq = 0L
    private val created = HashMap<String, Long>()
    private val delivered = HashMap<String, Long>()
    private val waiting = HashSet<String>()

    @Synchronized
    fun apply(messages: List<ChatMessage>): List<ChatMessage> {
        for (m in messages) {
            if (m.id in waiting && !m.isQueued) {
                waiting.remove(m.id)
                delivered[m.id] = ++seq
            }
        }
        for (m in messages) {
            if (m.id in created) continue
            created[m.id] = ++seq
            if (m.isQueued) waiting.add(m.id)
        }
        if (created.size > messages.size) {
            val live = messages.mapTo(HashSet(messages.size)) { it.id }
            created.keys.retainAll(live)
            delivered.keys.retainAll(live)
            waiting.retainAll(live)
        }
        if (delivered.isEmpty() && waiting.isEmpty()) return messages
        val rows = messages.map { QueuedDisplayOrder.Row(it.id, created.getValue(it.id), delivered[it.id], it.isQueued) }
        val order = QueuedDisplayOrder.ordered(rows)
        if (order.indices.all { order[it] == messages[it].id }) return messages
        val byId = messages.associateBy { it.id }
        return order.map(byId::getValue)
    }
}
