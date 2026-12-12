package com.openminis.app.ui.chat

import android.app.Application
import android.net.Uri
import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.ComposerMoveRule.Mode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * [FEAT-261116-08] "Move to...": a chat's unsent draft - text, attachments,
 * pasted blocks - goes to another chat. The owner's rules for all four
 * platforms: Append keeps everything, Replace replaces, Cancel changes
 * nothing; Undo puts it all back; nothing is ever lost.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ComposerMoveTest {

    private fun file(name: String) = InputAttachment(
        fileName = name, uri = Uri.parse("file:///cache/$name"), mimeType = "text/plain", kind = InputAttachment.Kind.DOCUMENT,
    )

    private val a = file("a.txt")
    private val b = file("b.png")
    private val c = file("c.pdf")

    // When it is offered

    @Test
    fun `the entry is there for text or an attachment, not for an empty input or while a message is edited`() {
        assertFalse(ComposerMoveRule.available(ComposerDraft(), editingMessage = false))
        assertFalse("blanks are not content", ComposerMoveRule.available(ComposerDraft(text = "  \n "), editingMessage = false))
        assertTrue(ComposerMoveRule.available(ComposerDraft(text = "hello"), editingMessage = false))
        assertTrue("attachments alone", ComposerMoveRule.available(ComposerDraft(attachments = listOf(a)), editingMessage = false))
        assertFalse(ComposerMoveRule.available(ComposerDraft(text = "hello"), editingMessage = true))
        // The question is asked only when the target has a draft of its own.
        assertFalse(ComposerMoveRule.needsPrompt(null))
        assertFalse(ComposerMoveRule.needsPrompt(ComposerDraft(text = " ")))
        assertTrue(ComposerMoveRule.needsPrompt(ComposerDraft(text = "x")))
        assertTrue(ComposerMoveRule.needsPrompt(ComposerDraft(attachments = listOf(a))))
    }

    // Append

    @Test
    fun `append keeps everything - one blank line between the texts, attachments after the target's, no doubles`() {
        val target = ComposerDraft(text = "target text", attachments = listOf(a, b))
        val moved = ComposerDraft(text = "moved text", attachments = listOf(b.copy(id = "other-id"), c))
        val out = ComposerMoveRule.merged(target, moved, Mode.APPEND, nextPasteNumber = 1)
        assertEquals("target text\n\nmoved text", out.text)
        assertEquals("nothing of the target is dropped, the same file is not doubled", listOf(a, b, c), out.attachments)
        // Exactly one blank line, whatever the target ended with.
        assertEquals("t\n\nm", ComposerMoveRule.joinText("t\n", "m"))
        assertEquals("t\n\nm", ComposerMoveRule.joinText("t\n\n", "m"))
        assertEquals("t\n\n\nm", ComposerMoveRule.joinText("t\n\n\n", "m"))
        // Into an empty target the draft arrives as it was.
        assertEquals(moved.copy(), ComposerMoveRule.merged(ComposerDraft(), moved, Mode.APPEND, 1))
        assertEquals("only attachments moved: the target's text is untouched", "target text",
            ComposerMoveRule.merged(target, ComposerDraft(attachments = listOf(c)), Mode.APPEND, 1).text)
    }

    @Test
    fun `replace puts the moved draft in the target's place`() {
        val target = ComposerDraft(text = "old", attachments = listOf(a), pasted = listOf(PastedText(1, "old paste")))
        val moved = ComposerDraft(text = "new", attachments = listOf(c))
        val out = ComposerMoveRule.merged(target, moved, Mode.REPLACE, nextPasteNumber = 2)
        assertEquals("new", out.text)
        assertEquals(listOf(c), out.attachments)
        assertTrue(out.pasted.isEmpty())
    }

    @Test
    fun `the same picture shared in twice is one attachment after an append`() {
        val dir = java.io.File(System.getProperty("java.io.tmpdir"), "move-test-${System.nanoTime()}").apply { mkdirs() }
        // Each share is staged under a name of its own: the display name differs too.
        fun copy(name: String, bytes: ByteArray) = java.io.File(dir, name).apply { writeBytes(bytes) }.let {
            InputAttachment(fileName = name, uri = Uri.fromFile(it), mimeType = "image/png", kind = InputAttachment.Kind.IMAGE)
        }
        val picture = ByteArray(5000) { (it % 251).toByte() }
        val first = copy("uuid1-photo.png", picture)
        val second = copy("uuid2-photo.png", picture)
        val other = copy("uuid3-photo.png", ByteArray(5000) { 7 })
        assertEquals("two copies, one file", ComposerMover.fileIdentity(first), ComposerMover.fileIdentity(second))
        assertFalse("same size, other bytes", ComposerMover.fileIdentity(first) == ComposerMover.fileIdentity(other))
        val out = ComposerMoveRule.joinAttachments(listOf(first), listOf(second, other), ComposerMover::fileIdentity)
        assertEquals(listOf(first, other), out)
        // A file that is gone, and a content Uri, are told apart by their Uri.
        assertEquals("content://media/1", ComposerMover.fileIdentity(InputAttachment(fileName = "x", uri = Uri.parse("content://media/1"), mimeType = "image/png", kind = InputAttachment.Kind.IMAGE)))
        assertEquals(a.uri.toString(), ComposerMover.fileIdentity(a))
        dir.deleteRecursively()
    }

    // Pasted blocks

    @Test
    fun `pasted blocks move with their markers and get the target's numbers`() {
        // Both chats have a [Pasted#1]; they are different texts.
        val target = ComposerDraft(text = "see [Pasted#1]", pasted = listOf(PastedText(1, "TARGET BLOCK")))
        val moved = ComposerDraft(
            text = "first [Pasted#1] then [Pasted#2] and [pasted#1] again",
            pasted = listOf(PastedText(1, "SOURCE ONE"), PastedText(2, "SOURCE TWO")),
        )
        val out = ComposerMoveRule.merged(target, moved, Mode.APPEND, nextPasteNumber = 2)
        assertEquals("see [Pasted#1]\n\nfirst [Pasted#2] then [Pasted#3] and [Pasted#2] again", out.text)
        assertEquals(
            listOf(PastedText(1, "TARGET BLOCK"), PastedText(2, "SOURCE ONE"), PastedText(3, "SOURCE TWO")),
            out.pasted,
        )
        // Every marker in the result has its block.
        val ids = out.pasted.map { it.id }.toSet()
        assertTrue(Regex("""\[[Pp]asted#(\d+)]""").findAll(out.text).all { it.groupValues[1].toInt() in ids })
        // A number already used in the target, also one whose block is gone, is never handed out again.
        val later = ComposerMoveRule.merged(ComposerDraft(), moved, Mode.APPEND, nextPasteNumber = 7)
        assertEquals(listOf(7, 8), later.pasted.map { it.id })
        // A marker without a block (hand-typed) is left as it is.
        assertEquals("[Pasted#9] [Pasted#4]", ComposerMoveRule.renumber("[Pasted#9] [Pasted#2]", mapOf(2 to 4)))
    }

    // Undo

    @Test
    fun `undo takes the moved content back out and keeps what was typed since`() {
        val before = ComposerDraft(text = "target text", attachments = listOf(a))
        val moved = ComposerDraft(text = "moved", attachments = listOf(c), pasted = listOf(PastedText(1, "P")))
        val after = ComposerMoveRule.merged(before, moved, Mode.APPEND, 1)
        assertEquals("untouched since the move: exactly as before", before, ComposerMoveRule.undone(before, after, after))
        // The input was focused: the user typed and attached something in those five seconds.
        val typed = after.copy(text = after.text + " and more", attachments = after.attachments + b)
        assertEquals(
            ComposerDraft(text = "target text and more", attachments = listOf(a, b)),
            ComposerMoveRule.undone(before, after, typed),
        )
        // Replace: the target's own draft comes back.
        val replaced = ComposerMoveRule.merged(before, moved, Mode.REPLACE, 1)
        assertEquals(before, ComposerMoveRule.undone(before, replaced, replaced))
        // Edited in the middle of what arrived: not taken apart; the caller still restores the source.
        assertNull(ComposerMoveRule.undone(before, after, after.copy(text = "target text\n\nmXved")))
        // The source gets its draft back in full: into the emptied input it is the same content.
        val backInSource = ComposerMoveRule.merged(ComposerDraft(), moved, Mode.APPEND, nextPasteNumber = 2)
        assertEquals("moved", backInSource.text)
        assertEquals(listOf(c), backInSource.attachments)
        assertEquals(listOf("P"), backInSource.pasted.map { it.text })
        assertEquals(5_000L, ComposerMoveRule.UNDO_MS)
    }

    // The input's menu

    @Test
    fun `Move to is in the input's menu only while there is something to move`() {
        assertTrue(ComposerMoveMenu.shown(available = true))
        assertFalse(ComposerMoveMenu.shown(available = false))
        val move = ProductionSources.read("ui/chat/ComposerMove.kt")
            .substringAfter("internal fun Modifier.composerMoveMenuItem(").substringBefore("internal object ComposerMoveMenu")
        // Added to the system's menu, not in place of it; the menu closes before the picker opens.
        assertTrue(move.contains("return appendTextContextMenuComponents {"))
        assertTrue(move.contains("if (ComposerMoveMenu.shown(state.available)) {"))
        assertTrue(move.indexOf("close()") in 0 until move.indexOf("state.openPicker()"))
    }

    // Wiring

    @Test
    fun `the move writes the target before it clears the source, and every entry opens the same picker`() {
        val move = ProductionSources.read("ui/chat/ComposerMove.kt")
        val mover = move.substringAfter("internal object ComposerMover").substringBefore("/** Takes a move back")
        val write = mover.indexOf("target.setComposerDraft(after)")
        val clear = mover.indexOf("source.setComposerDraft(ComposerDraft())")
        assertTrue("target first, source after", write in 0 until clear)
        assertTrue("a failed write returns before the source is touched", mover.substring(write, clear).contains("return null"))
        // Undo restores the source before it touches the target.
        val undo = move.substringAfter("fun undo(record: ComposerMoveUndo, source: ChatViewModel, target: ChatViewModel)")
            .substringBefore("internal class ComposerMoveState")
        assertTrue(undo.indexOf("source.setComposerDraft(") in 0 until undo.indexOf("target.setComposerDraft(restored)"))
        // Cancel and an outside tap move nothing; Append is the confirming button.
        assertTrue(move.contains("onDismissRequest = { state.askingFor = null }"))
        assertTrue(move.contains("confirmButton = {\n                MinisTextButton(onClick = { state.perform(targetId, ComposerMoveRule.Mode.APPEND) })"))
        // After the move: the target's input is focused and the app goes there.
        val perform = move.substringAfter("fun perform(targetId: String, mode: ComposerMoveRule.Mode) {").substringBefore("/** Undo, from the bar")
        assertTrue(perform.contains("target.requestComposerFocus()") && perform.contains("navigate(targetId)"))

        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("val composerMove = rememberComposerMoveState(viewModel, sessionId, onMoveToSession)"))
        assertTrue(screen.contains("ComposerMoveUi(composerMove, sessionId, chatRepository)"))
        // The share capsule, the input's menu and an attachment's long press.
        assertTrue(screen.contains("modifier = Modifier.clickable { composerMove.openPicker() },"))
        assertTrue(screen.contains(".composerMoveMenuItem(composerMove)"))
        assertTrue(screen.contains("onLongClick = { composerMove.chipMenuFor = attachment.id },"))
        assertTrue(screen.contains("ComposerMoveChipMenu(composerMove, attachment.id)"))
        // The old one-way stash is no longer written from the screen.
        assertFalse(screen.contains("ChatViewModelStore.stashPendingTransfer("))
        // A draft is the text, the attachments and the pasted blocks, read and written together.
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("ComposerDraft(_inputText.value, _attachments.value, _pastedTexts.value)"))
        assertTrue(vm.contains("nextPasteId = maxOf(nextPasteId, (draft.pasted.maxOfOrNull { it.id } ?: 0) + 1)"))
    }
}
