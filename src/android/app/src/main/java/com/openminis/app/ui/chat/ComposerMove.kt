package com.openminis.app.ui.chat

import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.contextmenu.builder.item
import androidx.compose.foundation.text.contextmenu.modifier.appendTextContextMenuComponents
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import com.openminis.app.R
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.components.MinisTextButton
import kotlinx.coroutines.delay

/**
 * [FEAT-261116-08] One chat's unsent draft: its text, its attachments and the
 * pasted blocks the text's `[Pasted#N]` markers stand for. See [ComposerMoveRule].
 */
internal data class ComposerDraft(
    val text: String = "",
    val attachments: List<InputAttachment> = emptyList(),
    val pasted: List<PastedText> = emptyList(),
) {
    /** Nothing to move: no text worth the name and no attachment. */
    val isEmpty: Boolean get() = text.isBlank() && attachments.isEmpty()
}

/**
 * [FEAT-261116-08] "Move to...": the unsent draft of one chat goes to another
 * chat - a move, not a copy. The owner's decision for all four platforms
 * (specs/move_to_owner_decision.md):
 *
 *  - The target already has a draft: ask every time - Append / Replace /
 *    Cancel. Append keeps everything (the moved text after one blank line,
 *    the attachments after the target's, without doubles); Replace puts the
 *    moved draft in the target's place; Cancel changes nothing.
 *  - After the move the app shows the target with its input focused, and a
 *    5 second "Moved to ..." bar with Undo, which puts everything back.
 *  - A failure never loses content: the target is written first and the
 *    source is cleared only after that.
 *
 * On Android a draft lives in its chat's ChatViewModel, in memory, and an
 * attachment is a Uri until the message is sent (nothing is in the chat's
 * folder yet), so a move hands the draft from one view model to the other:
 * no file is copied or moved, and the content is in exactly one chat at any
 * moment. Everything in this object is pure.
 */
internal object ComposerMoveRule {
    enum class Mode { APPEND, REPLACE }

    /** How long the "Moved to ..." bar and its Undo stay. */
    const val UNDO_MS = 5_000L

    /** The entry is offered: there is something to move and no sent message is being edited. */
    fun available(draft: ComposerDraft, editingMessage: Boolean): Boolean = !draft.isEmpty && !editingMessage

    /** The target holds a draft of its own: the user is asked what to do with it. */
    fun needsPrompt(target: ComposerDraft?): Boolean = target != null && !target.isEmpty

    /** [moved] after [target] with exactly one blank line between; either alone when the other is blank. */
    fun joinText(target: String, moved: String): String {
        if (target.isBlank()) return moved
        if (moved.isBlank()) return target
        val trailing = target.takeLastWhile { it == '\n' }.length
        return target + "\n".repeat((2 - trailing).coerceAtLeast(0)) + moved
    }

    /**
     * [moved] after [target], without the ones the target already holds.
     * [sameAs] names what makes two attachments the same file; by default the
     * same Uri ([ComposerMover] also compares the bytes of local files).
     */
    fun joinAttachments(
        target: List<InputAttachment>,
        moved: List<InputAttachment>,
        sameAs: (InputAttachment) -> String = { it.uri.toString() },
    ): List<InputAttachment> {
        val seen = target.mapTo(HashSet()) { sameAs(it) }
        return target + moved.filter { seen.add(sameAs(it)) }
    }

    private val MARKER = Regex("""\[[Pp]asted#(\d+)]""")

    /** Every `[Pasted#N]` of [text] whose N is in [ids] rewritten to its new number, in one pass. */
    fun renumber(text: String, ids: Map<Int, Int>): String =
        MARKER.replace(text) { m -> ids[m.groupValues[1].toIntOrNull()]?.let(PastedText::placeholderFor) ?: m.value }

    /**
     * The target's draft after [moved] arrives. The moved pasted blocks get
     * new numbers from [nextPasteNumber] on (the target's own numbering), and
     * the moved text's markers follow them, so a `[Pasted#1]` from the source
     * never points at the target's own first paste.
     */
    fun merged(
        target: ComposerDraft,
        moved: ComposerDraft,
        mode: Mode,
        nextPasteNumber: Int,
        sameAs: (InputAttachment) -> String = { it.uri.toString() },
    ): ComposerDraft {
        val base = if (mode == Mode.REPLACE) ComposerDraft() else target
        var next = maxOf(nextPasteNumber, (base.pasted.maxOfOrNull { it.id } ?: 0) + 1)
        val ids = LinkedHashMap<Int, Int>()
        val pasted = moved.pasted.map { p -> PastedText(next, p.text).also { ids[p.id] = next++ } }
        return ComposerDraft(
            text = joinText(base.text, renumber(moved.text, ids)),
            attachments = joinAttachments(base.attachments, moved.attachments, sameAs),
            pasted = base.pasted + pasted,
        )
    }

    /**
     * The target's draft after an Undo, or null when it cannot be taken back
     * out cleanly. [before] and [after] are the target's draft around the
     * move, [current] what it holds now. Text typed after the move (the input
     * is focused, so that is likely) is kept: it follows [before]. A draft
     * edited in the middle of the moved text gives null - the caller then
     * leaves the target as it is and still gives the source its content back:
     * twice rather than not at all.
     */
    fun undone(before: ComposerDraft, after: ComposerDraft, current: ComposerDraft): ComposerDraft? {
        if (!current.text.startsWith(after.text)) return null
        val afterUris = after.attachments.mapTo(HashSet()) { it.uri.toString() }
        val afterIds = after.pasted.mapTo(HashSet()) { it.id }
        return ComposerDraft(
            text = before.text + current.text.substring(after.text.length),
            attachments = before.attachments + current.attachments.filter { it.uri.toString() !in afterUris },
            pasted = before.pasted + current.pasted.filter { it.id !in afterIds },
        )
    }
}

/** [FEAT-261116-08] A move that can still be undone; one at a time, for [ComposerMoveRule.UNDO_MS]. */
internal data class ComposerMoveUndo(
    val sourceId: String,
    val targetId: String,
    val moved: ComposerDraft,
    val before: ComposerDraft,
    val after: ComposerDraft,
    val atMs: Long,
)

/** [FEAT-261116-08] The one undoable move, read by the target chat's screen. Main thread only. */
internal object ComposerMoveUndoSlot {
    var pending by mutableStateOf<ComposerMoveUndo?>(null)

    /**
     * Bumped when a draft arrives in or leaves an input. A chat screen then
     * puts its caret at the end: on a phone the same screen shows the target
     * next, and when the text that arrived is the text the field already
     * showed, the selection made for the menu (and its floating menu) stayed
     * up. Process-wide because the screen's own move state is rebuilt for the
     * chat it switches to.
     */
    var caretToEnd by mutableStateOf(0)
}

/**
 * [FEAT-261116-08] The moves themselves, on view models. Kept apart from the
 * screen so a test can run them.
 */
internal object ComposerMover {
    private const val TAG = "MoveTo"

    /**
     * Moves [source]'s draft into [target]. The target is written first; the
     * source is cleared only when that went through, so an error leaves the
     * draft where it was. Returns the undo record, or null when nothing moved.
     */
    fun move(
        source: ChatViewModel,
        target: ChatViewModel,
        sourceId: String,
        targetId: String,
        mode: ComposerMoveRule.Mode,
        nowMs: Long = System.currentTimeMillis(),
    ): ComposerMoveUndo? {
        val moved = source.composerDraft()
        if (moved.isEmpty || source === target) return null
        val before = target.composerDraft()
        val after = ComposerMoveRule.merged(before, moved, mode, target.nextPasteNumber, ::fileIdentity)
        try {
            target.setComposerDraft(after)
        } catch (e: RuntimeException) {
            AppLogger.error(TAG, "[MoveTo] target $targetId not written (${e.javaClass.simpleName}); the draft stays in $sourceId")
            return null
        }
        source.setComposerDraft(ComposerDraft())
        source.clearShareInjectedFlag()
        AppLogger.info(
            TAG,
            "[MoveTo] $sourceId -> $targetId mode=$mode text=${moved.text.length}ch " +
                "attachments=${moved.attachments.size} pasted=${moved.pasted.size} targetHadDraft=${!before.isEmpty}",
        )
        return ComposerMoveUndo(sourceId, targetId, moved, before, after, nowMs)
    }

    /**
     * What makes two attachments the same file. A file the app holds itself
     * (a shared-in or pasted copy under the cache folder) is named by its
     * size and a hash of its bytes: the same picture shared twice is two
     * copies with two paths - and two display names, each share is staged
     * under a name of its own - so comparing paths or names kept both.
     * Anything else (a picker's or the gallery's content Uri) is its Uri.
     */
    internal fun fileIdentity(attachment: InputAttachment): String {
        val uri = attachment.uri
        val file = uri.path?.takeIf { uri.scheme == "file" }?.let { java.io.File(it) }
        if (file == null || !file.isFile) return uri.toString()
        return try {
            val digest = java.security.MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                var left = HASHED_BYTES
                while (left > 0) {
                    val n = input.read(buffer, 0, minOf(buffer.size.toLong(), left).toInt())
                    if (n <= 0) break
                    digest.update(buffer, 0, n)
                    left -= n
                }
            }
            "file:${file.length()}:" + digest.digest().joinToString("") { "%02x".format(it) }
        } catch (e: java.io.IOException) {
            uri.toString()
        }
    }

    /** As much of a file as its identity reads: all of a normal attachment, the head of a huge one. */
    private const val HASHED_BYTES = 8L * 1024 * 1024

    /** Takes a move back: the target loses what arrived, the source gets its draft again. */
    fun undo(record: ComposerMoveUndo, source: ChatViewModel, target: ChatViewModel) {
        // The source first: whatever happens to the target, the content is back.
        val sourceNow = source.composerDraft()
        source.setComposerDraft(
            ComposerMoveRule.merged(sourceNow, record.moved, ComposerMoveRule.Mode.APPEND, source.nextPasteNumber, ::fileIdentity),
        )
        val restored = ComposerMoveRule.undone(record.before, record.after, target.composerDraft())
        if (restored != null) target.setComposerDraft(restored)
        AppLogger.info(
            TAG,
            "[MoveTo] undo ${record.targetId} -> ${record.sourceId} targetRestored=${restored != null}",
        )
    }
}

/**
 * [FEAT-261116-08] What the chat screen holds for "Move to...": whether the
 * picker or the merge question is up, and the actions behind the entries.
 * One per ChatScreen, created with [rememberComposerMoveState].
 */
internal class ComposerMoveState(
    private val context: Context,
    private val viewModel: ChatViewModel,
    /** The screen's own key; a new chat keeps its draft key here. */
    private val sessionKey: String,
    private val navigate: (String) -> Unit,
) {
    var pickerShown by mutableStateOf(false)
    /** The chat picked while it has a draft of its own: the question is up. */
    var askingFor by mutableStateOf<String?>(null)
    /** The attachment whose long-press menu is open. */
    var chipMenuFor by mutableStateOf<String?>(null)

    /**
     * This chat's title, for the bar on the chat a draft was moved into. Read
     * when the bar is drawn: a view model made for the move has not loaded
     * its title yet at the moment of the move ("New Chat").
     */
    val title get() = viewModel.sessionTitle

    /** The entries are offered (see [ComposerMoveRule.available]). */
    val available: Boolean
        get() = ComposerMoveRule.available(viewModel.composerDraft(), viewModel.editingMessageId.value != null)

    fun openPicker() {
        chipMenuFor = null
        if (available) pickerShown = true
    }

    /** A chat was picked. Its view model is the one its screen will use. */
    fun picked(targetId: String) {
        pickerShown = false
        val target = targetViewModel(targetId) ?: return failed()
        if (ComposerMoveRule.needsPrompt(target.composerDraft())) askingFor = targetId
        else perform(targetId, ComposerMoveRule.Mode.APPEND)
    }

    fun perform(targetId: String, mode: ComposerMoveRule.Mode) {
        askingFor = null
        val target = targetViewModel(targetId) ?: return failed()
        val sourceId = ChatViewModelStore.resolvePersistedId(sessionKey)
        val record = ComposerMover.move(viewModel, target, sourceId, targetId, mode) ?: return failed()
        ComposerMoveUndoSlot.pending = record
        ComposerMoveUndoSlot.caretToEnd++
        target.requestComposerFocus()
        navigate(targetId)
    }

    /** Undo, from the bar on the target's screen: [viewModel] is the target here. */
    fun undo(record: ComposerMoveUndo) {
        ComposerMoveUndoSlot.pending = null
        val source = targetViewModel(record.sourceId) ?: return failed()
        ComposerMover.undo(record, source, viewModel)
        ComposerMoveUndoSlot.caretToEnd++
        source.requestComposerFocus()
        navigate(record.sourceId)
    }

    private fun targetViewModel(id: String): ChatViewModel? = try {
        com.openminis.app.debug.HeadlessChatRunner.viewModelFor(context, id)
    } catch (e: RuntimeException) {
        AppLogger.error("MoveTo", "[MoveTo] no view model for $id: ${e.javaClass.simpleName}")
        null
    }

    private fun failed() {
        Toast.makeText(context, R.string.composer_move_failed, Toast.LENGTH_LONG).show()
    }
}

@Composable
internal fun rememberComposerMoveState(
    viewModel: ChatViewModel,
    sessionKey: String,
    navigate: (String) -> Unit,
): ComposerMoveState {
    val context = LocalContext.current
    val go by androidx.compose.runtime.rememberUpdatedState(navigate)
    return remember(viewModel, sessionKey) { ComposerMoveState(context, viewModel, sessionKey) { go(it) } }
}

/**
 * [FEAT-261116-08] Everything "Move to..." draws on a chat screen: the chat
 * picker, the Append / Replace / Cancel question, and - on the chat a draft
 * was just moved into - the "Moved to ..." bar with Undo.
 */
@Composable
internal fun ComposerMoveUi(state: ComposerMoveState, sessionKey: String, chatRepository: ChatRepository) {
    if (state.pickerShown) {
        MoveToSessionSheet(
            currentSessionId = sessionKey,
            chatRepository = chatRepository,
            onDismiss = { state.pickerShown = false },
            onSelect = { state.picked(it) },
        )
    }
    state.askingFor?.let { targetId ->
        AlertDialog(
            // Outside tap and Back are Cancel: nothing moves, the source keeps its draft.
            onDismissRequest = { state.askingFor = null },
            title = { Text(stringResource(R.string.composer_move_merge_title)) },
            text = { Text(stringResource(R.string.composer_move_merge_body)) },
            // Append is the default: it deletes nothing.
            confirmButton = {
                MinisTextButton(onClick = { state.perform(targetId, ComposerMoveRule.Mode.APPEND) }) {
                    Text(stringResource(R.string.composer_move_merge_append), fontWeight = FontWeight.SemiBold)
                }
            },
            dismissButton = {
                Row {
                    MinisTextButton(onClick = { state.askingFor = null }) {
                        Text(stringResource(android.R.string.cancel))
                    }
                    MinisTextButton(onClick = { state.perform(targetId, ComposerMoveRule.Mode.REPLACE) }) {
                        Text(stringResource(R.string.composer_move_merge_replace), color = MaterialTheme.colorScheme.error)
                    }
                }
            },
        )
    }
    ComposerMoveUndoBar(state, sessionKey)
}

/** The "Moved to ..." bar under the top bar of the chat the draft went to, for [ComposerMoveRule.UNDO_MS]. */
@Composable
private fun ComposerMoveUndoBar(state: ComposerMoveState, sessionKey: String) {
    val record = ComposerMoveUndoSlot.pending ?: return
    if (ChatViewModelStore.resolvePersistedId(record.targetId) != ChatViewModelStore.resolvePersistedId(sessionKey)) return
    LaunchedEffect(record) {
        delay((record.atMs + ComposerMoveRule.UNDO_MS - System.currentTimeMillis()).coerceAtLeast(0))
        if (ComposerMoveUndoSlot.pending === record) ComposerMoveUndoSlot.pending = null
    }
    val title by state.title.collectAsState()
    val top = WindowInsets.statusBars.asPaddingValues().calculateTopPadding() + UNDO_BAR_BELOW_STATUS_BAR
    val topPx = with(LocalDensity.current) { top.roundToPx() }
    Popup(
        alignment = Alignment.TopCenter,
        offset = IntOffset(0, topPx),
        // Not focusable: the input keeps the focus and the keyboard.
        properties = PopupProperties(focusable = false, dismissOnBackPress = false, dismissOnClickOutside = false),
    ) {
        Surface(
            shape = RoundedCornerShape(24.dp),
            color = MaterialTheme.colorScheme.inverseSurface,
            contentColor = MaterialTheme.colorScheme.inverseOnSurface,
            shadowElevation = 6.dp,
            modifier = Modifier.padding(horizontal = 16.dp).widthIn(max = 420.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.heightIn(min = 48.dp).padding(start = 16.dp, end = 4.dp),
            ) {
                Text(
                    text = stringResource(R.string.composer_move_done, title),
                    style = MaterialTheme.typography.bodyMedium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.composer_move_undo),
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.inversePrimary,
                    modifier = Modifier
                        .clickable(role = Role.Button) { state.undo(record) }
                        .heightIn(min = 48.dp)
                        .padding(horizontal = 12.dp, vertical = 14.dp),
                )
            }
        }
    }
}

/** Under the status bar and the chat's top bar. */
private val UNDO_BAR_BELOW_STATUS_BAR = 72.dp

/** [FEAT-261116-08] The long-press menu of an attachment in the input: "Move to...". */
@Composable
internal fun ComposerMoveChipMenu(state: ComposerMoveState, attachmentId: String) {
    DropdownMenu(expanded = state.chipMenuFor == attachmentId, onDismissRequest = { state.chipMenuFor = null }) {
        DropdownMenuItem(
            text = { Text(stringResource(R.string.composer_move_to)) },
            onClick = { state.openPicker() },
        )
    }
}

/**
 * [FEAT-261116-08] "Move to..." in the input's long-press / selection menu,
 * after the system's own items (Cut, Copy, Paste, Select all, and whatever
 * the device adds), while the input holds something to move.
 *
 * Compose 1.9 builds that menu itself (ComposeFoundationFlags
 * .isNewContextMenuEnabled is on by default) and no longer asks
 * LocalTextToolbar, so a custom toolbar is never called; an item is added
 * through this modifier instead. Checked on a Pixel 6: a TextToolbar provided
 * around the field left the menu exactly as it was.
 */
@Composable
internal fun Modifier.composerMoveMenuItem(state: ComposerMoveState): Modifier {
    val label = stringResource(R.string.composer_move_to)
    return appendTextContextMenuComponents {
        if (ComposerMoveMenu.shown(state.available)) {
            separator()
            item(key = ComposerMoveMenu.KEY, label = label) {
                close()
                state.openPicker()
            }
        }
    }
}

/** [FEAT-261116-08] The item's identity and when it is in the menu. */
internal object ComposerMoveMenu {
    /** Its key among the menu's components. */
    val KEY = Any()

    /** Hidden, not greyed, with nothing to move: a floating text menu has no disabled items. */
    fun shown(available: Boolean): Boolean = available
}
