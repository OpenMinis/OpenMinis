package com.openminis.app.ui.chat

import android.net.Uri
import com.openminis.app.ProductionSources
import com.openminis.app.backup.BackupRecordMapper
import com.openminis.app.data.repository.AttachedFilesInventory
import com.openminis.app.data.SessionFolderCopy
import com.openminis.app.data.session.SessionStorage
import com.openminis.app.data.storage.MediaStore
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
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
 * [FIX-261121-07] (OpenMinis/OpenMinis#593) A non-image attachment is stored
 * once, in the session's uploads folder; the second copy in the media store
 * is gone. These tests run the real ingest and the real readers' helper, and
 * hold the two promises of the change: new messages write one file, and a
 * message stored in the old form (a media-store file) is read as before.
 */
@RunWith(RobolectricTestRunner::class)
class OneCopyAttachmentTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private val filesDir get() = context.filesDir
    private lateinit var store: MediaStore
    // Session ids are UUIDs; SessionFolderCopy refuses anything else.
    private val sid = "0a000000-0000-4000-8000-00000000c0b1"
    private val copySid = "0a000000-0000-4000-8000-00000000c0b2"

    @Before fun setUp() { wipe(); store = MediaStore(context) }
    @After fun tearDown() = wipe()

    private fun wipe() {
        File(filesDir, "media").deleteRecursively()
        File(filesDir, "minis-sessions/$sid").deleteRecursively()
        File(filesDir, "minis-sessions/$copySid").deleteRecursively()
    }

    private fun mediaFiles(): List<File> =
        if (store.mediaBaseDir.isDirectory) store.mediaBaseDir.walkTopDown().filter { it.isFile }.toList() else emptyList()

    private fun uploadFiles(session: String = sid): List<File> =
        UploadedFileRef.uploadsDir(filesDir, session).listFiles()?.filter { it.isFile }?.sortedBy { it.name } ?: emptyList()

    private fun document(name: String, mime: String = "application/zip") = InputAttachment(
        fileName = name,
        uri = Uri.parse("content://test/$name"),
        mimeType = mime,
        kind = InputAttachment.Kind.DOCUMENT,
    )

    private val body = ByteArray(5000) { (it % 251).toByte() }

    private fun prepare(attachments: List<InputAttachment>, unsaved: MutableList<String> = mutableListOf()) =
        ChatAttachmentIngest.prepare(
            attachments = attachments,
            sessionId = sid,
            filesDir = filesDir,
            mediaStore = store,
            openStream = { ByteArrayInputStream(body) },
            clockMs = { 1_794_000_000_000L },
            onBudgetMutated = {},
            fileUri = { Uri.fromFile(it) },
            onUnsaved = { unsaved += it },
        )

    private fun valueOf(partJson: String): JSONObject = JSONObject(partJson).getJSONObject("value")

    // -- writing -----------------------------------------------------------

    @Test fun `a file is written once, to the uploads folder, and nothing to the media store`() {
        val prepared = prepare(listOf(document("notes.zip")))
        assertEquals(listOf("notes.zip"), uploadFiles().map { it.name })
        assertArrayEquals(body, uploadFiles().single().readBytes())
        assertEquals("no second copy", emptyList<File>(), mediaFiles())
        assertEquals(listOf("notes.zip"), prepared.attachmentNames)
        assertEquals(listOf(Uri.fromFile(uploadFiles().single())), prepared.nonImageUris)
        assertTrue(prepared.attachedFilesXml!!.contains("path=\"/var/minis/attachments/uploads/notes.zip\""))
        assertTrue(prepared.attachedFilesXml!!.contains("size=\"5000\""))
    }

    @Test fun `no part is stored for a file - the inventory text names it`() {
        // [FIX-261121-10] As on iOS: the card is rebuilt from the text.
        val prepared = prepare(listOf(document("notes.zip")))
        assertEquals(emptyList<String>(), prepared.mediaRefPartsJson)
        val parts = ChatPartsJson.buildUserPartsJson("see this", prepared.mediaRefPartsJson, prepared.attachedFilesXml)
        assertFalse(parts.contains("mediaRef"))
        assertFalse(parts.contains("relativePath"))
        val files = AttachedFilesInventory.uploadedFiles(parts)
        assertEquals(listOf("/var/minis/attachments/uploads/notes.zip"), files.map { it.linuxPath })
        assertEquals(listOf(5000L), files.map { it.size })
    }

    @Test fun `two files with one name get two files and two cards`() {
        val prepared = prepare(listOf(document("a b.txt", "text/plain"), document("a b.txt", "text/plain")))
        // [FIX-261203-02] OpenMinis#634: the space is kept (it used to become "_").
        assertEquals(listOf("a b.txt", "a b_1.txt"), uploadFiles().map { it.name })
        // The card shows the name on disk, which is what the text carries (as on iOS).
        assertEquals(listOf("a b.txt", "a b_1.txt"), prepared.attachmentNames)
        val parts = ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson, prepared.attachedFilesXml)
        assertEquals(listOf("a b.txt", "a b_1.txt"), AttachedFilesInventory.uploadedFiles(parts).map { it.name })
        // The inventory line: real name in path=, percent-encoded url=, no extra attribute.
        val xml = prepared.attachedFilesXml.orEmpty()
        assertTrue(xml, xml.contains("<file path=\"/var/minis/attachments/uploads/a b.txt\" url=\"minis://attachments/uploads/a%20b.txt\" size=\""))
        assertTrue(xml, xml.contains("url=\"minis://attachments/uploads/a%20b_1.txt\""))
        assertFalse(xml, xml.contains("original="))
    }

    @Test fun `a later send does not take over the name of a file that is still there`() {
        prepare(listOf(document("report.pdf", "application/pdf")))
        val second = prepare(listOf(document("report.pdf", "application/pdf")))
        assertEquals(listOf("report_1.pdf"), second.attachmentNames)
        assertTrue(second.attachedFilesXml!!.contains("path=\"/var/minis/attachments/uploads/report_1.pdf\""))
        assertEquals(2, uploadFiles().size)
    }

    @Test fun `a copy that fails leaves no file, no part and reports the name`() {
        File(filesDir, "minis-sessions/$sid/attachments").mkdirs()
        File(filesDir, "minis-sessions/$sid/attachments/uploads").writeText("not a directory")
        val unsaved = mutableListOf<String>()
        val prepared = prepare(listOf(document("notes.zip")), unsaved)
        assertEquals(listOf("notes.zip"), unsaved)
        assertEquals(emptyList<String>(), prepared.mediaRefPartsJson)
        assertEquals(emptyList<String>(), prepared.attachmentNames)
        assertNull("nothing to name in the text either", prepared.attachedFilesXml)
        assertEquals(emptyList<File>(), mediaFiles())
    }

    @Test fun `the ingest keeps the limits, the guarded stream and the clean-up of the first fix`() {
        val src = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val branch = src.substringAfter("// T150: non-image attachment").substringBefore("// T-imgsize: byte-level budget enforcement")
        assertTrue(branch.contains("AttachmentLimits.declaredTooLarge(sizeOf(attachment), isImage = false)"))
        assertTrue(branch.contains("GuardedInputStream(input, AttachmentLimits.MAX_DOCUMENT_BYTES, check).copyTo(output, 64 * 1024)"))
        assertTrue(branch.contains("catch (e: AttachmentTooLargeException)"))
        assertTrue(branch.contains("written.add(dest)"))
        assertTrue(branch.contains("written.forEach { f -> runCatching { f.delete() } }"))
        assertTrue(branch.contains("unsaved.add(attachment.fileName)"))
        assertFalse("the second copy is gone", branch.contains("saveMediaStreamed("))
        assertFalse("no part is written for a file", branch.contains("buildPartJson(") || branch.contains("MediaRefPartsJson.add("))
    }

    @Test fun `the image branch keeps its original once, in uploads, and records the model's copy`() {
        // [FIX-261121-11] The image branch no longer writes the media store either.
        val src = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val image = src.substringAfter("fun ingestImage(").substringBefore("fun addModelImage(")
        assertFalse(image.contains("mediaStore.saveMediaStreamed("))
        assertTrue(image.contains("mediaRefPartJson = modelCopyPartJson(ref, linuxPath, downscaled)"))
        assertFalse(image.contains("STORE_UPLOADS"))
    }

    // -- reading: both stored forms -----------------------------------------

    private fun oldFormValue(): JSONObject {
        // Exactly what the send path wrote before this change.
        val ref = store.saveMediaStreamed(ByteArrayInputStream(body), "application/pdf", sid, "old.pdf")!!
        return valueOf(ChatPartsJson.buildMediaRefPartJson(ref))
    }

    @Test fun `a part stored before the change resolves to its media-store file`() {
        val v = oldFormValue()
        assertNull(UploadedFileRef.safeNameOf(v))
        val resolved = UploadedFileRef.resolve(v, sid, filesDir, store.mediaBaseDir)!!
        assertFalse(resolved.isUploads)
        assertEquals(File(store.mediaBaseDir, v.getString("relativePath")), resolved.file)
        assertArrayEquals(body, resolved.file.readBytes())
    }

    @Test fun `an image part with a linuxPath is still a media-store part`() {
        val ref = store.saveMedia(body, "image/png", sid, "p.png")
        val v = valueOf(ChatPartsJson.buildMediaRefPartJson(ref, linuxPath = "/var/minis/attachments/uploads/p.png"))
        assertNull(UploadedFileRef.safeNameOf(v))
        assertFalse(UploadedFileRef.resolve(v, sid, filesDir, store.mediaBaseDir)!!.isUploads)
    }

    /** The form development builds wrote between FIX-261121-07 and FIX-261121-10: still read, never written. */
    private fun storeUploadsValue(name: String) = JSONObject()
        .put("id", "x").put("relativePath", "../minis-sessions/$sid/attachments/uploads/$name")
        .put("mimeType", "application/zip").put("originalFileName", name)
        .put("linuxPath", "/var/minis/attachments/uploads/$name").put("store", "uploads")

    @Test fun `a store-uploads part is still read, from the session the message is in`() {
        prepare(listOf(document("notes.zip")))
        val v = storeUploadsValue("notes.zip")
        val resolved = UploadedFileRef.resolve(v, sid, filesDir, store.mediaBaseDir)!!
        assertTrue(resolved.isUploads)
        assertEquals(uploadFiles().single(), resolved.file)
        val other = UploadedFileRef.resolve(v, copySid, filesDir, store.mediaBaseDir)!!
        assertEquals(File(filesDir, "minis-sessions/$copySid/attachments/uploads/notes.zip"), other.file)
        // And nothing writes that form any more.
        val helper = ProductionSources.read("ui/chat/UploadedFileRef.kt")
        assertFalse(helper.contains("fun buildPartJson(") || helper.contains("fun legacyRelativePath("))
        assertFalse(ProductionSources.read("ui/chat/ChatViewModel.kt").contains("mediaBaseDir.mkdirs()"))
    }

    @Test fun `a store-uploads part whose file was removed still resolves, to a file that does not exist`() {
        prepare(listOf(document("notes.zip")))
        assertTrue(uploadFiles().single().delete())
        val resolved = UploadedFileRef.resolve(storeUploadsValue("notes.zip"), sid, filesDir, store.mediaBaseDir)!!
        assertTrue(resolved.isUploads)
        assertFalse(resolved.file.exists())
        assertTrue(AttachmentFileState.isMissing(Uri.fromFile(resolved.file)))
    }

    @Test fun `a name that is not one plain component is not taken from a part`() {
        fun v(linux: String, store: String = "uploads") = JSONObject()
            .put("id", "x").put("relativePath", "r").put("mimeType", "text/plain")
            .put("linuxPath", linux).put("store", store)
        assertEquals("a.txt", UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/a.txt")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/../../../databases/minis.db")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/sub/a.txt")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/..")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/workspace/a.txt")))
        assertNull(UploadedFileRef.safeNameOf(v("/var/minis/attachments/uploads/a.txt", store = "media")))
        assertNull(UploadedFileRef.resolve(JSONObject().put("mimeType", "text/plain"), sid, filesDir, store.mediaBaseDir))
    }

    @Test fun `the missing check is for file uris only`() {
        val there = File(filesDir, "minis-sessions/$sid/attachments/uploads/x.bin").apply { parentFile!!.mkdirs(); writeBytes(body) }
        assertFalse(AttachmentFileState.isMissing(Uri.fromFile(there)))
        assertTrue(AttachmentFileState.isMissing(Uri.fromFile(File(there.parentFile, "gone.bin"))))
        assertFalse(AttachmentFileState.isMissing(Uri.parse("content://picker/1")))
        assertFalse(AttachmentFileState.isMissing(null))
    }

    @Test fun `the reopen path reads old parts through the resolver and new files from the text`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val reopen = vm.substringAfter("private fun List<MessageEntity>.toChatMessages()").substringBefore("T-PARTS-FALLBACK")
        assertTrue(reopen.contains("UploadedFileRef.resolve("))
        assertTrue(reopen.contains("value, entity.sessionId, context.filesDir, mediaStore.mediaBaseDir,"))
        assertTrue(reopen.contains("if (!resolved.isUploads && !file.exists()) continue"))
        assertTrue(reopen.contains("AttachedFilesInventory.uploadedFiles(array)"))
        assertTrue(reopen.contains("inventoryFileUris.add(Uri.fromFile(java.io.File(uploads, e.name)))"))
        val built = vm.substringAfter("T-PARTS-FALLBACK").substringBefore("toolBlocks = blocks,")
        // A message that is only a file is kept, whichever form names the file.
        assertTrue(built.contains("if (entity.role == \"user\" && text.isBlank() && restoredImageUris.isEmpty() &&"))
        assertTrue(built.contains("inventoryFileUris.isEmpty() && restoredAttachmentUris.isEmpty()"))
        assertTrue(built.contains("attachmentNames = restoredImageNames + inventoryFileNames + restoredFileNames,"))
        assertTrue(built.contains("attachmentUris = inventoryFileUris + restoredAttachmentUris,"))
        val rebuild = vm.substringAfter("fun toLLMMessage(").substringBefore("if (PastedMedia.isPastedRef(")
        assertTrue(rebuild.contains("if (UploadedFileRef.safeNameOf(v) != null) continue"))
        val ui = ProductionSources.read("ui/chat/ChatUserMessageUI.kt")
        assertTrue(ui.contains("missing = rememberAttachmentFileMissing(uri),"))
        assertTrue(ui.contains("textDecoration = if (missing) TextDecoration.LineThrough else null,"))
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("} else if (AttachmentFileState.isMissing(uri)) {"))
        assertTrue(screen.contains("context.getString(R.string.attachment_file_missing)"))
    }

    @Test fun `the chat list previews a file-only message by the file's name, old or new`() {
        val prepared = prepare(listOf(document("notes.zip")))
        val newParts = ChatPartsJson.buildUserPartsJson("", prepared.mediaRefPartsJson, prepared.attachedFilesXml)
        assertEquals("[File] notes.zip", com.openminis.app.data.repository.ChatRepository.extractTextPreview(newParts))
        val oldParts = ChatPartsJson.buildUserPartsJson(
            "", listOf(JSONObject().put("type", "mediaRef").put("value", oldFormValue().put("originalFileName", "notes.zip")).toString()),
            prepared.attachedFilesXml,
        )
        assertEquals("[File] notes.zip", com.openminis.app.data.repository.ChatRepository.extractTextPreview(oldParts))
    }

    // -- life cycle ----------------------------------------------------------

    @Test fun `a duplicated session opens its own copy of the file`() {
        val prepared = prepare(listOf(document("notes.zip")))
        val parts = ChatPartsJson.buildUserPartsJson("see", prepared.mediaRefPartsJson, prepared.attachedFilesXml)
        SessionFolderCopy.copy(filesDir, sid, copySid)
        // What SessionForkManager stores for the copy's message: nothing in it names the source session.
        val rebased = BackupRecordMapper.rebaseMediaPaths(parts, sid, copySid)
        assertEquals(parts, rebased)
        assertFalse(parts.contains(sid))
        val name = AttachedFilesInventory.uploadedFiles(rebased).single().name
        val file = File(UploadedFileRef.uploadsDir(filesDir, copySid), name)
        assertTrue(file.exists())
        assertNotEquals(uploadFiles(sid).single().canonicalPath, file.canonicalPath)
        assertArrayEquals(body, file.readBytes())
        // The source can go; the copy keeps its file.
        SessionStorage(filesDir).deleteFilesDetailed(sid)
        assertTrue(file.exists())
    }

    @Test fun `deleting the session removes the file, and an old-form message's two copies as before`() {
        prepare(listOf(document("notes.zip")))
        val old = oldFormValue()
        val oldMedia = File(store.mediaBaseDir, old.getString("relativePath"))
        assertTrue(oldMedia.exists())
        val result = SessionStorage(filesDir).deleteFilesDetailed(sid)
        assertTrue(result.isComplete)
        assertEquals(emptyList<File>(), uploadFiles())
        assertFalse(File(filesDir, "minis-sessions/$sid").exists())
        assertFalse(oldMedia.exists())
        assertEquals(emptyList<File>(), mediaFiles())
    }

    @Test fun `the session's size counts the one file once`() {
        prepare(listOf(document("notes.zip")))
        // The exact figure of the session folder depends on how the host
        // file system reports small files; what matters is which side counts.
        val storage = SessionStorage(filesDir)
        assertEquals(0L, storage.mediaSize(sid))
        assertEquals(emptyList<File>(), storage.mediaDirs(sid))
        assertEquals(5000L, uploadFiles().single().length())
    }

    @Test fun `every language has the missing-file line`() {
        // mainRoot() is .../src/main/java/com/openminis/app
        val res = File(ProductionSources.mainRoot()!!, "../../../../res").canonicalFile
        val dirs = res.listFiles { f -> f.isDirectory && File(f, "strings.xml").exists() }!!
        assertTrue(dirs.size >= 26)
        for (d in dirs) {
            assertTrue(d.name, File(d, "strings.xml").readText().contains("<string name=\"attachment_file_missing\">"))
        }
    }
}
