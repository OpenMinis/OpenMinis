package com.openminis.app.ui.chat

// [T-android-split-chat] User-message rendering extracted verbatim from
// ChatScreen.kt: UserMessageBubble, UserAttachmentList, FileAttachmentTile,
// fileIconFor, ImageGalleryDialog. Full import block copied (unused=warnings).
// Externally-called ones (UserMessageBubble, UserAttachmentList) are internal.

import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.OpenableColumns
import java.io.File
import androidx.core.content.ContextCompat
import androidx.compose.foundation.Image
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.gestures.verticalDrag
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.AudioFile
import androidx.compose.material.icons.filled.FolderZip
import androidx.compose.material.icons.filled.PictureAsPdf
import androidx.compose.material.icons.filled.VideoFile
import androidx.compose.material.icons.automirrored.filled.Article
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.sample
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import androidx.compose.runtime.withFrameNanos
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.IosShare
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AppShortcut
import androidx.compose.material.icons.filled.ArrowCircleUp
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.filled.BugReport
import androidx.compose.material.icons.filled.Compress
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Extension
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DataUsage
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.Image
import androidx.compose.material.icons.filled.CameraAlt
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.CloseFullscreen
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Lightbulb
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.StopCircle
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.RadioButtonChecked
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import com.openminis.app.BuildConfig
import com.openminis.app.R
import com.openminis.app.data.FileMentionIndex
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.components.MinisAlertDialog
import com.openminis.app.ui.components.MinisMenu
import com.openminis.app.ui.components.MinisMenuDivider
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Surface
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.produceState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.material.icons.automirrored.filled.FormatListBulleted
import androidx.compose.material.icons.filled.TextFields
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.outlined.Public
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material.icons.filled.SkipPrevious
import androidx.compose.material.icons.automirrored.filled.NoteAdd
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.EditNote
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Memory
import androidx.compose.material.icons.filled.ArrowCircleDown
import androidx.compose.material.icons.filled.AccountTree
import androidx.compose.material3.ButtonDefaults
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.openminis.app.offload.OffloadPermissionManager
import com.mikepenz.markdown.compose.components.markdownComponents
import com.mikepenz.markdown.m3.Markdown
import com.mikepenz.markdown.m3.markdownColor
import com.mikepenz.markdown.m3.markdownTypography
import org.intellij.markdown.ast.ASTNode
import org.intellij.markdown.ast.getTextInNode
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ModelGroup
import com.openminis.app.data.model.ProviderConfig
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.RoutingStrategy
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.data.repository.MemoryRepository
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.ui.browser.BrowserSheet
import com.openminis.app.ui.theme.ChatColors
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.MenuSymbols
import com.openminis.app.ui.components.MenuItemIcon

// ─── User Message (right-aligned, iOS: tertiarySystemFill bubble, 18dp radius) ─

/** [UI-261101-06] Reply text to user bubble, whichever way the reply ended. */
private const val REPLY_GAP_ABOVE_BUBBLE_DP = 16f

@Composable
@OptIn(ExperimentalFoundationApi::class)
internal fun UserMessageBubble(
    message: ChatMessage,
    // [T-android-candidate-bubble-gap] When true, this bubble directly
    // follows another user bubble (no AssistantHeader between them), so add
    // extra top padding to keep the two visually separated.
    precededByUser: Boolean = false,
    // [UI-261101-06] The blank left by the reply text above: see the layout below.
    replyBlankDp: Float = 0f,
    onCopy: () -> Unit = {},
    onRetry: (() -> Unit)? = {},
    onEdit: (() -> Unit)? = null,
    // [T-android-delete-from-here] Delete this message and everything after
    // it. Null hides the action (streaming, or a host with no truncation
    // capability).
    onDeleteFromHere: (() -> Unit)? = null,
    // [T-android-compact-above] Summarize everything above this message
    // (iOS parity: ChatMessageViews.swift's `onCompact`). Null hides the
    // action — same streaming gate as Retry/Edit/Delete From Here.
    onCompactAbove: (() -> Unit)? = null,
    onWithdraw: (() -> Unit)? = null,
    onPreviewFile: (Uri, String) -> Unit = { _, _ -> },
    // [T-multi-select-share] Opens the share picker with this message's round
    // selected. Null hides the action.
    onShareChat: (() -> Unit)? = null,
    // [T-in-chat-search] Opens Search in Chat. Null hides the action.
    onSearchInChat: (() -> Unit)? = null,
) {
    var showMenu by remember { mutableStateOf(false) }
    val isQueued = message.isQueued
    val haptics = LocalHapticFeedback.current

    BoxWithConstraints(
        modifier = Modifier
            .fillMaxWidth()
            // [UI-261101-06] Measured on a Pixel 6 the gaps were 29dp above the
            // bubble and 22dp below it. Below is about 13dp now; above is 16dp
            // whichever way the reply ended.
            // Above, the blank depends on how the reply ended (a paragraph
            // leaves 12.5dp, a list 20.5dp), so this row moves by the difference
            // from 16dp: it reports a different height and places itself to
            // match. Only above text: a tool pill or a card has no such blank.
            // Below, the
            // gap is spacedBy(2) + AssistantHeader.top(5.2).
            .layout { measurable, constraints ->
                val pull = if (replyBlankDp > 0f) (replyBlankDp - REPLY_GAP_ABOVE_BUBBLE_DP).dp.roundToPx() else 0
                val placeable = measurable.measure(constraints)
                layout(placeable.width, (placeable.height - pull).coerceAtLeast(0)) {
                    placeable.place(0, -pull)
                }
            }
            .padding(top = if (precededByUser) 9.dp else 2.dp),
    ) {
        // Cap the bubble at 80% of the LazyColumn's available width (mirrors iOS
        // proportional sizing; prevents single-line messages from spanning the
        // full row and losing their "trailing bubble" shape).
        val bubbleMaxWidth = this.maxWidth * 0.8f
        // [PAR-261116-01] The user's own picture, when one is set (Settings >
        // Soul > You, or minis-config soul.userIcon). It takes a slot at the
        // trailing edge and the leading inset gives up the same width, so the
        // bubble is as wide as without it. Never sent to the model.
        val userProfile = com.openminis.app.agent.SoulStore.cachedMetadata.collectAsState().value.user
        // [PAR-261116-02] Not on a queued message (iOS FEAT-261115-05b): it has
        // not been sent, and its dashed bubble already carries a withdraw button.
        val userIcon = if (isQueued) "" else userProfile.shownValue(com.openminis.app.agent.SoulUserProfile.KEY_ICON)
        var showAvatarCard by remember { mutableStateOf(false) }
        // Top of the text bubble inside the row, read in the placement phase.
        val textTopPx = remember { androidx.compose.runtime.mutableIntStateOf(0) }
    Row(
        modifier = Modifier.fillMaxWidth(),
    ) {
        Spacer(modifier = Modifier.weight(1f).widthIn(min = if (userIcon.isEmpty()) 60.dp else 60.dp - UserAvatarMetrics.SLOT))
        Box(
            modifier = Modifier
                .widthIn(max = bubbleMaxWidth)
                // pointerInput on the OUTER box (= MinisMenu's anchor). Long-press
                // anywhere on the bubble (text or attachments) opens the menu;
                // press coords are stored in this box's coordinate space, which
                // is exactly what DropdownMenu's `offset` parameter expects.
                .pointerInput(message.id) {
                    detectTapGestures(
                        onLongPress = {
                            // Haptic must be fired by hand here. `combinedClickable`
                            // (what the tool pill uses) buzzes on long-press for
                            // free; raw `detectTapGestures` does not, so this
                            // gesture — chosen for its press OFFSET — silently
                            // lost the feedback every other long-press menu has.
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            // Anchor the menu to the bubble — DropdownMenu
                            // already places itself just below the anchor and
                            // auto-flips above when there's no room. Using
                            // the press y as offset (previous behavior) made
                            // the menu jump halfway down a tall bubble away
                            // from the user's finger, which on multi-line
                            // user messages landed in screen center.
                            showMenu = true
                        }
                    )
                }
        ) {
            // iOS: VStack(alignment: .trailing, spacing: 6) { attachments; text bubble }
            Column(
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                // Attachments ABOVE the text bubble, right-aligned FlowRow (iOS UserAttachmentList)
                val hasAttachments = message.imageUris.isNotEmpty() || message.attachmentNames.isNotEmpty()
                if (hasAttachments) {
                    UserAttachmentList(
                        imageUris = message.imageUris,
                        imageOriginalUris = message.imageOriginalUris,
                        allFileNames = message.attachmentNames,
                        nonImageUris = message.attachmentUris,
                        onPreviewFile = onPreviewFile,
                    )
                }

                if (message.content.isNotBlank()) {
                    // Queued: transparent bg + dashed border + dimmed text +
                    // a red withdraw button alongside. Mirrors iOS
                    // AIChatView.swift queued-bubble overlay.
                    val secondaryTextColor = ChatColors.secondaryText
                    val userBubbleColor = ChatColors.userBubble
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        modifier = if (userIcon.isEmpty()) Modifier else Modifier.onPlaced {
                            textTopPx.intValue = it.positionInParent().y.toInt()
                        },
                    ) {
                        val textColor = if (isQueued) secondaryTextColor else MaterialTheme.colorScheme.onSurface
                        val bubbleBg = if (isQueued) Color.Transparent else userBubbleColor
                        val shape = RoundedCornerShape(18.dp)
                        val dashedStroke = if (isQueued) {
                            Modifier.drawBehind {
                                val stroke = androidx.compose.ui.graphics.drawscope.Stroke(
                                    width = 1.5.dp.toPx(),
                                    pathEffect = androidx.compose.ui.graphics.PathEffect.dashPathEffect(
                                        floatArrayOf(6.dp.toPx(), 4.dp.toPx()), 0f
                                    ),
                                )
                                val r = 18.dp.toPx()
                                drawRoundRect(
                                    color = secondaryTextColor.copy(alpha = 0.5f),
                                    cornerRadius = androidx.compose.ui.geometry.CornerRadius(r, r),
                                    style = stroke,
                                )
                            }
                        } else Modifier
                        // The whole LazyColumn is wrapped in a SelectionContainer,
                        // which by default starts text-selection on long-press. We
                        // want long-press on a user bubble to open the Copy/Retry
                        // menu instead, with NO selection ever registered against
                        // this Text. If we let selection register and the user
                        // taps "Retry", retryFromMessage truncates the list and
                        // the SelectionManager toolbar update then sorts stale
                        // LayoutCoordinates → IllegalArgumentException
                        // ("layouts are not part of the same hierarchy").
                        // DisableSelection scopes the bubble out of selection.
                        // Long-press is captured on the outer Box (above) so
                        // press coords share a LayoutCoordinates space with the
                        // menu anchor.
                        androidx.compose.foundation.text.selection.DisableSelection {
                            // T167: when queued, leave room for the 44dp cancel
                            // IconButton sibling. Without weight(1f, fill=false)
                            // a wide bubble would consume the full 80% width
                            // cap and squeeze the cancel button off-screen.
                            val bubbleModifier = if (isQueued && onWithdraw != null) {
                                Modifier.weight(1f, fill = false)
                            } else Modifier
                            // T-android-gc-storm-issue17: long user messages (rare,
                            // but legacy sessions can carry pasted log dumps) blow
                            // up text layout the same way large assistant content
                            // does. User bubbles never stream so isStreaming=false.
                            LargeContentGuard(
                                content = message.content,
                                isStreaming = false,
                                stableKey = "user:${message.id}",
                            ) {
                                Text(
                                    // [T-in-chat-search] matches painted in place
                                    text = com.openminis.app.ui.chat.search.rememberChatSearchHighlighted(message.content, com.openminis.app.ui.chat.search.ChatSearchUnits.BODY),
                                    color = textColor,
                                    // [FEAT-261105-14] Each paragraph keeps its content
                                    // direction (theme) and now aligns to its own start:
                                    // Arabic/Persian lines sit right inside the bubble.
                                    // The bubble itself stays on the right.
                                    style = MaterialTheme.typography.bodyMedium.copy(
                                        fontSize = 16.5.sp,
                                        textAlign = androidx.compose.ui.text.style.TextAlign.Start,
                                    ),
                                    modifier = bubbleModifier
                                        .background(bubbleBg, shape)
                                        .clip(shape)
                                        .then(dashedStroke)
                                        .padding(horizontal = 14.dp, vertical = 8.dp),
                                )
                            }
                        }
                        if (isQueued && onWithdraw != null) {
                            // T52: bring the withdraw target up to Material's
                            // 44dp recommended minimum so it can be hit
                            // reliably from the soft-IME-keyboard region;
                            // 28dp was below the spec and frustrating on
                            // Pixel-class displays. Icon nudged to 24dp to
                            // stay visually centred in the larger ring.
                            IconButton(
                                onClick = onWithdraw,
                                modifier = Modifier.size(44.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.Cancel,
                                    contentDescription = "Withdraw queued message",
                                    tint = Color(0xFFFF3B30),
                                    modifier = Modifier.size(24.dp),
                                )
                            }
                        }
                    }
                }
            }

            // Long-press context menu — anchored to the bubble itself.
            // Small positive y-offset so the menu doesn't sit flush against
            // the bubble; the alignEnd path mirrors the offset when it
            // auto-flips above (no room below), so the gap is symmetric in
            // both directions. T238: alignEnd pins the menu's right edge to
            // the bubble's right edge — user bubbles are right-aligned, the
            // menu should follow. Mirrors iOS Messages.app context menu.
            // T280: shrink width ~30% (default minWidth 240dp → 168dp,
            // alignEnd-branch max 280dp → 196dp) so the popup feels less
            // chunky on user bubbles, which only host 2-3 short items
            // (Copy / Retry / Edit). Override is local to the user-message
            // call site — other MinisMenu callers keep the default 240dp
            // minimum.
            // [T-android-tool-menu-minwidth] Match the tool-pill long-press
            // menu: width = min(220dp, screen width). Wants 220dp but must never
            // exceed the device width on a narrow screen; cap max to the same
            // value so the widthIn(min,max) range is always valid.
            val userMenuWidthDp = minOf(220, LocalConfiguration.current.screenWidthDp).dp
            MinisMenu(
                expanded = showMenu,
                onDismissRequest = { showMenu = false },
                offset = androidx.compose.ui.unit.DpOffset(0.dp, 6.dp),
                alignEnd = true,
                modifier = Modifier.widthIn(max = userMenuWidthDp),
                minWidth = userMenuWidthDp,
            ) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.chat_longpress_copy)) },
                    onClick = { showMenu = false; onCopy() },
                    leadingIcon = { MenuItemIcon(MenuSymbols.ContentCopy) },
                )
                // T119: while the model is generating, hide every action that
                // would mutate the in-flight turn. Retry truncates history and
                // restarts the stream, which corrupts state if it races a live
                // tool loop. Caller passes null for `onRetry` while streaming.
                if (onRetry != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.chat_longpress_retry)) },
                        onClick = { showMenu = false; onRetry() },
                        leadingIcon = { MenuItemIcon(MenuSymbols.Refresh) },
                    )
                }
                // T187: Edit replaces the original turn with edited text. Same
                // gating as retry — caller passes null while streaming.
                if (onEdit != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.chat_longpress_edit)) },
                        onClick = { showMenu = false; onEdit() },
                        leadingIcon = { MenuItemIcon(MenuSymbols.Edit) },
                    )
                }
                // [T-in-chat-search] Beside the reading actions (iOS user menu).
                if (onSearchInChat != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.chat_search_in_chat)) },
                        onClick = { showMenu = false; onSearchInChat() },
                        leadingIcon = { MenuItemIcon(MenuSymbols.Search) },
                    )
                }
                // [T-multi-select-share] Copy / Retry / Edit, a divider, then Share
                // Chat… on its own; the destructive items stay last after their own
                // divider (iOS ChatMessageRow's user menu).
                if (onShareChat != null) {
                    MinisMenuDivider()
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.chat_share_share_chat)) },
                        onClick = { showMenu = false; onShareChat() },
                        leadingIcon = { MenuItemIcon(MenuSymbols.IosShare) },
                    )
                    if (onDeleteFromHere != null || onCompactAbove != null) MinisMenuDivider()
                }
                // [T-android-delete-from-here] Removes this message and every
                // message after it. Destructive and not undoable, so it sits
                // last (furthest from the thumb's resting position on the
                // items above) and is tinted with the error colour like the
                // Retry affordance. Gated while streaming for the same reason
                // as Retry/Edit — the caller passes null.
                if (onDeleteFromHere != null) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                stringResource(R.string.chat_longpress_delete_from_here),
                                color = MaterialTheme.colorScheme.error,
                            )
                        },
                        onClick = { showMenu = false; onDeleteFromHere() },
                        leadingIcon = {
                            MenuItemIcon(MenuSymbols.Delete, tint = MaterialTheme.colorScheme.error)
                        },
                    )
                }
                // [T-android-compact-above] Summarizes every message above this
                // one. Sits last, after Delete From Here, matching the iOS
                // context menu's order. Warning-tinted like Delete rather than
                // plain: the replaced history is not recoverable, even though
                // nothing is literally deleted from the DB. The caller passes
                // null while streaming — compactAll() would reject the request
                // anyway, so hiding it avoids a menu entry that only produces a
                // "cannot compact while a turn is in progress" notice.
                if (onCompactAbove != null) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                stringResource(R.string.chat_longpress_compact_above),
                                color = MaterialTheme.colorScheme.error,
                            )
                        },
                        onClick = { showMenu = false; onCompactAbove() },
                        leadingIcon = {
                            MenuItemIcon(MenuSymbols.Compress, tint = MaterialTheme.colorScheme.error)
                        },
                    )
                }
            }
        }
        if (userIcon.isNotEmpty()) {
            // Centred on the first line of text, whatever the bubble's height
            // and whatever sits above it (attachment tiles); at the top of
            // the row for a message without text. 8 dp is the bubble's own
            // vertical padding.
            val hasText = message.content.isNotBlank()
            val lineHeight = MaterialTheme.typography.bodyMedium.lineHeight
            val density = LocalDensity.current
            val firstLineCentre = with(density) { if (lineHeight.isSp) lineHeight.toDp() else 22.dp } / 2 + 8.dp
            val avatarContext = LocalContext.current
            val avatarLabel = stringResource(R.string.soul_user_your_picture)
            Box(
                modifier = Modifier
                    .padding(start = UserAvatarMetrics.GAP)
                    .offset {
                        if (!hasText) return@offset androidx.compose.ui.unit.IntOffset.Zero
                        val y = textTopPx.intValue + (firstLineCentre - UserAvatarMetrics.SIZE / 2).roundToPx()
                        androidx.compose.ui.unit.IntOffset(0, y.coerceAtLeast(0))
                    }
                    .size(UserAvatarMetrics.SIZE)
                    .clip(CircleShape)
                    // A tap opens the page that edits it (iOS FIX-261115-01); a
                    // long press shows who this is (PAR-261116-02).
                    .combinedClickable(
                        onClickLabel = stringResource(R.string.soul_user_edit_in_settings),
                        onLongClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            showAvatarCard = true
                        },
                        onClick = { openUserProfileSettings(avatarContext) },
                    )
                    .semantics { contentDescription = avatarLabel },
            ) {
                UserAvatarGlyph(icon = userIcon, size = UserAvatarMetrics.SIZE)
            }
            if (showAvatarCard) {
                UserAvatarCard(
                    icon = userIcon,
                    displayName = userProfile.shownValue(com.openminis.app.agent.SoulUserProfile.KEY_NAME),
                    call = userProfile.shownValue(com.openminis.app.agent.SoulUserProfile.KEY_CALL),
                    onEdit = { showAvatarCard = false; openUserProfileSettings(avatarContext) },
                    onDismiss = { showAvatarCard = false },
                )
            }
        }
    }
    }
}

/** [PAR-261116-01] Settings > Soul, where the user's picture and names are edited. */
internal fun openUserProfileSettings(context: android.content.Context) {
    runCatching {
        context.startActivity(
            android.content.Intent(
                android.content.Intent.ACTION_VIEW,
                android.net.Uri.parse(UserAvatarMetrics.SETTINGS_LINK),
            ).setPackage(context.packageName)
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }
}

// ─── User Attachment List (iOS: UserAttachmentList — 64dp tiles, FlowRow, trailing) ─

/**
 * Mirrors iOS UserAttachmentList (AIChatView.swift:4416-4518).
 * 64dp uniform tiles in a FlowRow, right-aligned, 6dp gaps.
 * Images render as thumbnail (tap → fullscreen preview dialog).
 * Files render as icon + 2-line filename (tap → system handler).
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun UserAttachmentList(
    imageUris: List<Uri>,
    allFileNames: List<String>,
    nonImageUris: List<Uri> = emptyList(),
    onPreviewFile: (Uri, String) -> Unit = { _, _ -> },
    /** [FIX-261121-11] Parallel to [imageUris]: the original, when the tile is the model's smaller copy. */
    imageOriginalUris: List<Uri?> = emptyList(),
) {
    var previewImageIndex by remember { mutableStateOf<Int?>(null) }

    // attachmentNames[0..imageUris.size-1] correspond to images; rest are non-image files.
    val imageCount = imageUris.size
    val fileNames = allFileNames.drop(imageCount)

    val tileSize = 64.dp

    FlowRow(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        imageUris.forEachIndexed { idx, uri ->
            AsyncImage(
                model = uri,
                contentDescription = "Image attachment",
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .size(tileSize)
                    .clip(RoundedCornerShape(8.dp))
                    .background(ChatColors.secondaryBg)
                    .border(0.5.dp, ChatColors.thumbnailBorder, RoundedCornerShape(8.dp))
                    .clickable { previewImageIndex = idx },
            )
        }

        fileNames.forEachIndexed { idx, name ->
            val uri = nonImageUris.getOrNull(idx)
            FileAttachmentTile(
                fileName = name,
                searchIndex = idx,
                tileSize = tileSize,
                missing = rememberAttachmentFileMissing(uri),
                onClick = {
                    // T150: route into FilePreviewScreen when we have a stable
                    // host URI for this attachment (set via mediaRef on send
                    // and on session restore). Fall back to no-op when the
                    // chip predates T150 persistence.
                    if (uri != null) onPreviewFile(uri, name)
                },
            )
        }
    }

    previewImageIndex?.let { startIdx ->
        // T-imgswipe-4f446d83: route through the shared swipe-able
        // viewer so user-bubble image attachments get the same caption
        // capsule + Copy/Share/Save chrome as composer chip / markdown
        // taps. attachmentNames[0..imageCount-1] are the image filenames
        // in display order so they line up 1:1 with imageUris.
        // [FIX-261121-11] Full screen opens the original. When it is gone
        // (removed or renamed from the shell) the smaller copy the model was
        // sent is shown instead, and the caption says so.
        val originalMissing = androidx.compose.ui.res.stringResource(com.openminis.app.R.string.attachment_image_original_missing)
        val items = remember(imageUris, imageOriginalUris, allFileNames, startIdx) {
            imageUris.mapIndexed { i, uri ->
                val shown = AttachmentImageSource.fullScreen(uri, imageOriginalUris.getOrNull(i))
                val name = allFileNames.getOrNull(i)
                com.openminis.app.ui.components.ImageGalleryItem(
                    model = shown.uri,
                    caption = name,
                    notice = if (shown.degraded) originalMissing else null,
                )
            }
        }
        com.openminis.app.ui.components.ImageGalleryViewer(
            items = items,
            startIndex = startIdx,
            onDismiss = { previewImageIndex = null },
        )
    }
}

@Composable
private fun FileAttachmentTile(
    fileName: String,
    /** [T-in-chat-search] Index among the file tiles (unit field att:<i>). */
    searchIndex: Int = -1,
    tileSize: androidx.compose.ui.unit.Dp,
    /** [FIX-261121-07] The file behind the card is gone: drawn faded, the name struck through. */
    missing: Boolean = false,
    onClick: () -> Unit,
) {
    val missingLabel = androidx.compose.ui.res.stringResource(com.openminis.app.R.string.attachment_file_missing)
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
        modifier = Modifier
            .size(tileSize)
            .clip(RoundedCornerShape(8.dp))
            .background(ChatColors.secondaryBg)
            .clickable(onClick = onClick)
            .then(
                if (missing) {
                    Modifier
                        .semantics { stateDescription = missingLabel }
                        .alpha(AttachmentFileState.MISSING_ALPHA)
                } else Modifier,
            )
            .padding(horizontal = 4.dp, vertical = 6.dp),
    ) {
        Icon(
            imageVector = fileIconFor(fileName),
            contentDescription = null,
            tint = ChatColors.secondaryText,
            modifier = Modifier
                .size(20.dp)
                .weight(1f, fill = false),
        )
        Spacer(modifier = Modifier.height(2.dp))
        Text(
            text = com.openminis.app.ui.chat.search.rememberChatSearchHighlighted(fileName, com.openminis.app.ui.chat.search.ChatSearchUnits.attachment(searchIndex)),
            fontSize = 9.sp,
            lineHeight = 11.sp,
            color = ChatColors.primaryText,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            textAlign = androidx.compose.ui.text.style.TextAlign.Center,
            textDecoration = if (missing) TextDecoration.LineThrough else null,
        )
    }
}

/**
 * [FIX-261121-07] Whether the file behind a file card is gone.
 *
 * A file attached since the one-copy change lives only in the session's
 * uploads folder, which the assistant's shell can delete from or rename in;
 * there is no second copy to fall back on. The card then stays in the bubble,
 * faded and struck through, and a tap says the file no longer exists - it
 * neither disappears nor opens an empty preview.
 */
internal object AttachmentFileState {
    const val MISSING_ALPHA = 0.45f

    /** Only a `file://` uri can be checked: a queued bubble still holds the picker's `content://` uri. */
    fun isMissing(uri: Uri?): Boolean {
        if (uri == null || uri.scheme != "file") return false
        val path = uri.path ?: return false
        return !java.io.File(path).exists()
    }
}

/**
 * [FIX-261121-11] Which file an image attachment opens. An image stored once
 * has a tile made from the smaller copy the model was sent and an original in
 * the uploads folder; full screen and edit want the original, and fall back
 * to the copy when the original is gone. An older image has no separate
 * original: its tile is the original.
 */
internal object AttachmentImageSource {
    class Shown(val uri: Uri, val degraded: Boolean)

    fun fullScreen(tile: Uri, original: Uri?): Shown {
        if (original == null) return Shown(tile, degraded = false)
        if (!AttachmentFileState.isMissing(original)) return Shown(original, degraded = false)
        return Shown(tile, degraded = true)
    }
}

@Composable
private fun rememberAttachmentFileMissing(uri: Uri?): Boolean {
    // Checked again each time the screen is resumed: the file can go while
    // the chat is open (a shell command) and the card must follow.
    val owner = androidx.compose.ui.platform.LocalLifecycleOwner.current
    var missing by remember(uri) { mutableStateOf(AttachmentFileState.isMissing(uri)) }
    androidx.compose.runtime.DisposableEffect(owner, uri) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_RESUME) missing = AttachmentFileState.isMissing(uri)
        }
        owner.lifecycle.addObserver(observer)
        onDispose { owner.lifecycle.removeObserver(observer) }
    }
    return missing
}

/** Map a filename extension to a Material icon. Mirrors iOS fileIconName(for:). */
private fun fileIconFor(fileName: String): androidx.compose.ui.graphics.vector.ImageVector {
    val ext = fileName.substringAfterLast('.', "").lowercase()
    return when (ext) {
        "pdf" -> Icons.Default.PictureAsPdf
        "doc", "docx", "pages" -> Icons.AutoMirrored.Filled.Article
        "txt", "log", "csv", "md", "markdown" -> Icons.AutoMirrored.Filled.Article
        "mp4", "mov", "avi", "mkv" -> Icons.Default.VideoFile
        "mp3", "wav", "m4a", "aac" -> Icons.Default.AudioFile
        "zip", "tar", "gz", "7z" -> Icons.Default.FolderZip
        else -> Icons.AutoMirrored.Filled.InsertDriveFile
    }
}

/** Fullscreen image preview dialog with pager across all image attachments. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ImageGalleryDialog(
    uris: List<Uri>,
    startIndex: Int,
    onDismiss: () -> Unit,
) {
    androidx.compose.ui.window.Dialog(
        onDismissRequest = onDismiss,
        properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false),
    ) {
        val pagerState = androidx.compose.foundation.pager.rememberPagerState(
            initialPage = startIndex.coerceIn(0, (uris.size - 1).coerceAtLeast(0)),
            pageCount = { uris.size },
        )
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .clickable(
                    indication = null,
                    interactionSource = remember { MutableInteractionSource() },
                    onClick = onDismiss,
                ),
        ) {
            androidx.compose.foundation.pager.HorizontalPager(
                state = pagerState,
                modifier = Modifier.fillMaxSize(),
            ) { page ->
                AsyncImage(
                    model = uris[page],
                    contentDescription = null,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize(),
                )
            }
            IconButton(
                onClick = onDismiss,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(8.dp),
            ) {
                Icon(
                    androidx.compose.material.icons.Icons.Default.Close,
                    contentDescription = "Close",
                    tint = Color.White,
                )
            }
            if (uris.size > 1) {
                Text(
                    text = "${pagerState.currentPage + 1} / ${uris.size}",
                    color = Color.White,
                    fontSize = 12.sp,
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .padding(top = 16.dp)
                        .background(Color.Black.copy(alpha = 0.5f), RoundedCornerShape(10.dp))
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                )
            }
        }
    }
}

// ─── Assistant Message (left-aligned, no bubble, with "Minis" header like iOS) ─

// ─── Flattened chat items ────────────────────────────────────────────────────
// Each message is expanded into a sequence of independent LazyColumn items (header,
// text block, tool pill, etc.). This makes scroll-hovering stable during streaming:
// LazyListState anchors on a stable per-item key, so only the trailing streaming item
// changes height while earlier items remain frozen and their scroll positions
// untouched.

