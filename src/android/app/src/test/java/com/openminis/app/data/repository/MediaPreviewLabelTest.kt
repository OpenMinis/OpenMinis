package com.openminis.app.data.repository

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261111-06] Attachment-only rows preview by attachment type, not always "[Image]". */
class MediaPreviewLabelTest {

    private fun preview(json: String) = ChatRepository.extractTextPreview(json)

    private fun ref(mime: String? = null, name: String? = null, path: String? = "media/a1") = JSONObject().apply {
        put("id", "a1")
        if (path != null) put("relativePath", path)
        if (mime != null) put("mimeType", mime)
        if (name != null) put("originalFileName", name)
    }

    private fun part(v: JSONObject) = """{"type":"mediaRef","value":$v}"""

    private val attachedFiles =
        """{"type":"text","value":"<user-attached-files>\n<file path=\"/root/uploads/report.pdf\" />\n</user-attached-files>"}"""

    @Test
    fun `a lone pdf previews as its file name, not as an image`() {
        val row = "[${part(ref("application/pdf", "双十一清单.pdf"))},$attachedFiles]"
        assertEquals("[File] 双十一清单.pdf", preview(row))
    }

    @Test
    fun `image video and audio get their own labels`() {
        assertEquals("[Image]", preview("[${part(ref("image/jpeg", "IMG_1.jpg"))}]"))
        assertEquals("[Video]", preview("[${part(ref("video/mp4", "clip.mp4"))}]"))
        assertEquals("[Audio]", preview("[${part(ref("audio/mpeg", "voice.mp3"))}]"))
    }

    @Test
    fun `a file without a name previews as File alone`() {
        assertEquals("[File]", preview("[${part(ref("application/zip"))}]"))
        assertEquals("[File]", MediaPreviewLabel.of(null))
    }

    @Test
    fun `text in the row still wins`() {
        val row = """[{"type":"text","value":"看看这个"},${part(ref("application/pdf", "a.pdf"))}]"""
        assertEquals("看看这个", preview(row))
    }

    @Test
    fun `old rows without a mime type fall back to the extension, then to File`() {
        assertEquals("[Image]", MediaPreviewLabel.of(ref(name = "photo.HEIC")))
        assertEquals("[Video]", MediaPreviewLabel.of(ref(path = "media/x.mov")))
        assertEquals("[Audio]", MediaPreviewLabel.of(ref(mime = "application/octet-stream", name = "rec.m4a")))
        assertEquals("[File] notes.txt", MediaPreviewLabel.of(ref(name = "notes.txt")))
        assertEquals("[File]", MediaPreviewLabel.of(ref(path = "media/blob")))
        assertEquals("[File]", MediaPreviewLabel.of(ref(path = "media.d/blob")))
    }

    @Test
    fun `the first attachment decides a mixed row`() {
        val row = "[${part(ref("application/pdf", "a.pdf"))},${part(ref("image/png", "b.png"))}]"
        assertEquals("[File] a.pdf", preview(row))
        val row2 = "[${part(ref("image/png", "b.png"))},${part(ref("application/pdf", "a.pdf"))}]"
        assertEquals("[Image]", preview(row2))
    }

    @Test
    fun `a long file name stays within the preview ceiling`() {
        val label = MediaPreviewLabel.of(ref("application/pdf", "x".repeat(300) + ".pdf"))
        assertEquals(MediaPreviewLabel.MAX_LENGTH, label.length)
        assertTrue(label.startsWith("[File] x"))
        assertTrue(label.endsWith("…"))
    }
}
