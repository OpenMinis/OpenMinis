package com.openminis.app.data.repository

import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.BubbleRowLocator
import com.openminis.app.ui.chat.ChatPartsJson
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FIX-261121-10] (OpenMinis/OpenMinis#593) A file attachment has no part in
 * the stored message; its card is rebuilt from the `<user-attached-files>`
 * text, as on iOS. Messages stored earlier, with a `mediaRef` part for the
 * file, are recognised by that part and read the old way.
 */
@RunWith(RobolectricTestRunner::class)
class AttachedFilesInventoryTest {

    private fun xml(vararg names: String, note: String? = null) = buildString {
        append("<user-attached-files>\n")
        for (n in names) {
            append("  <file path=\"/var/minis/attachments/uploads/$n\" url=\"minis://attachments/uploads/$n\" size=\"5000\" modified=\"2026-11-21T08:00:00Z\" />\n")
        }
        if (note != null) append("  <!-- $note -->\n")
        append("</user-attached-files>")
    }

    private fun text(value: String) = JSONObject().put("type", "text").put("value", value)

    private fun ref(mime: String, relativePath: String, name: String? = null, linuxPath: String? = null, store: String? = null) =
        JSONObject().put("type", "mediaRef").put(
            "value",
            JSONObject().put("id", "i").put("relativePath", relativePath).put("mimeType", mime).apply {
                if (name != null) put("originalFileName", name)
                if (linuxPath != null) put("linuxPath", linuxPath)
                if (store != null) put("store", store)
            },
        )

    private fun parts(vararg p: JSONObject) = JSONArray().apply { p.forEach { put(it) } }

    private fun names(parts: JSONArray) = AttachedFilesInventory.uploadedFiles(parts).map { it.name }

    // -- the parser -----------------------------------------------------------

    @Test fun `the lines of the block are read in order, with their sizes`() {
        val e = AttachedFilesInventory.entries("hello\n" + xml("a.zip", "b_1.pdf"))
        assertEquals(listOf("/var/minis/attachments/uploads/a.zip", "/var/minis/attachments/uploads/b_1.pdf"), e.map { it.linuxPath })
        assertEquals(listOf(5000L, 5000L), e.map { it.size })
        assertEquals(listOf("a.zip", "b_1.pdf"), e.map { it.name })
    }

    @Test fun `text without the block has no entries, and a file tag outside it is not one`() {
        assertEquals(0, AttachedFilesInventory.entries("just text").size)
        assertEquals(0, AttachedFilesInventory.entries("<file path=\"/var/minis/attachments/uploads/x.zip\" />").size)
        assertEquals(1, AttachedFilesInventory.entries(xml("a.zip") + "\n<file path=\"/var/minis/attachments/uploads/x.zip\" />").size)
    }

    @Test fun `a block that was cut off is read to its end`() {
        val cut = xml("a.zip", "b.zip").removeSuffix("</user-attached-files>")
        assertEquals(listOf("a.zip", "b.zip"), AttachedFilesInventory.entries(cut).map { it.name })
    }

    @Test fun `a comment line in the block is not a file`() {
        val e = AttachedFilesInventory.entries(xml("fake.jpg", note = "/var/minis/attachments/uploads/fake.jpg was attached as an image but could not be decoded"))
        assertEquals(listOf("fake.jpg"), e.map { it.name })
    }

    @Test fun `what iOS writes is read the same way`() {
        // iOS AttachmentFileTag.line: the same attributes; names are not sanitised to ASCII.
        val ios = "<user-attached-files>\n  <file path=\"/var/minis/attachments/uploads/报告 final.pdf\" url=\"minis://attachments/uploads/%E6%8A%A5%E5%91%8A%20final.pdf\" size=\"1234\" modified=\"2026-11-20T01:02:03Z\"/>\n</user-attached-files>"
        val e = AttachedFilesInventory.uploadedFiles(parts(text("看这个"), text(ios))).single()
        assertEquals("报告 final.pdf", e.name)
        assertEquals(1234L, e.size)
    }

    @Test fun `only a plain name directly in the uploads folder becomes a file`() {
        assertEquals("a.zip", AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/a.zip"))
        assertNull(AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/../../../databases/minis.db"))
        assertNull(AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/sub/a.zip"))
        assertNull(AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/.."))
        assertNull(AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/"))
        assertNull(AttachedFilesInventory.uploadName("/var/minis/workspace/a.zip"))
        val bad = "<user-attached-files>\n  <file path=\"/var/minis/attachments/uploads/../../x\" />\n  <file path=\"/var/minis/workspace/y\" />\n</user-attached-files>"
        assertEquals(emptyList<String>(), names(parts(text(bad))))
    }

    // -- which messages take their cards from the text -------------------------

    @Test fun `a new message - a file has no part and gets its card from the text`() {
        assertEquals(listOf("notes.zip", "b.pdf"), names(parts(text("see"), text(xml("notes.zip", "b.pdf")))))
        assertEquals("a file-only message", listOf("notes.zip"), names(parts(text(""), text(xml("notes.zip")))))
    }

    @Test fun `an old message - a media-store part for the file means the text is not consulted`() {
        // Before FIX-261121-07: the part names the media copy, the text names the uploads copy.
        val old = parts(text("see"), ref("application/zip", "2026/11/01/s1/u1.zip", name = "notes.zip"), text(xml("notes.zip")))
        assertEquals(emptyList<String>(), names(old))
    }

    @Test fun `a store-uploads part is an old message too`() {
        val dev = parts(
            text("see"),
            ref("application/zip", "../minis-sessions/s1/attachments/uploads/notes.zip", name = "notes.zip",
                linuxPath = "/var/minis/attachments/uploads/notes.zip", store = "uploads"),
            text(xml("notes.zip")),
        )
        assertEquals(emptyList<String>(), names(dev))
    }

    @Test fun `an image keeps its part, and its line is not a second card`() {
        val img = ref("image/jpeg", "2026/11/21/s1/u1.jpg", name = "photo.jpg", linuxPath = "/var/minis/attachments/uploads/photo.jpg")
        assertEquals(emptyList<String>(), names(parts(text("look"), img, text(xml("photo.jpg")))))
        assertEquals("image and file together", listOf("notes.zip"), names(parts(text("look"), img, text(xml("photo.jpg", "notes.zip")))))
    }

    @Test fun `an image part without a path covers the image lines by kind`() {
        val img = ref("image/png", "2026/05/01/s1/u1.png", name = "shot.png")
        assertEquals(listOf("notes.zip"), names(parts(text("look"), img, text(xml("shot.png", "notes.zip")))))
    }

    @Test fun `a pasted block is content, not an old file part`() {
        val pasted = ref("text/plain", "2026/11/21/s1/p1.txt", name = "Pasted#1.txt")
        assertEquals(listOf("notes.zip"), names(parts(text("a"), pasted, text("b"), text(xml("notes.zip")))))
        assertEquals(emptyList<String>(), names(parts(text("a"), pasted, text("b"))))
    }

    @Test fun `messages that are not user files give nothing`() {
        assertEquals(emptyList<String>(), names(parts(text("plain"))))
        assertEquals(emptyList<String>(), AttachedFilesInventory.uploadedFiles("not json <user-attached-files>"))
        assertEquals(emptyList<String>(), AttachedFilesInventory.uploadedFiles("[]").map { it.name })
    }

    // -- the readers ------------------------------------------------------------

    private fun stored(body: String, xml: String?) = ChatPartsJson.buildUserPartsJson(body, emptyList(), xml)

    @Test fun `the chat list previews a file-only message by name and kind`() {
        assertEquals("[File] notes.zip", ChatRepository.extractTextPreview(stored("", xml("notes.zip"))))
        assertEquals("[Video]", ChatRepository.extractTextPreview(stored("", xml("clip.mp4"))))
        assertEquals("a caption wins", "see this", ChatRepository.extractTextPreview(stored("see this", xml("notes.zip"))))
        assertEquals("[File] notes.zip", MediaPreviewLabel.ofName("notes.zip"))
        assertEquals("[File]", MediaPreviewLabel.ofName(""))
        assertTrue(MediaPreviewLabel.ofName("a".repeat(300) + ".zip").length <= MediaPreviewLabel.MAX_LENGTH)
    }

    @Test fun `an old file-only message previews as before`() {
        val old = ChatPartsJson.buildUserPartsJson(
            "", listOf(ref("application/zip", "2026/11/01/s1/u1.zip", name = "notes.zip").toString()), xml("notes_1.zip"),
        )
        assertEquals("[File] notes.zip", ChatRepository.extractTextPreview(old))
    }

    @Test fun `a file-only message is a bubble`() {
        assertTrue(BubbleRowLocator.isVisibleUserRow(stored("", xml("notes.zip"))))
        assertTrue(BubbleRowLocator.isVisibleUserRow(stored("hi", null)))
        // A row that is only the inventory of an image-less, file-less turn stays invisible.
        assertFalse(BubbleRowLocator.isVisibleUserRow(stored("", "<user-attached-files>\n</user-attached-files>")))
        assertFalse(BubbleRowLocator.isVisibleUserRow("[{\"type\":\"text\",\"value\":\"<system-reminder>x</system-reminder>\"}]"))
    }

    @Test fun `the export counts a file that has no part`() {
        val src = ProductionSources.read("share/SessionExporter.kt")
        assertEquals(2, src.split("AttachedFilesInventory.uploadedFiles(row.partsJson).size").size - 1)
    }

    @Test fun `edit and resend take the card's file, which is the uploads file`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val edit = vm.substringAfter("[T-android-edit-loses-attachments] Restore the message's attachments").substringBefore("Replace rather than append")
        assertTrue(edit.contains("msg.attachmentUris.forEachIndexed { i, uri ->"))
        assertTrue(edit.contains("val name = msg.attachmentNames.getOrNull(msg.imageUris.size + i)"))
    }
}
