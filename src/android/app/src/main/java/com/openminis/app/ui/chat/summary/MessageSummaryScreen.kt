package com.openminis.app.ui.chat.summary

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.viewmodel.compose.viewModel
import com.openminis.app.R
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.delivery.MessageSummarySession
import com.openminis.app.ui.browser.BrowserExternalSchemeHandler
import com.openminis.app.ui.chat.ChatLinkAction
import com.openminis.app.ui.chat.ChatLinkResolver
import com.openminis.app.ui.chat.ChatMessage
import com.openminis.app.ui.chat.FlatChatItem
import com.openminis.app.ui.chat.LazyReadAloudPlayer
import com.openminis.app.ui.chat.LocalMarkdownSessionId
import com.openminis.app.ui.chat.LocalMarkdownUrlClickHandler
import com.openminis.app.ui.chat.StreamingMarkdownText
import com.openminis.app.ui.chat.search.ChatSearchBar
import com.openminis.app.ui.chat.search.ChatSearchController
import com.openminis.app.ui.chat.search.ResourceChatSearchTextSource
import com.openminis.app.ui.chat.share.ChatShareContent
import com.openminis.app.ui.chat.share.ChatShareRequest
import com.openminis.app.ui.chat.share.ChatShareSelectionDialog
import com.openminis.app.ui.components.MinisAlertDialog
import com.openminis.app.ui.components.MinisMenu
import com.openminis.app.ui.components.MinisMenuDivider
import com.openminis.app.ui.components.UrlPreviewSheet
import com.openminis.app.ui.sandbox.FileItem
import com.openminis.app.ui.theme.ChatColors
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * [T-message-summary] The read-only summary inbox.
 *
 * Deliberately not a mode of ChatScreen: there is no composer, model picker,
 * streaming state, or message editing here, and the three-dot menu is fixed.
 * Messages arrive only through the `session_message` tool.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
internal fun MessageSummaryScreen(
    chatRepository: ChatRepository,
    isTwoPane: Boolean,
    onBack: () -> Unit,
    onToggleSidebar: (() -> Unit)?,
    sidebarCollapsed: Boolean,
    onPreviewAttachment: (FileItem) -> Unit,
    onBrowseChatFolder: (String) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val viewModel: MessageSummaryViewModel = viewModel(
        factory = MessageSummaryViewModel.factory(chatRepository),
    )
    val entries by viewModel.entries.collectAsState()
    val summaryTitle = stringResource(R.string.message_summary_title)

    val listState = rememberLazyListState()
    val readAnchor = remember { SummaryReadAnchor(context) }
    var initialPositioned by remember { mutableStateOf(false) }
    var showOverflow by remember { mutableStateOf(false) }
    var showClearDialog by remember { mutableStateOf(false) }
    var shareRequest by remember { mutableStateOf<ChatShareRequest?>(null) }
    var previewUrl by remember { mutableStateOf<String?>(null) }

    val player = remember { LazyReadAloudPlayer(context) }
    var speakingId by remember { mutableStateOf<String?>(null) }
    DisposableEffect(Unit) {
        onDispose { player.shutdown() }
    }

    // [T-message-summary] Search in Chat over the delivered bodies.
    val chatSearch = remember {
        ChatSearchController(
            scope,
            ResourceChatSearchTextSource(context.resources),
        )
    }
    BackHandler(enabled = chatSearch.isActive) { chatSearch.deactivate() }
    val searchRows = remember(entries) {
        entries.map { entry ->
            FlatChatItem.UserBubble(
                ChatMessage(id = entry.id, role = "user", content = entry.body),
                precededByUser = false,
            )
        }
    }
    LaunchedEffect(searchRows) { chatSearch.onRows(searchRows) }
    val latestEntries by rememberUpdatedState(entries)
    LaunchedEffect(chatSearch) {
        chatSearch.navigations.collect { match ->
            val id = match.key.rowKey.removePrefix("user:")
            val index = latestEntries.indexOfFirst { it.id == id }
            if (index >= 0) listState.animateScrollToItem(index)
        }
    }

    // [T-message-summary] Open where the user stopped reading last time, not
    // at the newest report. Only the first non-empty load positions the list;
    // messages that arrive while it is open must not move the viewport.
    LaunchedEffect(entries) {
        if (!initialPositioned && entries.isNotEmpty()) {
            val ids = entries.map { it.id }
            val index = SummaryReadAnchor.targetIndex(ids, readAnchor.load())
            if (index >= 0) {
                // A scrollToItem issued in the same composition as the first
                // non-empty emission can be overwritten by that first measure
                // (the list lands at 0, the earliest row). Wait until the
                // LazyColumn has actually produced visible items first.
                snapshotFlow { listState.layoutInfo.visibleItemsInfo.isNotEmpty() }
                    .first { it }
                listState.scrollToItem(index)
                // Wait for the remembered row to be laid out so its height is
                // known, then pull it DOWN until its bottom sits at the viewport
                // bottom. `scrollToItem(index, positiveOffset)` scrolls the row
                // further UP (offscreen), so a negative scrollBy is the correct
                // direction; it clamps at the start/end of the list.
                snapshotFlow {
                    listState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == ids[index] }
                }.filterNotNull().first()
                val layout = listState.layoutInfo
                val item = layout.visibleItemsInfo.firstOrNull { it.key == ids[index] }
                val viewport = layout.viewportEndOffset - layout.viewportStartOffset
                if (item != null && item.size > 0 && viewport > 0) {
                    val bottomGap = viewport - (item.offset + item.size)
                    if (bottomGap > 0) {
                        listState.scrollBy(-bottomGap.toFloat())
                    }
                }
                // Keep the intended anchor even if the user leaves before a
                // scroll-stop event can save the bottom row again.
                readAnchor.save(ids[index])
            }
            initialPositioned = true
        }
    }
    LaunchedEffect(listState) {
        snapshotFlow { listState.isScrollInProgress }
            .filter { !it }
            .collect {
                // The first position is a programmatic jump to the remembered
                // message; saving while it is half-applied would overwrite the
                // anchor with an item that merely happened to be at the bottom.
                if (!initialPositioned) return@collect
                listState.layoutInfo.visibleItemsInfo.lastOrNull()?.key
                    ?.let { it as? String }
                    ?.let(readAnchor::save)
            }
    }
    DisposableEffect(listState) {
        onDispose {
            listState.layoutInfo.visibleItemsInfo.lastOrNull()?.key
                ?.let { it as? String }
                ?.let(readAnchor::save)
        }
    }

    val urlClickHandler: (String) -> Unit = { url ->
        when (val action = ChatLinkResolver.resolve(url, MessageSummarySession.ID, context)) {
            is ChatLinkAction.DeepLink -> ChatLinkResolver.dispatchDeepLink(context, url)
            is ChatLinkAction.SandboxFile -> onPreviewAttachment(action.item)
            is ChatLinkAction.SandboxFolder -> onBrowseChatFolder(action.linuxPath)
            is ChatLinkAction.ExternalApp -> BrowserExternalSchemeHandler.handle(
                context,
                action.url,
                BrowserExternalSchemeHandler.Origin.USER_INITIATED,
            )
            is ChatLinkAction.Web -> previewUrl = action.url
        }
    }

    // [T-message-summary] Links and files inside a delivered report open the
    // same previews as links in a normal chat.
    CompositionLocalProvider(
        LocalMarkdownUrlClickHandler provides urlClickHandler,
        LocalMarkdownSessionId provides MessageSummarySession.ID,
    ) {
    Scaffold(
        containerColor = ChatColors.background,
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = summaryTitle,
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                navigationIcon = {
                    if (!isTwoPane) {
                        IconButton(onClick = onBack) {
                            Icon(
                                Icons.AutoMirrored.Filled.ArrowBack,
                                contentDescription = stringResource(R.string.back),
                            )
                        }
                    } else if (onToggleSidebar != null) {
                        IconButton(
                            onClick = onToggleSidebar,
                            modifier = Modifier.offset(y = (-2).dp),
                        ) {
                            Icon(
                                Icons.Filled.Menu,
                                contentDescription = stringResource(
                                    if (sidebarCollapsed) R.string.chat_show_sidebar
                                    else R.string.chat_hide_sidebar,
                                ),
                                modifier = Modifier.size(28.dp),
                            )
                        }
                    }
                },
                actions = {
                    Box {
                        IconButton(onClick = { showOverflow = true }) {
                            Icon(Icons.Filled.MoreVert, contentDescription = null)
                        }
                        DropdownMenu(
                            expanded = showOverflow,
                            onDismissRequest = { showOverflow = false },
                        ) {
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_share_share_chat)) },
                                onClick = {
                                    showOverflow = false
                                    shareRequest = buildShareRequest(
                                        entries = entries,
                                        title = summaryTitle,
                                        sourceLine = { entry ->
                                            context.getString(
                                                R.string.message_summary_source,
                                                entry.senderTitle.ifBlank {
                                                    context.getString(
                                                        R.string.message_summary_unknown_source,
                                                    )
                                                },
                                                entry.senderId.ifBlank {
                                                    context.getString(
                                                        R.string.message_summary_unknown_source,
                                                    )
                                                },
                                            )
                                        },
                                    )
                                },
                            )
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_search_in_chat)) },
                                onClick = {
                                    showOverflow = false
                                    chatSearch.activate()
                                },
                            )
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        stringResource(R.string.chat_menu_clear_chat),
                                        color = MaterialTheme.colorScheme.error,
                                    )
                                },
                                onClick = {
                                    showOverflow = false
                                    showClearDialog = true
                                },
                            )
                        }
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = ChatColors.background,
                ),
            )
        },
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
        ) {
            if (entries.isEmpty()) {
                Text(
                    text = stringResource(R.string.message_summary_empty),
                    style = MaterialTheme.typography.bodyLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.align(Alignment.Center),
                )
            } else {
                SelectionContainer {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(
                            start = 16.dp,
                            end = 16.dp,
                            top = 12.dp,
                            bottom = if (chatSearch.isActive) 88.dp else 24.dp,
                        ),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        items(entries, key = { it.id }) { entry ->
                            SummaryCard(
                                entry = entry,
                                isCurrentMatch = chatSearch.highlight
                                    .rowIsCurrent("user:${entry.id}"),
                                isSpeaking = speakingId == entry.id,
                                onCopy = {
                                    val clipboard = context.getSystemService(
                                        Context.CLIPBOARD_SERVICE,
                                    ) as ClipboardManager
                                    clipboard.setPrimaryClip(
                                        ClipData.newPlainText("summary", entry.body),
                                    )
                                },
                                onReadAloud = {
                                    if (speakingId == entry.id) {
                                        player.stop()
                                        speakingId = null
                                    } else {
                                        player.speak(entry.body)
                                        speakingId = entry.id
                                    }
                                },
                                onDelete = { viewModel.deleteMessage(entry.id) },
                            )
                        }
                    }
                }
            }

            if (chatSearch.isActive) {
                ChatSearchBar(
                    controller = chatSearch,
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .navigationBarsPadding()
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                )
            }
        }
    }
    }

    if (showClearDialog) {
        MinisAlertDialog(
            onDismissRequest = { showClearDialog = false },
            title = stringResource(R.string.chat_menu_clear_chat),
            text = stringResource(R.string.chat_clear_dialog_body),
            confirmText = stringResource(R.string.chat_clear_dialog_confirm),
            isDestructive = true,
            onConfirm = {
                viewModel.clear()
                readAnchor.clear()
                showClearDialog = false
            },
        )
    }

    shareRequest?.let { request ->
        ChatShareSelectionDialog(request = request, onDismiss = { shareRequest = null })
    }

    previewUrl?.let { url ->
        UrlPreviewSheet(url = url, onDismiss = { previewUrl = null })
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SummaryCard(
    entry: SummaryEntry,
    isCurrentMatch: Boolean,
    isSpeaking: Boolean,
    onCopy: () -> Unit,
    onReadAloud: () -> Unit,
    onDelete: () -> Unit,
) {
    var showMenu by remember { mutableStateOf(false) }
    val unknown = stringResource(R.string.message_summary_unknown_source)
    val source = stringResource(
        R.string.message_summary_source,
        entry.senderTitle.ifBlank { unknown },
        entry.senderId.ifBlank { unknown },
    )
    Box(modifier = Modifier.fillMaxWidth()) {
        Surface(
            shape = RoundedCornerShape(16.dp),
            color = if (isCurrentMatch) {
                MaterialTheme.colorScheme.primary.copy(alpha = 0.08f)
            } else {
                MaterialTheme.colorScheme.surface
            },
            border = if (isCurrentMatch) {
                androidx.compose.foundation.BorderStroke(
                    1.5.dp,
                    MaterialTheme.colorScheme.primary,
                )
            } else null,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(modifier = Modifier.padding(14.dp)) {
                // Card menu: long-press only the provenance header. The header
                // is scoped out of the outer SelectionContainer (DisableSelection)
                // so opening the popup cannot race the selection toolbar's
                // LayoutCoordinates update and crash with "layouts are not
                // part of the same hierarchy". The body stays selectable.
                androidx.compose.foundation.text.selection.DisableSelection {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .pointerInput(entry.id) {
                                detectTapGestures(
                                    onLongPress = { showMenu = true },
                                )
                            },
                    ) {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = source,
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = summaryTimeLabel(entry.createdAt),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.outline,
                            )
                        }
                    }
                }
                StreamingMarkdownText(
                    content = entry.body,
                    isStreaming = false,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
        MinisMenu(
            expanded = showMenu,
            onDismissRequest = { showMenu = false },
            alignEnd = true,
            offset = DpOffset(0.dp, 6.dp),
        ) {
            DropdownMenuItem(
                text = { Text(stringResource(R.string.chat_longpress_copy)) },
                leadingIcon = {
                    Icon(
                        Icons.Default.ContentCopy,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                },
                onClick = {
                    showMenu = false
                    onCopy()
                },
            )
            DropdownMenuItem(
                text = {
                    Text(
                        stringResource(
                            if (isSpeaking) R.string.message_summary_stop_reading
                            else R.string.message_summary_read_aloud,
                        ),
                    )
                },
                onClick = {
                    showMenu = false
                    onReadAloud()
                },
            )
            MinisMenuDivider()
            DropdownMenuItem(
                text = {
                    Text(
                        stringResource(R.string.delete),
                        color = MaterialTheme.colorScheme.error,
                    )
                },
                leadingIcon = {
                    Icon(
                        Icons.Default.Delete,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                },
                onClick = {
                    showMenu = false
                    onDelete()
                },
            )
        }
    }
}

private fun summaryTimeLabel(ms: Long): String =
    SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault()).format(Date(ms))

/**
 * The share picker expects the chat's own messages; the inbox reconstructs
 * each report as a user cell whose visible text keeps the provenance header,
 * so the exported image says who sent it.
 */
private fun buildShareRequest(
    entries: List<SummaryEntry>,
    title: String,
    sourceLine: (SummaryEntry) -> String,
): ChatShareRequest? {
    if (entries.isEmpty()) return null
    val messages = entries.map { entry ->
        ChatMessage(
            id = entry.id,
            role = "user",
            content = "${sourceLine(entry)}\n${summaryTimeLabel(entry.createdAt)}\n\n${entry.body}",
        )
    }
    val cells = ChatShareContent.cells(messages, currentThinkingEnabled = false)
    if (cells.isEmpty()) return null
    val byId = entries.associateBy { it.id }
    return ChatShareRequest(
        cells = cells,
        messages = messages,
        initialSelection = emptySet(),
        title = title,
        modelName = null,
        loadDate = { covered -> covered.mapNotNull { byId[it.id]?.createdAt }.minOrNull() },
    )
}
