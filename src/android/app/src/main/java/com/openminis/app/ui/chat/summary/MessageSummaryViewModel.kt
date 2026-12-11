package com.openminis.app.ui.chat.summary

import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.delivery.MessageSummarySession
import com.openminis.app.delivery.SessionDeliveryMarker
import com.openminis.app.delivery.SessionSummaryInbox
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import org.json.JSONArray

/**
 * [T-message-summary] One delivered report as the inbox renders it.
 *
 * [body] is the marker body (never the raw envelope). [senderTitle] is
 * blank when the sender had no title; the screen substitutes a localized
 * "Unknown source" so the resource stays out of the ViewModel.
 */
internal data class SummaryEntry(
    val id: String,
    val senderTitle: String,
    val senderId: String,
    val createdAt: Long,
    val body: String,
)

/**
 * [T-message-summary] Read-only inbox. There is no send path here: summaries
 * are written by `session_message`, and the only mutation the screen offers
 * is clearing the list.
 */
internal class MessageSummaryViewModel(
    private val repo: ChatRepository,
) : ViewModel() {

    val entries: StateFlow<List<SummaryEntry>> = repo
        .observeMessages(MessageSummarySession.ID)
        .map { rows -> rows.mapNotNull(::parseEntry) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, emptyList())

    init {
        // The row may not exist yet on a fresh install; the list screen also
        // ensures it, but opening the inbox directly must not depend on that.
        viewModelScope.launch {
            runCatching { repo.ensureSummarySession() }
        }
    }

    fun clear() {
        viewModelScope.launch {
            // Serialize against live deliveries so a summary that lands while
            // the clear runs is neither lost nor given a duplicate order.
            SessionSummaryInbox.serialized {
                repo.clearSessionMessages(MessageSummarySession.ID)
            }
        }
    }

    fun deleteMessage(id: String) {
        viewModelScope.launch {
            SessionSummaryInbox.serialized {
                repo.dao.deleteMessageById(id)
                val rows = repo.dao.loadMessages(MessageSummarySession.ID)
                val last = rows.lastOrNull()
                repo.dao.updateLastMessage(
                    MessageSummarySession.ID,
                    last?.let {
                        com.openminis.app.data.repository.ChatRepository.extractTextPreview(it.partsJson)
                    },
                    last?.createdAt ?: System.currentTimeMillis(),
                )
            }
        }
    }

    companion object {
        internal fun parseEntry(entity: MessageEntity): SummaryEntry? {
            if (entity.role != "user") return null
            val raw = runCatching { textParts(entity.partsJson) }.getOrDefault("")
            if (raw.isBlank()) return null
            val delivery = SessionDeliveryMarker.parse(raw)
            val body = delivery?.body ?: raw
            if (body.isBlank()) return null
            return SummaryEntry(
                id = entity.id,
                senderTitle = delivery?.senderTitle.orEmpty(),
                senderId = delivery?.senderId.orEmpty(),
                createdAt = entity.createdAt,
                body = body,
            )
        }

        private fun textParts(partsJson: String): String {
            val array = JSONArray(partsJson)
            val out = StringBuilder()
            for (i in 0 until array.length()) {
                val part = array.getJSONObject(i)
                if (part.optString("type") == "text") {
                    out.append(part.optString("value", ""))
                }
            }
            return out.toString()
        }

        fun factory(repo: ChatRepository): ViewModelProvider.Factory =
            object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T =
                    MessageSummaryViewModel(repo) as T
            }
    }
}
