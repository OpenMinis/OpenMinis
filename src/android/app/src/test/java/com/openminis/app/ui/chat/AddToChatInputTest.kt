package com.openminis.app.ui.chat

import android.net.Uri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/**
 * [FEAT-261112-07] "Add to Chat Input" in a preview: the previewed local file
 * goes back into the composer as an attachment, by reference.
 */
@RunWith(RobolectricTestRunner::class)
class AddToChatInputTest {

    @get:Rule val tmp = TemporaryFolder()

    @Test fun `only a local file is offered`() {
        val f = tmp.newFile("a.png")
        assertEquals(f, AddToChatInput.localFile(f))
        assertEquals(f, AddToChatInput.localFile(Uri.fromFile(f)))
        assertEquals(f, AddToChatInput.localFile(f.absolutePath))
        assertEquals(f, AddToChatInput.localFile("file://" + f.absolutePath))
        // A cached HTML page shown with a query and a fragment is still that file.
        assertEquals(f, AddToChatInput.localFile("file://" + f.absolutePath + "?v=2#top"))
        // An encoded path.
        val spaced = tmp.newFile("my report.pdf")
        assertEquals(spaced, AddToChatInput.localFile("file://" + spaced.absolutePath.replace(" ", "%20")))

        assertNull(AddToChatInput.localFile("https://example.com/a.png"))
        assertNull(AddToChatInput.localFile("http://127.0.0.1:8080/index.html"))
        assertNull(AddToChatInput.localFile(Uri.parse("content://media/external/images/1")))
        assertNull(AddToChatInput.localFile("about:blank"))
        assertNull(AddToChatInput.localFile(""))
        assertNull(AddToChatInput.localFile(null))
        assertNull(AddToChatInput.localFile(42))
        // A folder is not a file to attach.
        assertNull(AddToChatInput.localFile(tmp.root))
    }

    @Test fun `a file that is gone is still offered, and the add says so`() {
        val gone = File(tmp.root, "deleted.md")
        assertNotNull(AddToChatInput.localFile(gone))
        assertEquals(AddToChatInput.Outcome.FILE_MISSING, AddToChatInput.plan(emptyList(), gone))
        val empty = tmp.newFile("empty.txt")
        assertEquals(AddToChatInput.Outcome.ADDED, AddToChatInput.plan(emptyList(), empty))
    }

    @Test fun `the attachment points at the file itself`() {
        val f = tmp.newFile("notes.md").apply { writeText("# hi") }
        val a = AddToChatInput.attachmentFor(f)
        assertEquals("notes.md", a.fileName)
        assertEquals("file", a.uri.scheme)
        assertEquals(f.absolutePath, a.uri.path)
        assertEquals(InputAttachment.Kind.DOCUMENT, a.kind)
        assertEquals("text/markdown", a.mimeType)
    }

    @Test fun `kinds follow the picker - only images are images`() {
        fun kind(name: String) = AddToChatInput.attachmentFor(tmp.newFile(name)).kind
        assertEquals(InputAttachment.Kind.IMAGE, kind("p.png"))
        assertEquals(InputAttachment.Kind.IMAGE, kind("p.JPG"))
        assertEquals(InputAttachment.Kind.IMAGE, kind("p.webp"))
        // Video, audio and documents travel as files, as from the picker.
        assertEquals(InputAttachment.Kind.DOCUMENT, kind("v.mp4"))
        assertEquals(InputAttachment.Kind.DOCUMENT, kind("s.mp3"))
        assertEquals(InputAttachment.Kind.DOCUMENT, kind("d.pdf"))
        assertEquals(InputAttachment.Kind.DOCUMENT, kind("page.html"))
        assertEquals(InputAttachment.Kind.DOCUMENT, kind("noext"))
        assertEquals("video/mp4", AddToChatInput.attachmentFor(File(tmp.root, "v.mp4")).mimeType)
        assertEquals("application/pdf", AddToChatInput.attachmentFor(File(tmp.root, "d.pdf")).mimeType)
        assertEquals("application/octet-stream", AddToChatInput.attachmentFor(File(tmp.root, "noext")).mimeType)
    }

    @Test fun `the name is the one the preview showed`() {
        // A sent attachment is stored under an id; its preview is titled with
        // the name the user gave it, and that is the name to attach.
        val stored = tmp.newFile("17e6ff27-af08-4868-8fd0-1c2d3e4f5a6b.md")
        assertEquals("notes.md", AddToChatInput.attachmentFor(stored, "notes.md").fileName)
        assertEquals(stored.absolutePath, AddToChatInput.attachmentFor(stored, "notes.md").uri.path)
        assertEquals("text/markdown", AddToChatInput.attachmentFor(stored, "notes.md").mimeType)
        assertEquals("Report.PDF", AddToChatInput.attachmentFor(tmp.newFile("x1.pdf"), "Report.PDF").fileName)
        // A title that is not this file's name (an image's alt text, a path,
        // another type) is not used.
        val image = tmp.newFile("chart.png")
        assertEquals("chart.png", AddToChatInput.attachmentFor(image, "Sales by quarter").fileName)
        assertEquals("chart.png", AddToChatInput.attachmentFor(image, "chart.jpg").fileName)
        assertEquals("chart.png", AddToChatInput.attachmentFor(image, "").fileName)
        assertEquals("chart.png", AddToChatInput.attachmentFor(image, null).fileName)
        assertEquals("b.png", AddToChatInput.attachmentFor(image, "../a/b.png").fileName)
    }

    @Test fun `the same file is not added twice`() {
        val f = tmp.newFile("a.png").apply { writeBytes(byteArrayOf(1)) }
        val other = tmp.newFile("b.png").apply { writeBytes(byteArrayOf(1)) }
        val held = listOf(AddToChatInput.attachmentFor(f))
        assertEquals(AddToChatInput.Outcome.ALREADY_THERE, AddToChatInput.plan(held, f))
        // The same file reached by another spelling of its path.
        val dotted = File(f.parentFile, "./" + f.name)
        assertEquals(AddToChatInput.Outcome.ALREADY_THERE, AddToChatInput.plan(held, dotted))
        assertEquals(AddToChatInput.Outcome.ADDED, AddToChatInput.plan(held, other))
        // A picked (content://) attachment with the same name is another file.
        val picked = InputAttachment(
            fileName = "a.png",
            uri = Uri.parse("content://media/external/images/1"),
            mimeType = "image/png",
            kind = InputAttachment.Kind.IMAGE,
        )
        assertEquals(AddToChatInput.Outcome.ADDED, AddToChatInput.plan(listOf(picked), f))
    }

    @Test fun `no chat to add to means no menu item`() {
        val f = tmp.newFile("a.png")
        ChatViewModelStore.setActiveSession(null)
        assertTrue(!AddToChatInput.available(f, sessionId = null))
        // A session id alone is not enough either: its chat must be alive.
        assertTrue(!AddToChatInput.available(f, sessionId = "no-such-session"))
        assertTrue(!AddToChatInput.available("https://example.com/a.png", sessionId = "no-such-session"))
    }
}
