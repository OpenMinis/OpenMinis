package com.openminis.app.ui.chat

import android.net.Uri
import com.openminis.app.data.storage.MediaStore
import com.openminis.app.imagerepro.ImageRealFixtures
import com.openminis.app.imagerepro.ImageRealJvmCodec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.ByteArrayInputStream
import java.io.File

/**
 * [FIX-261122-03] Edit and resend sends the files the edited message stored:
 * no second copy in uploads, no `_1` name (so the card keeps the name), no
 * second model copy of an image. These run the real ingest with the
 * attachments [ChatViewModel.editMessage] puts back, and hold the edges:
 * Stop does not delete a reused file, a new file of the same name still gets
 * its own name, a file outside this session's uploads folder (symlink, `..`,
 * another session) is copied, older records are matched by name and size,
 * and a file the agent removed falls back to the copy it always was.
 */
@RunWith(RobolectricTestRunner::class)
class EditResendReuseTest {

    private val F = ImageRealFixtures
    private val context get() = RuntimeEnvironment.getApplication()
    private val filesDir get() = context.filesDir
    private lateinit var store: MediaStore
    private val sid = "0a000000-0000-4000-8000-00000000e1e1"
    private val sid2 = "0a000000-0000-4000-8000-00000000e2e2"
    private val sessions get() = File(filesDir, "minis-sessions")
    private val pdf = "%PDF-1.4 five pages".toByteArray()

    @Before fun setUp() { wipe(); store = MediaStore(context) }
    @After fun tearDown() = wipe()

    private fun wipe() {
        File(filesDir, "media").deleteRecursively()
        sessions.deleteRecursively()
        File(filesDir, "outside").deleteRecursively()
    }

    private fun uploads(s: String = sid) = UploadedFileRef.uploadsDir(filesDir, s)
    private fun uploadNames(s: String = sid) = uploads(s).listFiles()?.map { it.name }?.sorted() ?: emptyList()
    private fun modelCopies(s: String = sid) = File(sessions, "$s/attachments").listFiles()?.filter { it.isFile }?.map { it.name }?.sorted() ?: emptyList()

    private fun picked(name: String, image: Boolean = false) = InputAttachment(
        fileName = name, uri = Uri.parse("content://test/$name"),
        mimeType = if (image) "image/jpeg" else "application/pdf",
        kind = if (image) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
    )

    /** What editMessage puts back: the stored file's uri, marked with the message. */
    private fun restored(name: String, file: File, image: Boolean = false) = InputAttachment(
        fileName = name, uri = Uri.fromFile(file),
        mimeType = if (image) "image/jpeg" else "application/pdf",
        kind = if (image) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
        fromMessageId = "m1",
    )

    private class Opened : RuntimeException()

    private fun prepare(
        attachments: List<InputAttachment>,
        bodies: Map<String, ByteArray> = emptyMap(),
        source: EditResendReuse.Source? = null,
        check: () -> Unit = {},
        unsaved: MutableList<String> = mutableListOf(),
        opened: MutableList<String> = mutableListOf(),
        s: String = sid,
    ) = ChatAttachmentIngest.prepare(
        attachments = attachments,
        sessionId = s,
        filesDir = filesDir,
        mediaStore = store,
        openStream = { a ->
            opened += a.fileName
            if (a.uri.scheme == "file") a.uri.path?.let { File(it) }?.takeIf { it.isFile }?.inputStream()
            else bodies[a.fileName]?.let { ByteArrayInputStream(it) }
        },
        clockMs = { 1_794_000_000_000L },
        onBudgetMutated = {},
        fileUri = { Uri.fromFile(it) },
        onUnsaved = { unsaved += it },
        checkCancelled = check,
        reuseSource = source,
    )

    /** The parts the first send stored, as a row would hold them. */
    private fun rowOf(p: PreparedAttachments): EditResendReuse.Source {
        val arr = JSONArray()
        p.mediaRefPartsJson.forEach { arr.put(JSONObject(it)) }
        arr.put(JSONObject().put("type", "text").put("value", "What is on page 1?\n" + (p.attachedFilesXml ?: "")))
        return EditResendReuse.Source.of(listOf(arr.toString()))
    }

    // -- (a) records since FIX-261121-07/-11 ----------------------------------

    @Test fun `a pdf is resent as the stored file - no copy, no _1, the card keeps its name`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        val opened = mutableListOf<String>()
        val again = prepare(listOf(restored("report5.pdf", File(uploads(), "report5.pdf"))), source = rowOf(first), opened = opened)
        assertEquals(listOf("report5.pdf"), uploadNames())
        assertEquals("not read again", emptyList<String>(), opened)
        assertEquals(listOf("report5.pdf"), again.attachmentNames)
        // Named as the app names it everywhere, not by its canonical path.
        assertEquals(first.nonImageUris, again.nonImageUris)
        assertTrue(again.attachedFilesXml!!.contains("path=\"/var/minis/attachments/uploads/report5.pdf\""))
        assertTrue(again.attachedFilesXml!!.contains("size=\"${pdf.size}\""))
        assertFalse(again.attachedFilesXml!!.contains("_1"))
        // The card of the resent message, rebuilt from its text, reads the original name.
        val row = JSONArray().put(JSONObject().put("type", "text").put("value", "q\n" + again.attachedFilesXml))
        assertEquals(listOf("report5.pdf"), com.openminis.app.data.repository.AttachedFilesInventory.uploadedFiles(row).map { it.name })
    }

    @Test fun `an image is resent with its stored original and model copy - nothing new on disk`() = ImageRealJvmCodec.with {
        val raw = F.jpeg(3000, 2000)
        val first = prepare(listOf(picked("img_a.jpg", image = true)), mapOf("img_a.jpg" to raw))
        val copiesBefore = modelCopies()
        val opened = mutableListOf<String>()
        val again = prepare(listOf(restored("img_a.jpg", File(uploads(), "img_a.jpg"), image = true)), source = rowOf(first), opened = opened)
        assertEquals(listOf("img_a.jpg"), uploadNames())
        assertEquals("no second model copy", copiesBefore, modelCopies())
        assertEquals(emptyList<String>(), opened)
        assertArrayEquals(first.imageParts.single().data, again.imageParts.single().data)
        assertEquals(first.imageParts.single().mimeType, again.imageParts.single().mimeType)
        assertEquals(JSONObject(first.mediaRefPartsJson.single()).toString(), JSONObject(again.mediaRefPartsJson.single()).toString())
        assertEquals(first.imageModelNotes, again.imageModelNotes)
        assertNotNull("downscaled image keeps its note", again.imageModelNotes.single())
        assertEquals(first.imageUris, again.imageUris)
        assertEquals(first.imageUploadPaths, again.imageUploadPaths)
        assertEquals(listOf("img_a.jpg"), again.attachmentNames)
        assertTrue(again.attachedFilesXml!!.contains("size=\"${raw.size}\""))
    }

    @Test fun `without the stored row an image reuses the original and writes only a model copy`() = ImageRealJvmCodec.with {
        prepare(listOf(picked("img_a.jpg", image = true)), mapOf("img_a.jpg" to F.jpeg(1200, 900)))
        val again = prepare(listOf(restored("img_a.jpg", File(uploads(), "img_a.jpg"), image = true)), source = null)
        assertEquals(listOf("img_a.jpg"), uploadNames())
        assertEquals(2, modelCopies().size)
        assertEquals(listOf("/var/minis/attachments/uploads/img_a.jpg"), again.imageUploadPaths)
    }

    @Test fun `a file the agent changed in place is sent as it is now`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        val changed = "%PDF-1.4 edited by the agent, longer".toByteArray()
        File(uploads(), "report5.pdf").writeBytes(changed)
        val again = prepare(listOf(restored("report5.pdf", File(uploads(), "report5.pdf"))), source = rowOf(first))
        assertEquals(listOf("report5.pdf"), uploadNames())
        assertTrue(again.attachedFilesXml!!.contains("size=\"${changed.size}\""))
    }

    // -- the risks --------------------------------------------------------------

    @Test fun `Stop during the resend removes what it copied but never the reused file`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        val stop = RuntimeException("stopped")
        var calls = 0
        try {
            prepare(
                listOf(restored("report5.pdf", File(uploads(), "report5.pdf")), picked("new.pdf")),
                mapOf("new.pdf" to ByteArray(300_000) { 1 }),
                source = rowOf(first),
                check = { if (++calls > 3) throw stop },
            )
            throw AssertionError("not stopped")
        } catch (e: RuntimeException) {
            assertTrue(e === stop)
        }
        assertEquals(listOf("report5.pdf"), uploadNames())
        assertArrayEquals(pdf, File(uploads(), "report5.pdf").readBytes())
    }

    @Test fun `Stop during an image resend keeps the reused original and model copy`() = ImageRealJvmCodec.with {
        val first = prepare(listOf(picked("img_a.jpg", image = true)), mapOf("img_a.jpg" to F.jpeg(1200, 900)))
        val copies = modelCopies()
        val stop = RuntimeException("stopped")
        var calls = 0
        try {
            prepare(
                listOf(restored("img_a.jpg", File(uploads(), "img_a.jpg"), image = true), picked("b.jpg", image = true)),
                mapOf("b.jpg" to F.jpeg(1200, 900)),
                source = rowOf(first),
                check = { if (++calls > 3) throw stop },
            )
            throw AssertionError("not stopped")
        } catch (e: RuntimeException) {
            assertTrue(e === stop)
        }
        assertEquals(listOf("img_a.jpg"), uploadNames())
        assertEquals(copies, modelCopies())
    }

    @Test fun `a new attachment with the same name added while editing still gets its own name`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        val other = "%PDF-1.4 another file".toByteArray()
        val again = prepare(
            listOf(restored("report5.pdf", File(uploads(), "report5.pdf")), picked("report5.pdf")),
            mapOf("report5.pdf" to other),
            source = rowOf(first),
        )
        assertEquals(listOf("report5.pdf", "report5_1.pdf"), uploadNames())
        assertEquals(listOf("report5.pdf", "report5_1.pdf"), again.attachmentNames)
        assertArrayEquals(pdf, File(uploads(), "report5.pdf").readBytes())
        assertArrayEquals(other, File(uploads(), "report5_1.pdf").readBytes())
    }

    @Test fun `an attachment removed or replaced in the composer is simply not sent - the stored file stays`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        // Removed: the composer holds nothing from the message; a replacement is a new pick.
        val again = prepare(listOf(picked("other.pdf")), mapOf("other.pdf" to "x".toByteArray()), source = rowOf(first))
        assertEquals(listOf("other.pdf"), again.attachmentNames)
        assertEquals(listOf("other.pdf", "report5.pdf"), uploadNames())
    }

    @Test fun `the same stored file restored twice is reused once and copied once`() {
        val first = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        val f = File(uploads(), "report5.pdf")
        val again = prepare(listOf(restored("report5.pdf", f), restored("report5.pdf", f)), source = rowOf(first))
        assertEquals(listOf("report5.pdf", "report5_1.pdf"), again.attachmentNames)
    }

    @Test fun `a file the agent deleted fails as it did before, and an image falls back to a copy of its tile`() = ImageRealJvmCodec.with {
        val firstPdf = prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf))
        File(uploads(), "report5.pdf").delete()
        val unsaved = mutableListOf<String>()
        val again = prepare(listOf(restored("report5.pdf", File(uploads(), "report5.pdf"))), source = rowOf(firstPdf), unsaved = unsaved)
        assertEquals(listOf("report5.pdf"), unsaved)
        assertNull(again.attachedFilesXml)

        val first = prepare(listOf(picked("img_a.jpg", image = true)), mapOf("img_a.jpg" to F.jpeg(1200, 900)))
        File(uploads(), "img_a.jpg").delete()
        // editMessage puts the model copy back when the original is gone.
        val tile = EditResendReuse.localFile(first.imageUris.single())!!
        val img = prepare(listOf(restored("img_a.jpg", tile, image = true)), source = rowOf(first))
        assertEquals("copied under its own name again", listOf("img_a.jpg"), uploadNames())
        assertEquals(listOf("/var/minis/attachments/uploads/img_a.jpg"), img.imageUploadPaths)
        assertTrue("the tile it was copied from is still there", tile.isFile)
    }

    @Test fun `a symlink in uploads that points outside is copied, not reused`() {
        val outside = File(filesDir, "outside").apply { mkdirs() }
        val target = File(outside, "secret.pdf").apply { writeBytes(pdf) }
        uploads().mkdirs()
        val link = File(uploads(), "link.pdf")
        java.nio.file.Files.createSymbolicLink(link.toPath(), target.toPath())
        val a = restored("link.pdf", link)
        assertNull(EditResendReuse.resolve(a, uploads(), sessions, sid, null, mutableSetOf()))
    }

    @Test fun `another session's uploads, a dot-dot path and an unmarked attachment are not reused`() {
        prepare(listOf(picked("report5.pdf")), mapOf("report5.pdf" to pdf), s = sid2)
        val foreign = File(uploads(sid2), "report5.pdf")
        assertNull(EditResendReuse.resolve(restored("report5.pdf", foreign), uploads(), sessions, sid, null, mutableSetOf()))
        uploads().mkdirs()
        val dotdot = File(uploads(), "../../../$sid2/attachments/uploads/report5.pdf")
        assertTrue("the path really reaches the other session's file", dotdot.isFile)
        assertNull(EditResendReuse.resolve(restored("report5.pdf", dotdot), uploads(), sessions, sid, null, mutableSetOf()))
        prepare(listOf(picked("own.pdf")), mapOf("own.pdf" to pdf))
        val own = File(uploads(), "own.pdf")
        assertNull("only what an edit restored", EditResendReuse.resolve(restored("own.pdf", own).copy(fromMessageId = null), uploads(), sessions, sid, null, mutableSetOf()))
        assertNotNull(EditResendReuse.resolve(restored("own.pdf", own), uploads(), sessions, sid, null, mutableSetOf()))
    }

    @Test fun `an image part whose model copy name tries to leave the session folder is not used`() = ImageRealJvmCodec.with {
        val first = prepare(listOf(picked("img_a.jpg", image = true)), mapOf("img_a.jpg" to F.jpeg(1200, 900)))
        val part = JSONObject(first.mediaRefPartsJson.single())
        part.getJSONObject("value").put("relativePath", "$sid/attachments/../../$sid2/attachments/x.jpg")
        val arr = JSONArray().put(part)
        val plan = EditResendReuse.resolve(
            restored("img_a.jpg", File(uploads(), "img_a.jpg"), image = true),
            uploads(), sessions, sid, EditResendReuse.Source.of(listOf(arr.toString())), mutableSetOf(),
        )!!
        assertNull(plan.modelPart)
    }

    // -- (b) older records: the file came back from the media store ----------------

    private fun mediaFile(name: String, bytes: ByteArray): File =
        File(store.mediaBaseDir, "2026/11/22/$sid/$name").apply { parentFile!!.mkdirs(); writeBytes(bytes) }

    private fun oldRow(vararg uploadsNames: Pair<String, Int>): EditResendReuse.Source {
        val xml = buildString {
            append("<user-attached-files>\n")
            for ((n, size) in uploadsNames) append("  <file path=\"/var/minis/attachments/uploads/$n\" url=\"minis://attachments/uploads/$n\" size=\"$size\" modified=\"2026-11-01T00:00:00Z\" />\n")
            append("</user-attached-files>")
        }
        val arr = JSONArray()
            .put(JSONObject().put("type", "mediaRef").put("value", JSONObject().put("id", "x").put("relativePath", "2026/11/22/$sid/a.pdf").put("mimeType", "application/pdf").put("originalFileName", "report 5.pdf")))
            .put(JSONObject().put("type", "text").put("value", "q\n$xml"))
        return EditResendReuse.Source.of(listOf(arr.toString()))
    }

    @Test fun `an older record reuses the uploads file its message listed, matched by name and size`() {
        uploads().mkdirs()
        File(uploads(), "report_5.pdf").writeBytes(pdf)
        val media = mediaFile("a.pdf", pdf)
        val opened = mutableListOf<String>()
        val again = prepare(listOf(restored("report 5.pdf", media)), source = oldRow("report_5.pdf" to pdf.size), opened = opened)
        assertEquals(listOf("report_5.pdf"), uploadNames())
        assertEquals(emptyList<String>(), opened)
        assertEquals(listOf("report_5.pdf"), again.attachmentNames)
    }

    @Test fun `an older record whose uploads file is an earlier _N name is matched too`() {
        uploads().mkdirs()
        File(uploads(), "report_5_1.pdf").writeBytes(pdf)
        val again = prepare(listOf(restored("report 5.pdf", mediaFile("a.pdf", pdf))), source = oldRow("report_5_1.pdf" to pdf.size))
        assertEquals(listOf("report_5_1.pdf"), again.attachmentNames)
        assertEquals(listOf("report_5_1.pdf"), uploadNames())
    }

    @Test fun `an older record whose uploads file changed size, or has another name, is copied as before`() {
        uploads().mkdirs()
        File(uploads(), "report_5.pdf").writeBytes("changed".toByteArray())
        val again = prepare(listOf(restored("report 5.pdf", mediaFile("a.pdf", pdf))), source = oldRow("report_5.pdf" to pdf.size))
        // [FIX-261203-02] #634: the new copy keeps the real name, so it no
        // longer collides with the old ASCII-only report_5.pdf (was report_5_1.pdf).
        assertEquals(listOf("report 5.pdf"), again.attachmentNames)

        wipe(); store = MediaStore(context); uploads().mkdirs()
        File(uploads(), "unrelated.pdf").writeBytes(pdf)
        val other = prepare(listOf(restored("report 5.pdf", mediaFile("a.pdf", pdf))), source = oldRow("unrelated.pdf" to pdf.size))
        assertEquals(listOf("report 5.pdf"), other.attachmentNames)
    }

    @Test fun `an older image record reuses its uploads original and writes one model copy`() = ImageRealJvmCodec.with {
        val raw = F.jpeg(1200, 900)
        uploads().mkdirs()
        File(uploads(), "img_a.jpg").writeBytes(raw)
        val again = prepare(listOf(restored("img_a.jpg", mediaFile("u.jpg", raw), image = true)), source = oldRow("img_a.jpg" to raw.size))
        assertEquals(listOf("img_a.jpg"), uploadNames())
        assertEquals(1, modelCopies().size)
        assertEquals(listOf("/var/minis/attachments/uploads/img_a.jpg"), again.imageUploadPaths)
    }

    @Test fun `a mixed message reuses the new-form file and the older-form file in one resend`() {
        val first = prepare(listOf(picked("new.pdf")), mapOf("new.pdf" to pdf))
        File(uploads(), "old.pdf").writeBytes("old bytes".toByteArray())
        val src = EditResendReuse.Source.of(listOf(
            JSONArray().put(JSONObject().put("type", "text").put("value", first.attachedFilesXml!! + "\n" +
                "<user-attached-files>\n  <file path=\"/var/minis/attachments/uploads/old.pdf\" url=\"minis://attachments/uploads/old.pdf\" size=\"9\" modified=\"x\" />\n</user-attached-files>")).toString(),
        ))
        val again = prepare(
            listOf(restored("new.pdf", File(uploads(), "new.pdf")), restored("old.pdf", mediaFile("o.pdf", "old bytes".toByteArray()))),
            source = src,
        )
        assertEquals(listOf("new.pdf", "old.pdf"), again.attachmentNames)
        assertEquals(listOf("new.pdf", "old.pdf"), uploadNames())
    }

    // -- naming ------------------------------------------------------------------

    @Test fun `upload names a file could have been given`() {
        val f = EditResendReuse::couldBeUploadNameOf
        assertTrue(f("report_5.pdf", "report 5.pdf"))
        assertTrue(f("report_5_1.pdf", "report 5.pdf"))
        assertTrue(f("report_5_12.pdf", "report 5.pdf"))
        assertFalse(f("report_5_x.pdf", "report 5.pdf"))
        assertFalse(f("report_5_.pdf", "report 5.pdf"))
        assertFalse(f("other.pdf", "report 5.pdf"))
        assertFalse(f("report_5.pdf.exe", "report 5.pdf"))
        assertTrue(f("README", "README"))
        assertTrue(f("README_2", "README"))
    }
}
