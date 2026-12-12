package com.openminis.app.ui.chat

import android.net.Uri
import com.openminis.app.backup.BackupRecordMapper
import com.openminis.app.data.SessionFolderCopy
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.storage.MediaStore
import com.openminis.app.imagerepro.ImageRealFixtures
import com.openminis.app.imagerepro.ImageRealJvmCodec
import com.openminis.app.provider.ImageBudget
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
 * [FIX-261121-11] (OpenMinis/OpenMinis#593) An image's original is stored
 * once (uploads); the message records the model's copy in the session folder
 * ([ModelImageRef]). These run the real ingest and the real history rebuild
 * and hold: the bytes a rebuild sends are the bytes the first send sent;
 * older records read as before; a duplicate and a restored backup keep the
 * image; a missing original or a missing copy degrades without losing the
 * picture; and no path from a record reaches outside its session's folder.
 */
@RunWith(RobolectricTestRunner::class)
class ImageOneCopyTest {

    private val F = ImageRealFixtures
    private val context get() = RuntimeEnvironment.getApplication()
    private val filesDir get() = context.filesDir
    private lateinit var store: MediaStore
    private val sid = "0a000000-0000-4000-8000-00000000f1f1"
    private val sid2 = "0a000000-0000-4000-8000-00000000f2f2"
    private val sessions get() = File(filesDir, "minis-sessions")

    @Before fun setUp() { wipe(); store = MediaStore(context) }
    @After fun tearDown() = wipe()

    private fun wipe() {
        File(filesDir, "media").deleteRecursively()
        File(filesDir, "minis-sessions").deleteRecursively()
    }

    private fun attachmentsDir(s: String = sid) = File(sessions, "$s/attachments")
    private fun copies(s: String = sid) = attachmentsDir(s).listFiles()?.filter { it.isFile }?.sortedBy { it.name } ?: emptyList()
    private fun uploads(s: String = sid) = UploadedFileRef.uploadsDir(filesDir, s)
    private fun mediaFiles() = if (store.mediaBaseDir.isDirectory) store.mediaBaseDir.walkTopDown().filter { it.isFile }.toList() else emptyList()

    private fun image(name: String, mime: String = "image/jpeg") = InputAttachment(
        fileName = name, uri = Uri.parse("content://test/$name"), mimeType = mime, kind = InputAttachment.Kind.IMAGE,
    )

    private fun prepare(bodies: Map<String, ByteArray>, unsaved: MutableList<String> = mutableListOf(), check: () -> Unit = {}, mime: String = "image/jpeg") =
        ChatAttachmentIngest.prepare(
            attachments = bodies.keys.map { image(it, mime) },
            sessionId = sid,
            filesDir = filesDir,
            mediaStore = store,
            openStream = { ByteArrayInputStream(bodies.getValue(it.fileName)) },
            clockMs = { 1_794_000_000_000L },
            onBudgetMutated = {},
            fileUri = { Uri.fromFile(it) },
            onUnsaved = { unsaved += it },
            checkCancelled = check,
        )

    private fun entity(parts: String, s: String = sid) =
        MessageEntity(id = "u1", sessionId = s, role = "user", partsJson = parts, createdAt = 0L, sortOrder = 0)

    private fun rebuild(parts: String, s: String = sid) = ChatHistoryRebuild.toLLMMessage(entity(parts, s), store.mediaBaseDir) { null }

    /** Random pixels (the JVM's AWT, reached by reflection as ImageRealFixtures does): a file no encoder shrinks. */
    private fun noiseImage(w: Int, h: Int, format: String): ByteArray {
        System.setProperty("java.awt.headless", "true")
        val int = Int::class.javaPrimitiveType
        val bi = Class.forName("java.awt.image.BufferedImage")
        val img = bi.getConstructor(int, int, int).newInstance(w, h, 1)
        val rnd = java.util.Random(7)
        val px = IntArray(w * h) { rnd.nextInt(0xFFFFFF) }
        bi.getMethod("setRGB", int, int, int, int, IntArray::class.java, int, int).invoke(img, 0, 0, w, h, px, 0, w)
        val out = java.io.ByteArrayOutputStream()
        Class.forName("javax.imageio.ImageIO")
            .getMethod("write", Class.forName("java.awt.image.RenderedImage"), String::class.java, java.io.OutputStream::class.java)
            .invoke(null, img, format, out)
        return out.toByteArray()
    }

    // -- storage --------------------------------------------------------------

    @Test fun `one original in uploads, the model's copy beside it, nothing in the media store`() = ImageRealJvmCodec.with {
        val raw = F.jpeg(4032, 3024)
        val prepared = prepare(mapOf("photo.jpg" to raw))
        assertEquals(emptyList<File>(), mediaFiles())
        assertArrayEquals(raw, File(uploads(), "photo.jpg").readBytes())
        val copy = copies().single()
        assertArrayEquals(prepared.imageParts.single().data, copy.readBytes())
        val v = JSONObject(prepared.mediaRefPartsJson.single()).getJSONObject("value")
        assertEquals(ModelImageRef.COPY_MODEL, v.getString(ModelImageRef.COPY_KEY))
        assertEquals("iOS's <sid>/attachments/<name>", "$sid/attachments/${copy.name}", v.getString("relativePath"))
        assertEquals("image/jpeg", v.getString("mimeType"))
        assertEquals("/var/minis/attachments/uploads/photo.jpg", v.getString("linuxPath"))
        assertEquals("photo.jpg", v.getString("originalFileName"))
        val d = v.getJSONObject(ModelImageRef.DOWNSCALE_KEY)
        assertEquals(listOf(4032, 3024, 2000, 1500), listOf(d.getInt("originalWidth"), d.getInt("originalHeight"), d.getInt("width"), d.getInt("height")))
        // The <user-attached-files> entry still names the original and its size.
        assertTrue(prepared.attachedFilesXml!!.contains("path=\"/var/minis/attachments/uploads/photo.jpg\""))
        assertTrue(prepared.attachedFilesXml!!.contains("size=\"${raw.size}\""))
        assertEquals(listOf(Uri.fromFile(copy)), prepared.imageUris)
        assertEquals(listOf(Uri.fromFile(File(uploads(), "photo.jpg"))), prepared.imageOriginalUris)
    }

    @Test fun `an image that already fits records no reduction and its copy is the original's bytes`() = ImageRealJvmCodec.with {
        val raw = F.jpeg(800, 600)
        val prepared = prepare(mapOf("small.jpg" to raw))
        assertArrayEquals(raw, copies().single().readBytes())
        assertFalse(JSONObject(prepared.mediaRefPartsJson.single()).getJSONObject("value").has(ModelImageRef.DOWNSCALE_KEY))
        assertNull(prepared.imageModelNotes.single())
    }

    @Test fun `a stopped ingest leaves neither the original nor the copy`() = ImageRealJvmCodec.with {
        var calls = 0
        val stop = RuntimeException("stopped")
        try {
            prepare(mapOf("a.jpg" to F.jpeg(1200, 900), "b.jpg" to F.jpeg(1200, 900)), check = { if (++calls > 3) throw stop })
            throw AssertionError("not stopped")
        } catch (e: RuntimeException) {
            assertTrue(e === stop)
        }
        assertEquals(emptyList<File>(), copies())
        assertEquals(emptyList<String>(), uploads().list()?.toList() ?: emptyList<String>())
    }

    @Test fun `an image the byte budget re-encodes is stored as the re-encoded bytes`() = ImageRealJvmCodec.with {
        val raw = noiseImage(1900, 1900, "png")
        assertTrue("fixture must be over the per-image cap", raw.size > ImageBudget.MAX_PER_IMAGE_RAW_BYTES)
        val prepared = prepare(mapOf("noise.png" to raw), mime = "image/png")
        val sent = prepared.imageParts.single()
        assertEquals("image/jpeg", sent.mimeType)
        assertArrayEquals("the copy is what this message sent", sent.data, copies().single().readBytes())
        val v = JSONObject(prepared.mediaRefPartsJson.single()).getJSONObject("value")
        assertEquals("image/jpeg", v.getString("mimeType"))
        assertArrayEquals(sent.data, rebuild(ChatPartsJson.buildUserPartsJson("x", prepared.mediaRefPartsJson)).imageParts.single().data)
    }

    // -- rebuild --------------------------------------------------------------

    @Test fun `a rebuild sends exactly the first send's bytes, MIME and note, without decoding`() = ImageRealJvmCodec.with {
        for (raw in listOf(F.jpeg(4032, 3024), F.png(1264, 6000), F.jpeg(800, 600))) {
            wipe()
            val prepared = prepare(mapOf("img" to raw))
            val live = ChatAttachmentIngest.liveUserTurn("", prepared.imageParts, prepared.imageUploadPaths, prepared.imageModelNotes, null, "u1") { null }
            val rebuilt = rebuild(ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson))
            val liveImg = live.contentParts.filterIsInstance<AgentContentPart.ImageData>().single()
            val reImg = rebuilt.contentParts.filterIsInstance<AgentContentPart.ImageData>().single()
            assertArrayEquals(liveImg.data, reImg.data)
            assertEquals(liveImg.mimeType, reImg.mimeType)
            assertEquals(liveImg.linuxPath, reImg.linuxPath)
            val note = { m: com.openminis.app.data.model.LLMMessage -> m.contentParts.filterIsInstance<AgentContentPart.Text>().map { it.text }.filter { it.startsWith("[Image downscaled") } }
            assertEquals(note(live), note(rebuilt))
        }
    }

    @Test fun `the stored copy is sent even when the original has been deleted`() = ImageRealJvmCodec.with {
        val prepared = prepare(mapOf("photo.jpg" to F.jpeg(4032, 3024)))
        File(uploads(), "photo.jpg").delete()
        val rebuilt = rebuild(ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson))
        assertArrayEquals(prepared.imageParts.single().data, rebuilt.imageParts.single().data)
    }

    @Test fun `a missing copy is made again from the original`() = ImageRealJvmCodec.with {
        val raw = F.jpeg(4032, 3024)
        val prepared = prepare(mapOf("photo.jpg" to raw))
        copies().single().delete()
        val rebuilt = rebuild(ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson))
        assertArrayEquals(prepared.imageParts.single().data, rebuilt.imageParts.single().data)
        assertTrue(rebuilt.contentParts.any { it is AgentContentPart.Text && it.text.startsWith("[Image downscaled") })
    }

    @Test fun `with both files gone the model is told an image was here`() = ImageRealJvmCodec.with {
        val prepared = prepare(mapOf("photo.jpg" to F.jpeg(1200, 900)))
        copies().single().delete()
        File(uploads(), "photo.jpg").delete()
        val rebuilt = rebuild(ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson))
        assertTrue(rebuilt.imageParts.isEmpty())
        assertTrue(rebuilt.contentParts.any { it is AgentContentPart.Text && it.text == ModelImageRef.missingImagePlaceholder("/var/minis/attachments/uploads/photo.jpg") })
    }

    @Test fun `an older record and a new one in the same chat are both rebuilt`() = ImageRealJvmCodec.with {
        val oldRaw = F.jpeg(4032, 3024)
        val oldRef = store.saveMedia(oldRaw, "image/jpeg", sid, "old.jpg")
        val oldPart = ChatPartsJson.buildMediaRefPartJson(oldRef, "/var/minis/attachments/uploads/old.jpg")
        val prepared = prepare(mapOf("new.jpg" to F.jpeg(3000, 2000)))
        val rebuilt = rebuild(ChatPartsJson.buildUserPartsJson("", listOf(oldPart) + prepared.mediaRefPartsJson))
        assertEquals(2, rebuilt.imageParts.size)
        assertArrayEquals(ImageBudget.downscaleForModel(oldRaw)!!.bytes, rebuilt.imageParts[0].data)
        assertArrayEquals(prepared.imageParts.single().data, rebuilt.imageParts[1].data)
    }

    // -- duplicate, backup, paths -----------------------------------------------

    @Test fun `a duplicate keeps the image after the source is deleted`() = ImageRealJvmCodec.with {
        val prepared = prepare(mapOf("photo.jpg" to F.jpeg(3000, 2000)))
        val parts = ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson)
        // SessionForkManager.duplicateSession: the folder copied, the paths moved.
        SessionFolderCopy.copy(filesDir, sid, sid2)
        val copied = BackupRecordMapper.rebaseMediaPaths(parts, sid, sid2)
        assertTrue(copied.contains("$sid2/attachments/"))
        File(sessions, sid).deleteRecursively()
        store.deleteSessionMedia(sid)
        assertArrayEquals(prepared.imageParts.single().data, rebuild(copied, sid2).imageParts.single().data)
    }

    @Test fun `a record is read in its own session's folder whatever its paths say`() = ImageRealJvmCodec.with {
        val prepared = prepare(mapOf("photo.jpg" to F.jpeg(3000, 2000)))
        // Copied to another session without moving the paths (an older keep_both).
        SessionFolderCopy.copy(filesDir, sid, sid2)
        val parts = ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson)
        File(sessions, sid).deleteRecursively()
        assertArrayEquals(prepared.imageParts.single().data, rebuild(parts, sid2).imageParts.single().data)
    }

    @Test fun `a name that is not one plain file name is never opened`() {
        val base = JSONObject().put("copy", "model").put("mimeType", "image/jpeg")
        for (rel in listOf("$sid/attachments/../../x.jpg", "$sid/attachments/a/b.jpg", "../$sid/attachments/x.jpg", "$sid/uploads/x.jpg", "$sid/attachments/..", "")) {
            assertNull(rel, ModelImageRef.modelFile(JSONObject(base.toString()).put("relativePath", rel), sid, sessions))
        }
        for (linux in listOf("/var/minis/attachments/uploads/../x", "/var/minis/attachments/uploads/a/b", "/var/minis/shared/x", "/var/minis/attachments/uploads/")) {
            assertNull(linux, ModelImageRef.originalFile(JSONObject(base.toString()).put("linuxPath", linux), sid, sessions))
        }
        val ok = JSONObject(base.toString()).put("relativePath", "other/attachments/x.jpg").put("linuxPath", "/var/minis/attachments/uploads/p.jpg")
        assertEquals(File(sessions, "$sid/attachments/x.jpg"), ModelImageRef.modelFile(ok, sid, sessions))
        assertEquals(File(sessions, "$sid/attachments/uploads/p.jpg"), ModelImageRef.originalFile(ok, sid, sessions))
        assertNull("an unmarked part is an older record", ModelImageRef.modelFile(JSONObject().put("relativePath", "$sid/attachments/x.jpg"), sid, sessions))
    }

    @Test fun `an older record is never read as a model copy`() {
        val ref = store.saveMedia(byteArrayOf(1, 2, 3), "image/jpeg", sid, "old.jpg")
        val v = JSONObject(ChatPartsJson.buildMediaRefPartJson(ref, "/var/minis/attachments/uploads/old.jpg")).getJSONObject("value")
        assertFalse(ModelImageRef.isModelCopy(v))
        assertNull(ModelImageRef.originalFile(v, sid, sessions))
    }

    @Test fun `the new part keeps every field iOS's MediaRef requires`() = ImageRealJvmCodec.with {
        val prepared = prepare(mapOf("photo.jpg" to F.jpeg(1200, 900)))
        val part = JSONArray(ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson)).getJSONObject(0)
        assertEquals("mediaRef", part.getString("type"))
        val v = part.getJSONObject("value")
        for (k in listOf("id", "relativePath", "mimeType")) assertTrue(k, v.optString(k).isNotEmpty())
        // On iOS the file is <base>/<relativePath>: the backup's chats/<sid>/attachments/<name>.
        assertTrue(File(sessions, v.getString("relativePath")).isFile)
    }

    // -- the bubble -----------------------------------------------------------

    @Test fun `full screen opens the original, and the copy with a note when the original is gone`() {
        val tile = File(attachmentsDir(), "c.jpg").apply { parentFile!!.mkdirs(); writeBytes(byteArrayOf(1)) }
        val original = File(uploads(), "o.jpg").apply { parentFile!!.mkdirs(); writeBytes(byteArrayOf(2)) }
        val shown = AttachmentImageSource.fullScreen(Uri.fromFile(tile), Uri.fromFile(original))
        assertEquals(Uri.fromFile(original), shown.uri); assertFalse(shown.degraded)
        original.delete()
        val degraded = AttachmentImageSource.fullScreen(Uri.fromFile(tile), Uri.fromFile(original))
        assertEquals(Uri.fromFile(tile), degraded.uri); assertTrue(degraded.degraded)
        val old = AttachmentImageSource.fullScreen(Uri.fromFile(tile), null)
        assertEquals("an older image's tile is the original", Uri.fromFile(tile), old.uri); assertFalse(old.degraded)
    }

    @Test fun `every language has the full-screen note`() {
        val res = File("src/main/res")
        val dirs = res.listFiles()!!.filter { it.name.startsWith("values") && File(it, "strings.xml").isFile && File(it, "strings.xml").readText().contains("name=\"attachment_file_missing\"") }
        assertTrue(dirs.size >= 26)
        for (d in dirs) assertTrue(d.name, File(d, "strings.xml").readText().contains("name=\"attachment_image_original_missing\""))
    }

    @Test fun `the missing-original note is its own wrapped line, not part of the name`() {
        // Device check (Pixel 4a) found it cut off when it was a second line of the
        // one-line caption; the caption is also the name used by Add to chat.
        val ui = com.openminis.app.ProductionSources.read("ui/chat/ChatUserMessageUI.kt")
        assertTrue(ui.contains("caption = name,"))
        assertTrue(ui.contains("notice = if (shown.degraded) originalMissing else null,"))
        val viewer = com.openminis.app.ProductionSources.read("ui/components/ImageGalleryViewer.kt")
        val notice = viewer.substringAfter("if (!currentItem.notice.isNullOrBlank()) {").substringBefore("}")
        assertTrue(notice.contains("text = currentItem.notice"))
        assertFalse("the note is never cut", notice.contains("maxLines"))
    }

    @Test fun `the reload reads the new form before the old media-store path`() {
        val src = com.openminis.app.ProductionSources.read("ui/chat/ChatViewModel.kt")
        val chat = src.substringAfter("private fun List<MessageEntity>.toChatMessages()").substringBefore("private data class ToolResultData")
        assertTrue(chat.indexOf("ModelImageRef.isModelCopy(value)") in 0 until chat.indexOf("UploadedFileRef.resolve("))
        assertNotNull(chat)
    }
}
