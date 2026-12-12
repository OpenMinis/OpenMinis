package com.openminis.app.ui.chat

import android.net.Uri
import java.util.UUID

data class InputAttachment(
    val id: String = UUID.randomUUID().toString(),
    val fileName: String,
    val uri: Uri,
    val mimeType: String,
    val kind: Kind,
    /**
     * [FIX-261122-03] The message this attachment was put back from by an
     * edit, else null. Such an attachment may be sent as the file that
     * message already stored instead of a new copy ([EditResendReuse]).
     */
    val fromMessageId: String? = null,
) {
    enum class Kind { IMAGE, DOCUMENT }

    val isImage: Boolean get() = kind == Kind.IMAGE
}
