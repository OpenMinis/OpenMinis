package com.openminis.app.ui.chat

import com.openminis.app.data.repository.AttachedFilesInventory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * [FIX-261203-02] OpenMinis#634. An uploaded file keeps the user's own name
 * (CJK, spaces, emoji) in the uploads folder and in the `<user-attached-files>`
 * inventory; only path-hostile characters are replaced, the name is cut to
 * 255 UTF-8 bytes, the `url=` is percent-encoded, and an edit-resend still
 * matches files stored under the old ASCII-only names.
 */
class UploadFileNameTest {

    @get:Rule val tmp = TemporaryFolder()

    private val ing = ChatAttachmentIngest
    private fun s(name: String) = ing.sanitizeUploadName(name)
    private fun bytes(name: String) = name.toByteArray(Charsets.UTF_8).size

    /** Well-formed: every surrogate is paired, so UTF-8 round-trips exactly. */
    private fun wellFormed(name: String) = String(name.toByteArray(Charsets.UTF_8), Charsets.UTF_8) == name

    // ---- what is kept ----

    @Test fun `CJK, spaces and emoji are kept`() {
        assertEquals("深空当铺假红信Mod.rar", s("深空当铺假红信Mod.rar"))
        assertEquals("报告 第2版.txt", s("报告 第2版.txt"))
        assertEquals("😀 photo 🇨🇳.jpg", s("😀 photo 🇨🇳.jpg"))
        assertEquals("👨‍👩‍👧 family.png", s("👨‍👩‍👧 family.png"))
        assertEquals("Report & Analysis (v2) + notes#1?.md", s("Report & Analysis (v2) + notes#1?.md"))
        // Names made of [A-Za-z0-9._-] - every name before #634 - are unchanged.
        assertEquals("IMG_0002.HEIC", s("IMG_0002.HEIC"))
        assertEquals("Pasted_20251009-120000-abcd1234.txt", s("Pasted_20251009-120000-abcd1234.txt"))
    }

    // ---- what is replaced ----

    @Test fun `quote, control characters and unpaired surrogates become underscores`() {
        assertEquals("a_b.txt", s("a\"b.txt"))
        assertEquals("a_b_c_d.txt", s("a\u0000b\nc\td.txt"))
        assertEquals("a_b.txt", s("a\u007Fb.txt"))
        assertEquals("a_b.txt", s("a\u2028b.txt"))
        assertEquals("_x.txt", s("\uD800x.txt"))
        assertEquals("x_.txt", s("x\uDC00.txt"))
    }

    @Test fun `leading dots become underscores - no hidden files, no dot or dot-dot`() {
        assertEquals("_env", s(".env"))
        assertEquals("_", s("."))
        assertEquals("__", s(".."))
        assertEquals("___x", s("...x"))
        assertEquals("__hidden.txt", s("..hidden.txt"))
        assertEquals("a..b.txt", s("a..b.txt"))
    }

    @Test fun `only the last path component is kept and a blank name is image jpg`() {
        assertEquals("x.y.z", s("dir/sub/x.y.z"))
        assertEquals("slash.gif", s("back\\slash.gif"))
        assertEquals("名字.txt", s("C:\\Users\\me\\名字.txt"))
        assertEquals("image.jpg", s(""))
        assertEquals("image.jpg", s("   "))
        assertEquals("image.jpg", s("dir/"))
    }

    // ---- 255-byte limit ----

    @Test fun `a long CJK name is cut to the byte limit on a code point, keeping the extension`() {
        assertEquals(240, ChatAttachmentIngest.UPLOAD_NAME_MAX_BYTES)
        val name = "长".repeat(200) + ".txt"
        val out = s(name)
        assertTrue("${bytes(out)}", bytes(out) <= 240)
        assertTrue(out.endsWith(".txt"))
        assertTrue(name.startsWith(out.removeSuffix(".txt")))
        assertTrue(wellFormed(out))
        // 236 bytes are left for the stem; whole 3-byte characters fill 234 of them.
        assertEquals(234, bytes(out.removeSuffix(".txt")))
    }

    @Test fun `a long emoji name never splits a surrogate pair or leaves a joiner`() {
        for (unit in listOf("😀", "👨‍👩‍👧", "a😀")) {
            val out = s(unit.repeat(120) + ".png")
            assertTrue("$unit ${bytes(out)}", bytes(out) <= 240)
            assertTrue(unit, out.endsWith(".png"))
            assertTrue(unit, wellFormed(out))
            assertFalse(unit, out.removeSuffix(".png").endsWith("\u200D"))
        }
    }

    @Test fun `an over-long extension counts as part of the name`() {
        val out = s("a." + "x".repeat(300))
        assertTrue(bytes(out) <= 240)
        assertTrue(out.startsWith("a.xxx"))
    }

    // ---- dedupe ----

    @Test fun `dedupe adds _N before the extension and stays within the limit`() {
        val dir = tmp.newFolder("uploads")
        java.io.File(dir, "报告 第2版.txt").writeText("x")
        assertEquals("报告 第2版_1.txt", ing.uniqueUploadFileName(dir, "报告 第2版.txt"))
        java.io.File(dir, "报告 第2版_1.txt").writeText("x")
        assertEquals("报告 第2版_2.txt", ing.uniqueUploadFileName(dir, "报告 第2版.txt"))

        val long = "长".repeat(200) + ".txt"
        val first = ing.uniqueUploadFileName(dir, long)
        java.io.File(dir, first).writeText("x")
        val second = ing.uniqueUploadFileName(dir, long)
        assertTrue(second.endsWith("_1.txt"))
        assertTrue("${bytes(second)}", bytes(second) <= 240)
        assertTrue(wellFormed(second))
        // The file system takes both names.
        java.io.File(dir, second).writeText("y")
        assertTrue(java.io.File(dir, second).isFile)
    }

    @Test fun `files with these names really exist on disk`() {
        val dir = tmp.newFolder("disk")
        for (n in listOf("深空当铺假红信Mod.rar", "报告 第2版.txt", "😀 photo.jpg", "长".repeat(200) + ".txt", ".env")) {
            val name = ing.uniqueUploadFileName(dir, n)
            java.io.File(dir, name).writeText("x")
            assertTrue(n, java.io.File(dir, name).isFile)
            assertTrue(n, dir.list()!!.contains(name))
        }
    }

    // ---- url= ----

    @Test fun `url is percent-encoded once and decodes back to the path`() {
        val path = "/var/minis/attachments/uploads/深空 Mod+1#?%.rar"
        val url = ing.minisUrlForLinuxPath(path)
        assertEquals("minis://attachments/uploads/%E6%B7%B1%E7%A9%BA%20Mod%2B1%23%3F%25.rar", url)
        // URLDecoder (MinisImageFetcher, ReadImageTool, markdown links) reads '+' as a space,
        // so '+' must be encoded; it decodes back exactly.
        assertEquals(path.removePrefix("/var/minis/"), java.net.URLDecoder.decode(url.removePrefix("minis://"), "UTF-8"))
        // The resolver that decodes %XX only gives the same.
        assertTrue(ChatLinkResolver.minisPathCandidates(url.removePrefix("minis://")).contains(path.removePrefix("/var/minis/")) ||
            ChatLinkResolver.minisPathCandidates(url.removePrefix("minis://")).any { it.endsWith("深空 Mod+1#?%.rar") })
    }

    @Test fun `url keeps the characters iOS keeps, except plus`() {
        assertEquals(
            "minis://attachments/uploads/Report%20&%20Analysis%20(v2).txt",
            ing.minisUrlForLinuxPath("/var/minis/attachments/uploads/Report & Analysis (v2).txt"),
        )
        // Every pre-#634 name is unchanged, so existing ASCII inventories are byte-identical.
        for (n in listOf("IMG_0002.HEIC", "Pasted_20251009-120000-abcd1234.txt", "a_1.jpg", "report.pdf")) {
            assertEquals("minis://attachments/uploads/$n", ing.minisUrlForLinuxPath("/var/minis/attachments/uploads/$n"))
        }
        assertFalse(ing.minisUrlForLinuxPath("/var/minis/attachments/uploads/a\"b").contains("\""))
    }

    @Test fun `the inventory reader takes the new names`() {
        assertEquals("深空当铺假红信Mod.rar", AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/深空当铺假红信Mod.rar"))
        assertEquals("😀 photo.jpg", AttachedFilesInventory.uploadName("/var/minis/attachments/uploads/😀 photo.jpg"))
    }

    // ---- edit-resend matching ----

    @Test fun `edit-resend matches the new names and the old ASCII-only ones`() {
        val f = EditResendReuse::couldBeUploadNameOf
        val orig = "深空当铺假红信Mod.rar"
        assertTrue(f(orig, orig))
        assertTrue(f("深空当铺假红信Mod_1.rar", orig))
        assertTrue(f("深空当铺假红信Mod_12.rar", orig))
        // Stored before #634.
        assertTrue(f("_______Mod.rar", orig))
        assertTrue(f("_______Mod_2.rar", orig))
        assertFalse(f("深空当铺假红信Mod_x.rar", orig))
        assertFalse(f("深空当铺假红信Mod_.rar", orig))
        assertFalse(f("other.rar", orig))
        assertFalse(f("深空当铺假红信Mod.rar.exe", orig))
        // Leading dot: new form and old form.
        assertTrue(f("_env", ".env"))
        assertTrue(f(".env", ".env"))
        // Spaces: new form and old form.
        assertTrue(f("report 5.pdf", "report 5.pdf"))
        assertTrue(f("report_5.pdf", "report 5.pdf"))
        assertTrue(f("report 5_3.pdf", "report 5.pdf"))
        // Emoji.
        assertTrue(f("😀 photo.jpg", "😀 photo.jpg"))
        // Old form: Java's regex matches by code point, so the emoji and the
        // space each became one "_".
        assertTrue(f("__photo.jpg", "😀 photo.jpg"))
    }

    @Test fun `edit-resend matches a cut long name and its dedupe`() {
        val dir = tmp.newFolder("resend")
        val long = "长".repeat(200) + ".txt"
        val first = ing.uniqueUploadFileName(dir, long)
        java.io.File(dir, first).writeText("x")
        val second = ing.uniqueUploadFileName(dir, long)
        assertTrue(EditResendReuse.couldBeUploadNameOf(first, long))
        assertTrue(EditResendReuse.couldBeUploadNameOf(second, long))
        assertFalse(EditResendReuse.couldBeUploadNameOf(second, "短".repeat(200) + ".txt"))
        assertFalse(EditResendReuse.couldBeUploadNameOf(second, "长".repeat(200) + ".pdf"))
    }

    @Test fun `the ingest and edit-resend share one naming`() {
        val vm = com.openminis.app.ProductionSources.read("ui/chat/EditResendReuse.kt")
        assertFalse("no private copy of the sanitizer", vm.contains("Regex(\"[^A-Za-z0-9._-]\")"))
        assertTrue(vm.contains("ChatAttachmentIngest.sanitizeUploadName(fileName)"))
        val cvm = com.openminis.app.ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(cvm.contains("append(ChatAttachmentIngest.minisUrlForLinuxPath(m.linuxPath))"))
        assertFalse("no extra attribute on the wire", cvm.contains("\" original=\""))
    }
}
