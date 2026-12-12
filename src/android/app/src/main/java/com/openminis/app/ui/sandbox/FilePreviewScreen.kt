package com.openminis.app.ui.sandbox

import androidx.compose.material.icons.outlined.PictureInPictureAlt
import com.openminis.app.R
import androidx.compose.ui.res.stringResource
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.print.PrintAttributes
import android.print.PrintManager
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.overscroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
import androidx.compose.material.icons.filled.Android
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.foundation.background
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.FileProvider
import androidx.core.graphics.drawable.toBitmap
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.components.rememberIosBounceOverscrollEffect
import com.openminis.app.ui.markdown.MarkdownText
import com.openminis.app.ui.chat.StreamingMarkdownText
import com.openminis.app.ui.media.InlineAudioPlayer
import com.openminis.app.ui.media.InlineVideoPlayer
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.OutputStream
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.safeLaunchPicker

private const val MAX_TEXT_PREVIEW_BYTES = 512_000 // 500 KB

@Composable
fun FilePreviewScreen(
    item: FileItem,
    onBack: () -> Unit,
    sessionId: String? = null,
    /**
     * [FEAT-261111-08] Non-null shows Floating Window for a text, code,
     * Markdown, JSON, CSV or PDF file; gets the file on screen and where it is
     * scrolled to.
     */
    onFloat: ((FileItem, com.openminis.app.ui.floating.DocScrollBridge) -> Unit)? = null,
    /** [FEAT-261111-08] Scroll position to restore (a floating item reopened). */
    docScroll: com.openminis.app.ui.floating.DocScrollBridge? = null,
) {
    // [T-md-preview-links] Files opened from links inside a previewed
    // markdown document replace the page; Back walks this history before it
    // leaves the screen.
    val context = LocalContext.current
    var current by remember(item.file.absolutePath) { mutableStateOf(item) }
    val history = remember(item.file.absolutePath) { mutableStateListOf<FileItem>() }
    // A web link opens in the in-app browser sheet, as it does from the chat.
    var webUrl by remember { mutableStateOf<String?>(null) }
    val back: () -> Unit = {
        if (history.isNotEmpty()) current = history.removeAt(history.lastIndex) else onBack()
    }
    androidx.activity.compose.BackHandler(enabled = history.isNotEmpty()) { back() }

    fun open(file: java.io.File) {
        val next = file.takeIf { it.exists() && !it.isDirectory }?.let { FileItem.from(it) }
        if (next == null) {
            AppLogger.warning("FilePreview", "md link target missing or a folder: ${file.name}")
            return
        }
        if (next.file.absolutePath == current.file.absolutePath) return
        history.add(current)
        current = next
    }
    val onMarkdownLink: (String) -> Unit = { url ->
        when (val target = MarkdownPreviewLinks.target(url, current.file)) {
            MarkdownPreviewLinkTarget.Ignore -> Unit
            is MarkdownPreviewLinkTarget.Relative -> open(target.file)
            is MarkdownPreviewLinkTarget.Chat -> when (
                // The chat this file was opened from (null from the file
                // browser): minis:// resolves in that session, as in the chat.
                val action = com.openminis.app.ui.chat.ChatLinkResolver.resolve(target.url, sessionId, context)
            ) {
                is com.openminis.app.ui.chat.ChatLinkAction.DeepLink ->
                    com.openminis.app.ui.chat.ChatLinkResolver.dispatchDeepLink(context, target.url)
                is com.openminis.app.ui.chat.ChatLinkAction.SandboxFile -> open(action.item.file)
                is com.openminis.app.ui.chat.ChatLinkAction.SandboxFolder ->
                    AppLogger.info("FilePreview", "md link to a folder ignored: ${action.linuxPath}")
                is com.openminis.app.ui.chat.ChatLinkAction.ExternalApp ->
                    com.openminis.app.ui.browser.BrowserExternalSchemeHandler.handle(
                        context,
                        action.url,
                        com.openminis.app.ui.browser.BrowserExternalSchemeHandler.Origin.USER_INITIATED,
                    )
                is com.openminis.app.ui.chat.ChatLinkAction.Web ->
                    if (action.url.startsWith("minis:") || action.url.startsWith("/")) {
                        // A sandbox link whose file does not exist.
                        AppLogger.warning("FilePreview", "md link target missing: ${action.url.take(200)}")
                    } else {
                        webUrl = action.url
                    }
            }
        }
    }
    // [FIX-261116-B-Android] The file's date and size are part of the key: a
    // preview read the file once, when opened, and went on showing the old
    // text after the agent rewrote it. When either changes, everything below
    // loads again (the stamp is re-read when the page returns to the front and
    // when a writing tool finishes).
    val fileStamp = com.openminis.app.sandbox.rememberFileStamp(current.file)
    androidx.compose.runtime.key(current.file.absolutePath, fileStamp) {
        // [FEAT-261111-08] The first file restores the floating item's position;
        // a file reached through a link starts at its top.
        val bridge = remember {
            docScroll?.takeIf { current.file.absolutePath == item.file.absolutePath }
                ?: com.openminis.app.ui.floating.DocScrollBridge()
        }
        val floatCurrent: (() -> Unit)? = onFloat
            ?.takeIf { com.openminis.app.ui.floating.FloatingDocumentContent.floats(current) }
            ?.let { f -> { f(current, bridge) } }
        androidx.compose.runtime.CompositionLocalProvider(com.openminis.app.ui.floating.LocalDocScroll provides bridge) {
            FilePreviewContent(
                item = current,
                onBack = back,
                onMarkdownLink = onMarkdownLink,
                onFloat = floatCurrent,
                // [FEAT-261112-07] The file on screen goes back into its chat's
                // composer; the whole preview closes (not one step of history).
                onAddToChatInput = com.openminis.app.ui.chat.AddToChatInput.action(context, current.file, sessionId, current.name, close = onBack),
                addToChatSessionId = sessionId,
            )
        }
    }
    webUrl?.let { url ->
        com.openminis.app.ui.components.UrlPreviewSheet(url = url, onDismiss = { webUrl = null })
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun FilePreviewContent(
    item: FileItem,
    onBack: () -> Unit,
    onMarkdownLink: (String) -> Unit,
    onFloat: (() -> Unit)? = null,
    /** [FEAT-261112-07] Non-null shows "Add to Chat Input" in the More menu. */
    onAddToChatInput: (() -> Unit)? = null,
    addToChatSessionId: String? = null,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    // T-android-preview-title-toggle-path: tap the title to swap between
    // file name and absolute path. Mirrors the iOS preview's tap-to-toggle
    // behavior so the user can read the source location without leaving
    // the preview. Long paths use TextOverflow.Ellipsis (the TopAppBar
    // title slot is single-line by spec).
    var showFullPath by remember(item.file) { mutableStateOf(false) }

    // T144: SAF Save-As for non-image files (image keeps T142 MediaStore).
    val mimeType = remember(item.file) {
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(
            item.file.extension.lowercase(),
        ) ?: "application/octet-stream"
    }
    val saveAsLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.CreateDocument(mimeType),
    ) { uri: Uri? ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch(Dispatchers.IO) {
            val ok = try {
                context.contentResolver.openOutputStream(uri)?.use { out ->
                    item.file.inputStream().use { it.copyTo(out) }
                }
                true
            } catch (e: Exception) {
                AppLogger.warning("FilePreview", "Save-As failed: ${e.message}")
                false
            }
            withContext(Dispatchers.Main) {
                Toast.makeText(
                    context,
                    context.getString(if (ok) R.string.file_saved_toast else R.string.file_save_failed_toast),
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }
    }

    // T-imgswipe-4f446d83: image files take the swipe-able gallery route
    // (siblings from the same directory) instead of the in-place
    // ImagePreview column. Gallery owns its own close / save / share /
    // copy chrome, so we skip the Scaffold + TopAppBar entirely.
    if (item.isImageFile) {
        val galleryState = remember(item.file.absolutePath) {
            collectImageGallery(item.file)
        }
        com.openminis.app.ui.components.ImageGalleryViewer(
            items = galleryState.first,
            startIndex = galleryState.second,
            onDismiss = onBack,
            addToChatSessionId = addToChatSessionId,
        )
        return
    }

    // T279: mirror FileBrowserScreen — vanilla Scaffold + vanilla TopAppBar.
    // Earlier attempts (custom containerColor, contentWindowInsets=0,
    // windowInsets=statusBars on TopAppBar, body windowInsetsPadding +
    // background, DisposableEffect setting statusBarColor / isAppearanceLight)
    // all left visible gray bands above the bar / below the gesture bar
    // because they fought the Activity's edge-to-edge transparent-scrim
    // setup instead of cooperating with it. The "Browse Chat Files" screen
    // (FileBrowserScreen) renders correctly with zero overrides; do the same.
    //
    // [T-android-file-preview-statusbar] ...with one exception, which that
    // note predates. Since 988bd6491 this screen is a NavHost `dialog`
    // destination (so the chat keeps its scroll position), i.e. it runs in
    // its OWN window, on top. The status bar takes its icon colour from that
    // top window, and nothing set it: a Dialog window defaults to light
    // (white) icons. In light mode that is white on the white top bar — the
    // status bar looked blank. Set the dialog window's icon appearance from
    // the app theme; bar colours are left alone (they are what the note
    // above warns about). Same fix the other own-window viewers carry
    // (WebPreviewBottomSheet, FullscreenImageViewer, InlineMediaPlayer).
    val previewDark = com.openminis.app.ui.theme.ChatColors.isDark
    val hostView = androidx.compose.ui.platform.LocalView.current
    androidx.compose.runtime.DisposableEffect(hostView, previewDark) {
        filePreviewDialogWindow(hostView)?.let { w ->
            androidx.core.view.WindowInsetsControllerCompat(w, w.decorView).apply {
                isAppearanceLightStatusBars = !previewDark
                isAppearanceLightNavigationBars = !previewDark
            }
        }
        onDispose { }
    }
    Scaffold(
        topBar = {
            TopAppBar(
                // [UI-261115-19] A Markdown document runs behind the bar, as a
                // chat does: the bar is see-through and GlassBarBody's scrim
                // (blur, tint and the hairline) is its surface. The other
                // file types end at the bar's edge and keep the solid bar.
                colors = if (item.isMarkdownFile) {
                    com.openminis.app.ui.components.glassTopBarColors()
                } else {
                    androidx.compose.material3.TopAppBarDefaults.topAppBarColors()
                },
                title = {
                    Text(
                        text = if (showFullPath) item.file.absolutePath else item.name,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.clickable { showFullPath = !showFullPath },
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.common_back))
                    }
                },
                actions = {
                    if (onFloat != null) {
                        IconButton(onClick = onFloat) {
                            Icon(
                                androidx.compose.material.icons.Icons.Outlined.PictureInPictureAlt,
                                contentDescription = stringResource(R.string.floating_window),
                            )
                        }
                    }
                    // [PAR-261028-02] One-tap Copy All for text-like files, left
                    // of Share (iOS FEAT-261022-02): selecting a long file by
                    // hand is impractical. A check shows for 1.5 s as the
                    // confirmation.
                    if (item.isMarkdownFile || item.isTextFile || item.isJsonFile || item.isCsvFile) {
                        var copied by remember(item.file) { mutableStateOf(false) }
                        IconButton(onClick = {
                            scope.launch {
                                if (copyWholeFile(context, item.file)) {
                                    copied = true
                                    kotlinx.coroutines.delay(1_500)
                                    copied = false
                                }
                            }
                        }) {
                            Icon(
                                if (copied) Icons.Default.Check else Icons.Default.ContentCopy,
                                contentDescription = stringResource(if (copied) R.string.image_copied_toast else R.string.terminal_copy_all),
                            )
                        }
                    }
                    // T142: Share works for any file — FileProvider URI +
                    // ACTION_SEND + FLAG_GRANT_READ_URI_PERMISSION. iOS parity.
                    IconButton(onClick = { shareFile(context, item) }) {
                        Icon(Icons.Default.Share, contentDescription = stringResource(R.string.filepreview_share))
                    }
                    if (item.isImageFile) {
                        // T142 image → MediaStore Save to Gallery.
                        IconButton(onClick = {
                            scope.launch {
                                val ok = saveImageToGallery(context, item.file)
                                Toast.makeText(
                                    context,
                                    context.getString(if (ok) R.string.image_saved_to_album_toast else R.string.image_save_failed_toast),
                                    Toast.LENGTH_SHORT,
                                ).show()
                            }
                        }) {
                            Icon(Icons.Default.Download, contentDescription = stringResource(R.string.filepreview_save_to_gallery))
                        }
                    } else {
                        // T144 non-image → SAF Save-As (user picks location).
                        IconButton(onClick = { saveAsLauncher.safeLaunchPicker(item.name, context, "FilePreview") }) {
                            Icon(Icons.Default.Download, contentDescription = stringResource(R.string.filepreview_save_as))
                        }
                    }
                    // [FEAT-261112-07] More menu: Add to Chat Input, and Print,
                    // which moved here from the bar so the bar holds no more
                    // buttons than before (the title keeps its room).
                    // Print: HTML renders via WebView; markdown / plain text /
                    // json / csv print their raw text wrapped in a WebView so we
                    // reuse the single createPrintDocumentAdapter path (Android
                    // has no UISimpleTextPrintFormatter equivalent). Image files
                    // take the gallery route above and never reach this bar.
                    val printable = item.isHtmlFile || item.isMarkdownFile || item.isTextFile ||
                        item.isJsonFile || item.isCsvFile
                    if (onAddToChatInput != null || printable) {
                        var moreOpen by remember { mutableStateOf(false) }
                        Box {
                            IconButton(onClick = { moreOpen = true }) {
                                Icon(Icons.Default.MoreVert, contentDescription = stringResource(R.string.webpreview_more))
                            }
                            com.openminis.app.ui.components.MinisMenu(
                                expanded = moreOpen,
                                onDismissRequest = { moreOpen = false },
                            ) {
                                if (onAddToChatInput != null) {
                                    androidx.compose.material3.DropdownMenuItem(
                                        text = { Text(stringResource(R.string.add_to_chat_input)) },
                                        leadingIcon = {
                                            com.openminis.app.ui.components.MenuItemIcon(
                                                com.openminis.app.ui.components.MenuSymbols.AttachFileAdd,
                                            )
                                        },
                                        onClick = {
                                            moreOpen = false
                                            onAddToChatInput()
                                        },
                                    )
                                }
                                if (printable) {
                                    androidx.compose.material3.DropdownMenuItem(
                                        text = { Text(stringResource(R.string.action_print)) },
                                        leadingIcon = {
                                            com.openminis.app.ui.components.MenuItemIcon(
                                                com.openminis.app.ui.components.MenuSymbols.Print,
                                            )
                                        },
                                        onClick = {
                                            moreOpen = false
                                            printFile(context, item)
                                        },
                                    )
                                }
                            }
                        }
                    }
                },
            )
        },
    ) { padding ->
        // Order matters: markdown / html before generic text — both are
        // technically text but warrant richer renderers.
        if (item.isMarkdownFile) {
            // [UI-261115-19] The chat's top bar for the document: its text
            // scrolls under the bar and is blurred there, and a hairline
            // marks the bar's edge once something is behind it. At the top
            // of the document the bar is clear, as in a chat.
            val listState = com.openminis.app.ui.floating.rememberDocLazyListState()
            com.openminis.app.ui.components.GlassBarBody(
                padding,
                contentBehind = {
                    com.openminis.app.ui.chat.chatTopBarContentBehind(
                        listState.layoutInfo.totalItemsCount, listState.canScrollBackward,
                    )
                },
            ) { bar ->
                MarkdownPreview(
                    item, onMarkdownLink, listState,
                    listModifier = with(bar) { Modifier.fillMaxSize().behindTopBar() },
                    barHeight = bar.top,
                )
            }
        } else Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
        ) {
            when {
                item.isHtmlFile -> HtmlPreview(item)
                item.isImageFile -> ImagePreview(item)
                item.isAudioFile -> AudioPreview(item)
                item.isVideoFile -> VideoPreview(item)
                item.isPdfFile -> PdfPreview(item)
                item.isCsvFile -> CsvPreview(item)
                item.isJsonFile -> JsonPreview(item)
                // [T-android-apk-preview] BEFORE isArchiveFile — an APK is a
                // ZIP, and the generic archive branch would win and dump its
                // entry list.
                item.isApkFile -> ApkPreview(item)
                item.isArchiveFile -> ArchivePreview(item)
                item.isOfficeFile -> OfficeOpenExternal(item)
                item.isTextFile -> TextPreview(item)
                else -> FileInfoView(item)
            }
        }
    }
}

/**
 * [FIX-261121-02] "Showing the first 512 KB of 150 MB". The size is the
 * file's length now, formatted with a context (FIX-261121-04: every size on
 * these screens was blank on a device for want of one).
 */
@Composable
private fun truncatedNotice(item: FileItem): String = stringResource(
    R.string.filepreview_truncated_notice,
    MAX_TEXT_PREVIEW_BYTES / 1000,
    FileSizeText.format(LocalContext.current, item.file.length()),
)

// ==================== Image Preview ====================

// Also the file preview of the in-chat Skills sheet (SessionSkillsSheet).
@Composable
internal fun ImagePreview(item: FileItem) {
    var bitmap by remember { mutableStateOf<android.graphics.Bitmap?>(null) }
    // The file's own pixel size: the bitmap may be a sampled-down copy.
    var sourceSize by remember { mutableStateOf<Pair<Int, Int>?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val ctx = androidx.compose.ui.platform.LocalContext.current

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                // [FIX-261121-02] Bounded decode: a bare decodeFile allocated
                // the image at full size (432 MB for a 12000x9000 photo).
                val decoded = com.openminis.app.ui.DisplayBitmapLimits.decodeFileWithinPixels(item.file.absolutePath)
                if (decoded != null) {
                    sourceSize = Pair(decoded.sourceWidth, decoded.sourceHeight)
                    bitmap = decoded.bitmap
                } else {
                    error = ctx.getString(R.string.filepreview_image_decode_error)
                }
            } catch (e: Exception) {
                error = e.message ?: ctx.getString(R.string.filepreview_image_load_error)
            } catch (e: OutOfMemoryError) {
                // An Error, not an Exception: uncaught, it ended the app.
                AppLogger.warning("FilePreview", "image preview out of memory for ${item.name} (${item.file.length()} bytes)")
                error = ctx.getString(R.string.filepreview_image_load_error)
            }
        }
    }

    when {
        error != null -> {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(
                        Icons.AutoMirrored.Filled.InsertDriveFile,
                        contentDescription = null,
                        modifier = Modifier.size(48.dp),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Spacer(modifier = Modifier.height(8.dp))
                    Text(
                        error!!,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            }
        }

        bitmap != null -> {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .verticalScroll(rememberScrollState()),
            ) {
                Image(
                    bitmap = bitmap!!.asImageBitmap(),
                    contentDescription = item.name,
                    modifier = Modifier.fillMaxWidth(),
                    contentScale = ContentScale.FillWidth,
                )
                Spacer(modifier = Modifier.height(8.dp))
                // Image info
                Text(
                    text = "${sourceSize?.first ?: bitmap!!.width} x ${sourceSize?.second ?: bitmap!!.height} px  |  ${item.formattedSize(LocalContext.current)}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                )
            }
        }

        else -> {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                Text(stringResource(R.string.filepreview_loading), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

// ==================== Text/Code Preview ====================

// Also the file preview of the in-chat Skills sheet (SessionSkillsSheet).
@Composable
internal fun TextPreview(item: FileItem) {
    var content by remember { mutableStateOf<String?>(null) }
    var truncated by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                // [FIX-261121-02] Only the part that is shown is read.
                val head = BoundedTextRead.read(item.file, MAX_TEXT_PREVIEW_BYTES)
                content = head.text
                truncated = head.truncated
            } catch (e: Exception) {
                error = e.message ?: "Failed to read file"
            } catch (e: OutOfMemoryError) {
                AppLogger.warning("FilePreview", "text preview out of memory for ${item.name}")
                error = "Failed to read file"
            }
        }
    }

    when {
        error != null -> {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                Text(error!!, color = MaterialTheme.colorScheme.error)
            }
        }

        content != null -> {
            Column(
                modifier = Modifier.fillMaxSize(),
            ) {
                if (truncated) {
                    Text(
                        text = truncatedNotice(item),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    )
                    HorizontalDivider()
                }

                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(com.openminis.app.ui.floating.rememberDocScrollState()),
                ) {
                    Box(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                    ) {
                        // Long-press selects; the toolbar copies (kilolonion, 10-19:
                        // previewed text could only be copied by sharing it elsewhere).
                        SafeCopySelection {
                            Text(
                                text = content!!,
                                style = MaterialTheme.typography.bodySmall.copy(
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 12.sp,
                                    lineHeight = 18.sp,
                                ),
                                softWrap = false,
                                modifier = Modifier.padding(12.dp),
                            )
                        }
                    }
                }
            }
        }

        else -> {
            Box(
                modifier = Modifier.fillMaxSize(),
                contentAlignment = Alignment.Center,
            ) {
                Text(stringResource(R.string.filepreview_loading), color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

// ==================== Markdown Preview ====================

@Composable
private fun MarkdownPreview(
    item: FileItem,
    onLink: (String) -> Unit,
    state: androidx.compose.foundation.lazy.LazyListState,
    /** [UI-261115-19] The list's own modifier: it reaches up behind the top bar. */
    listModifier: Modifier,
    /** The bar's height, added above the first block so it starts under the bar. */
    barHeight: androidx.compose.ui.unit.Dp,
) {
    var content by remember { mutableStateOf<String?>(null) }
    var truncated by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                // [FIX-261121-02] Only the part that is shown is read.
                val head = BoundedTextRead.read(item.file, MAX_TEXT_PREVIEW_BYTES)
                truncated = head.truncated
                content = head.text
            } catch (e: Exception) {
                error = e.message ?: "Failed to read file"
                AppLogger.warning("FilePreview", "markdown read failed for ${item.name}: ${e.message}")
            } catch (e: OutOfMemoryError) {
                error = "Failed to read file"
                AppLogger.warning("FilePreview", "markdown preview out of memory for ${item.name}")
            }
        }
    }

    when {
        error != null -> Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(error!!, color = MaterialTheme.colorScheme.error)
        }
        content != null -> Box(modifier = Modifier.fillMaxSize()) { androidx.compose.runtime.CompositionLocalProvider(
            // [T-md-preview-links] Without this the chat's handler is absent
            // here and every link in the document is a dead tap.
            com.openminis.app.ui.chat.LocalMarkdownUrlClickHandler provides onLink,
        ) { com.openminis.app.ui.chat.MarkdownDocument(
            // T285-md: was StreamingMarkdownText inside verticalScroll{}, which
            // composed the full document up-front and stalled the chat-tap →
            // preview transition with main-thread parseInline scans across
            // all blocks (~150-300ms for a multi-KB markdown). MarkdownDocument
            // uses LazyColumn so only viewport-visible blocks compose on the
            // first frame — transition completes before the off-screen blocks
            // are touched.
            content = content!!,
            modifier = listModifier,
            contentPadding = androidx.compose.foundation.layout.PaddingValues(
                start = 16.dp, top = barHeight + 12.dp, end = 16.dp, bottom = 12.dp,
            ),
            state = state,
        ) }
            // [FIX-261121-02] The document goes on past what was read: say so,
            // over the bottom edge, where the text stops.
            if (truncated) {
                Text(
                    text = truncatedNotice(item),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(bottom = 12.dp)
                        .clip(androidx.compose.foundation.shape.RoundedCornerShape(12.dp))
                        .background(MaterialTheme.colorScheme.surfaceVariant)
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                )
            }
        }
        else -> Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text("Loading...", color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

// ==================== HTML Preview (WebView) ====================

@Composable
private fun HtmlPreview(item: FileItem) {
    AndroidView(
        modifier = Modifier.fillMaxSize(),
        factory = { ctx ->
            WebView(ctx).apply {
                settings.javaScriptEnabled = false
                settings.allowFileAccess = true
                // T-webview-popup-d3c6e10f: mirror ffc85ad's WebPreviewBottomSheet
                // fix. Pages using `height: 100vh` + `overflow: hidden` were
                // collapsing to a 0-height clipped box (white screen) on first
                // compose because Blink resolved CSS viewport units against a
                // 0×0 measured container. useWideViewPort + loadWithOverviewMode
                // decouple the CSS viewport from initial measured size, and
                // deferring loadUrl via `post {}` guarantees the WebView has
                // been laid out (positive width/height) before Blink resolves
                // viewport units.
                settings.useWideViewPort = true
                settings.loadWithOverviewMode = true
                // [T-android-webview-render-process-gone] (GH#341) Was a bare
                // `WebViewClient()`; it has to be a subclass to override the
                // callback at all.
                webViewClient = object : WebViewClient() {
                    // [T-net-android-phase3] Settings > Network: answer the local entry's
                    // proxy challenge (WebViewNetworkProxy); any other auth request as before.
                    override fun onReceivedHttpAuthRequest(view: android.webkit.WebView?, handler: android.webkit.HttpAuthHandler?, host: String?, realm: String?) {
                        if (handler != null && com.openminis.app.network.WebViewNetworkProxy.answerAuth(handler, host, realm, view?.url)) return
                        super.onReceivedHttpAuthRequest(view, handler, host, realm)
                    }

                    override fun onRenderProcessGone(
                        view: WebView?,
                        detail: android.webkit.RenderProcessGoneDetail?,
                    ): Boolean = com.openminis.app.ui.webview.WebViewRenderProcess
                        .handle("FilePreviewScreen.inline", detail)
                }
                val targetUrl = "file://${item.file.absolutePath}"
                post { loadUrl(targetUrl) }
            }
        },
    )
}

// ==================== Audio Preview ====================

@Composable
private fun AudioPreview(item: FileItem) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = androidx.compose.foundation.layout.Arrangement.Top,
    ) {
        InlineAudioPlayer(filePath = item.file.absolutePath)
        Spacer(modifier = Modifier.height(12.dp))
        Text(
            text = item.formattedSize(LocalContext.current),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

// ==================== Video Preview ====================

@Composable
private fun VideoPreview(item: FileItem) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
    ) {
        InlineVideoPlayer(filePath = item.file.absolutePath)
        Spacer(modifier = Modifier.height(12.dp))
        Text(
            text = item.formattedSize(LocalContext.current),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

// ==================== PDF (native PdfRenderer) ====================

/**
 * T144: in-app PDF viewer via Android's stock [PdfRenderer]. Each page is
 * rendered to a Bitmap once, scaled to the page's natural aspect at the
 * card width, and shown in a LazyColumn so 100-page PDFs don't OOM.
 * Capped at 50 pages — full doc available via Save-As / external open.
 */
@Composable
private fun PdfPreview(item: FileItem) {
    var pages by remember(item.file) { mutableStateOf<List<Bitmap>?>(null) }
    var error by remember(item.file) { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                ParcelFileDescriptor.open(item.file, ParcelFileDescriptor.MODE_READ_ONLY).use { pfd ->
                    PdfRenderer(pfd).use { renderer ->
                        val out = ArrayList<Bitmap>(renderer.pageCount)
                        val limit = minOf(renderer.pageCount, 50)
                        for (i in 0 until limit) {
                            renderer.openPage(i).use { page ->
                                val targetW = 1600
                                val targetH = (targetW.toFloat() * page.height / page.width).toInt()
                                val bmp = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
                                bmp.eraseColor(android.graphics.Color.WHITE)
                                page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                out.add(bmp)
                            }
                        }
                        pages = out
                    }
                }
            } catch (e: Exception) {
                AppLogger.warning("FilePreview", "PdfRenderer failed for ${item.name}: ${e.message}")
                error = e.message ?: "Failed to render PDF"
            }
        }
    }

    when {
        error != null -> PdfOpenExternalFallback(item, error!!)
        pages == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(stringResource(R.string.filepreview_loading_pdf), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        pages!!.isEmpty() -> PdfOpenExternalFallback(item, stringResource(R.string.filepreview_pdf_empty))
        else -> {
            val rendered = pages!!
            LazyColumn(
                modifier = Modifier.fillMaxSize().padding(8.dp),
                // [FEAT-261111-08] A floating PDF reopens on the same page.
                state = com.openminis.app.ui.floating.rememberDocLazyListState(),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                items(rendered.size) { idx ->
                    Image(
                        bitmap = rendered[idx].asImageBitmap(),
                        contentDescription = stringResource(R.string.filepreview_page_n, idx + 1),
                        modifier = Modifier.fillMaxWidth(),
                        contentScale = ContentScale.FillWidth,
                    )
                }
            }
        }
    }
}

@Composable
private fun PdfOpenExternalFallback(item: FileItem, reason: String) {
    val context = LocalContext.current
    // T149: same regression as Office — fallback page now reuses the shared
    // metadata block under the placeholder so an unrenderable PDF still shows
    // file basics rather than just a button.
    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState()),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Icon(
                Icons.AutoMirrored.Filled.InsertDriveFile,
                contentDescription = null,
                modifier = Modifier.size(64.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            Text(
                stringResource(R.string.filepreview_pdf_render_failed, reason),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            MinisTextButton(onClick = { openExternally(context, item, "application/pdf") }) {
                Text(stringResource(R.string.filepreview_open_externally))
            }
        }
        FileMetadataBlock(item)
    }
}

// ==================== CSV / TSV ====================

@Composable
private fun CsvPreview(item: FileItem) {
    var rows by remember(item.file) { mutableStateOf<List<List<String>>?>(null) }
    var truncated by remember(item.file) { mutableStateOf(false) }
    var error by remember(item.file) { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                val sep = if (item.file.extension.equals("tsv", true)) '\t' else ','
                val parsed = mutableListOf<List<String>>()
                item.file.bufferedReader(Charsets.UTF_8).use { br ->
                    var read = 0
                    var line: String?
                    while (br.readLine().also { line = it } != null) {
                        if (read >= 200) { truncated = true; break }
                        parsed.add(parseCsvLine(line!!, sep))
                        read++
                    }
                }
                rows = parsed
            } catch (e: Exception) {
                error = e.message ?: "Failed to parse CSV"
            }
        }
    }

    when {
        error != null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(error!!, color = MaterialTheme.colorScheme.error)
        }
        rows == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(stringResource(R.string.filepreview_loading), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        else -> {
            val table = rows!!
            Column(Modifier.fillMaxSize()) {
                if (truncated) {
                    Text(
                        text = "Showing first 200 rows of ${item.formattedSize(LocalContext.current)}",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    )
                    HorizontalDivider()
                }
                LazyColumn(modifier = Modifier.fillMaxSize().horizontalScroll(rememberScrollState())) {
                    items(table.size) { rowIdx ->
                        val cols = table[rowIdx]
                        Row(modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)) {
                            cols.forEach { cell ->
                                Text(
                                    text = cell,
                                    style = MaterialTheme.typography.bodySmall.copy(
                                        fontFamily = FontFamily.Monospace,
                                        fontSize = 12.sp,
                                        fontWeight = if (rowIdx == 0) FontWeight.Bold else FontWeight.Normal,
                                    ),
                                    modifier = Modifier.padding(end = 16.dp).width(140.dp),
                                    maxLines = 1,
                                )
                            }
                        }
                        if (rowIdx == 0) HorizontalDivider()
                    }
                }
            }
        }
    }
}

private fun parseCsvLine(line: String, sep: Char): List<String> {
    val out = mutableListOf<String>()
    val cur = StringBuilder()
    var inQuotes = false
    var i = 0
    while (i < line.length) {
        val c = line[i]
        when {
            inQuotes && c == '"' && i + 1 < line.length && line[i + 1] == '"' -> {
                cur.append('"'); i += 2; continue
            }
            c == '"' -> inQuotes = !inQuotes
            c == sep && !inQuotes -> { out.add(cur.toString()); cur.clear() }
            else -> cur.append(c)
        }
        i++
    }
    out.add(cur.toString())
    return out
}

// ==================== JSON pretty-print ====================

@Composable
private fun JsonPreview(item: FileItem) {
    var pretty by remember(item.file) { mutableStateOf<String?>(null) }
    var truncated by remember(item.file) { mutableStateOf(false) }
    var error by remember(item.file) { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                // [FIX-261121-02] Only the part that is shown is read.
                val head = BoundedTextRead.read(item.file, MAX_TEXT_PREVIEW_BYTES)
                truncated = head.truncated
                val raw = head.text
                pretty = try {
                    when (raw.trimStart().firstOrNull()) {
                        '{' -> org.json.JSONObject(raw).toString(2)
                        '[' -> org.json.JSONArray(raw).toString(2)
                        else -> raw
                    }
                } catch (_: Exception) { raw }
            } catch (e: Exception) {
                error = e.message ?: "Failed to read file"
            } catch (e: OutOfMemoryError) {
                AppLogger.warning("FilePreview", "json preview out of memory for ${item.name}")
                error = "Failed to read file"
            }
        }
    }

    when {
        error != null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(error!!, color = MaterialTheme.colorScheme.error)
        }
        pretty == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(stringResource(R.string.filepreview_loading), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        else -> Column(Modifier.fillMaxSize()) {
            if (truncated) {
                Text(
                    text = truncatedNotice(item),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                )
                HorizontalDivider()
            }
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .verticalScroll(com.openminis.app.ui.floating.rememberDocScrollState()),
            ) {
                Box(
                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                ) {
                    // Long-press selects; the toolbar copies (kilolonion, 10-19:
                    // previewed text could only be copied by sharing it elsewhere).
                    SafeCopySelection {
                        Text(
                            text = pretty!!,
                            style = MaterialTheme.typography.bodySmall.copy(
                                fontFamily = FontFamily.Monospace,
                                fontSize = 12.sp,
                                lineHeight = 18.sp,
                            ),
                            softWrap = false,
                            modifier = Modifier.padding(12.dp),
                        )
                    }
                }
            }
        }
    }
}

// ==================== APK ====================

/**
 * [T-android-apk-preview] Package card for an .apk, instead of the ZIP entry
 * list the generic archive renderer used to show.
 *
 * An APK *is* a ZIP, so it fell into [ArchivePreview] and rendered 282 rows of
 * `META-INF/androidx.*.version` — accurate and useless. Someone who taps an APK
 * in a chat wants to know what app it is and then install it, so this shows the
 * package identity (icon, label, version, package name, min/target SDK) and
 * puts "Install" front and centre.
 *
 * Metadata is read with [PackageManager.getPackageArchiveInfo], which parses the
 * manifest WITHOUT installing anything. Its `applicationInfo` comes back with
 * `sourceDir`/`publicSourceDir` unset — they must be pointed at the file by hand
 * or `loadIcon`/`loadLabel` resolve against the wrong package and return this
 * app's own icon.
 *
 * Parsing can fail (a corrupt download, or an .xapk which is a ZIP OF apks and
 * has no manifest of its own). That is not an error state worth blocking on:
 * the file still exists and can still be opened or shared, so the card falls
 * back to filename + size and keeps the actions live.
 */
@Composable
private fun ApkPreview(item: FileItem) {
    val context = androidx.compose.ui.platform.LocalContext.current
    data class ApkInfo(
        val label: String?,
        val packageName: String?,
        val versionName: String?,
        val versionCode: Long?,
        val minSdk: Int?,
        val targetSdk: Int?,
        val icon: android.graphics.drawable.Drawable?,
    )

    var info by remember(item.file) { mutableStateOf<ApkInfo?>(null) }
    var parsed by remember(item.file) { mutableStateOf(false) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            val result = try {
                val pm = context.packageManager
                val pkg = pm.getPackageArchiveInfo(item.file.absolutePath, 0)
                if (pkg == null) {
                    null
                } else {
                    // Without these the icon/label lookups resolve against the
                    // HOST package and silently return Minis' own assets.
                    pkg.applicationInfo?.let { app ->
                        app.sourceDir = item.file.absolutePath
                        app.publicSourceDir = item.file.absolutePath
                    }
                    ApkInfo(
                        label = pkg.applicationInfo?.let { runCatching { pm.getApplicationLabel(it).toString() }.getOrNull() },
                        packageName = pkg.packageName,
                        versionName = pkg.versionName,
                        versionCode = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
                            pkg.longVersionCode
                        } else {
                            @Suppress("DEPRECATION") pkg.versionCode.toLong()
                        },
                        minSdk = pkg.applicationInfo?.minSdkVersion,
                        targetSdk = pkg.applicationInfo?.targetSdkVersion,
                        icon = pkg.applicationInfo?.let { runCatching { pm.getApplicationIcon(it) }.getOrNull() },
                    )
                }
            } catch (e: Exception) {
                AppLogger.warning("FilePreview", "APK parse failed: ${e.message}")
                null
            }
            info = result
            parsed = true
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState()),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp, vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            val icon = info?.icon
            if (icon != null) {
                androidx.compose.foundation.Image(
                    painter = androidx.compose.ui.graphics.painter.BitmapPainter(
                        icon.toBitmap().asImageBitmap(),
                    ),
                    contentDescription = null,
                    modifier = Modifier.size(72.dp),
                )
            } else {
                Icon(
                    Icons.Default.Android,
                    contentDescription = null,
                    modifier = Modifier.size(72.dp),
                    tint = MaterialTheme.colorScheme.primary,
                )
            }
            Spacer(Modifier.height(16.dp))
            Text(
                // Falls back to the filename when the manifest could not be
                // read — still the most useful thing we can name it.
                text = info?.label ?: item.name,
                style = MaterialTheme.typography.titleMedium,
                textAlign = androidx.compose.ui.text.style.TextAlign.Center,
            )
            info?.packageName?.let { pkg ->
                Spacer(Modifier.height(4.dp))
                Text(
                    text = pkg,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                )
            }
            val version = info?.versionName
            if (version != null) {
                Spacer(Modifier.height(2.dp))
                val code = info?.versionCode
                Text(
                    text = if (code != null) "$version ($code)" else version,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Spacer(Modifier.height(6.dp))
            Text(
                text = item.formattedSize(LocalContext.current),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (parsed && info == null) {
                // Say so rather than showing a bare filename and letting the
                // user wonder whether the file is broken.
                Spacer(Modifier.height(8.dp))
                Text(
                    text = stringResource(R.string.filepreview_apk_unreadable),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                )
            }
            Spacer(Modifier.height(24.dp))
            // ACTION_VIEW on an application/vnd.android.package-archive URI is
            // what reaches the system installer. It is offered even when the
            // manifest failed to parse: the installer does its own, stricter
            // validation and will report a bad package better than we can.
            MinisTextButton(onClick = {
                openExternally(context, item, "application/vnd.android.package-archive")
            }) {
                Text(stringResource(R.string.filepreview_apk_install))
            }
        }
        FileMetadataBlock(item)
    }
}

// ==================== Archive (ZIP/JAR/APK) ====================

@Composable
private fun ArchivePreview(item: FileItem) {
    data class Entry(val name: String, val size: Long, val isDir: Boolean)
    var entries by remember(item.file) { mutableStateOf<List<Entry>?>(null) }
    var error by remember(item.file) { mutableStateOf<String?>(null) }

    LaunchedEffect(item.file) {
        withContext(Dispatchers.IO) {
            try {
                val out = mutableListOf<Entry>()
                java.util.zip.ZipFile(item.file).use { zf ->
                    val it = zf.entries()
                    while (it.hasMoreElements()) {
                        val e = it.nextElement()
                        out.add(Entry(e.name, e.size, e.isDirectory))
                        if (out.size >= 2000) break
                    }
                }
                entries = out.sortedBy { it.name }
            } catch (e: Exception) {
                error = e.message ?: "Failed to read archive"
            }
        }
    }

    when {
        error != null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(error!!, color = MaterialTheme.colorScheme.error)
        }
        entries == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(stringResource(R.string.filepreview_loading_archive), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        else -> {
            val list = entries!!
            Column(Modifier.fillMaxSize()) {
                Text(
                    text = "${list.size} entries  •  ${item.formattedSize(LocalContext.current)}",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                )
                HorizontalDivider()
                LazyColumn(Modifier.fillMaxSize()) {
                    items(list.size) { i ->
                        val e = list[i]
                        ListItem(
                            headlineContent = {
                                Text(
                                    e.name,
                                    style = MaterialTheme.typography.bodySmall.copy(
                                        fontFamily = FontFamily.Monospace,
                                        fontSize = 12.sp,
                                    ),
                                    maxLines = 1,
                                )
                            },
                            supportingContent = if (e.isDir) null else {
                                { Text(FileSizeText.format(LocalContext.current, e.size)) }
                            },
                        )
                        HorizontalDivider()
                    }
                }
            }
        }
    }
}

// ==================== Office (xlsx/docx/pptx → external) ====================

@Composable
private fun OfficeOpenExternal(item: FileItem) {
    val context = LocalContext.current
    // T149: was full-screen-centered placeholder + button only — restored
    // metadata block beneath. Top half = preview hint + Open externally,
    // bottom = Name/Size/Type/Modified/Path so the user always sees the
    // basic file info that existed pre-T144.
    // T164: outer scrollable wrapper pumps overscroll deltas into our
    // IosBounceOverscrollEffect — `Modifier.verticalScroll` doesn't
    // expose an overscrollEffect slot, so we mirror the
    // AlwaysStretchOverscrollBox trick (wrap with a noop scrollable
    // that consumes 0 deltas, pipe the same effect through both
    // Modifier.scrollable's overscrollEffect param and Modifier.overscroll
    // for the visual rubber-band). The inner verticalScroll still owns
    // the actual scroll position; only the over-edge component gets
    // routed through the spring bounce.
    val bounce = rememberIosBounceOverscrollEffect()
    val noopState = rememberScrollableState { 0f }
    Column(
        modifier = Modifier
            .fillMaxSize()
            .clipToBounds()
            .scrollable(
                state = noopState,
                orientation = Orientation.Vertical,
                overscrollEffect = bounce,
            )
            .overscroll(bounce)
            .verticalScroll(rememberScrollState()),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Icon(
                Icons.AutoMirrored.Filled.InsertDriveFile,
                contentDescription = null,
                modifier = Modifier.size(64.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            Text(
                stringResource(R.string.filepreview_office_subtitle),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            MinisTextButton(onClick = {
                val mime = MimeTypeMap.getSingleton()
                    .getMimeTypeFromExtension(item.file.extension.lowercase())
                    ?: "application/octet-stream"
                openExternally(context, item, mime)
            }) {
                Text(stringResource(R.string.filepreview_open_externally))
            }
        }
        FileMetadataBlock(item)
    }
}

private fun openExternally(context: Context, item: FileItem, mime: String) {
    try {
        val authority = "${context.packageName}.fileprovider"
        val uri = FileProvider.getUriForFile(context, authority, item.file)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(Intent.createChooser(intent, "Open with…"))
    } catch (e: android.content.ActivityNotFoundException) {
        AppLogger.warning("FilePreview", "openExternally failed: ${e.message}")
        Toast.makeText(context, "No app available to open this file.", Toast.LENGTH_SHORT).show()
    } catch (e: Exception) {
        // [T-android-mount-fileprovider-root] Everything else is OUR failure —
        // typically getUriForFile rejecting a path no provider root covers.
        // Reporting it as "No app available" sent users looking for a missing
        // viewer app when the file itself was never handed over.
        AppLogger.warning("FilePreview", "openExternally failed: ${e.message}")
        Toast.makeText(
            context,
            context.getString(R.string.file_open_failed_toast, e.message ?: ""),
            Toast.LENGTH_SHORT,
        ).show()
    }
}

// ==================== File Info (fallback for unsupported types) ====================

@Composable
private fun FileInfoView(item: FileItem) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState()),
    ) {
        // Icon header
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 32.dp),
            contentAlignment = Alignment.Center,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(
                    Icons.AutoMirrored.Filled.InsertDriveFile,
                    contentDescription = null,
                    modifier = Modifier.size(48.dp),
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(modifier = Modifier.height(8.dp))
                Text(
                    "Preview not available",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }

        FileMetadataBlock(item)
    }
}

/**
 * T149: shared metadata list — Name / Size / Type / Modified / Path (+ symlink
 * target). Pre-T142 this lived inline in FileInfoView; T144 only wired it for
 * the unknown-type fallback, so Office/PDF-fallback regressed to "just a
 * button". Extracted so any preview path that doesn't render bytes inline can
 * still surface the basics.
 */
@Composable
private fun FileMetadataBlock(item: FileItem) {
    HorizontalDivider()
    val attrsContext = LocalContext.current
    val attrs = remember(item, attrsContext) { buildFileAttributes(item, attrsContext) }
    attrs.forEach { (key, value) ->
        ListItem(
            headlineContent = { Text(value) },
            overlineContent = { Text(key) },
        )
    }
}

private fun buildFileAttributes(item: FileItem, context: android.content.Context): List<Pair<String, String>> {
    val attrs = mutableListOf<Pair<String, String>>()
    attrs.add("Name" to item.name)
    attrs.add("Size" to item.formattedSize(context))

    val ext = item.file.extension
    if (ext.isNotEmpty()) {
        attrs.add("Type" to ext.uppercase())
    }

    val modified = item.file.lastModified()
    if (modified > 0) {
        attrs.add("Modified" to FileBrowserViewModel.formatDate(modified))
    }

    attrs.add("Path" to item.file.absolutePath)

    if (item.isSymlink) {
        try {
            val target = java.nio.file.Files.readSymbolicLink(item.file.toPath())
            attrs.add("Link Target" to target.toString())
        } catch (_: Exception) { }
    }

    return attrs
}

// ==================== Share / Save helpers (T142) ====================

/**
 * Share any file via the system share sheet. Mirrors iOS UIActivityViewController.
 * Uses our FileProvider authority so the receiving app can read the bytes,
 * with FLAG_GRANT_READ_URI_PERMISSION attached so the grant follows the chooser
 * pick (the chooser itself launches a separate activity that wouldn't otherwise
 * be in the granted set).
 */
internal fun shareFile(context: Context, item: FileItem) {
    try {
        val authority = "${context.packageName}.fileprovider"
        val uri = FileProvider.getUriForFile(context, authority, item.file)
        val mime = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(item.file.extension.lowercase())
            ?: "*/*"
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, context.getString(R.string.file_share_chooser_title)))
    } catch (e: Exception) {
        AppLogger.warning("FilePreview", "share failed for ${item.name}: ${e.message}")
        Toast.makeText(context, context.getString(R.string.file_share_failed_toast, e.message ?: ""), Toast.LENGTH_SHORT).show()
    }
}

/**
 * Print a previewable file via the Android print framework. HTML loads
 * directly; text-based files (markdown / plain text / json / csv) are wrapped
 * in an HTML `<pre>` block so a single `WebView.createPrintDocumentAdapter`
 * path covers every case. Mirrors iOS where every preview surface funnels
 * through one print controller.
 *
 * The off-screen WebView must outlive this function: print is async (we kick it
 * off only after `onPageFinished`), so we hold the instance in a captured var
 * and clear it once the adapter is handed to PrintManager.
 */
private fun printFile(context: Context, item: FileItem) {
    try {
        val webView = WebView(context).apply {
            settings.javaScriptEnabled = false
            settings.allowFileAccess = true
        }
        // Keep a reference alive until the print job is dispatched.
        var holder: WebView? = webView
        webView.webViewClient = object : WebViewClient() {
            // [T-net-android-phase3] Settings > Network: answer the local entry's
            // proxy challenge (WebViewNetworkProxy); any other auth request as before.
            override fun onReceivedHttpAuthRequest(view: android.webkit.WebView?, handler: android.webkit.HttpAuthHandler?, host: String?, realm: String?) {
                if (handler != null && com.openminis.app.network.WebViewNetworkProxy.answerAuth(handler, host, realm, view?.url)) return
                super.onReceivedHttpAuthRequest(view, handler, host, realm)
            }

            // [T-android-webview-render-process-gone] (GH#341) Throwaway
            // WebView built just to drive the print adapter; if its renderer
            // dies the print simply does not happen, which beats killing the
            // app. Nothing holds a reference afterwards.
            override fun onRenderProcessGone(
                view: WebView?,
                detail: android.webkit.RenderProcessGoneDetail?,
            ): Boolean = com.openminis.app.ui.webview.WebViewRenderProcess
                .handle("FilePreviewScreen.print", detail)

            override fun onPageFinished(view: WebView, url: String) {
                val printManager =
                    context.getSystemService(Context.PRINT_SERVICE) as PrintManager
                val jobName = "${context.getString(R.string.app_name)} - ${item.name}"
                val adapter = view.createPrintDocumentAdapter(jobName)
                printManager.print(
                    jobName,
                    adapter,
                    PrintAttributes.Builder().build(),
                )
                holder = null
            }
        }
        if (item.isHtmlFile) {
            webView.loadUrl("file://${item.file.absolutePath}")
        } else {
            // [FIX-261121-02] Only the part that is printed is read.
            val raw = BoundedTextRead.read(item.file, MAX_TEXT_PREVIEW_BYTES).text
            val html = buildString {
                append("<html><head><meta charset=\"utf-8\">")
                append("<style>body{font-family:monospace;font-size:12px;white-space:pre-wrap;word-wrap:break-word;}</style>")
                append("</head><body><pre>")
                append(escapeHtml(raw))
                append("</pre></body></html>")
            }
            webView.loadDataWithBaseURL(null, html, "text/html", "utf-8", null)
        }
        // Silence the unused-assignment warning while documenting intent: the
        // holder keeps `webView` reachable across the async page load.
        @Suppress("UNUSED_VALUE")
        holder = webView
    } catch (e: Exception) {
        AppLogger.warning("FilePreview", "print failed for ${item.name}: ${e.message}")
        Toast.makeText(context, context.getString(R.string.file_print_failed_toast, e.message ?: ""), Toast.LENGTH_SHORT).show()
    }
}

private fun escapeHtml(s: String): String =
    s.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")

/**
 * Save an image file from the rootfs to the user's gallery. Q+ uses
 * MediaStore (scoped storage); pre-Q falls back to public Pictures dir.
 * Mirrors FullscreenImageViewer.saveToGallery so the two save paths stay
 * consistent — read bytes off the source file (which may be a multi-MB
 * PNG/JPEG) on Dispatchers.IO.
 */
private suspend fun saveImageToGallery(context: Context, src: File): Boolean =
    withContext(Dispatchers.IO) {
        try {
            val ext = src.extension.lowercase().ifEmpty { "png" }
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "image/png"
            val filename = "minis_${System.currentTimeMillis()}.$ext"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Images.Media.DISPLAY_NAME, filename)
                    put(MediaStore.Images.Media.MIME_TYPE, mime)
                    put(
                        MediaStore.Images.Media.RELATIVE_PATH,
                        Environment.DIRECTORY_PICTURES + "/Minis",
                    )
                    put(MediaStore.Images.Media.IS_PENDING, 1)
                }
                val uri = context.contentResolver.insert(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values,
                ) ?: return@withContext false
                context.contentResolver.openOutputStream(uri)?.use { out: OutputStream ->
                    src.inputStream().use { it.copyTo(out) }
                }
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                context.contentResolver.update(uri, values, null, null)
            } else {
                @Suppress("DEPRECATION")
                val dir = Environment.getExternalStoragePublicDirectory(
                    Environment.DIRECTORY_PICTURES,
                )
                val minisDir = File(dir, "Minis").also { it.mkdirs() }
                val dest = File(minisDir, filename)
                src.inputStream().use { input ->
                    dest.outputStream().use { input.copyTo(it) }
                }
            }
            true
        } catch (e: Exception) {
            AppLogger.warning("FilePreview", "saveImageToGallery failed: ${e.message}")
            false
        }
    }

/**
 * Build the swipe-able gallery's (items, startIndex) for a tapped image
 * file: enumerate all image siblings in its parent directory (sorted by
 * name, case-insensitive), find the tapped one's index, and wrap them as
 * [com.openminis.app.ui.components.ImageGalleryItem]. Non-image files are
 * filtered by extension here — matches [FileItem.isImageFile].
 *
 * Falls back to a 1-item list (just the tapped file) when the parent dir
 * can't be listed.
 */
private val IMAGE_GALLERY_EXTENSIONS =
    setOf("png", "jpg", "jpeg", "gif", "bmp", "webp", "ico")

private fun collectImageGallery(
    file: java.io.File,
): Pair<List<com.openminis.app.ui.components.ImageGalleryItem>, Int> {
    val parent = file.parentFile
    val siblings = parent?.listFiles()
        ?.filter {
            it.isFile && it.extension.lowercase() in IMAGE_GALLERY_EXTENSIONS
        }
        ?.sortedBy { it.name.lowercase() }
        .orEmpty()
    val list = if (siblings.isEmpty()) listOf(file) else siblings
    val startIdx = list.indexOfFirst { it.absolutePath == file.absolutePath }
        .coerceAtLeast(0)
    val items = list.map {
        com.openminis.app.ui.components.ImageGalleryItem(
            model = it,
            caption = it.name,
        )
    }
    return items to startIdx
}

/**
 * [T-android-file-preview-statusbar] The Dialog window this preview runs in
 * (as a NavHost `dialog` destination), or null when it is hosted directly in
 * an Activity window.
 */
private fun filePreviewDialogWindow(view: android.view.View): android.view.Window? {
    var p: android.view.ViewParent? = view.parent
    while (p != null) {
        if (p is androidx.compose.ui.window.DialogWindowProvider) return p.window
        p = p.parent
    }
    return null
}

/**
 * [PAR-261028-02] Puts the whole file's text (raw markdown for a .md) on the
 * clipboard. Refuses past [SafeCopyClipboard.MAX_COPY_CHARS] with the same
 * "use Share" hint as an oversize selection, and never crashes on a clipboard
 * failure. Returns whether the text was copied.
 */
private suspend fun copyWholeFile(context: android.content.Context, file: java.io.File): Boolean {
    val max = SafeCopyClipboard.MAX_COPY_CHARS
    val text = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        // A UTF-8 char is at most 4 bytes: anything bigger is over the limit unread.
        if (file.length() > max.toLong() * 4) null else runCatching { file.readText() }.getOrNull()
    }
    val refuse = {
        Toast.makeText(context, context.getString(R.string.file_preview_copy_too_large), Toast.LENGTH_LONG).show()
        false
    }
    if (text == null || text.length > max) {
        com.openminis.app.logging.AppLogger.info("FilePreview", "copy all refused: ${file.length()} bytes")
        return refuse()
    }
    if (text.isEmpty()) return false
    return try {
        val cm = context.getSystemService(android.content.ClipboardManager::class.java)
        cm.setPrimaryClip(android.content.ClipData.newPlainText(file.name, text))
        true
    } catch (e: RuntimeException) {
        com.openminis.app.logging.AppLogger.warning("FilePreview", "copy all failed: ${e.javaClass.simpleName}")
        refuse()
    }
}

/**
 * [FIX-261025-13] Copying a whole large preview (up to 500 KB of text) went
 * through the system clipboard's binder call, which throws
 * TransactionTooLargeException around 1 MB and crashed the app. This
 * selection copies through a clipboard that refuses an oversize copy with a
 * hint to use Share, and catches a clipboard failure instead of crashing.
 */
@Composable
private fun SafeCopySelection(content: @Composable () -> Unit) {
    val context = LocalContext.current
    val base = androidx.compose.ui.platform.LocalClipboard.current
    val safe = remember(base, context) {
        SafeCopyClipboard(base) {
            Toast.makeText(context, context.getString(com.openminis.app.R.string.file_preview_copy_too_large), Toast.LENGTH_LONG).show()
        }
    }
    androidx.compose.runtime.CompositionLocalProvider(androidx.compose.ui.platform.LocalClipboard provides safe) {
        SelectionContainer { content() }
    }
}

internal class SafeCopyClipboard(
    private val base: androidx.compose.ui.platform.Clipboard,
    private val onRefused: () -> Unit,
) : androidx.compose.ui.platform.Clipboard {
    override val nativeClipboard get() = base.nativeClipboard

    override suspend fun getClipEntry(): androidx.compose.ui.platform.ClipEntry? = base.getClipEntry()

    override suspend fun setClipEntry(clipEntry: androidx.compose.ui.platform.ClipEntry?) {
        val clip = clipEntry?.clipData
        val chars = if (clip == null) 0 else (0 until clip.itemCount).sumOf { clip.getItemAt(it).text?.length ?: 0 }
        if (chars > MAX_COPY_CHARS) {
            com.openminis.app.logging.AppLogger.info("FilePreview", "copy refused: $chars chars is over the clipboard limit")
            onRefused()
            return
        }
        try {
            base.setClipEntry(clipEntry)
        } catch (e: RuntimeException) {
            com.openminis.app.logging.AppLogger.warning("FilePreview", "copy failed: ${e.javaClass.simpleName}")
            onRefused()
        }
    }

    companion object {
        /** ~800 KB as UTF-16 in the parcel: under the ~1 MB binder transaction limit. */
        const val MAX_COPY_CHARS = 400_000
    }
}
