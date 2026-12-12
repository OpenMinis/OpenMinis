package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261126-07] Found on the Pixel 6 (TEST-261126-01): a message with no
 * text and only an attachment over the limit had the attachment left out
 * and was still stored and sent EMPTY; the model answered it and the chat
 * showed two replies in a row. Nothing is sent now.
 */
class EmptySendAfterLeftOutTest {
    private val mb = AttachmentLimits.MB

    @Test
    fun `all attachments over the limit by their declared size`() {
        assertTrue(AttachmentLimits.allDeclaredTooLarge(listOf((101 * mb) to true)))
        assertTrue(AttachmentLimits.allDeclaredTooLarge(listOf((101 * mb) to true, (513 * mb) to false)))
        assertFalse("one fits", AttachmentLimits.allDeclaredTooLarge(listOf((101 * mb) to true, (1 * mb) to true)))
        assertFalse("a 101 MB file is not an image", AttachmentLimits.allDeclaredTooLarge(listOf((101 * mb) to false)))
        assertFalse("unknown size is decided during the copy", AttachmentLimits.allDeclaredTooLarge(listOf(null to true)))
        assertFalse("no attachments", AttachmentLimits.allDeclaredTooLarge(emptyList()))
    }

    private fun prepared(names: List<String> = emptyList(), xml: String? = null, refs: List<String> = emptyList()) =
        PreparedAttachments(
            imageParts = emptyList(), imageUris = emptyList(), attachmentNames = names, mediaRefPartsJson = refs,
            imageUploadPaths = emptyList(), attachedFilesXml = xml, nonImageUris = emptyList(),
        )

    @Test
    fun `prepared attachments are empty only when nothing was kept`() {
        assertTrue(prepared().isEmpty)
        assertFalse(prepared(names = listOf("a.pdf")).isEmpty)
        assertFalse(prepared(xml = "<user-attached-files/>").isEmpty)
        assertFalse(prepared(refs = listOf("{}")).isEmpty)
    }

    @Test
    fun `the send checks before storing anything and again after the ingest`() {
        val src = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val up = src.indexOf("AttachmentLimits.allDeclaredTooLarge(promptAttachments")
        val claim = src.indexOf("_isStreaming.value = true\n", up)
        assertTrue("up-front check exists", up > 0)
        assertTrue("it runs before the send claims the stream", claim > up)
        assertTrue(src.contains("return SubmitOutcome.Rejected(\"attachments_too_large\")"))
        val after = src.indexOf("if (trimmed.isBlank() && currentAttachments.isNotEmpty() && prepared.isEmpty)")
        val append = src.indexOf("chatRepository.appendMessage(activeSessionId, \"user\", userPartsJson", after)
        assertTrue("post-ingest check exists", after > 0)
        assertTrue("it runs before the user message is stored", append > after)
        assertEquals(1, Regex("prepared\\.isEmpty\\)").findAll(src).count())
    }
}
