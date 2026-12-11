package com.openminis.app.delivery

import android.content.Context
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.repository.ChatRepository
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.io.File

/**
 * Writes inbound summaries into the read-only inbox.
 *
 * `ChatRepository.appendMessage` reads `MAX(sort_order)` and then inserts;
 * with several sessions reporting at once, two appends can read the same
 * maximum. Every writer goes through this one process-wide mutex so the
 * inbox keeps a strict arrival order.
 */
object SessionSummaryInbox {
    private val mutex = Mutex()

    /** `/var/minis/shared/summaries` on the host side. */
    fun summariesDir(context: Context): File =
        File(context.filesDir, "minis-global/shared/summaries")

    /**
     * Insert [envelope] as one inbox message and refresh the row preview.
     * Returns the persisted row.
     */
    suspend fun append(repo: ChatRepository, envelope: String): MessageEntity = serialized {
        repo.ensureSummarySession()
        repo.appendMessage(
            sessionId = MessageSummarySession.ID,
            role = "user",
            partsJson = textPartsJson(envelope),
        )
    }

    /** Serialize a restore against live deliveries. */
    suspend fun <T> serialized(block: suspend () -> T): T = mutex.withLock { block() }

    private fun textPartsJson(text: String): String =
        """[{"type":"text","value":${JSONObject.quote(text)}}]"""
}
