package com.openminis.app.ui.chat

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
import androidx.compose.animation.Crossfade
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
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.Compress
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.VerticalAlignTop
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
import androidx.compose.foundation.interaction.PressInteraction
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
import androidx.compose.foundation.layout.wrapContentWidth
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
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AppShortcut
import androidx.compose.material.icons.filled.ArrowCircleUp
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.filled.BugReport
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
import androidx.compose.material.icons.outlined.IosShare
import androidx.compose.material.icons.filled.RadioButtonChecked
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.ripple
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Switch
import com.openminis.app.ui.settings.SettingsSwitch
import com.openminis.app.BuildConfig
import com.openminis.app.R
import com.openminis.app.data.FileMentionIndex
import com.openminis.app.logging.AppLogger
import com.openminis.app.ui.components.MinisAlertDialog
import com.openminis.app.ui.components.MinisMenu
import com.openminis.app.ui.components.chatPanelSurface
import androidx.compose.material.icons.outlined.BugReport
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.CloseFullscreen
import androidx.compose.material.icons.outlined.Tag
import androidx.compose.material.icons.outlined.Psychology
import androidx.compose.material.icons.outlined.Handyman
import androidx.compose.material.icons.outlined.Extension
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material.icons.outlined.Delete
import com.openminis.app.ui.components.MenuItemIcon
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
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.produceState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.onGloballyPositioned
import com.openminis.app.ui.floating.FloatingIconLayer
import com.openminis.app.ui.floating.FloatingObstacleRegistry
import com.openminis.app.ui.floating.floatingObstacle
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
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
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.material.icons.automirrored.filled.FormatListBulleted
import androidx.compose.material.icons.filled.TextFields
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.PlatformTextStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.outlined.Forum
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
import com.openminis.app.agent.jobs.AgentJobRegistry
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.data.repository.MemoryRepository
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.ui.browser.BrowserSheet
import com.openminis.app.ui.theme.ChatColors
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.safeLaunchPicker
import com.openminis.app.ui.components.MenuSymbols

// iOS ChatColors equivalent
internal val ToolCheckColor = Color(0xFF34C759) // iOS .green
internal val ToolErrorColor = Color(0xFFFF3B30) // iOS .red
internal val ToolCancelColor = Color(0xFFFFCC00) // iOS .yellow
// Memory tool accent — matches iOS `.pink` on SF Symbols.
internal val ToolMemoryAccent = Color(0xFFFF2D55)
// Sparkle gradient colors (iOS uses linear gradient)
internal val SparkleColor1 = Color(0xFFB8B096) // rgb(0.72, 0.69, 0.59)
internal val SparkleColor2 = Color(0xFF99998C) // rgb(0.6, 0.6, 0.55)

// T129: cap photo/video and file pickers at 50 items per launch. Above this
// count Android's PickMultipleVisualMedia silently truncates anyway, but our
// document picker has no native cap — so we apply the same limit on both
// sides and toast the user when their selection is trimmed. Mirrors iOS
// PHPickerConfiguration.selectionLimit = 50.
private const val ATTACHMENT_PICK_LIMIT = 50

/**
 * [T-android-send-no-autoscroll-behind-preview] Follow-grace window after a
 * user message append: within it the reserve-change pin bypasses the
 * isNearBottom gate (send intent is unambiguous; the freshly-inserted rows
 * make the live anchor transiently read "not at bottom").
 */
private const val SEND_FOLLOW_GRACE_MS = 2_000L

// [T-android-stream-end-arm-race] How long after streaming→idle the
// position-driven userScrolledAway net stays suppressed, so the final
// markdown reflow (which lands ~100-150 ms after _isStreaming clears and
// changes row heights just like streaming growth did) cannot arm the flag
// and neuter the stream-end re-pin. Comfortably covers the settle LE's own
// 220 ms delay plus its 900 ms verification pass.
private const val STREAM_END_ARM_GRACE_MS = 1_500L


/**
 * [T-slash-picker-fixed-height port from iOS 73f1b94a] Locked popup
 * height for the slash and mention pickers: up to 4 rows are visible,
 * any overflow scrolls. Computed as `rowHeight * visibleRows + 8dp`.
 * [T-android-slash-menu-density] Rows were tightened (vertical padding
 * 10→7dp) so rowHeight ≈ 42dp covers a 14sp title + 11sp subtitle + 7dp
 * vertical padding; 42*4 + 8 ≈ 176dp. Keeps 4 rows visible with no extra
 * blank space at the bottom.
 *
 * This is the height at the DEFAULT font scale only — see
 * [slashPickerHeight], which is what the pickers actually use.
 */
private val SLASH_PICKER_FIXED_HEIGHT: Dp = 176.dp

/**
 * Upper bound for [slashPickerHeight]. At the largest accessibility font
 * sizes an honestly-scaled 4-row band would grow past 300dp and the popup
 * would cover most of a small screen, pushing the composer out of reach.
 * Past this point the band stops growing and the rows scroll instead —
 * which is the same fallback overflow already uses.
 */
private val SLASH_PICKER_MAX_HEIGHT: Dp = 280.dp

/**
 * [T-android-slash-picker-fontscale] The picker band's height, scaled with
 * the system font size.
 *
 * Why this is not a constant any more: the row's text is sized in `sp`, so
 * at fontScale > 1 a 14sp title and 11sp subtitle render TALLER than the
 * 14dp+11dp the fixed 176dp band was budgeted against, while the band
 * itself — being `dp` — does not move, so the last visible row gets
 * clipped mid-glyph. Reported on a Xiaomi 23127PN0CC (Android 16) whose
 * display defaults to a font scale above 1.0.
 *
 * Measured on a Pixel 4a (density 2.75) while fixing this, and worth
 * recording because it contradicts the constant's own arithmetic: the
 * real row pitch is ~61.7dp, not the ~42dp the 176dp figure assumes. So
 * the band only ever showed ~2.8 rows, and the third row's subtitle was
 * already clipped at fontScale 1.0 — font scaling makes an existing bug
 * worse rather than causing it. The 4-row budget is therefore aspirational
 * at every scale; this function keeps the same intent (and the same
 * default-scale pixels) while letting the band grow with the text, and
 * deliberately does NOT re-lock the default-scale height to ~256dp, which
 * would fit 4 real rows but is a visual change nobody asked for.
 *
 * The scaling is applied to the TEXT portion only, because that is the
 * only part that scales: the 7dp vertical padding and the 18dp leading
 * icon are `dp` and stay put. Modelling the row as
 * `max(textHeight, iconHeight) + padding` mirrors the `Row`'s own
 * `CenterVertically` measurement, so the band tracks what is actually
 * drawn instead of a second, independent guess at it.
 *
 * At fontScale 1.0 this returns [SLASH_PICKER_FIXED_HEIGHT] verbatim, so
 * the default-font layout is byte-identical to before — the computed path
 * is only consulted when the user has actually scaled their font up.
 */
/**
 * [T-android-chat-max-content-width] Reading-measure cap for the conversation
 * and the composer on a wide window.
 *
 * 900dp verbatim from iOS `AIChatView.maxContentWidth`, which returns 900 in the
 * regular horizontal size class and nil in compact. The unit maps directly: an
 * iOS point and an Android dp are both 1/160 inch at baseline density, so the
 * two platforms cap at the same physical measure.
 *
 * No explicit compact branch is needed to match "nil when compact": `widthIn`
 * is an upper bound, so on any window narrower than this — every phone, and a
 * tablet's list pane — it is inert and the content still fills the width.
 */
private val CHAT_MAX_CONTENT_WIDTH = 900.dp

/**
 * [UI-261103-05] The scroll buttons' extra end inset in a pane [paneWidth]
 * wide (T-android-scroll-fab-content-inset): half the width past the content
 * cap, 0 on a phone. For controls that share their column, outside this file.
 */
internal fun chatFabEndInset(paneWidth: Dp): Dp {
    val leftover = paneWidth - CHAT_MAX_CONTENT_WIDTH
    return if (leftover > 0.dp) leftover / 2 else 0.dp
}

@Composable
private fun slashPickerHeight(
    titleSp: TextUnit = 14.sp,
    subtitleSp: TextUnit = 11.sp,
    verticalPadding: Dp = 7.dp,
    iconSize: Dp = 18.dp,
): Dp {
    val fontScale = LocalDensity.current.fontScale
    if (fontScale <= 1f) return SLASH_PICKER_FIXED_HEIGHT

    val density = LocalDensity.current
    return with(density) {
        // Compose applies a ~1.2x line-height multiplier to a bare
        // fontSize; the two Text rows are maxLines=1 so each contributes
        // exactly one line.
        val textHeight = (titleSp.toDp() + subtitleSp.toDp()) * 1.2f
        val rowHeight = maxOf(textHeight, iconSize) + verticalPadding * 2
        (rowHeight * SLASH_PICKER_VISIBLE_ROWS + 8.dp)
            .coerceIn(SLASH_PICKER_FIXED_HEIGHT, SLASH_PICKER_MAX_HEIGHT)
    }
}

/** Rows visible in the picker band before it starts scrolling. */
/**
 * [T-android-fab-up-anr] How many viewport-sized probes the scroll-to-previous-
 * turn fallback may spend hunting an off-screen row.
 *
 * Each probe is a synchronous `scrollToItem`, i.e. a full Compose measure and
 * layout on the main thread. The old value was 200, which on a long sub-agent
 * conversation exceeded the 5s input-dispatch deadline and ANR'd on the tap.
 * The primary resolution path is now a key->index map lookup, so this only
 * covers the brief window before a flatten has published one.
 */
private const val MAX_FAB_UP_SEEK_PROBES = 12

private const val SLASH_PICKER_VISIBLE_ROWS = 4

/**
 * Draw a thin scroll thumb on the right edge of a [LazyColumn] (or any
 * scrollable) so the user can see at a glance that the list overflows
 * and is scrollable — mirrors iOS `.scrollIndicators(.visible)` which
 * Compose does not provide out of the box for LazyColumn.
 *
 * The thumb fades in while scrolling / shortly after, similar to the
 * platform scrollbar.
 */
private fun Modifier.verticalScrollbar(
    listState: androidx.compose.foundation.lazy.LazyListState,
    width: Dp = 3.dp,
    color: Color = Color(0x55888888),
): Modifier = this.then(Modifier.drawWithContent {
    drawContent()
    val layoutInfo = listState.layoutInfo
    val totalItems = layoutInfo.totalItemsCount
    val visibleItems = layoutInfo.visibleItemsInfo
    if (totalItems == 0 || visibleItems.isEmpty()) return@drawWithContent
    if (visibleItems.size >= totalItems &&
        visibleItems.first().index == 0 &&
        visibleItems.last().index == totalItems - 1 &&
        visibleItems.first().offset >= 0
    ) {
        // Fully visible, no scroll possible — no thumb.
        return@drawWithContent
    }
    val firstIndex = visibleItems.first().index
    val firstOffsetPx = visibleItems.first().offset.toFloat()
    val avgItemSize = visibleItems.sumOf { it.size }.toFloat() / visibleItems.size
    val totalContentPx = avgItemSize * totalItems
    val viewportHeight = this.size.height
    if (totalContentPx <= viewportHeight || avgItemSize <= 0f) return@drawWithContent
    val scrollOffsetPx = firstIndex * avgItemSize - firstOffsetPx
    val thumbHeight = (viewportHeight * (viewportHeight / totalContentPx)).coerceAtLeast(24f)
    val maxScroll = (totalContentPx - viewportHeight).coerceAtLeast(1f)
    val maxTop = (viewportHeight - thumbHeight).coerceAtLeast(0f)
    val thumbTop = (scrollOffsetPx / maxScroll * maxTop).coerceIn(0f, maxTop)
    val widthPx = width.toPx()
    drawRoundRect(
        color = color,
        topLeft = androidx.compose.ui.geometry.Offset(this.size.width - widthPx - 1f, thumbTop),
        size = androidx.compose.ui.geometry.Size(widthPx, thumbHeight),
        cornerRadius = androidx.compose.ui.geometry.CornerRadius(widthPx / 2, widthPx / 2),
    )
})

// [T-android-tool-autoscroll] Combined signal for the streaming auto-follow
// LaunchedEffect. data class so distinctUntilChanged uses structural equality
// — any field flip propagates a tick. Per-block (id, kind, status, length)
// folded into [blockSig] (FNV-1a 64-bit hash) so a RUNNING→SUCCESS flip on a
// tool block, a new block appearing (id flips), or a kind change all wake the
// collector even when growth/size/awaiting alone would have stayed equal.
private data class ScrollFollowKey(
    val lastIndex: Int,
    val growth: Long,
    val toolBlockCount: Int,
    val awaiting: Boolean,
    val blockSig: Long,
)

@OptIn(ExperimentalMaterial3Api::class, kotlinx.coroutines.FlowPreview::class, ExperimentalLayoutApi::class)
@Composable
fun ChatScreen(
    sessionId: String,
    chatRepository: ChatRepository,
    providerRepository: ProviderRepository,
    memoryRepository: MemoryRepository? = null,
    skillRepository: com.openminis.app.data.repository.SkillRepository? = null,
    mcpRepository: com.openminis.app.data.repository.MCPRepository? = null,
    onBack: () -> Unit,
    /**
     * [T-android-tablet-split] True when this chat is rendered as the DETAIL
     * pane beside the session list. The back arrow is suppressed then: it means
     * "return to the list", and the list is already on screen, so the arrow has
     * nowhere meaningful to go. SwiftUI's NavigationSplitView omits the
     * detail-column back button for the same reason; ListDetailPaneScaffold
     * does not, so it has to be done by hand.
     */
    isTwoPane: Boolean = false,
    /**
     * [T-android-tablet-sidebar-collapse] Show/hide the session list, or null
     * when there is nothing to toggle.
     *
     * Two-pane frees up the navigation slot (the back arrow means "return to
     * the list", which is pointless while the list is visible), and that slot
     * is exactly where a user looks for the list. So the collapse control
     * takes it over rather than being added somewhere new.
     */
    onToggleSidebar: (() -> Unit)? = null,
    /** Whether the list is currently hidden — decides which way the icon points. */
    sidebarCollapsed: Boolean = false,
    /** [T-new-chat-menu-entry] "New Chat" from the chat "..." menu: caller
     *  navigates to a fresh draft chat (same funnel as the session list's
     *  new-chat button), replacing this chat on the back stack. */
    onNewChat: () -> Unit = {},
    onOpenTerminal: () -> Unit = {},
    /** Open the in-app terminal with [command] pre-filled at the prompt
     *  (no trailing newline — the user reviews and presses Enter manually).
     *  Wired to the top-right Terminal button on a shell_execute ToolDetailSheet. */
    onOpenTerminalWithCommand: (command: String) -> Unit = {},
    /** [T-p2-agent-series] Open the full-screen read-only transcript of an
     *  agent's child session (from the tool sheet's chat-bubble button). */
    onOpenAgentTranscript: (childSessionId: String) -> Unit = {},
    /** "Move to…" capsule (T51): called when the user picks a target session
     *  from MoveToSessionSheet after a share-injected turn. The caller is
     *  responsible for navigating; this screen has already stashed the
     *  pending transfer in [ChatViewModelStore.stashPendingTransfer]. */
    onMoveToSession: (sessionId: String) -> Unit = {},
    onBrowseChatFiles: () -> Unit = {},
    /** [T-minis-folder-link] Open the chat file browser at a Linux folder path. */
    onBrowseChatFolder: (String) -> Unit = {},
    /** T150: open FilePreviewScreen for a non-image attachment in a user bubble. */
    onPreviewAttachment: (com.openminis.app.ui.sandbox.FileItem) -> Unit = {},
    /** [T-android-modelpicker-group-edit] Navigate to the Model Groups
     *  management screen — wired to the "Edit" button on the model picker's
     *  Model Groups section header. */
    onModelGroupsClick: () -> Unit = {},
    /** [T-android-picker-provider-edit] Open one provider instance's settings —
     *  wired to the edit button on each provider section of the model picker. */
    onEditProviderClick: (instanceId: String) -> Unit = {},
) {
    val context = LocalContext.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    // Scoped to a process-level per-session ViewModelStore (ChatViewModelStore)
    // so the ViewModel and its viewModelScope survive:
    //   - configuration changes (rotation — NavBackStackEntry still alive)
    //   - leaving the chat screen via popBackStack (NavBackStackEntry destroyed)
    // The VM is released only when the session is deleted (see SessionListViewModel).
    val viewModel: ChatViewModel = viewModel(
        viewModelStoreOwner = ChatViewModelStore.ownerFor(sessionId),
        factory = ChatViewModel.factory(
            sessionId = sessionId,
            chatRepository = chatRepository,
            providerRepository = providerRepository,
            appContext = context.applicationContext,
            memoryRepository = memoryRepository,
            skillRepository = skillRepository,
            mcpRepository = mcpRepository,
        ),
    )
    // [UI-261023-07] While this chat is in the foreground it is being read:
    // clear its unread dot, and keep a turn that ends now from raising one.
    val unreadLifecycleOwner = androidx.compose.ui.platform.LocalLifecycleOwner.current
    DisposableEffect(viewModel, unreadLifecycleOwner) {
        val token = Any()
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            when (event) {
                androidx.lifecycle.Lifecycle.Event.ON_RESUME ->
                    com.openminis.app.service.SessionUnreadStore.startViewing(token) { viewModel.currentSessionId }
                androidx.lifecycle.Lifecycle.Event.ON_PAUSE ->
                    com.openminis.app.service.SessionUnreadStore.stopViewing(token)
                else -> Unit
            }
        }
        unreadLifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            unreadLifecycleOwner.lifecycle.removeObserver(observer)
            com.openminis.app.service.SessionUnreadStore.stopViewing(token)
        }
    }
    // [T-android-larky-longsession-followup] Consume the tail-windowed
    // view instead of the canonical full list. For sessions with ≤300
    // messages this is the SAME reference (zero overhead); for longer
    // sessions (Larky's 600+) it caps at INITIAL_VISIBLE_MESSAGE_CAP and
    // grows in steps when the user reaches the top via [viewModel.loadOlderMessages].
    // Callers needing the full history (compact / fork / regenerate / send)
    // continue to read viewModel.messages directly inside the VM.
    val messages by viewModel.uiMessages.collectAsState()
    // [T-android-usage-capsule-style] Which replies currently show their usage
    // capsule. Empty by default — it is revealed by tapping the reply's tail.
    val revealedUsageIds by viewModel.revealedUsageIds.collectAsState()
    val hasOlderMessages by viewModel.hasOlderMessages.collectAsState()
    val isStreaming by viewModel.isStreaming.collectAsState()
    // [T-android-jankdiag] Tag frame summaries with "a reply is streaming".
    LaunchedEffect(isStreaming) { com.openminis.app.diagnostics.JankDiag.setStreaming(isStreaming) }
    // [FIX-261104-15] Read this session's new replies aloud while "Read
    // replies" is on, in text mode as well as with the voice panel open.
    LaunchedEffect(viewModel) { viewModel.startReplyReadAloud(context) }
    // [T-android-jankdiag] A chat opens inside the sessions route on a phone: name it.
    DisposableEffect(sessionId) {
        com.openminis.app.diagnostics.JankDiag.enterScreen("chat")
        onDispose { com.openminis.app.diagnostics.JankDiag.leaveScreen("chat") }
    }
    val canResume by viewModel.canResume.collectAsState()
    // [T-android-context-usage-hint] Context-window pressure. `contextUsage`
    // is live (drives the glow on every usage chunk); `contextUsageHint` is
    // the discrete, generation-keyed placeholder line.
    val contextUsage by viewModel.contextUsage.collectAsState()
    val contextUsageHint by viewModel.contextUsageHint.collectAsState()
    // [T-android-compact-progress] null when no compaction is running.
    val compactProgress by viewModel.compactProgress.collectAsState()
    val error by viewModel.error.collectAsState()
    val modelName by viewModel.modelName.collectAsState()
    val sessionTitle by viewModel.sessionTitle.collectAsState()
    val sessionCategory by viewModel.sessionCategory.collectAsState()
    val attachments by viewModel.attachments.collectAsState()
    // [T-android-paste-placeholder] Folded pastes, rendered as chips above the
    // attachment row.
    val pastedTexts by viewModel.pastedTexts.collectAsState()
    val availableGroups by viewModel.availableGroups.collectAsState()
    val selectedGroupId by viewModel.selectedGroupId.collectAsState()
    val showBrowserSheet by viewModel.showBrowserSheet.collectAsState()
    val showMemorySheet by viewModel.showMemorySheet.collectAsState()
    val memoryToolRecords by viewModel.memoryToolRecords.collectAsState()
    val selectedGroupName by viewModel.selectedGroupName.collectAsState()
    val providerName by viewModel.providerName.collectAsState()
    val snackbarHostState = remember { SnackbarHostState() }

    // [T-android-voice-panel] Shared 3-stage RECORD_AUDIO permission flow
    // (system dialog → post-DENY poll → in-app settings gate). Extracted from
    // the mic button's triggerVoiceInput so the inline voice panel can request
    // the same way. Returns true when granted.
    val ensureMicPermissionFlow: suspend () -> Boolean = ensure@{
        val perm = android.Manifest.permission.RECORD_AUDIO
        val hasPerm: () -> Boolean = {
            androidx.core.content.ContextCompat.checkSelfPermission(context, perm) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        if (hasPerm()) return@ensure true
        var result = com.openminis.app.offload.OffloadPermissionManager
            .requestAndroidPermission(listOf(perm))
        if (result == com.openminis.app.offload.OffloadPermissionManager
                .AndroidPermissionResult.DENIED &&
            com.openminis.app.offload.OffloadPermissionManager.pollForGrantRace(hasPerm)
        ) {
            result = com.openminis.app.offload.OffloadPermissionManager
                .AndroidPermissionResult.GRANTED
        }
        if (result == com.openminis.app.offload.OffloadPermissionManager
                .AndroidPermissionResult.DENIED
        ) {
            result = com.openminis.app.offload.OffloadPermissionManager.requestSettingsGate(
                com.openminis.app.offload.OffloadPermissionManager.SettingsGateRequest(
                    id = perm,
                    title = context.getString(R.string.mic_permission_title),
                    message = context.getString(R.string.mic_permission_message),
                    settingsAction = android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    requiresPackageUri = true,
                    positiveLabel = context.getString(R.string.mic_permission_open_settings),
                    negativeLabel = context.getString(R.string.mic_permission_cancel),
                ),
                check = hasPerm,
            )
        }
        result == com.openminis.app.offload.OffloadPermissionManager.AndroidPermissionResult.GRANTED
    }
    // Hoisted to ChatViewModel so it survives ChatScreen disposal/recomposition
    // across forward navigation (file preview, env vars, etc.); see
    // ChatViewModel.listState for the why.
    val listState = viewModel.listState
    // [T-user-ask-resolved-expand] Lets a card or a folded tool row the user
    // opens or shuts keep its top in place in this reverseLayout list (iOS
    // e563158e2). Created here so the bottom drift snap below can stand down
    // while it works ([T-toggle-anchor-snap-yield]).
    val toggleAnchorScope = rememberCoroutineScope()
    val toggleAnchor = remember(listState) { ChatToggleAnchor(listState) }
    toggleAnchor.scope = toggleAnchorScope
    // [T-android-voice-viewport-context] The rows the chat list is rendering,
    // for voice correction's on-screen context. Filled next to `flatItems`.
    val voiceScreenItems = remember(sessionId) { VoiceScreenItemsHolder() }
    // T325: draft persists on the VM so navigation (e.g. push EnvVars and
    // pop back) doesn't wipe what the user has typed. Mirrors iOS
    // `AIChatView` which binds the composer against `vm.inputText`.
    val inputText by viewModel.inputText.collectAsState()

    // ─── T51: Share Injection + Move-to capsule ───────────────────────
    // Drain any pending share buffered by ShareCoordinator (cold start =
    // bufferVersion already non-zero on first composition; warm start =
    // version increments while the user is mid-session). Runs on every
    // bufferVersion bump.
    val shareBufferVersion by com.openminis.app.share.ShareCoordinator.bufferVersion.collectAsState()
    androidx.compose.runtime.LaunchedEffect(shareBufferVersion) {
        if (shareBufferVersion == 0) return@LaunchedEffect
        // [T-android-share-routing] Only the chat the share was addressed to
        // takes it (the router - ChatSplitScaffold / AppNavigation - picks the
        // visible chat or opens a new draft). Any other chat composing at the
        // same moment gets null here and leaves it alone.
        val pending = com.openminis.app.share.ShareCoordinator.consumeBuffer(context, sessionId)
            ?: return@LaunchedEffect
        com.openminis.app.logging.AppLogger.info(
            "ChatScreen",
            "[Share] injecting ${pending.items.size} item(s) into chat session=$sessionId",
        )
        val sharedDir = com.openminis.app.share.SharedShareStore.sharedFileDirectory(context)
        // [T-android-share-buffer-merge] Accumulate locally rather than
        // reading `inputText` inside the loop. `inputText` is captured from
        // composition and does NOT observe the setInputText calls made here,
        // so every text item was appended to the same stale base and only the
        // last one survived — a two-text share landed as just the second one
        // even after the store-level merge delivered both.
        var draft = inputText
        for (item in pending.items) {
            when (item.kind) {
                com.openminis.app.share.PendingShare.Item.Kind.INLINE_TEXT -> {
                    val sep = if (draft.isNotEmpty()) "\n" else ""
                    val needsTrailingSpace = item.value.startsWith("http://") ||
                        item.value.startsWith("https://")
                    draft = draft + sep + item.value +
                        if (needsTrailingSpace) " " else ""
                    viewModel.setInputText(draft)
                }
                com.openminis.app.share.PendingShare.Item.Kind.ATTACHMENT -> {
                    viewModel.addAttachmentFromStagedShare(java.io.File(sharedDir, item.value))
                }
            }
        }
        // [XSessionDiag] Hypothesis 2: the composer state AFTER injection. If the
        // reported corrupted input was assembled here, this line holds it verbatim
        // (head-truncated) together with the session that received it — which is
        // the direct check against a user's "I only typed 你好" report.
        com.openminis.app.logging.AppLogger.info(
            "XSessionDiag",
            "[XSessionDiag] share/injected: session=${sessionId.take(8)} " +
                "items=${pending.items.size} draftLen=${draft.length} " +
                "draftHead=\"${draft.take(200).replace("\n", "\\n")}\"",
        )
        viewModel.markShareInjected()
        com.openminis.app.share.SharedShareStore.cleanSharedFiles(context)
        // [T-android-share-routing] Say where it went. The composer chip alone
        // was easy to miss, and a share that seemed to vanish was retried.
        // "New chat" means an empty one: a chat opened with the New Chat
        // button keeps its `__new__…` key for the life of the screen even
        // after its first message, so the key cannot tell.
        val isEmptyChat = viewModel.messages.value.isEmpty()
        val title = viewModel.sessionTitle.value.takeIf {
            it.isNotBlank() && it != ChatViewModel.UNTITLED_SESSION_TITLE
        }
        android.widget.Toast.makeText(
            context,
            when {
                isEmptyChat -> context.getString(com.openminis.app.R.string.share_added_new_chat)
                title != null -> context.getString(com.openminis.app.R.string.share_added_to_chat, title)
                else -> context.getString(com.openminis.app.R.string.share_added_this_chat)
            },
            android.widget.Toast.LENGTH_SHORT,
        ).show()
    }

    // T311: publish "this is the active chat" while ChatScreen is composed,
    // so `minis-config session.*` reads/writes target it. Mirrors iOS
    // `AIChatViewModel.activeSessionId` which is updated on appear / disappear.
    // [T-HANG-DIAG] capture the application context so we can read the
    // current hang count from non-composable scopes below. LocalContext is
    // already used elsewhere in this file via `context`, but DisposableEffect
    // is a non-composable scope so we lift the read up here.
    val tHangDiagAppContext = androidx.compose.ui.platform.LocalContext.current.applicationContext
    androidx.compose.runtime.DisposableEffect(sessionId) {
        ChatViewModelStore.setActiveSession(sessionId)
        // [FEAT-261111-08] Its floating icons show while it is on screen.
        com.openminis.app.ui.floating.FloatingStore.chatAppeared(sessionId)
        // [OpenMinis#433] On screen again (back from a pushed page, or reopened
        // by New Chat): no other New Chat may take this draft now.
        ChatViewModelStore.unparkDraft(sessionId)
        // [T-android-stop-late-write] A reopened chat reuses its cached view
        // model, overlay and all: a pill stuck on RUNNING by a turn that is
        // over heals here instead of waiting for a cold start.
        viewModel.healStaleInFlightTools("screen-open")
        // [T-HANG-DIAG] enter / dispose markers around the ChatScreen lifetime
        // so we can correlate "user tapped session X" → loadSession timings
        // and any subsequent hang record. Removable by grepping out
        // `[T-HANG-DIAG]` from this file.
        println(
            "[T-HANG-DIAG] ChatScreen MOUNT session=$sessionId hangCount=" +
                com.openminis.app.diagnostics.HangDetector.currentHangCount(tHangDiagAppContext),
        )
        com.openminis.app.diagnostics.PerfLongCtx.step(sessionId, "chatScreen.mount")
        onDispose {
            println("[T-HANG-DIAG] ChatScreen UNMOUNT session=$sessionId")
            // [T-android-active-session-cas] Compare-and-clear, not a blind null:
            // on a CHAT -> CHAT navigation the NavHost keeps the outgoing screen
            // composed through its exit transition, so the incoming screen's
            // setActiveSession(X) runs FIRST and this dispose lands after it.
            // Nulling unconditionally left the chat on screen unprotected from
            // eviction and made `minis-config session.*` report no session.
            ChatViewModelStore.clearActiveSession(sessionId)
            com.openminis.app.ui.floating.FloatingStore.chatDisappeared(
                sessionId,
                changingConfiguration = (context as? android.app.Activity)?.isChangingConfigurations == true,
            )
            // [OpenMinis#433] A new chat left with unsent text or attachments
            // keeps them, like an existing session does: the next New Chat for
            // the same model group and folder reopens this draft. Leaving it
            // empty clears its slot. No-op for anything but a New Chat draft.
            // Both layouts land here: the phone's back stack and the two-pane
            // detail swap both dispose this screen.
            ChatViewModelStore.parkDraftIfUnsent(sessionId, viewModel.hasUnsentDraft)
            // T-android-new-chat-empty-residue: drop sessions materialised by
            // a settings toggle (ensureSession via /memory, /thinking, etc.)
            // but never sent a real message. VM guards on streaming + DB count
            // so an in-flight agent or non-empty session is left alone.
            // Skip cleanup on configuration changes (e.g. rotation) — the
            // composable is about to re-mount with the same session and its
            // pending attachments would be lost if we released the ViewModel.
            val activity = context as? android.app.Activity
            if (activity?.isChangingConfigurations != true) {
                viewModel.cleanupIfEmptyOnExit()
            }
        }
    }

    // Hang-detector quiet-period reset: if the user lands on a chat session
    // and stays for 10s without the watchdog firing again, the previous
    // hang count was a transient blip and the breaker can release. The call
    // itself is cheap — early-returns when the count is already zero.
    androidx.compose.runtime.LaunchedEffect(sessionId) {
        kotlinx.coroutines.delay(10_000)
        com.openminis.app.diagnostics.HangDetector.markHealthyTick()
    }

    // Drain any pending Move-to transfer when entering this session — the
    // source ChatScreen stashed (inputText + attachments) into the global
    // ChatViewModelStore.pendingTransfer slot before navigating here.
    androidx.compose.runtime.LaunchedEffect(sessionId) {
        // [T-android-moveto-stash-binding] Pass this screen's session so the
        // store only hands over a stash addressed to it (and drops stale ones).
        val transfer = ChatViewModelStore.consumePendingTransfer(sessionId) ?: return@LaunchedEffect
        com.openminis.app.logging.AppLogger.info(
            "ChatScreen",
            "[MoveTo] draining transfer into session=$sessionId text=${transfer.inputText.length}ch attachments=${transfer.attachments.size}",
        )
        // Clear any stale unsent attachments on the target session before
        // injecting (mirrors iOS injectPendingTransferIfNeeded).
        viewModel.clearAttachments()
        if (transfer.inputText.isNotEmpty()) {
            val sep = if (inputText.isNotEmpty()) "\n" else ""
            viewModel.setInputText(inputText + sep + transfer.inputText)
        }
        for (a in transfer.attachments) viewModel.addAttachment(a)
        // [T-android-moveto-empty-content] The move is done: the content now
        // belongs to this chat like anything typed here, so no "Move to…"
        // capsule follows it in (iOS injectPendingTransferIfNeeded does not
        // set hasInjectedShareContent either). It used to re-arm the capsule
        // here, so the button jumped along with every move.
    }

    // Mirrors `inputText` for the BasicTextField but tracks selection so we
    // can position the cursor (e.g. AFTER the leading "/" when the slash
    // button inserts it) — a plain String overload would reset cursor to 0
    // on every external write.
    var inputFieldValue by remember {
        mutableStateOf(androidx.compose.ui.text.input.TextFieldValue(""))
    }
    // T217-2: suppress IME commits arriving briefly after send. clearFocus
    // triggers finishComposingText, which makes voice/Pinyin IMEs commit
    // their pending candidate back through onValueChange even after we
    // cleared inputText. Drop those late commits during a short window.
    var lastSendTimeMs by remember { mutableStateOf(0L) }
    // [T-voice-mode-memory-refine-android] True when a voice recording started
    // since the composer was last cleared. The SEND is what commits the mode:
    // mic-start no longer writes "voice" (an accidental mic tap with no send
    // must not flip the default) — instead this flag is consulted on send.
    var voiceUsedSinceClear by remember { mutableStateOf(false) }
    // Shared by both send paths (send button / Enter): commit the composer
    // mode at send time — "voice" if this composition used voice, otherwise
    // "text" — then reset the tracker for the now-cleared composer.
    val noteSendForInputModePref: () -> Unit = {
        ComposerInputModePrefs.save(context, voice = voiceUsedSinceClear)
        voiceUsedSinceClear = false
        // [T-android-voice-correction] A send is the natural moment to mine
        // typed vocabulary: the message is committed, and the builder's own
        // hourly throttle makes the common case a no-op. Consent-gated and
        // fire-and-forget inside.
        com.openminis.app.speech.correction.VoiceCorrection.mineVocabularyIfNeeded(context)
    }
    // [T-android-send-no-autoscroll-behind-preview] Timestamp of the most
    // recent USER message append, stamped in LE(messages.size) so it covers
    // every origin (send button, Enter, RPC, enqueue-while-streaming). Used
    // as the follow-grace window for the reserve-change pin. Deliberately
    // separate from lastSendTimeMs above — that one also drives the 300ms
    // IME-residue suppression in the composer and must stay UI-send-only.
    var lastUserAppendMs by remember { mutableStateOf(0L) }
    // [T-android-stream-end-arm-race] Timestamp of the last streaming→idle
    // edge. Guards the position-driven userScrolledAway net against the final
    // markdown reflow that lands just after _isStreaming clears.
    var lastStreamEndMs by remember { mutableStateOf(0L) }
    // [T-android-stream-follow-deadband] Last distance-from-bottom the streaming
    // follow loop acted on, and when that distance last GREW. A shrinking
    // distance means the content got shorter mid-stream — almost always inline
    // markdown re-measuring (an inline-code chip closing changes the line's
    // height), not the user's content actually moving. See StreamFollowDeadband.
    var followLastDistPx by remember { mutableStateOf(0f) }
    var followLastGrowMs by remember { mutableStateOf(0L) }
    // [FEAT-261116-08] After a draft was moved in or out: no selection left over.
    androidx.compose.runtime.LaunchedEffect(ComposerMoveUndoSlot.caretToEnd) {
        if (ComposerMoveUndoSlot.caretToEnd > 0) {
            inputFieldValue = inputFieldValue.copy(selection = androidx.compose.ui.text.TextRange(inputFieldValue.text.length))
        }
    }
    androidx.compose.runtime.LaunchedEffect(inputText) {
        if (inputFieldValue.text != inputText) {
            // [T-android-slash-menu-align-ios-prepend] Honor a one-shot caret
            // override from the slash flow (prepend "/ " → caret 1; insert
            // "/<skill> " → caret after the prefix). Read-and-clear so it
            // applies exactly once; otherwise default the caret to the end
            // (existing behavior). Coerce into bounds defensively.
            val caret = viewModel.consumePendingCaret()?.coerceIn(0, inputText.length)
                ?: inputText.length
            inputFieldValue = androidx.compose.ui.text.input.TextFieldValue(
                text = inputText,
                selection = androidx.compose.ui.text.TextRange(caret),
                // T217: explicitly drop any pending IME composing buffer so voice
                // recognition / Pinyin candidates don't get re-committed back into
                // the field after send (mirrors iOS unmarkText in AIChatView.swift
                // updateUIView L5638).
                composition = null,
            )
        }
    }
    val inputFocusRequester = remember { androidx.compose.ui.focus.FocusRequester() }
    // Mirror of iOS `inputFocused` — needed so the swipe-up-on-empty-input
    // gesture only pops the keyboard when it's actually collapsed.
    var inputFocused by remember { mutableStateOf(false) }

    // --- Swipe-up-to-send (parity with iOS AIChatView.swift) ---------------
    // Drag progress 0..1 as fraction of the trigger distance. Drives the
    // floating send-arrow hint + "Release to send" capsule overlay. Only
    // updated while the input has non-empty text.
    var sendSwipeProgress by remember { mutableStateOf(0f) }
    // Live fingertip position inside the input bar (px). Hint floats ~60dp
    // above this point so it isn't hidden under the user's thumb.
    var sendSwipeLocation by remember { mutableStateOf(Offset.Zero) }
    val composerTouch = remember { arrayOf(Offset.Zero) }
    val previewTuck = remember(sessionId) { PreviewTuckState() }
    // [PAR-261101-15] The voice transcript is being edited with no room to spare.
    var voiceEditNeedsToolRow by remember { mutableStateOf(false) }
    val swipeThresholdPx = with(LocalDensity.current) { 120.dp.toPx() }
    // Match iOS: haptic + capsule full-opacity + release-fires-send all
    // engage at this fraction (below 1.0 so user gets earlier confirmation).
    val swipeArmFraction = 0.8f
    val swipeHapticOffsetPx = with(LocalDensity.current) { 60.dp.toPx() }
    val swipeArrowHalfPx = with(LocalDensity.current) { 17.dp.toPx() }
    val swipeHaptics = androidx.compose.ui.platform.LocalHapticFeedback.current

    val coroutineScope = rememberCoroutineScope()

    var showModelPicker by remember { mutableStateOf(false) }
    // [T-android-picker-provider-edit] Reopen the picker after a hand-off to
    // a provider's settings or Model Groups (iOS shows those over the picker).
    val reopenModelPickerOnResume = com.openminis.app.ui.components.rememberReopenOnResume {
        showModelPicker = true
    }
    // [T-android-modelpicker-stuck-ripple] Interaction source for the navbar
    // model-picker row, owned here so the press can be drained when the picker
    // closes. See the clickable's comment for why the release never arrives on
    // its own.
    // [T-android-modelpicker-stuck-ripple] The row owns an InteractionSource
    // that is REPLACED whenever the picker closes, rather than one whose
    // presses we try to cancel individually.
    //
    // Why replacement: opening the picker puts a modal sheet over this row, so
    // the pointer's UP never reaches the clickable — Compose emits
    // PressInteraction.Press with no matching Release and the ripple stays
    // lit, still visible after the sheet closes as a permanent grey highlight.
    //
    // The obvious fix (collect the interactions, remember the open presses,
    // emit Cancel for each on close) does NOT work reliably, and shipping it
    // was the first attempt: MutableInteractionSource's flow has replay=0 and
    // the collector is started by a LaunchedEffect coroutine, so a Press that
    // lands before that coroutine is dispatched is never observed. The
    // bookkeeping list is then empty, no Cancel is emitted, and the ripple
    // stays exactly as stuck as before — while the ripple's own internal
    // subscriber, registered during composition, did see it.
    //
    // Handing the clickable a brand-new source drops every interaction the old
    // one was holding, with no dependence on collector timing.
    var modelPickerInteractionGeneration by remember { mutableIntStateOf(0) }
    val modelPickerInteraction = remember(modelPickerInteractionGeneration) {
        MutableInteractionSource()
    }
    LaunchedEffect(showModelPicker) {
        if (!showModelPicker) modelPickerInteractionGeneration++
    }
    // [T-android-thinking-badge-navbar] Whether the thinking-level sheet
    // (opened by tapping the navbar thinking badge) is presented. Mirrors iOS
    // AIChatView.showThinkingLevelSheet.
    var showThinkingLevelSheet by remember { mutableStateOf(false) }
    var showAttachMenu by remember { mutableStateOf(false) }
    var showChatMenu by remember { mutableStateOf(false) }
    // [T-speed-tier] The "Speed ›" submenu, opened from the chat menu.
    var showSpeedMenu by remember { mutableStateOf(false) }
    var showSkillsSheet by remember { mutableStateOf(false) }
    // [T-mcp-integration-android] MCPs-in-Session sheet visibility.
    var showMcpsSheet by remember { mutableStateOf(false) }
    var showTokenUsageSheet by remember { mutableStateOf(false) }
    // T185: Move-to-session sheet visibility. Hoisted to the top of
    // ChatScreen so the trigger (capsule inside the composer) and the
    // sheet body (rendered later in the layout tree) share the same
    // backing state without needing fragile scope wiring.
    // [FEAT-261116-08] "Move to...": the picker, the merge question, the undo
    // bar and the entries' actions live in ComposerMoveState (ComposerMove.kt),
    // not in this function's body.
    val composerMove = rememberComposerMoveState(viewModel, sessionId, onMoveToSession)
    var showClearChatDialog by remember { mutableStateOf(false) }
    // [T-android-delete-from-here] Id of the message a pending "Delete From
    // Here" would cut at, or null when no confirmation is open. Holding the
    // id (rather than a boolean plus a separate field) keeps the dialog and
    // its target impossible to desynchronize.
    var deleteFromHereTargetId by remember { mutableStateOf<String?>(null) }
    // [T-android-compact-above] Id of the message a pending "Compact Above"
    // would summarize up to, or null when no confirmation is open. Same
    // id-as-state shape as deleteFromHereTargetId above.
    var compactAboveTargetId by remember { mutableStateOf<String?>(null) }
    // [T-new-chat-menu-entry] Confirmation gate for "New Chat" while the
    // current session is still streaming — stopping the running task needs
    // an explicit confirm; idle sessions skip the dialog entirely.
    var showNewChatStopDialog by remember { mutableStateOf(false) }
    // [T-multi-select-share] The open share picker's request, or null.
    var shareRequest by remember { mutableStateOf<com.openminis.app.ui.chat.share.ChatShareRequest?>(null) }
    val newChatTitle = stringResource(R.string.new_chat)
    // Long-press "Share Chat…" (a message's round preselected) and the "…" menu
    // (nothing preselected) open the same picker.
    val openSharePicker: (String?) -> Unit = { messageId ->
        shareRequest = com.openminis.app.ui.chat.share.buildChatShareRequest(viewModel, messageId, newChatTitle, context)
    }
    // [T-android-enhanced-cache] First-enable confirmation dialog visibility.
    var showEnhancedCacheDialog by remember { mutableStateOf(false) }

    // Bridge VM's slash-command "/clear" request into local Compose state so
    // the menu and slash-command entry points share a single confirmation
    // dialog instance. ack the VM flag immediately to avoid re-firing on
    // recomposition.
    val clearChatRequested by viewModel.clearChatConfirmRequested.collectAsState()
    LaunchedEffect(clearChatRequested) {
        if (clearChatRequested) {
            showClearChatDialog = true
            viewModel.ackClearChatConfirmRequest()
        }
    }

    // "Choose Photos & Videos" — uses the Photo Picker on Android 13+ via the
    // PickMultipleVisualMedia contract; AndroidX falls back to
    // ACTION_OPEN_DOCUMENT on older versions. Mirrors iOS PHPicker
    // (.imagesAndVideos, selectionLimit=50). T129: switched from single to
    // multi-select with a 50-item cap — picks above 50 are truncated and we
    // toast the user so they aren't silently dropped.
    val mediaPickerLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.PickMultipleVisualMedia(
            maxItems = ATTACHMENT_PICK_LIMIT,
        ),
    ) { uris: List<Uri> ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        val limited = uris.take(ATTACHMENT_PICK_LIMIT)
        for (uri in limited) {
            // [FIX-261121-01] (#593) An item the system gives no type for is
            // no longer taken for a JPEG: that sent anything unclassified (a
            // video included) down the path that reads the whole file into
            // memory. Its name's extension, then its first bytes, decide;
            // only a recognised picture is an image.
            val pickedName = getFileName(context, uri)
            val sniffed = AttachmentKindSniffer.classify(context.contentResolver.getType(uri), pickedName) {
                runCatching {
                    context.contentResolver.openInputStream(uri)?.use { input ->
                        val head = ByteArray(AttachmentKindSniffer.HEAD_BYTES)
                        val n = input.read(head)
                        if (n > 0) head.copyOf(n) else null
                    }
                }.getOrNull()
            }
            val mimeType = sniffed.mimeType
            val defaultName = when {
                sniffed.isImage -> "image.jpg"
                mimeType.startsWith("video/") -> "video.mp4"
                else -> "file"
            }
            val fileName = pickedName ?: defaultName
            viewModel.addAttachment(
                InputAttachment(
                    fileName = fileName,
                    uri = uri,
                    mimeType = mimeType,
                    // Videos are routed as DOCUMENT for now — vision pipeline only
                    // handles images today; videos still upload as raw files so
                    // tools that read them (e.g. ffmpeg) get the bytes.
                    kind = if (sniffed.isImage) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
                ),
            )
        }
        if (uris.size > ATTACHMENT_PICK_LIMIT) {
            android.widget.Toast.makeText(
                context,
                "Only the first $ATTACHMENT_PICK_LIMIT items were attached.",
                android.widget.Toast.LENGTH_SHORT,
            ).show()
        }
    }

    // "Take Photo" — Bug 1 in the MIUI feedback report had this silently
    // drop photos because the default TakePicture contract trusts
    // resultCode, and MIUI's camera occasionally returns CANCELED even
    // after writing the file (or OK with the file flushed late). We use
    // StartActivityForResult directly and trust the filesystem instead:
    // if the staging file has nonzero length, we got a photo.
    // [T-android-camera-rotate-lost-photo] MainActivity has no
    // configChanges="orientation", so capturing in one orientation and
    // returning in another RECREATES the Activity. These pending handles must
    // therefore survive the recreate — `remember` is reset on recomposition
    // after recreation, so the ActivityResult callback would see a null uri
    // and silently drop the just-taken photo (gallery picks are unaffected:
    // their result Uri arrives directly in-callback). `rememberSaveable`
    // persists through savedInstanceState: Uri is Parcelable; the staging
    // File is saved as its absolute path string and rebuilt on read.
    var pendingCameraUri by rememberSaveable { mutableStateOf<Uri?>(null) }
    var pendingCameraFilePath by rememberSaveable { mutableStateOf<String?>(null) }
    val cameraLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.StartActivityForResult()
    ) { result ->
        // [T-android-overlay-hide-camera] Release the overlay-suppress
        // gate as soon as we hear back from the camera Activity (success,
        // cancel, or system kill). Without this the floating overlay
        // would stay suppressed indefinitely after a single capture.
        com.openminis.app.service.SessionActivityTracker.setCameraSuppressActive(false)
        val uri = pendingCameraUri
        val file = pendingCameraFilePath?.let { java.io.File(it) }
        pendingCameraUri = null
        pendingCameraFilePath = null
        if (uri == null || file == null) return@rememberLauncherForActivityResult
        // Don't trust resultCode on MIUI — check the file.
        val ok = file.exists() && file.length() > 0
        if (ok) {
            val fileName = getFileName(context, uri) ?: file.name
            viewModel.addAttachment(
                InputAttachment(
                    fileName = fileName,
                    uri = uri,
                    mimeType = "image/jpeg",
                    kind = InputAttachment.Kind.IMAGE,
                ),
            )
        } else {
            AppLogger.warning(
                "Camera",
                "capture failed: rc=${result.resultCode}, file=${file.name} len=${file.length()}",
            )
            file.delete()
        }
    }
    val launchCamera: () -> Unit = {
        val (uri, file) = createCameraOutputUri(context)
        pendingCameraUri = uri
        pendingCameraFilePath = file.absolutePath
        val intent = android.content.Intent(
            android.provider.MediaStore.ACTION_IMAGE_CAPTURE,
        ).apply {
            putExtra(android.provider.MediaStore.EXTRA_OUTPUT, uri)
            addFlags(android.content.Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        // [T-android-overlay-hide-camera] Suppress the floating bg-overlay
        // BEFORE handing off to the system camera. The camera Activity
        // takes foreground, which by #451's rule would otherwise satisfy
        // "Minis backgrounded → show overlay" and the capsule would draw
        // on top of the viewfinder. Cleared in the ActivityResult callback.
        com.openminis.app.service.SessionActivityTracker.setCameraSuppressActive(true)
        runCatching { cameraLauncher.launch(intent) }
            .onFailure {
                AppLogger.warning("Camera", "launch failed: ${it.message}")
                // Launch never reached the camera Activity — release the
                // suppress flag here since the result callback won't fire.
                com.openminis.app.service.SessionActivityTracker.setCameraSuppressActive(false)
                pendingCameraUri = null
                pendingCameraFilePath = null
                file.delete()
            }
    }
    val cameraPermissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) launchCamera()
    }

    // App-icon quick action: when the user launched via
    // `minis://action/camera_chat`, auto-open the camera on first compose.
    // Consumed exactly once so re-entering the chat later does NOT re-trigger.
    // Voice variant lives next to the MicButton because it needs sttAvailable
    // — camera is always available so it can fire from the top-level scope.
    LaunchedEffect(sessionId) {
        val pending = com.openminis.app.deeplink.DeepLinkCoordinator
            .pendingChatAction.value
        if (pending == com.openminis.app.deeplink.DeepLinkCoordinator
                .ChatAction.OPEN_CAMERA
        ) {
            com.openminis.app.deeplink.DeepLinkCoordinator
                .consumePendingChatAction()
            val granted = ContextCompat.checkSelfPermission(
                context,
                android.Manifest.permission.CAMERA,
            ) == PackageManager.PERMISSION_GRANTED
            if (granted) launchCamera()
            else cameraPermissionLauncher.launch(android.Manifest.permission.CAMERA)
        }
    }

    // File picker launcher — T129: multi-select via OpenMultipleDocuments
    // (GetContent has no multi-select equivalent). The launch arg is now a
    // mime-type array; "*/*" stays as the wildcard. Selections above
    // ATTACHMENT_PICK_LIMIT are truncated with a toast so silent drops can't
    // happen. OpenMultipleDocuments returns persistable URIs by default
    // (good — survives process death better than the GetContent stream).
    val filePickerLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenMultipleDocuments()
    ) { uris: List<Uri> ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        val limited = uris.take(ATTACHMENT_PICK_LIMIT)
        for (uri in limited) {
            val fileName = getFileName(context, uri) ?: "file"
            val mimeType = context.contentResolver.getType(uri) ?: "application/octet-stream"
            val kind = if (mimeType.startsWith("image/")) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT
            viewModel.addAttachment(
                InputAttachment(fileName = fileName, uri = uri, mimeType = mimeType, kind = kind)
            )
        }
        if (uris.size > ATTACHMENT_PICK_LIMIT) {
            android.widget.Toast.makeText(
                context,
                "Only the first $ATTACHMENT_PICK_LIMIT files were attached.",
                android.widget.Toast.LENGTH_SHORT,
            ).show()
        }
    }

    // Android system permission launcher for agent tools (e.g. location).
    //
    // The launcher's `results` map can't be trusted alone: on several Android
    // versions `RequestMultiplePermissions` returns an empty map (or `false`
    // entries) for permissions that were already granted and thus didn't need
    // a dialog. Re-query the live permission state via checkSelfPermission to
    // decide success — this is what actually matters to the caller.
    val currentPermissionsRef = remember { mutableStateOf<Array<String>>(emptyArray()) }
    val androidPermissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestMultiplePermissions()
    ) { _ ->
        val perms = currentPermissionsRef.value
        val grantedNow = perms.isNotEmpty() && perms.any { p ->
            ContextCompat.checkSelfPermission(context, p) == PackageManager.PERMISSION_GRANTED
        }
        OffloadPermissionManager.respondToAndroidPermission(grantedNow)
    }
    val pendingAndroidPermission by OffloadPermissionManager.pendingAndroidPermission.collectAsState()
    LaunchedEffect(pendingAndroidPermission) {
        val req = pendingAndroidPermission ?: return@LaunchedEffect
        val perms = req.permissions.toTypedArray()
        // Short-circuit when everything's already granted — some OEM builds
        // launch a no-op dialog that still flashes on screen otherwise.
        val alreadyGranted = perms.isNotEmpty() && perms.any { p ->
            ContextCompat.checkSelfPermission(context, p) == PackageManager.PERMISSION_GRANTED
        }
        if (alreadyGranted) {
            OffloadPermissionManager.respondToAndroidPermission(true)
            return@LaunchedEffect
        }
        currentPermissionsRef.value = perms
        androidPermissionLauncher.launch(perms)
    }

    val tagScroll = "ChatScrollFollow"
    // Scroll wrappers used by every code path that mutates the LazyColumn
    // position. Kept as named lambdas so re-enabling per-call telemetry
    // (during a scroll-positioning regression) is a one-line edit here
    // instead of changing 20+ call sites. Currently silent.
    val tracedScrollToItem: suspend (source: String, idx: Int, off: Int) -> Unit = { source, idx, off ->
        // [T-android-top-drag-jump] Diagnostic for "which programmatic scroll
        // fights the user near the top". Muted via AppLogger's
        // `mutedDebugCategories` rather than deleted, so it can be switched
        // back on in one line — see [T-android-fab-up-anr], which found this
        // firing on a path that could run it hundreds of times in a single
        // frame while eagerly formatting six fields of layout state.
        AppLogger.debug("ScrollSrc") {
            "scrollToItem src=$source idx=$idx off=$off canBwd=${listState.canScrollBackward} firstIdx=${listState.firstVisibleItemIndex} firstOff=${listState.firstVisibleItemScrollOffset} inProgress=${listState.isScrollInProgress}"
        }
        com.openminis.app.diagnostics.StreamJitterProbe.scroll(source, idx)
        runCatching { listState.scrollToItem(idx, off) }
        Unit
    }
    val tracedScrollBy: suspend (source: String, delta: Float) -> Unit = { source, delta ->
        AppLogger.debug(
            "ScrollSrc",
            "scrollBy src=$source delta=$delta canBwd=${listState.canScrollBackward} firstIdx=${listState.firstVisibleItemIndex} firstOff=${listState.firstVisibleItemScrollOffset}",
        )
        runCatching { listState.scrollBy(delta) }
        Unit
    }
    // T-android-jank-profile: gate verbose scroll telemetry behind a constant
    // so every snapshotFlow / derivedStateOf body in this file can cheaply
    // skip the AppLogger.debug call (which builds a long format string and
    // writes a daily log file). Flip locally when debugging scroll behavior.
    val verboseScrollLogs = false

    // ─── T120: scroll-follow rewrite (supersedes T66 / T92 / T99 / T100 / T101 / T112) ───
    //
    // Five iterations of "fight the LazyColumn" (anchor lock, fling-settle
    // gate, isStreaming/lastToolCount/lastAwaiting force-follow LEs) never
    // truly stopped the streaming jitter. The pattern that works
    // for a Compose chat list:
    //
    //   1. Trust reverseLayout's native bottom anchor — do not call
    //      scrollToItem(0) on every streaming token.
    //   2. Auto-scroll only on TERMINAL events (user sends, IME opens,
    //      stream finishes) — never per-token.
    //   3. Treat "user scrolled away" as a derived value of the current
    //      list position, not a stateful flag mutated by a gesture flow.
    //   4. Provide a JumpToBottom FAB as the universal escape hatch
    //      (already present in this file).
    //
    // What was removed
    //   - Anchor-lock LaunchedEffect (T92 / T99 / T112) — Compose's
    //     reverseLayout already keeps a fixed item anchored, the lock
    //     was fighting that.
    //   - userScrolledAway state mutation in two snapshotFlow collectors —
    //     replaced by a single derivedStateOf<Boolean>.
    //   - LE(isStreaming) edge force-follow.
    //   - LE(lastToolCount) force-follow.
    //   - LE(lastAwaiting) force-follow.
    //   - LE(bottomReserve) inside the toolbar block.
    //   - LE(messages.size) for assistant/tool/system rows — only the
    //     user-send branch survives, because sending is the one event
    //     where "follow the new turn" is unambiguously the user's intent.
    //
    // What stayed
    //   - User-action scroll calls at the send button, retry buttons,
    //     and the JumpToBottom FAB — those are direct user intent.
    //   - reverseLayout=true on the LazyColumn — handles "stick to
    //     bottom while user is at bottom" natively.

    // T128: tightened from 90 dp to 32 dp.
    // 90 dp made the JumpToBottom FAB appear well before the user had
    // really left the bottom — users reported the "Quick to bottom" button
    // appearing too often. 32 dp is roughly half the floating tool-bar height, so the
    // visual definition of "at bottom" lines up with what the user sees.
    val nearBottomThresholdPx = with(LocalDensity.current) { 32.dp.toPx() }
    // T138 phase 2 v3: ground-truth bottom test via layoutInfo. If
    // LazyList currently renders the visual-bottom item (data-index 0
    // under reverseLayout) and its bottom edge sits within `threshold`
    // px of the viewport bottom, the user is visually at the bottom.
    // `firstVisibleItemIndex` is unreliable here: when a single message
    // emission expands into N tool / text flat items, firstVisible
    // drifts by N in one frame (logcat showed jumps of 5+ on a
    // multi-tool turn). Anchor on the rendered set instead.
    val isNearBottom = remember(listState, nearBottomThresholdPx) {
        derivedStateOf {
            val info = listState.layoutInfo
            val bottomItem = info.visibleItemsInfo.firstOrNull { it.index == 0 }
            val viewportEnd = info.viewportEndOffset
            val itemBottom = bottomItem?.let { it.offset + it.size } ?: Int.MIN_VALUE
            val gap = viewportEnd - itemBottom
            // T173: when the bottom row is taller than the viewport (e.g. one
            // big assistant message with code blocks), `gap` is permanently
            // hugely negative even when the user is anchored at the bottom —
            // because reverseLayout pins index 0's *bottom* to the viewport
            // bottom, but the item's geometric bottom is below the viewport
            // (it extends downward off-screen in layoutInfo terms). The
            // earlier `gap < threshold` test happened to be true in that
            // case, but it ALSO stayed true as the user scrolled up by
            // thousands of px — settle-after-interaction then snapped them
            // right back. Use the LazyListState anchor instead: under
            // reverseLayout, "at bottom" ⇔ index 0 is the first item AND
            // its scroll offset is within `threshold` px. Any drag upward
            // grows firstVisibleItemScrollOffset past threshold instantly,
            // so the user's intent flips into userScrolledAway.
            val firstIdx = listState.firstVisibleItemIndex
            val firstOff = listState.firstVisibleItemScrollOffset
            // [T-android-scroll-isnearbottom-bug] Anchor authority lives on
            // listState.firstVisibleItem(Index|ScrollOffset). Previous form
            // required `bottomItem != null` too, but during a fresh measure
            // pass visibleItemsInfo can transiently be empty even when the
            // user IS at the bottom (firstIdx=0 / firstOff=0). The empty
            // window read as "not at bottom" and propagated to:
            //   - reserve-change SKIP at the bottom (recovery yank lost)
            //   - scroll-to-bottom FAB shown on a session that's actually
            //     bottom-anchored
            //   - trailing-row pin gated on isNearBottom failing
            // Anchor on firstIdx/firstOff
            // alone — they survive the measure window.
            val result = firstIdx == 0 && firstOff <= nearBottomThresholdPx.toInt()
            // T-android-jank-profile: was logging on every scroll frame (this
            // is a derivedStateOf body — it re-runs when any of
            // listState.layoutInfo / firstVisibleItemIndex /
            // firstVisibleItemScrollOffset / canScrollForward / etc. change,
            // i.e. ~60 times/second during a scroll fling). String-building
            // + file write per frame measurably contributed to scroll jank.
            // Gate behind a debug toggle so the log path stays available for
            // future scroll-debugging sessions but doesn't ship by default.
            if (false) {
                AppLogger.debug(
                    tagScroll,
                    "isNearBottom: bottomVisible=${bottomItem != null} itemBottom=$itemBottom viewportEnd=$viewportEnd gap=$gap threshold=${nearBottomThresholdPx.toInt()} firstVisible=$firstIdx firstOffset=$firstOff canScrollForward=${listState.canScrollForward} canScrollBackward=${listState.canScrollBackward} totalItems=${info.totalItemsCount} visibleItems=${info.visibleItemsInfo.size} isScrollInProgress=${listState.isScrollInProgress} → $result",
                )
            }
            result
        }
    }
    // T170: derived "does content actually overflow the viewport?". Mirrors
    // iOS where `maxOffset > 0` naturally hides the FAB on short sessions.
    // Without this, an IME-driven synthetic drag-stop on a short chat could
    // pin the FAB on screen until the keyboard closed.
    val contentOverflows = remember(listState) {
        derivedStateOf {
            val info = listState.layoutInfo
            val viewportSize = info.viewportEndOffset - info.viewportStartOffset
            val canScroll = listState.canScrollForward || listState.canScrollBackward
            val moreItemsThanVisible = info.totalItemsCount > info.visibleItemsInfo.size
            val visibleSum = info.visibleItemsInfo.sumOf { it.size }
            val sumExceedsViewport = visibleSum > viewportSize
            val result = canScroll || moreItemsThanVisible || sumExceedsViewport
            // T-android-jank-profile: gate per-frame derivedStateOf logs.
            if (false) {
                AppLogger.debug(
                    tagScroll,
                    "contentOverflows: canScroll=$canScroll moreItems=$moreItemsThanVisible sumExceeds=$sumExceedsViewport visibleSum=$visibleSum viewport=$viewportSize total=${info.totalItemsCount} visible=${info.visibleItemsInfo.size} → $result",
                )
            }
            result
        }
    }

    // [T-android-scrollbtn-turn-walk] Per-index observed item sizes. These once
    // backed the up-button's isFarFromTop/isFarFromBottom gate (now removed in
    // favour of the shared !isNearBottom condition); they are retained because
    // the streaming-content glide still uses the running average to size its
    // per-frame scroll steps.
    //
    // The list is reverseLayout=true: index 0 is the NEWEST message (visual
    // bottom), the highest index is the OLDEST (visual top).
    // [T-android-scroll-to-first-message] Compose's LazyListLayoutInfo exposes
    // sizes of CURRENTLY visible items only — no contentSize / contentOffset
    // equivalent to iOS's UIScrollView. Earlier estimations (off-screen item
    // count × avg/min visible-item size) misfired badly because one assistant
    // message expands into many FlatChatItems (header, several markdown
    // blocks, tool blocks, typing indicator); the index count balloons out
    // of proportion to actual pixel distance, so the up-button kept popping
    // up right above the input bar when only a tool-block + header lay
    // off-screen.
    //
    // Instead we OBSERVE: every time an item enters the viewport, cache its
    // (index → size). As the user scrolls we accumulate ground truth for
    // every index we've ever seen. Distance to either end then = sum of
    // cached sizes for the off-screen indices we know about, plus the
    // visible items' real partial overhang. Indices we've never seen still
    // contribute zero — that's a strict lower bound, so we can only
    // under-show the button, never flash it near an end.
    val itemSizeByIndex = remember(listState) { mutableStateMapOf<Int, Int>() }
    LaunchedEffect(listState) {
        snapshotFlow { listState.layoutInfo.visibleItemsInfo }
            .collect { vis ->
                for (it in vis) {
                    val cached = itemSizeByIndex[it.index]
                    if (cached == null || cached != it.size) itemSizeByIndex[it.index] = it.size
                }
            }
    }
    // [T-android-scroll-fab-first-entry] Average observed item size, used to
    // estimate the height of indices we've never had on-screen. The pure
    // cache-only approach (b58e9515) was one-sided: belowSum (already-scrolled-
    // past items, cached) worked, but aboveSum summed indices we hadn't reached
    // yet, which are NEVER cached at the moment they're off-screen ABOVE — so
    // aboveSum stayed 0 forever and the up-button never appeared (logged:
    // aboveSum=0 across an entire top-scroll, even with all 68 items eventually
    // cached). Estimating unknown indices by the running average makes BOTH
    // ends symmetric and direction-independent. The average is a real measured
    // mean (not a wild min/avg-of-visible extrapolation that the commit comment
    // warned against), so it tracks actual pixel distance closely enough for a
    // one-viewport threshold.
    val avgItemSize = remember(listState, itemSizeByIndex) {
        derivedStateOf {
            val sizes = itemSizeByIndex.values
            if (sizes.isEmpty()) 0 else sizes.sum() / sizes.size
        }
    }
    // [T-android-scrollbtn-turn-walk] The isFarFromTop / isFarFromBottom pair
    // that used to live here is gone, mirroring iOS dcdec3c5: the up-button's
    // visibility is now the shared `!isNearBottom` condition, so the separate
    // one-viewport-from-both-ends estimation has no remaining consumer.
    // `itemSizeByIndex` / `avgItemSize` above are deliberately KEPT — the
    // streaming glide (LE(streaming-content)) still uses the running average to
    // size its per-frame steps.

    // T138 phase 2 v3: separate "user scrolled away" intent from listState
    // position. isNearBottom flips false during the transient window where
    // new items are inserted at index 0 but listState still anchors on the
    // previous item — that is NOT user intent. Drive auto-follow off
    // `userScrolledAway` which only toggles on real user drags.
    var userScrolledAway by remember { mutableStateOf(false) }
    // [FIX-261022-07 #443 #472] Keeps what a scrolled-away reader sees in place
    // when the anchor row grows or the keyboard resizes the list (ReadingAnchor.kt).
    val readingAnchor = remember(listState) { ReadingAnchor(listState, toggleAnchor) }
    readingAnchor.readerAway = { userScrolledAway }
    readingAnchor.scope = toggleAnchorScope

    // [T-android-scrollbtn-turn-walk] Up-button turn-walk state, mirroring iOS
    // `lastJumpedUserId` (dcdec3c5). Holds the id of the user message the
    // up-button last jumped to, so a REPEATED tap walks one turn further back
    // instead of re-landing on the same turn. Reset to null whenever the
    // anchoring context changes — manual drag, jump-to-bottom, message-list
    // change, or session switch — so the next tap re-anchors to whatever the
    // user is currently looking at rather than continuing a stale sequence.
    var lastJumpedUserId by remember(sessionId) { mutableStateOf<String?>(null) }

    // [T-android-scrollbtn-turn-walk] Content changed (new/removed messages) —
    // the turn-walk anchor may no longer line up, so restart it on the next tap.
    // iOS does this in its snapshot-apply path; on Android the equivalent
    // trigger is the message list itself changing identity/size.
    LaunchedEffect(messages.size) { lastJumpedUserId = null }

    // [T-android-scrollbtn-turn-walk] Up-button action: walk backwards through
    // the conversation one USER turn at a time (iOS `scrollToPreviousUserTurn`).
    // Replaces the old "jump to the very first message":
    //   - First tap: scroll to the user message of the turn the viewport is
    //     currently in (nearest user message at or above the visual top).
    //   - Repeated taps (no intervening drag / new message): each goes one
    //     turn further back.
    //   - Already at the first turn: stay put, no overscroll.
    // A browse action — it must NOT clear `userScrolledAway`, so streaming
    // doesn't yank the user back down after they jump up (same rationale as
    // iOS leaving scrollMode untouched).
    //
    // Index resolution goes through the LazyColumn's stable item KEYS
    // ("user:<id>", set in FlatChatItem.UserBubble) rather than arithmetic on
    // message indices. Two things make raw arithmetic wrong here: one message
    // flattens into MANY rows (header / markdown blocks / tool blocks), and a
    // conditional resume-banner item sits at index 0 ahead of items(), shifting
    // every subsequent index by one. Keys are immune to both.
    // [T-android-fab-up-anr] Position of every flattened row, by item key.
    //
    // Published by the flatten effect that builds `flatItems` (declared far
    // below, inside the LazyColumn's scope) so this function can resolve an
    // OFF-SCREEN target with a map lookup. Without it the only way to find a
    // row was to scroll the viewport onto it and re-read layoutInfo — see the
    // seek loop below for what that cost.
    //
    // A plain snapshot state, not derivedStateOf: it is written once per
    // flatten, and reading it here must not subscribe this lambda to
    // recomposition.
    val flatRowIndexByKey = remember(sessionId) { mutableStateOf<Map<String, Int>>(emptyMap()) }

    val scrollToPreviousUserTurn: suspend () -> Unit = scrollToPreviousUserTurn@{
        val info = listState.layoutInfo
        val visible = info.visibleItemsInfo
        if (visible.isEmpty()) return@scrollToPreviousUserTurn
        // Ordered oldest → newest list of user-message ids, matching the order
        // the user reads the conversation in.
        //
        // [T-android-fab-up-target] `rendersAsUserBubble()`, not `role ==
        // "user"`. Scheduled-task prompts and sub agent callbacks are written
        // with the user role but render as their own cards, so counting them
        // here aimed the walk at turns that have no `user:` row to land on —
        // the tap then either sat on the wrong content or fell through to
        // RESTORE and looked dead. Reported after sub agent cards shipped,
        // which is when these rows started appearing in quantity.
        val userIds = messages.filter { it.rendersAsUserBubble() }.map { it.id }
        if (userIds.isEmpty()) {
            // No user turns (rare) — fall back to the oldest item (the HIGHEST
            // index; see the orientation note below) so the button is never a
            // dead no-op.
            tracedScrollToItem("FAB-UP/no-user-turns", (info.totalItemsCount - 1).coerceAtLeast(0), 0)
            return@scrollToPreviousUserTurn
        }
        // Row-index orientation — measured on device, not inferred. Earlier
        // rounds of this feature flip-flopped because "reverseLayout=true" was
        // reasoned about instead of observed; the authoritative signal is each
        // visible item's `offset` (its pixel position in the viewport).
        //
        // A real dump (7-turn session, viewport spanning rows 8..23):
        //     idx  offset  kind      msg
        //      11     122  user      c4061ef7  (TURN5)
        //      15     461  user      4e2a5ad2  (TURN4)
        //      19     800  user      bfa090b0  (TURN3)
        //      23    1403  user      345b4a6c  (TURN2)
        //
        // Offset ASCENDS with index, so a HIGHER index sits LOWER on screen; and
        // the turn numbers DESCEND, so a HIGHER index is also OLDER. Both facts
        // hold at once because this list renders newest-at-top.
        //
        // Therefore:
        //   • visual top      = LOWEST visible index   (used here)
        //   • older / "back"  = HIGHER index           (used by the seek below)
        // Conflating those two — assuming the visual top must also be the
        // "back" direction — is what produced the wrong anchor in the previous
        // implementation.
        val topKey = visible.minByOrNull { it.index }?.key as? String
        // Map the top row back to its position in `messages`. Row keys are
        // "<kind>:<messageId>[:extra]", and some kinds append their own suffix
        // after the id (e.g. "mdblock:<id>:text_<id>_0:1"), so the id is the
        // segment between the FIRST and SECOND colon — not everything after the
        // first one.
        val topMessageId = topKey
            ?.split(':')
            ?.getOrNull(1)
            ?.takeIf { it.isNotEmpty() }
        // `messages` is a TAIL WINDOW (ChatViewModel.uiMessages + loadOlderMessages),
        // so the visible top row can belong to a message that is not loaded yet.
        // The top of the viewport is the OLDEST content on screen, so when it
        // resolves to nothing the user is at/above the start of the window —
        // anchor on the oldest loaded message (index 0) and let the walk proceed
        // from there.
        val topMsgIdx = topMessageId
            ?.let { id -> messages.indexOfFirst { it.id == id } }
            ?.takeIf { it >= 0 }
            ?: 0
        // The current turn's anchor = nearest user message AT OR ABOVE the top
        // row (searching backwards through the conversation).
        // [T-android-fab-up-target] Same predicate as `userIds` above — an
        // anchor that is not in that list makes `userIds.indexOf(walkFrom)`
        // return -1, and the walk then starts from the wrong end entirely.
        val currentAnchor = messages.take(topMsgIdx + 1).lastOrNull { it.rendersAsUserBubble() }?.id
            ?: userIds.first()
        // Decide the target — the rule from iOS `scrollToPreviousUserTurn`: if
        // the viewport is already at the anchor we last jumped to (the user has
        // seen this turn's start), step to the previous turn; otherwise land on
        // the current turn's anchor first.
        //
        // Android cannot re-derive the walk position from the viewport the way
        // iOS does, for two independent reasons — so once a walk has started we
        // always continue from `lastJumpedUserId`:
        //
        //  1. A LazyColumn CLAMPS at the end of its content. Near the oldest rows
        //     the target can't reach the top, `currentAnchor` recomputes to the
        //     same turn every tap, and the walk oscillates (device: taps 6/7
        //     flipping bfa090b0 <-> 345b4a6c).
        //  2. Top-aligning the landing (below) deliberately anchors the viewport
        //     on a NEWER row than the target, so the recomputed `currentAnchor`
        //     reads a turn NEWER than the one we just jumped to — the walk then
        //     bounced 9 -> 22 -> 9 -> 22 forever.
        //
        // `lastJumpedUserId` is cleared on drag / jump-to-bottom / new messages /
        // session switch, so this only ever chains genuine repeated taps; the
        // first tap after any of those still anchors off the viewport.
        val walkFrom = lastJumpedUserId?.takeIf { it in userIds } ?: currentAnchor
        val pos = userIds.indexOf(walkFrom)
        val steppedTarget = if (lastJumpedUserId == walkFrom && pos > 0) {
            userIds[pos - 1]
        } else {
            walkFrom
        }
        // [T-android-fab-up-skip-visible] Never "scroll" to a turn the user is
        // already looking at.
        //
        // `currentAnchor` is the nearest user message AT OR ABOVE the viewport
        // top, so when a user bubble is already on screen it IS the anchor —
        // and on the first tap (lastJumpedUserId == null) the target is the
        // anchor itself. The button then scrolls to a bubble that is already
        // visible, which reads as a dead tap: the transcript barely moves and
        // the user has to tap twice to go back one turn.
        //
        // Fix: treat every user turn currently rendered in the viewport as
        // "already seen" and walk further back until we find one that is not.
        // Only fully-visible bubbles count — a turn scrolled half off the top
        // edge is one the user has NOT finished reading, and jumping to it to
        // align its top edge is a genuine, useful move.
        //
        // Visibility is read from the pre-seek layout on purpose: the seek
        // below mutates the viewport, so anything derived afterwards would
        // describe where the search happened to stop, not where the user was.
        // [UI-261101-14] 0, the composer's top edge: below it a turn is behind the
        // composer. Under reverseLayout the viewport's start is its visual bottom.
        val viewportTop = 0
        // [UI-261101-07] Not the space behind the top bar: a turn there is not
        // readable. Under reverseLayout the end of the viewport is its visual top.
        val viewportBottom = info.viewportEndOffset - info.afterContentPadding
        val fullyVisibleUserIds: Set<String> = visible
            .asSequence()
            .filter { item ->
                val k = item.key as? String ?: return@filter false
                k.startsWith("user:") &&
                    item.offset >= viewportTop &&
                    item.offset + item.size <= viewportBottom
            }
            .mapNotNull { (it.key as? String)?.removePrefix("user:")?.takeIf { id -> id.isNotEmpty() } }
            .toSet()

        val target = if (steppedTarget in fullyVisibleUserIds) {
            // Walk back (toward older turns = LOWER index in `userIds`, which is
            // ordered oldest → newest) past every turn already on screen. If all
            // of them are visible we stop at the oldest — `scrollToItem` clamps,
            // so this stays a harmless no-op at the start of the conversation
            // rather than an overscroll.
            var i = userIds.indexOf(steppedTarget)
            while (i > 0 && userIds[i] in fullyVisibleUserIds) i--
            userIds[i]
        } else {
            steppedTarget
        }
        // Resolve the target user bubble's row index by its stable key.
        //
        // The flat-item list is built inside the LazyColumn's own scope and is
        // not reachable from here, so an off-screen target has to be found by
        // walking the viewport toward it. Two things make that delicate, and
        // both were observed failing on device before this shape:
        //
        //  1. The seek MUTATES the viewport. The anchor must therefore be
        //     computed BEFORE any seeking (it is — `currentAnchor` above is
        //     derived from the pre-seek layout), or every tap re-anchors to
        //     wherever the previous tap's seek happened to stop and the walk
        //     never advances.
        //  2. A seek that overshoots to the oldest row leaves the list unable
        //     to scroll further; if the target still isn't found we must
        //     RESTORE the original position rather than strand the user at the
        //     top of the transcript.
        val targetKey = "user:$target"
        fun indexOfTargetKey(): Int? =
            listState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == targetKey }?.index

        val restoreIndex = listState.firstVisibleItemIndex
        val restoreOffset = listState.firstVisibleItemScrollOffset
        // [T-android-fab-up-anr] Ask the flattened list where the row IS,
        // before considering any seek. This is a hash lookup against the same
        // keys the LazyColumn renders, so it resolves an off-screen target for
        // free and the common case becomes exactly one scrollToItem.
        //
        // The map holds positions within `flatItems`; the LazyColumn puts up to
        // two conditional items (compact progress, resume banner) ahead of
        // items(), so those positions are offset from real row indices. Rather
        // than re-derive that condition here — where it would silently rot the
        // day someone adds a third leading item — measure it from what is
        // actually on screen: any visible row whose key the map knows gives the
        // delta directly.
        // The list is rendered `flatItems.asReversed()`, so a row index counts
        // from the NEWEST row while the map counts from the oldest. Measuring
        // `item.index - flatPos` therefore captured the wrong relationship
        // entirely: on device it produced offset=-17 and a target row of -17,
        // which scrollToItem clamps to the very top — the button jumped to the
        // start of the conversation instead of the previous turn.
        //
        // The real relationship is `row = (lastFlat - flatPos) + leading`,
        // where `leading` is however many conditional items (compact progress,
        // resume banner) sit ahead of items(). Only `leading` has to be
        // measured, and it is still measured rather than re-derived, for the
        // reason below.
        val lastFlat = (flatRowIndexByKey.value.size - 1).coerceAtLeast(0)
        val leadingItemCount: Int? = visible.firstNotNullOfOrNull { item ->
            (item.key as? String)
                ?.let { flatRowIndexByKey.value[it] }
                ?.let { flat -> item.index - (lastFlat - flat) }
        }
        var targetIndex = indexOfTargetKey()
            ?: flatRowIndexByKey.value[targetKey]?.let { flat ->
                leadingItemCount?.let { lead -> (lastFlat - flat) + lead }
            }?.takeIf { it >= 0 }
        // [T-android-fab-up-target] Decision trace. Every input to the choice
        // in one line, so a tap that lands wrong can be diagnosed from a log
        // instead of guessed at: which turn was picked and why, whether the
        // map resolved it, and what the viewport looked like beforehand.
        AppLogger.debug("ScrollSrc") {
            "FAB-UP decide anchor=${currentAnchor?.take(8)} walkFrom=${walkFrom.take(8)} " +
                "stepped=${steppedTarget.take(8)} target=${target.take(8)} " +
                "pos=$pos/${userIds.size} lastJumped=${lastJumpedUserId?.take(8)} " +
                "visibleUserIds=${fullyVisibleUserIds.size} " +
                "targetIndex=$targetIndex viaMap=${flatRowIndexByKey.value[targetKey]} " +
                "lead=$leadingItemCount lastFlat=$lastFlat mapSize=${flatRowIndexByKey.value.size} " +
                "firstVisible=${listState.firstVisibleItemIndex} total=${info.totalItemsCount}"
        }
        var guard = 0
        // Scan every row until the target's key shows up.
        //
        // The previous seek walked only toward HIGHER indices in viewport-sized
        // strides, and that produced the user's dead tap: opening a long test
        // session and dragging slightly left the viewport on rows 0..8 with the
        // target user bubble at row 9 — just BELOW it. The stride seek jumped
        // 17 -> 41, straight past the target, found nothing, and fell into
        // RESTORE (a visible no-op).
        //
        // Direction genuinely cannot be assumed: `currentAnchor` is the nearest
        // user message at or above the viewport TOP, and how far its row sits
        // from the current window depends entirely on how tall the intervening
        // tool / thinking / shell-output blocks are — which in real
        // conversations is wildly variable (one assistant message in this
        // session spans rows 23..46). Sweeping the whole list from the top is
        // direction-free and cannot step over the target.
        //
        // [T-android-fab-up-anr] But "each step is just a layout pass" was the
        // mistake: every `scrollToItem` forces a full Compose measure+layout,
        // and this ran up to 200 of them synchronously in one frame on the main
        // thread. On a Pixel 4a it blew the 5s input-dispatch deadline and
        // ANR'd on the tap itself (22:28 trace: 80% CPU in-app, zero memory
        // pressure — real compute, not swapping). Sub-agent conversations made
        // it reachable: their cards add rows AND each row is a nested layout,
        // so both factors of `probes x cost-per-probe` grew at once.
        //
        // The map lookup above resolves the target directly, so this is now a
        // fallback for the window where a flatten has not published yet. The
        // budget is small deliberately: a handful of probes still finds a
        // nearby target, and giving up early is far better than freezing the
        // UI — an unfound target already has a defined outcome (RESTORE, a
        // no-op tap) rather than a wrong jump.
        if (targetIndex == null) {
            val maxIdx = (info.totalItemsCount - 1).coerceAtLeast(0)
            var probe = 0
            while (targetIndex == null && probe <= maxIdx && guard++ < MAX_FAB_UP_SEEK_PROBES) {
                tracedScrollToItem("FAB-UP/seek", probe, 0)
                targetIndex = indexOfTargetKey()
                // Advance past whatever is now on screen rather than one row at
                // a time, but never skip ahead of the rows we have inspected.
                val hi = listState.layoutInfo.visibleItemsInfo.maxByOrNull { it.index }?.index
                probe = (hi ?: probe) + 1
            }
        }
        if (targetIndex == null) {
            // Target never materialised — undo the seek so the button is a
            // no-op rather than a jump to the very top.
            AppLogger.debug("ScrollSrc") {
                "FAB-UP RESTORE — target=${target.take(8)} never resolved after $guard probe(s)"
            }
            tracedScrollToItem("FAB-UP/restore", restoreIndex, restoreOffset)
            return@scrollToPreviousUserTurn
        }
        AppLogger.debug("ScrollSrc") {
            "FAB-UP LAND target=${target.take(8)} row=$targetIndex probes=$guard"
        }
        lastJumpedUserId = target
        val landIndex: Int = targetIndex
        // Land the user bubble's TOP edge just under the header — iOS's
        // `scrollToItem(at: .top)`.
        //
        // Uses the scrollOffset overload directly: it is defined against the
        // layout direction, so no sign has to be inferred and no stepping /
        // scrollBy feedback loop is needed (both were tried and failed — anchor
        // granularity is ~130px, far coarser than the residual gap).
        //
        // Calibrated on device (Pixel 4a, a long test session, 148px row, 1646px
        // viewport) by sweeping the parameter and reading the bubble's physical
        // top-y from uiautomator:
        //     scrollOffset  -400  ->  y=1254
        //     scrollOffset  -800  ->  y= 854
        //     scrollOffset -1200  ->  y= 454
        // A clean line, slope +1: screen_y = scrollOffset + 1654. Solving for a
        // top edge just under the header (header bottom y=304) gives -1324,
        // which measured EXACTLY y=330 height=65 (unclipped), and -1300 measured
        // y=354 — both matching the model.
        //
        // Rewritten against runtime quantities so nothing is device-specific:
        // scrollOffset = rowSize - viewportHeight + beforeContentPadding, where
        // beforeContentPadding is the space the list already reserves for the
        // floating header.
        val vpH = listState.layoutInfo.viewportSize.height
        // Row height must come from the item itself: it varies per bubble, and
        // the offset has to account for it. Position once to materialise the row,
        // read its size, then place it precisely.
        tracedScrollToItem("FAB-UP/turn-walk", landIndex, 0)
        val rowSize = listState.layoutInfo.visibleItemsInfo
            .firstOrNull { it.key == targetKey }?.size ?: 0
        // The inset is the LazyColumn's own top content padding, which is exactly
        // the space reserved for the floating header — so the bubble comes to
        // rest just below it rather than behind it. Taken from layoutInfo rather
        // than hardcoded, so it follows the header/status-bar height on any
        // device.
        val headerInset = listState.layoutInfo.beforeContentPadding
        // [UI-261101-07] The viewport now runs behind the top bar: the space
        // reserved for the bar is the list's after-content padding (the visual
        // top under reverseLayout), and the bubble rests below it.
        val topOffset = rowSize - vpH + headerInset + listState.layoutInfo.afterContentPadding
        tracedScrollToItem("FAB-UP/turn-walk-top", landIndex, topOffset)
    }

    // [T-android-scroll-fab-reversed] TEMP diagnostic — capture BOTH FABs'
    // gates so we can verify the matrix (bottom=none, middle=both, top=down
    // only) and why the down-FAB is missing at the top. Remove after fix.
    LaunchedEffect(listState) {
        snapshotFlow {
            val up = !isNearBottom.value && messages.isNotEmpty()
            val down = userScrolledAway && contentOverflows.value && messages.isNotEmpty()
            "FABs up=$up down=$down | nearBottom=${isNearBottom.value} lastJumped=${lastJumpedUserId?.take(8)} scrolledAway=$userScrolledAway overflow=${contentOverflows.value} canFwd=${listState.canScrollForward} canBwd=${listState.canScrollBackward}"
        }.collect { AppLogger.debug("ScrollFAB2", it) }
    }

    // T-drag-send-queue: shared send-or-enqueue handler used by BOTH the
    // send-button tap and the swipe-up-to-send drag. Routes through
    // `viewModel.sendMessage(...)` which internally dispatches to
    // `enqueuePrompt()` when `_isStreaming.value` is true, so the message is
    // queued rather than dropped when the agent loop is mid-flight. Slash-
    // command input short-circuits to the command runner (mirrors the tap
    // path). Caller decides whether to invoke this — gating (canActivate,
    // armFraction, swipedUp) stays at the call site.
    // [T-android-hwkeyboard-keep-focus] With a physical keyboard attached,
    // dropping focus after a send is wrong: there is no on-screen keyboard
    // occupying half the display to reclaim, and the user's hands are already
    // on the keys — they expect to type the next message immediately, the way
    // every desktop chat client behaves. Without this a hardware-keyboard user
    // has to reach up and tap the composer again after every single send.
    //
    // Read from Configuration rather than an input-device scan: `qwerty` +
    // `keysexposed` is exactly the state Android already tracks for this, it
    // updates live when a Bluetooth keyboard connects or a cover folds shut,
    // and it recomposes the caller for free. Verified on a Mate Pad, which
    // reports `keysexposed-qwerty` with its keyboard attached.
    // [T-android-hwkeyboard-virtual-false-positive] Decided from the actual
    // input devices, not Configuration.keyboard: that flag is also raised by
    // VIRTUAL alphabetic devices — a `scrcpy --keyboard=uhid` session was
    // enough to make a touch-only Pixel 4a stop dismissing the IME after
    // every send. See HardwareKeyboard for the rule.
    val hasHardwareKeyboard = com.openminis.app.ui.components.rememberHasHardwareKeyboard()

    /**
     * [T-android-hwkeyboard-keep-focus] Release the composer after a send —
     * except on a hardware keyboard, where focus is kept so the user can keep
     * typing. Centralised so every send path makes the same choice; there are
     * four of them (button, Enter, slash-command via either) and they had
     * drifted into repeating the same two lines.
     */
    val releaseComposerAfterSend: () -> Unit = {
        if (!hasHardwareKeyboard) {
            keyboardController?.hide()
            focusManager.clearFocus()
        }
    }

    val stashPaste: (String) -> String = { pasted ->
        if (pasted.length > PASTE_AS_FILE_THRESHOLD) {
            if (viewModel.stashPastedTextAsFile(pasted) != null) {
                ""
            } else {
                viewModel.stashPastedText(pasted)
            }
        } else {
            viewModel.stashPastedText(pasted)
        }
    }

    // [PAR-261101-14] The voice panel's Paste. The clipboard is read here, on
    // the tap, and never while building the menu (iOS f66786de5: a pasteboard
    // read in a view's body hung the main thread into the watchdog). Images
    // when there are any, otherwise text, which folds like a typed paste.
    val pasteIntoComposer: () -> Unit = paste@{
        val manager = context.getSystemService(android.content.Context.CLIPBOARD_SERVICE)
            as android.content.ClipboardManager
        val clip = runCatching { manager.primaryClip }.getOrNull()
        if (clip == null || clip.itemCount == 0) {
            com.openminis.app.logging.AppLogger.info("Voice", "[voice-paste] clipboard is empty")
            return@paste
        }
        val images = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
            .mapNotNull { uri -> context.contentResolver.getType(uri)?.takeIf { it.startsWith("image/") }?.let { uri to it } }
        if (images.isNotEmpty()) {
            for ((uri, mimeType) in images) {
                viewModel.addAttachment(
                    InputAttachment(
                        fileName = getFileName(context, uri) ?: "image.jpg",
                        uri = uri,
                        mimeType = mimeType,
                        kind = InputAttachment.Kind.IMAGE,
                    ),
                )
            }
            return@paste
        }
        val text = clip.getItemAt(0).coerceToText(context)?.toString().orEmpty()
        if (text.isEmpty()) {
            com.openminis.app.logging.AppLogger.info("Voice", "[voice-paste] clipboard holds nothing to paste")
            return@paste
        }
        val joined = inputFieldValue.text + text
        val value = foldLongPasteIfNeeded(
            old = inputFieldValue,
            new = androidx.compose.ui.text.input.TextFieldValue(joined, androidx.compose.ui.text.TextRange(joined.length)),
            stash = stashPaste,
        )
        inputFieldValue = value
        viewModel.setInputText(value.text)
        viewModel.updateSlashMenuState(value.text)
    }

    val performSendOrEnqueueNow: (String) -> Unit = handler@{ rawText ->
        if (viewModel.tryExecuteInputAsSlashCommand(rawText)) {
            viewModel.setInputText("")
            releaseComposerAfterSend()
            return@handler
        }
        lastSendTimeMs = System.currentTimeMillis()
        // [T-android-slash-send-keeps-text] A send always ends the slash session.
        //
        // Tapping the "/" button over existing text puts the composer into
        // "over-content" mode: it prepends "/ " (so "hello" becomes "/ hello")
        // and stashes the original in savedInputBeforeSlash so every exit path
        // can restore it. But SEND was not one of those exit paths — it cleared
        // the text while leaving the stash and the open menu behind, so the
        // just-sent body was restored into the composer and the user saw their
        // message both sent AND still sitting in the input.
        //
        // Clearing the session here, before the text is cleared, makes send a
        // proper terminal exit: nothing is left to restore. The dismiss and
        // command-row paths keep their own restore behaviour untouched.
        viewModel.endSlashSessionForSend()
        viewModel.setInputText("")
        releaseComposerAfterSend()
        viewModel.sendMessage(rawText)
        noteSendForInputModePref()
        userScrolledAway = false
        coroutineScope.launch {
            tracedScrollToItem("SEND-PATH/initial", 0, 0)
            kotlinx.coroutines.delay(100)
            tracedScrollToItem("SEND-PATH/settle", 0, 0)
        }
    }
    // [T-voice-send-waits-for-asr] Second half of a send deferred until voice
    // input finished. The transcript reaches the composer through the panel's
    // callbacks, so copy the final transcript over explicitly before deciding,
    // then send (or enqueue, while a reply runs — sendMessage routes that)
    // exactly as the tap would have.
    val submitAfterVoice: () -> Unit = {
        val transcript = com.openminis.app.ui.chat.voice.VoiceSendGate.transcript
        if (com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive &&
            transcript.isNotEmpty() && viewModel.inputText.value != transcript
        ) {
            viewModel.setInputText(transcript)
            viewModel.updateSlashMenuState(transcript)
        }
        val text = viewModel.inputText.value
        if (text.isNotBlank() || viewModel.attachments.value.isNotEmpty()) {
            performSendOrEnqueueNow(text)
        } else {
            AppLogger.info("VoiceSend", "[voice-send] nothing to send after recognition finished")
        }
    }
    // [T-voice-send-waits-for-asr] Every send entry goes through this gate:
    // while voice mode still owes text (mic capturing, audio held below the
    // segment minimum, a transcription in flight) the send waits for it
    // instead of clearing the composer — which cancelled the capture and lost
    // the last sentence spoken before the tap.
    val deferSendUntilVoiceFinished: () -> Boolean = {
        com.openminis.app.ui.chat.voice.VoiceSendGate.deferSendIfOwed(coroutineScope, context) {
            submitAfterVoice()
        }
    }
    val performSendOrEnqueue: (String) -> Unit = handler@{ rawText ->
        if (deferSendUntilVoiceFinished()) return@handler
        performSendOrEnqueueNow(rawText)
    }
    // T196: timestamp of the last drag-stop. The streaming auto-follow LE
    // below has three stages (initial scroll → re-pin after frame → settle
    // after 220 ms) any of which can fire on the *next* token after a drag
    // ends. When the user drags down while already near the bottom,
    // userScrolledAway never flips true, so without this grace window the
    // three stages all run on the next chunk and the user sees the chat
    // "jump back" three times. 1 s covers a typical fling settle (~500-
    // 800 ms) plus a small buffer; the user can re-engage follow at any
    // time by scrolling all the way to the bottom (LE(isNearBottom) above
    // resets userScrolledAway).
    var lastInterruptMs by remember { mutableStateOf(0L) }
    // [T-android-composer-input-blocked-while-streaming] True only while the
    // user's FINGER is actively dragging the message list. Programmatic scrolls
    // (the streaming auto-follow glide, settle, pin-to-bottom) go through
    // `listState.scroll { }` / `scrollToItem`, which set
    // `listState.isScrollInProgress = true` but emit NO DragInteraction. So a
    // gesture-only signal lets us distinguish "user scrolled the transcript"
    // (should dismiss the keyboard) from "streaming auto-followed" (must NOT
    // touch focus). Without this the keyboard closed itself mid-stream and
    // dropped the in-flight keystroke (the reported "can't type while
    // streaming" bug).
    var isUserDragging by remember { mutableStateOf(false) }
    readingAnchor.keepOnResize = { userScrolledAway || isUserDragging }
    LaunchedEffect(listState) {
        listState.interactionSource.interactions.collect { interaction ->
            // T-android-jank-profile: drag interactions fire on every drag
            // event during a scroll (Press / Cancel / Stop). String-building
            // logs here added measurable load. Gate behind a constant.
            when (interaction) {
                is androidx.compose.foundation.interaction.DragInteraction.Start -> {
                    isUserDragging = true
                    // [T-android-scrollbtn-turn-walk] A manual drag breaks the
                    // up-button's turn-walk chain: the next tap should re-anchor
                    // to wherever the user landed, not continue the old sequence.
                    lastJumpedUserId = null
                }
                is androidx.compose.foundation.interaction.DragInteraction.Stop -> {
                    isUserDragging = false
                    lastInterruptMs = System.currentTimeMillis()
                    val nowAtBottom = isNearBottom.value
                    val newScrolledAway = !nowAtBottom
                    if (newScrolledAway != userScrolledAway) {
                        userScrolledAway = newScrolledAway
                    }
                }
                is androidx.compose.foundation.interaction.DragInteraction.Cancel ->
                    isUserDragging = false
                else -> Unit
            }
        }
    }
    // [T-android-userask-edge-bounce] A scroller nested in the list (the
    // pending user_ask card's body) hands its leftover drag to the list at
    // its edge. That arrives as a raw delta: isScrollInProgress stays false
    // and there is no DragInteraction, so the follow-bottom code did not see
    // a user scroll and snapped the list back each frame. This connection
    // sits above the list's own scrollable, so it sees every nested delta on
    // its way up; it records the child-driven ones and, when that gesture
    // ends, applies the rule a finger lifted from the list itself gets.
    var childScrollGestureOpen by remember { mutableStateOf(false) }
    var lastChildScrollMs by remember { mutableStateOf(0L) }
    val childScrollWatch = remember(listState) {
        object : androidx.compose.ui.input.nestedscroll.NestedScrollConnection {
            override fun onPreScroll(
                available: Offset,
                source: androidx.compose.ui.input.nestedscroll.NestedScrollSource,
            ): Offset {
                if (ChatNestedScrollFollow.isChildUserScroll(
                        source == androidx.compose.ui.input.nestedscroll.NestedScrollSource.UserInput,
                        available.y,
                        isUserDragging,
                    )
                ) {
                    childScrollGestureOpen = true
                    lastChildScrollMs = System.currentTimeMillis()
                }
                return Offset.Zero
            }

            override suspend fun onPostFling(
                consumed: androidx.compose.ui.unit.Velocity,
                available: androidx.compose.ui.unit.Velocity,
            ): androidx.compose.ui.unit.Velocity {
                if (childScrollGestureOpen) {
                    childScrollGestureOpen = false
                    lastInterruptMs = System.currentTimeMillis()
                    val away = ChatNestedScrollFollow.scrolledAwayAfterGesture(isNearBottom.value)
                    if (away != userScrolledAway) userScrolledAway = away
                    AppLogger.debug("ScrollFollow", "child scroll gesture ended scrolledAway=$away")
                }
                return androidx.compose.ui.unit.Velocity.Zero
            }
        }
    }
    // Re-engage follow whenever the user (manually or via FAB) returns
    // the viewport to the bottom.
    //
    // [T-android-stream-end-anchor-jump] Gate the clear on RECENT USER
    // INTERACTION. Without this, the final markdown re-render at the
    // streaming→idle edge briefly collapses the last assistant row's height
    // (large code blocks / tables / images finalizing their layout), which
    // clamps firstVisibleItemScrollOffset within the nearBottomThreshold for
    // one frame. isNearBottom flips true, this LE clears userScrolledAway,
    // and the stream-end settle LE — whose live-anchor check sees the same
    // bogus near-bottom offset — then scrollToItem()s the user back to
    // wherever the layout collapse parked them (often the start of the
    // current user message, because that's the "first content row" the
    // settle LE pins on). Only accept the clear when the user actually
    // dragged into this position recently — a real return-to-bottom gesture
    // always trails a DragInteraction.Stop, which lastInterruptMs records.
    // FAB taps also work because the FAB onClick path resets userScrolledAway
    // directly (line 1124) and never relies on this LE.
    LaunchedEffect(isNearBottom.value) {
        if (isNearBottom.value && userScrolledAway) {
            val sinceDragMs = System.currentTimeMillis() - lastInterruptMs
            // KEEP userScrolledAway when no recent drag — the at-bottom
            // reading came from a stream-end layout reflow, not a real
            // return-to-bottom gesture.
            if (sinceDragMs > 1500L) return@LaunchedEffect
            userScrolledAway = false
        }
    }
    // T169 / T170: an IME show/hide animates the LazyColumn's content area,
    // which can briefly register as a synthetic drag-stop and flip
    // userScrolledAway=true even though the user never actually scrolled.
    //
    // T170: only force-reset when we're actually back at the bottom. Earlier
    // behaviour of unconditionally clearing userScrolledAway hid the FAB on
    // users who had scrolled up to read history and then opened the keyboard
    // to send a follow-up — auto-follow then yanked them away from where
    // they were reading.
    val imeBottomPx = WindowInsets.ime.getBottom(LocalDensity.current)
    LaunchedEffect(imeBottomPx) {
        if (userScrolledAway && isNearBottom.value) userScrolledAway = false
    }
    // [T-android-tool-autoscroll] Start-of-turn edge from ViewModel: resume() /
    // retryLast() / retryFromMessage() / rerunFromToolBlock() emit Unit on
    // forceScrollToBottom because they don't append a new user-message row, so
    // LE(messages.size) below skips them. Without this collector the "Minis is
    // thinking…" placeholder stays parked behind the input bar until the first
    // streamed token finally bumps the auto-follow tuple.
    LaunchedEffect(listState, viewModel) {
        viewModel.forceScrollToBottom.collect {
            // Match the user-send path: clear any prior "scrolled away" flag
            // so the streaming auto-follow stays active for the new turn.
            userScrolledAway = false
            tracedScrollToItem("FORCE-SCROLL-TO-BOTTOM(resume/retry/rerun)", 0, 0)
        }
    }
    // Auto-scroll on user-send: explicit "show me the next response"
    // gesture, fires regardless of current scroll position.
    LaunchedEffect(messages.size) {
        val lastMsg = messages.lastOrNull() ?: return@LaunchedEffect
        // [T-android-snap-real-sends-only] Only something the user sent
        // (a user bubble - including a prompt queued while a turn runs) may
        // pull the list to the bottom. Sub agent callbacks and scheduled-task
        // fires are also written with role "user" but render as cards; one
        // of them starting a turn used to yank a user who was reading
        // history down to the bottom.
        if (!lastMsg.rendersAsUserBubble()) return@LaunchedEffect
        // T255: catch-all reset so any user-message append path
        // (send button / Enter / enqueue-while-streaming / future
        // entry points) restores auto-follow even if a call-site reset
        // was missed.
        lastUserAppendMs = System.currentTimeMillis()
        userScrolledAway = false
        tracedScrollToItem("LE(messages.size)USER-SEND-SNAP", 0, 0)
    }
    // T128: streaming auto-follow when the user is at the bottom.
    //
    // T120 removed all per-token scroll calls assuming reverseLayout
    // would keep the bottom pinned natively. That's true for *new
    // LazyList items*, but a streaming text block grows by appending
    // characters into the same index-0 message item — its height
    // increases while LazyListState keeps firstVisibleItemIndex=0
    // and offset=0, so the new tokens push out below the viewport
    // (and behind the floating tool thumbnail). Result: users at the
    // bottom watched the FAB pop up, tapped it, and immediately had
    // to tap again as the next chunk landed.
    //
    // T170: align with iOS three-stage pin (initial scroll → wait for
    // layoutIfNeeded → re-pin to catch async self-sizing). After
    // scrollToItem(0) we await one frame then re-pin, which catches the
    // common case of a tool-pill + typing indicator inserted in the same
    // recomposition: the first scroll pins to the pre-grow position, the
    // second pin captures the post-self-sizing height. Suppressed when
    // the user is currently dragging — never compete with active touch.
    // T256: streaming auto-follow via snapshotFlow + conflate + sample.
    // Replaces the per-token `LaunchedEffect(lastAssistantStreamingKey)`
    // that pegged the Pixel 4a UI thread (95p frame 77ms / 29% janky) by
    // restarting the entire 3-stage scroll dance on every token. The new
    // pipeline:
    //   1. snapshotFlow emits a tuple per recomposition rather than the
    //      raw content string — content-length comparison is cheap.
    //   2. conflate() drops intermediate ticks the collector never saw.
    //   3. sample(150L) caps follow rate to ~6.5 Hz, matching iOS's
    //      80ms scroll-coalesce + 100ms layout-flush combined gate.
    // Stage 2 (frame settle) and stage 3 (220ms offset clip) move into a
    // separate edge-triggered LE that fires once per stream END, not per
    // token — async self-sizing / image height settling needs the safety
    // net but not at 50ms cadence.
    LaunchedEffect(listState, userScrolledAway) {
        // T-streaming-side-channel: combine the canonical messages flow
        // with streamingById so growth signals (content length, toolBlocks
        // count, awaiting flag) reflect the live stream — otherwise the
        // auto-follow scroll-to-bottom stops firing during a turn because
        // messages no longer ticks per token.
        kotlinx.coroutines.flow.combine(
            snapshotFlow { messages },
            viewModel.streamingById,
        ) { msgs, stream ->
            // [T-android-stream-overlay-subset] Only the streaming messages are
            // needed to find the live assistant turn; the untouched prefix never
            // holds a newer assistant than the one currently streaming. Falling
            // back to the full list when nothing streams keeps the pre-turn and
            // just-finalized frames correct.
            val effective = if (stream.isEmpty()) msgs else streamingOverlaySubset(msgs, stream)
            val m = effective.lastOrNull { it.role == "assistant" }
                ?: msgs.lastOrNull { it.role == "assistant" }
                ?: return@combine null
            // [T-android-tool-autoscroll] Trigger tuple includes a per-block
            // signature (FNV-1a hash over id/kind/status/length) so the
            // collector wakes on RUNNING→SUCCESS transitions, new-block
            // appearances, kind flips, and per-token content growth alike.
            // Without blockSig the previous (lastIdx, growth, size, awaiting)
            // tuple missed several mid-loop transitions and the auto-follow
            // skipped scroll ticks during tool swaps.
            var growth: Long = m.content.length.toLong()
            var blockSig: Long = 1469598103934665603L // FNV-1a 64-bit offset basis
            for (b in m.toolBlocks) {
                growth += b.content.length.toLong()
                blockSig = blockSig xor b.id.hashCode().toLong()
                blockSig *= 1099511628211L
                blockSig = blockSig xor b.kind.hashCode().toLong()
                blockSig *= 1099511628211L
                blockSig = blockSig xor (b.toolStatus?.ordinal?.toLong() ?: -1L)
                blockSig *= 1099511628211L
                blockSig = blockSig xor b.content.length.toLong()
                blockSig *= 1099511628211L
            }
            ScrollFollowKey(
                lastIndex = effective.lastIndex,
                growth = growth,
                toolBlockCount = m.toolBlocks.size,
                awaiting = m.isAwaitingModelResponse,
                blockSig = blockSig,
            )
        }
            .filterNotNull()
            .distinctUntilChanged()
            .conflate()
            // [T-android-stream-grow-anim] Follow the bottom often enough that
            // the viewport never falls more than a fraction of one item behind.
            // Diagnostics with a 350ms sample showed GLIDE starting from
            // fIdx=1..5 — the viewport was whole items behind, and
            // animateScrollToItem across multiple items snaps most of the
            // distance instantly then animates only the last sliver, so it
            // read as "no animation". With the VM-side dual-path flush already
            // pacing content updates to 200–500ms, a 120ms scroll sample keeps
            // the viewport within the SAME item (fIdx=0, small fOff), where
            // animateScrollToItem is a genuine smooth glide. (The "accumulate
            // then glide" the user asked for now lives in the VM flush; here we
            // just keep up smoothly.)
            // [PERF-261210-03] Not sample(): its ticker never stops.
            .throttleLatest(120L)
            .collect {
                if (!viewModel.isStreaming.value) return@collect
                if (userScrolledAway) return@collect
                if (listState.isScrollInProgress) return@collect
                val sinceInterrupt = System.currentTimeMillis() - lastInterruptMs
                if (sinceInterrupt < 1000L) return@collect
                // [T-android-stream-grow-anim] Frame-driven glide to the bottom.
                // animateScrollToItem(0) was the problem: when the viewport had
                // fallen >= 1 item behind (diagnostics showed fIdx=1..5 during
                // fast streams), it snaps most of the distance instantly and
                // animates only the final sliver — reading as "no animation".
                // Instead, scroll toward the bottom a bounded amount per frame
                // inside one scroll session until index 0 is fully pinned
                // (fIdx==0 && fOff==0). Every frame moves, so the whole catch-up
                // is visibly animated regardless of how many items behind we
                // are. We never measure item heights (the source of earlier
                // stutter) — we just step toward the bottom and stop when the
                // pin condition is met. In reverseLayout, the bottom (newest,
                // index 0) is the NEGATIVE scroll direction.
                if (listState.firstVisibleItemIndex != 0 ||
                    listState.firstVisibleItemScrollOffset != 0
                ) {
                    // [T-android-stream-grow-anim review] Cold start: item sizes
                    // not measured yet → avgItemSize==0 → the distance estimate
                    // is bogus and the glide would under-scroll. Snap instead;
                    // by the next sample the cache is warm and glides resume.
                    if (avgItemSize.value <= 0) {
                        tracedScrollToItem("LE(streaming-content)cold", 0, 0)
                        return@collect
                    }
                    // [T-android-stream-follow-deadband] Sit out a SMALL reversal
                    // that lands while the stream is still growing. The distance
                    // below shrinks when a line re-measures — an inline-code chip
                    // closing mid-stream changes its own height — and chasing that
                    // makes the viewport walk backwards for a frame. Measured on a
                    // user report: -18px then +8px across three frames, with a
                    // whole line of new text arriving in between, which append-only
                    // growth cannot explain. Large reversals (an image finishing
                    // decode, a table settling) are an order of magnitude bigger and
                    // still pass, so no widget type needs special-casing here.
                    val distNow = listState.firstVisibleItemIndex * avgItemSize.value.toFloat() +
                        listState.firstVisibleItemScrollOffset
                    val nowMs = System.currentTimeMillis()
                    if (StreamFollowDeadband.shouldSuppress(
                            current = distNow,
                            previous = followLastDistPx,
                            msSinceGrowth = nowMs - followLastGrowMs,
                        )
                    ) {
                        return@collect
                    }
                    if (distNow > followLastDistPx) followLastGrowMs = nowMs
                    followLastDistPx = distNow
                    // [T-android-stream-grow-anim] Ease-out frame-driven glide
                    // to the bottom. Each frame moves a fraction of the
                    // estimated remaining distance so the motion decelerates as
                    // it lands (curveEaseOut, the shape iOS uses for its 0.2s
                    // contentOffset animate). Two caps keep it smooth on the
                    // matched matters:
                    //   • per-frame step is capped well BELOW a typical
                    //     streaming fragment (~tens of px) so a single frame
                    //     can never leap a whole item — that leap was the
                    //     residual "frames=1 jump" in earlier diagnostics
                    //     (avg-estimated remaining over-shot, step hit the cap,
                    //     one frame crossed an item).
                    //   • a gentler 0.22 fraction + 14px floor stretches even a
                    //     short catch-up across several frames, so it always
                    //     reads as a glide rather than a hop.
                    // Distance uses the running average visible-item height (an
                    // aggregate, not a per-item delta, so no re-block noise).
                    // Debug-only A/B hook for the jitter harness: `adb shell
                    // setprop debug.minis.glide snap` replaces the frame-driven
                    // glide with a single snap so the glide's own per-frame
                    // cost can be bounded on-device. No-op in release.
                    if (com.openminis.app.diagnostics.StreamJitterProbe.experiment("glide") == "snap") {
                        tracedScrollToItem("LE(streaming-content)exp-snap", 0, 0)
                        return@collect
                    }
                    val avg = avgItemSize.value.toFloat().coerceAtLeast(1f)
                    // Step ceiling: ~40% of the average item, so >= ~3 frames
                    // cross any one item. Bounded to a sane absolute window.
                    val stepCeil = (avg * 0.40f).coerceIn(28f, 80f)
                    runCatching {
                        listState.scroll {
                            var guard = 0
                            while (
                                (listState.firstVisibleItemIndex != 0 ||
                                    listState.firstVisibleItemScrollOffset != 0) &&
                                guard < 120
                            ) {
                                guard++
                                val remaining = listState.firstVisibleItemIndex * avg +
                                    listState.firstVisibleItemScrollOffset
                                // [T-android-stream-follow-deadband] Floor lowered
                                // 14f -> 5f. The floor is what keeps a long
                                // catch-up moving, but it also applied to the LAST
                                // frame: any 1-13px residual was crossed in one
                                // 14px step, overshooting to a hard stop. That is
                                // the micro-hop at the end of every glide. 5px
                                // still guarantees termination (the guard below
                                // caps iterations anyway) while letting the tail
                                // of the ease-out actually land softly.
                                val step = (remaining * 0.22f).coerceIn(5f, stepCeil)
                                // Negative = toward newest/bottom in reverseLayout.
                                val consumed = withFrameNanos { scrollBy(-step) }
                                if (consumed == 0f) break
                            }
                        }
                    }
                }
            }
    }
    // T256: stage-2/3 settle moved out of the per-token LE — runs once on
    // the stream-end edge (isAwaitingModelResponse stays false but the
    // assistant message growth rate drops to zero). Catches async
    // self-sizing of code blocks / tables / images that finish layout
    // beyond the last sample tick.
    // T-streaming-side-channel: derive streamingNowFlag from isStreaming
    // VM flow directly (turn-level signal) rather than reading per-token
    // assistant content, so this state doesn't tick during a stream.
    val streamingNowFlag = isStreaming
    LaunchedEffect(streamingNowFlag) {
        if (streamingNowFlag) return@LaunchedEffect  // edge fires only on streaming→idle
        // [T-android-stream-end-arm-race] Stamp the edge BEFORE the 220 ms
        // delay below: the final reflow that would otherwise arm
        // userScrolledAway (and turn this very LE into a no-op) fires inside
        // that window, so the grace has to already be open when it lands.
        lastStreamEndMs = System.currentTimeMillis()
        // [T-android-stream-end-reflow-flicker-v18] The user-was-reading
        // branch is a HARD NO-OP. After the v18 ChatFlatItems fix (keep
        // rawFragments on the last assistant turn regardless of
        // isStreaming), the mdblock key set no longer changes across
        // stream-end, so LazyColumn's key reconciliation preserves the
        // user's visual position natively. Versions v6..v17 of this LE
        // tried every cross-key restore strategy (exact, fuzzy, neighbor,
        // numeric, totalItems-delta) and every one made the symptom
        // worse — see commits cd08a334 and 9873a3ed for the analysis.
        kotlinx.coroutines.delay(220)
        if (userScrolledAway || listState.isScrollInProgress) return@LaunchedEffect
        val sinceInterrupt = System.currentTimeMillis() - lastInterruptMs
        if (sinceInterrupt < 1000L) return@LaunchedEffect
        // At-bottom settle: user was following the stream; re-pin to
        // index 0 so async self-sizing (code blocks / tables / images)
        // finishing after our last per-token scrollToItem still leaves
        // the bottom item flush with the viewport bottom.
        tracedScrollToItem("stream-end/AT-BOTTOM-RE-PIN", 0, 0)
        withFrameNanos { }
        kotlinx.coroutines.delay(900)
        if (userScrolledAway || listState.isScrollInProgress) return@LaunchedEffect
        if (listState.firstVisibleItemIndex != 0) {
            val sinceDrag = System.currentTimeMillis() - lastInterruptMs
            if (sinceDrag > 1500L) tracedScrollToItem("stream-end/LATE-REPIN", 0, 0)
        }
    }
    // T170: layoutInfo-driven safety net. iOS pins via contentSize KVO on
    // every height change; on Compose the equivalent is a snapshotFlow over
    // layoutInfo. This catches:
    //   - Async self-sizing that completes >1 frame after the streaming LE
    //   - StreamingMarkdownText reflow when its width changes (orientation,
    //     IME pad)
    //   - Tool-block height changes (e.g. terminal preview expanding)
    // Triggers ONLY when the bottom item is visible AND the user hasn't
    // scrolled away — otherwise we'd fight the user's manual scroll.
    LaunchedEffect(listState) {
        snapshotFlow {
            val info = listState.layoutInfo
            val bottomItem = info.visibleItemsInfo.firstOrNull { it.index == 0 }
            // Track (bottom-item-size, total-content-size, viewport-end) so
            // any height change re-fires.
            Triple(
                bottomItem?.size ?: -1,
                info.visibleItemsInfo.sumOf { it.size },
                info.viewportEndOffset,
            )
        }.distinctUntilChanged().collectLatest { _ ->
            // [T-android-userask-edge-bounce] Not while the user moves the list,
            // by dragging it or through a nested scroller at its edge.
            val childScrolling = ChatNestedScrollFollow.childScrollActive(
                childScrollGestureOpen, System.currentTimeMillis() - lastChildScrollMs,
            )
            if (!ChatNestedScrollFollow.followMaySnap(userScrolledAway, listState.isScrollInProgress, childScrolling)) {
                return@collectLatest
            }
            // [T-toggle-anchor-snap-yield] A card or fold row the user is
            // opening / shutting moves the list on purpose, one frame at a
            // time; snapping back to the bottom would undo each step a frame
            // later (the card would grow upward with a wobble).
            if (toggleAnchor.isBusy) return@collectLatest
            if (!isNearBottom.value) return@collectLatest
            // Pin only if the current offset has actually drifted from
            // the bottom (avoid no-op scroll spam).
            val info = listState.layoutInfo
            val bottomItemNow = info.visibleItemsInfo.firstOrNull { it.index == 0 }
            // T180/T181: in reverseLayout=true, the bottom item (index 0,
            // newest) anchors to viewport bottom when its offset == 0.
            // When NEW items are inserted at index 0 and the LazyList does
            // NOT auto-shift older items, the bottom item ends up below
            // the viewport (negative offset). That's the only drift we
            // need to fix. Don't react to gap<0 — for a tall bottom item
            // that's the correct anchored-at-bottom state.
            val bottomOffsetNow = bottomItemNow?.offset ?: 0
            if (bottomOffsetNow >= 0) return@collectLatest
            tracedScrollToItem("LAYOUT-DRIFT-SNAP", 0, 0)
            val infoAfter = listState.layoutInfo
            val bottomNow = infoAfter.visibleItemsInfo.firstOrNull { it.index == 0 }
            if (bottomNow != null && bottomNow.offset < 0) {
                tracedScrollBy("LAYOUT-DRIFT-CLIP", bottomNow.offset.toFloat())
            }
        }
    }
    // T170: when a user-initiated drag ends near the bottom, give the
    // streaming follow path one extra pin in case content grew during the
    // drag (we suppressed the streaming LE while isScrollInProgress). This
    // mirrors iOS settleAfterInteraction.
    LaunchedEffect(listState) {
        snapshotFlow { listState.isScrollInProgress }
            .distinctUntilChanged()
            .collect { inProgress ->
                // [T-android-small-drag-snaps-back] Re-pin to bottom after a
                // drag-end ONLY while actively STREAMING. T170's purpose is to
                // catch content that grew during a drag we suppressed the
                // streaming-follow LE for — that only matters mid-stream. When
                // NOT streaming, a finger lift near the bottom must NOT yank the
                // viewport back: that was the "small upward drag snaps back to
                // bottom" bug (logged: settle-after-interaction firing with
                // firstOff=27/34 right after a sub-threshold peek). The earlier
                // bottom-item-offset<0 guard could not distinguish a user's
                // upward peek from content drift — in reverseLayout BOTH push the
                // bottom item's offset negative — so it never actually gated.
                // isStreaming is the real discriminator. The streaming-content LE
                // (gated by lastInterruptMs + isScrollInProgress) handles the
                // follow itself; this is just the post-drag settle for it.
                // [T-android-settle-programmatic-scroll] Key on a RECENT USER
                // DRAG, not on the isScrollInProgress edge alone. The streaming
                // auto-follow glide is itself a `listState.scroll { }` block, so
                // every glide that finished also produced this edge and the
                // settle snapped `scrollToItem(0, 0)` on top of it — measured
                // 103 times in one 300-paragraph turn on a Pixel 4a, seen as an
                // eased glide followed by an instant jump, over and over.
                // Programmatic scrolls emit no DragInteraction; only a real
                // finger lift stamps lastInterruptMs (DragInteraction.Stop
                // handler above), so that timestamp is the discriminator.
                if (SettleAfterInteractionGate.shouldSettle(
                        scrollInProgress = inProgress,
                        userScrolledAway = userScrolledAway,
                        nearBottom = isNearBottom.value,
                        streaming = viewModel.isStreaming.value,
                        msSinceDrag = System.currentTimeMillis() - lastInterruptMs,
                    )
                ) {
                    tracedScrollToItem("settle-after-interaction", 0, 0)
                }
                // [T-android-scroll-fling-stale-userscrolledaway #49] Catch
                // the stale-userScrolledAway window left by a fling-from-
                // bottom: DragInteraction.Stop fires at finger lift while
                // isNearBottom is still true, so the DragStop handler sets
                // userScrolledAway=false; the fling then carries the
                // viewport off-bottom. Use the isScrollInProgress→false
                // edge (past drag AND fling settle) as the authoritative
                // checkpoint and re-arm userScrolledAway.
                if (!inProgress && !isNearBottom.value && !userScrolledAway) {
                    userScrolledAway = true
                }
            }
    }

    // [T-android-updown-fab-asymmetry] Position-driven safety net for the
    // down-button's gate.
    //
    // The re-arm above keys on the `isScrollInProgress` FALLING EDGE, so it only
    // covers viewport movement that Compose reports as a scroll — drags and
    // flings. `listState.scrollToItem` (used by every programmatic jump here,
    // including the up-button's turn-walk) moves the viewport WITHOUT ever
    // setting that flag, so no edge arrives and `userScrolledAway` stays false
    // while the user is nowhere near the bottom. The down-button is then hidden
    // and the only way back is a manual drag — the reported bug.
    //
    // Keying on the position itself closes that hole for ALL movers, present and
    // future, instead of patching each call site. Deliberately one-directional:
    // this only ARMS the flag. Clearing stays with the existing handlers (drag
    // stop, jump-to-bottom, send, session switch), because "we drifted near the
    // bottom" must not be mistaken for "the user chose to follow again" — that
    // conflation is what T138/T170 were fixed for.
    //
    // [T-android-stream-follow-dies-after-first-paragraph] The arm must NOT
    // fire on content growth. `isNearBottom` goes false for two very different
    // reasons: (a) the user moved the viewport away, and (b) the streaming
    // message grew taller than the viewport while the viewport stood still.
    // Case (b) happens on essentially every multi-paragraph reply — the row at
    // index 0 gets taller under reverseLayout, so the bottom edge slides out
    // from under us before the next follow-scroll runs. Arming on (b) was
    // self-defeating: the flag killed the streaming auto-follow that would
    // have restored the bottom, so the reply scrolled through its first
    // paragraph and then froze with the rest hidden behind the tool bar and
    // composer, with no drag anywhere in the trace (observed 20:35:56.145 —
    // `scrolledAway=true` 1.4s after send, zero DragInteraction).
    //
    // Suppress the arm outright while a turn is streaming. A first attempt
    // tried to keep the net alive during streaming by demanding a "viewport
    // moved" signal (isScrollInProgress, or firstVisibleItemIndex changing).
    // That is not a valid discriminator and the on-device trace disproved it:
    //
    //   [20:40:45.050] ScrollFollow userScrolledAway ARMED
    //                  inProgress=false firstIdx=1 streaming=true
    //
    // A growing row at index 0 pushes the previous row across the viewport
    // boundary, so firstVisibleItemIndex advances 0→1 with the user's finger
    // nowhere near the screen — indistinguishable, by position alone, from a
    // real scroll. There is no purely positional test that separates the two.
    //
    // So gate on the turn instead: while isStreaming is true, the streaming
    // auto-follow owns the viewport and an off-bottom reading is expected
    // drift, not intent. Real user gestures during a stream are still honoured
    // — the DragInteraction.Stop handler above sets userScrolledAway directly
    // and does not route through this net. Outside a stream the net keeps its
    // original T-android-updown-fab-asymmetry behaviour untouched, which is
    // the case it was actually built for (programmatic turn-walk jumps).
    //
    // [T-android-stream-end-arm-race] The window must extend PAST the
    // streaming→idle edge. The final markdown re-render (code blocks, tables
    // and lists finishing their real layout) lands AFTER _isStreaming flips
    // false, and it changes row heights exactly like streaming growth did:
    //
    //   21:20:52.959  _isStreaming=false
    //   21:20:53.066  coldPrewarm.done + firstItem re-compose  (final reflow)
    //   21:20:53.076  ARMED  inProgress=false firstIdx=1 streaming=false
    //
    // 117 ms after the flag cleared, so the isStreaming gate no longer
    // covered it and the reflow armed userScrolledAway with the user's finger
    // nowhere near the screen. That in turn made the stream-end settle LE
    // (which sleeps 220 ms then bails on `if (userScrolledAway)`) a no-op, so
    // the transcript was left parked mid-reply with the down-FAB showing —
    // reported as "output stopped but the view isn't at the bottom".
    //
    // STREAM_END_ARM_GRACE_MS keeps the suppression alive across that reflow.
    // It is deliberately longer than the settle LE's own 220 ms delay so the
    // re-pin gets to run first and legitimately restore the bottom; a real
    // drag inside the window still arms the flag directly via the
    // DragInteraction.Stop handler, which never routes through this net.
    LaunchedEffect(listState) {
        snapshotFlow { isNearBottom.value }
            .distinctUntilChanged()
            .collect { nearBottom ->
                val firstIdx = listState.firstVisibleItemIndex
                // Content-growth drift during a live turn is not a user intent.
                val sinceStreamEnd = System.currentTimeMillis() - lastStreamEndMs
                val streamingDrift = viewModel.isStreaming.value ||
                    (lastStreamEndMs > 0L && sinceStreamEnd <= STREAM_END_ARM_GRACE_MS)
                if (!nearBottom && !userScrolledAway && !streamingDrift) {
                    userScrolledAway = true
                    // [T-android-stream-follow-dies-after-first-paragraph]
                    // Arming kills streaming auto-follow, so record WHY. If a
                    // "reply stopped scrolling" report ever recurs, this line
                    // is the first thing to grep: streaming=true here means
                    // the drift heuristic let a non-gesture through.
                    AppLogger.debug(
                        "ScrollFollow",
                        "userScrolledAway ARMED inProgress=${listState.isScrollInProgress} " +
                            "firstIdx=$firstIdx streaming=${viewModel.isStreaming.value}",
                    )
                } else if (!nearBottom && streamingDrift) {
                    val why = if (viewModel.isStreaming.value) "streaming content growth"
                              else "stream-end reflow (+${sinceStreamEnd}ms)"
                    AppLogger.debug(
                        "ScrollFollow",
                        "arm SUPPRESSED ($why) firstIdx=$firstIdx",
                    )
                }
            }
    }

    // Auto-focus input on new sessions so keyboard pops up immediately.
    //
    // T176: theme switch (Activity recreate) re-enters this LE before the
    // composer's `Modifier.focusRequester(inputFocusRequester)` has been
    // attached for the new composition. requestFocus() then throws
    // `FocusRequester is not initialized` and the process crashes. Guard
    // with try/catch — we lose nothing if the focus call is a no-op on
    // the recreated activity (the user wasn't typing anyway), and the
    // common new-session path still works because the 300 ms delay lets
    // the Modifier attach.
    // [T-android-draft-placeholder-row] Keyed on sessionId, not Unit. In the
    // two-pane layout the detail pane is NOT recreated when the user starts
    // another new chat — only the pane's content key changes — so a
    // `LaunchedEffect(Unit)` would fire for the first draft of the screen's
    // life and never again, leaving every subsequent New Chat unfocused.
    // [T-android-no-keyboard-on-open] An existing chat opens without focus
    // (see ChatSplitScaffold's focusable detail pane) - except with a
    // hardware keyboard, where focusing the composer raises no soft keyboard
    // and lets the user type straight away, as it did before.
    LaunchedEffect(sessionId) {
        if (sessionId.startsWith("__new__") || hasHardwareKeyboard) {
            // Small delay to let the layout settle before requesting focus
            kotlinx.coroutines.delay(300)
            try {
                inputFocusRequester.requestFocus()
            } catch (e: IllegalStateException) {
                AppLogger.debug(
                    tagScroll,
                    "auto-focus skipped: FocusRequester not attached (likely activity recreate / theme switch): ${e.message}",
                )
            }
        }
    }

    // Show top-level error in snackbar (only for errors without an assistant message)
    LaunchedEffect(error) {
        error?.let {
            snackbarHostState.showSnackbar(it)
            viewModel.clearError()
        }
    }

    // T-imgsize: surface composer-side image-budget DROPS via Snackbar - the
    // user's attachment did not go out, which they need to know.
    // [T-silence-auto-notices] Compression is not surfaced any more (only the
    // ViewModel's "[ImageBudget] compose" log): it changes nothing the user
    // has to act on, and iOS never showed it.
    LaunchedEffect(Unit) {
        viewModel.imageBudgetEvent.collect { ev ->
            if (ev.droppedCount > 0) {
                snackbarHostState.showSnackbar(
                    context.getString(R.string.image_budget_total_exceeded),
                )
            }
        }
    }

    // [PAR-261112-01] An attachment that could not be stored on this device
    // was left out of the message: say so (iOS 119711a1f, #253).
    LaunchedEffect(Unit) {
        viewModel.attachmentSaveFailedEvent.collect { count ->
            snackbarHostState.showSnackbar(
                context.resources.getQuantityString(R.plurals.attachment_save_failed, count, count),
            )
        }
    }

    // [PERF-261121-08] An image the device could not decode went out as a
    // plain file, not as a picture: the model did not see it.
    LaunchedEffect(Unit) {
        viewModel.attachmentImageAsFileEvent.collect { count ->
            snackbarHostState.showSnackbar(context.getString(R.string.attachment_image_as_file, count))
        }
    }

    // [FIX-261121-01] (#593) An attachment over the size limit was left out
    // of the message: said apart from "could not be saved".
    LaunchedEffect(Unit) {
        viewModel.attachmentTooLargeEvent.collect { count ->
            snackbarHostState.showSnackbar(
                context.getString(
                    R.string.attachment_too_large,
                    count,
                    (AttachmentLimits.MAX_IMAGE_BYTES / AttachmentLimits.MB).toInt(),
                    (AttachmentLimits.MAX_DOCUMENT_BYTES / AttachmentLimits.MB).toInt(),
                ),
            )
        }
    }

    // [FEAT-261112-07] A preview's "Add to Chat Input" focuses the composer.
    ComposerFocusOnRequest(viewModel, inputFocusRequester)

    // [T-silence-auto-notices] Request-level image elisions (older history
    // images replaced by placeholders to fit the 25MB request cap) are no
    // longer shown. Once a chat crossed the cap the Snackbar came back on
    // every request - each tool round, retry and model switch - with nothing
    // for the user to decide; the model already gets the placeholder text.
    // applyRequestImageBudget still logs each elision.

    val appearancePrefs = remember { com.openminis.app.ui.settings.getAppearancePrefs(context) }
    var messageFontLevel by remember { mutableStateOf(appearancePrefs.getInt(com.openminis.app.ui.settings.KEY_FONT_MESSAGE, 0)) }
    var chatInputLevel by remember { mutableStateOf(appearancePrefs.getInt(com.openminis.app.ui.settings.KEY_FONT_CHAT_INPUT, 0)) }
    var toolPreviewEnabled by remember { mutableStateOf(appearancePrefs.getBoolean(com.openminis.app.ui.settings.KEY_TOOL_PREVIEW, true)) }
    var toolPreviewTrailing by remember { mutableStateOf(appearancePrefs.getBoolean(com.openminis.app.ui.settings.KEY_TOOL_PREVIEW_TRAILING, false)) }
    // T-chat-title-pill: live-toggled by Settings → Appearance and by
    // `minis-config set appearance.show_chat_title …`. Default ON.
    var showChatTitlePill by remember { mutableStateOf(appearancePrefs.getBoolean(com.openminis.app.ui.settings.KEY_SHOW_CHAT_TITLE, true)) }
    // T-chat-title-pill-edit: state for the in-chat edit-title sheet (the
    // exact same SessionEditSheet hosted by the session list home screen,
    // reused via `internal` visibility — no duplicate UI). Populated by an
    // async repo lookup once the user taps the title pill.
    var editingSession by remember { mutableStateOf<com.openminis.app.data.db.ChatSessionEntity?>(null) }
    DisposableEffect(appearancePrefs) {
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { sp, key ->
            when (key) {
                com.openminis.app.ui.settings.KEY_FONT_MESSAGE -> messageFontLevel = sp.getInt(key, 0)
                com.openminis.app.ui.settings.KEY_FONT_CHAT_INPUT -> chatInputLevel = sp.getInt(key, 0)
                com.openminis.app.ui.settings.KEY_TOOL_PREVIEW -> toolPreviewEnabled = sp.getBoolean(key, true)
                com.openminis.app.ui.settings.KEY_TOOL_PREVIEW_TRAILING -> toolPreviewTrailing = sp.getBoolean(key, false)
                com.openminis.app.ui.settings.KEY_SHOW_CHAT_TITLE -> showChatTitlePill = sp.getBoolean(key, true)
            }
        }
        appearancePrefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { appearancePrefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    // [T-port-fold-tools] Folding of consecutive tool calls (ToolFoldRows.kt):
    // the setting, the opened runs, and whether the user is scrolled up. Its
    // `changes` re-runs the list pipeline below.
    val toolFold = remember(sessionId) {
        ToolFoldController().apply {
            enabled = appearancePrefs.getBoolean(
                com.openminis.app.ui.settings.KEY_FOLD_TOOLS, com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT,
            )
        }
    }
    DisposableEffect(appearancePrefs, toolFold) {
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { sp, key ->
            if (key == com.openminis.app.ui.settings.KEY_FOLD_TOOLS) {
                toolFold.enabled = sp.getBoolean(key, com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT)
            }
        }
        appearancePrefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { appearancePrefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    LaunchedEffect(toolFold) {
        snapshotFlow { userScrolledAway }.collect { toolFold.browsing = it }
    }
    // [T-in-chat-search] Search in Chat for this conversation (ui/chat/search).
    // Screen-held, not in ChatViewModel: typing or stepping must redraw the
    // bar and a few highlighted texts, not the page. A new session starts
    // closed. The list pipeline feeds it rows (chatSearch.onRows) below.
    val chatSearch = remember(sessionId) {
        com.openminis.app.ui.chat.search.ChatSearchController(
            coroutineScope,
            com.openminis.app.ui.chat.search.ResourceChatSearchTextSource(context.resources),
        )
    }
    androidx.activity.compose.BackHandler(enabled = chatSearch.isActive) { chatSearch.deactivate() }
    // [FEAT-261112-04] Opened from a session-list search result that quoted a
    // message: land on that message with the keyword highlighted. A long chat
    // shows its newest messages only, so older ones are loaded until the
    // message is there.
    LaunchedEffect(chatSearch) {
        com.openminis.app.ui.chat.search.ChatSearchJumpRequests.take(sessionId)?.let { terms ->
            chatSearch.requestJump(terms, canLoadOlder = { viewModel.hasOlderMessages.value }, loadOlder = { viewModel.loadOlderMessages() })
        }
    }
    // [T-android-retry-badge] The retry log sheet, opened from the typing row's
    // badge. Shows the live log, or the log as it was when opened once the
    // generation has ended and the live one was emptied.
    var retrySheetSnapshot by remember(sessionId) { mutableStateOf<List<RetryRecord>?>(null) }
    retrySheetSnapshot?.let { snapshot ->
        val liveRetries by viewModel.retryLog.collectAsState()
        RetryLogSheet(records = liveRetries.ifEmpty { snapshot }, onDismiss = { retrySheetSnapshot = null })
    }
    val markdownFontScale = com.openminis.app.ui.settings.fontScaleForLevel(messageFontLevel)
    val chatInputFontScale = com.openminis.app.ui.settings.fontScaleForLevel(chatInputLevel)

    var previewUrl by remember { mutableStateOf<String?>(null) }
    // T146: dedicated state for the immersive HTML preview path. Holding
    // both a `holder` and `fullscreen` flag (rather than two separate
    // states) ensures the same WebView survives the sheet→fullscreen
    // toggle without reloading the page (iOS parity, WebPreviewSheet.swift).
    var htmlPreviewHolder by remember {
        mutableStateOf<com.openminis.app.ui.preview.WebViewHolder?>(null)
    }
    var htmlPreviewFallbackTitle by remember { mutableStateOf("") }
    var htmlPreviewFullscreen by remember { mutableStateOf(false) }
    val appCtx = context.applicationContext
    val openHtmlPreview = remember<(java.io.File, String) -> Unit>(appCtx) {
        { file, title ->
            // Reuse the same WebViewHolder as long as the file path doesn't
            // change. Tapping the same html link twice should pick up wherever
            // the user left off rather than reloading from scratch.
            val url = "file://${file.absolutePath}"
            val existing = htmlPreviewHolder
            // [T-android-webview-render-process-gone] (GH#341) `isDead` joins
            // the URL check: a holder whose renderer died has already been
            // destroyed and cannot be revived, so reusing it would show a
            // permanently blank preview.
            if (existing == null || existing.currentUrl != url || existing.isDead) {
                existing?.destroy()
                htmlPreviewHolder = com.openminis.app.ui.preview.WebViewHolder(appCtx, url)
            }
            htmlPreviewFallbackTitle = title
            htmlPreviewFullscreen = false
        }
    }
    // Pinned-shortcut deep link: minis://session/<id>/<resource-path>
    // consumes here on first composition iff this screen is showing the
    // matching session; opens fullscreen HTML preview backed by a fresh
    // holder. Pending state is left untouched when a different chat is on
    // screen so the right ChatScreen instance still consumes it later.
    LaunchedEffect(sessionId) {
        val pending = com.openminis.app.deeplink.DeepLinkCoordinator
            .pendingHtmlPreview.value ?: return@LaunchedEffect
        if (pending.sessionId != sessionId) return@LaunchedEffect
        com.openminis.app.deeplink.DeepLinkCoordinator.consumePendingHtmlPreview()
        val absPath = "/var/minis" + pending.resourcePath
        val file = java.io.File(absPath)
        if (!file.exists()) {
            com.openminis.app.logging.AppLogger.warning(
                "ChatScreen",
                "pinned HTML preview path missing: $absPath",
            )
            return@LaunchedEffect
        }
        val url = "file://${file.absolutePath}"
        htmlPreviewHolder?.destroy()
        htmlPreviewHolder = com.openminis.app.ui.preview.WebViewHolder(appCtx, url)
        htmlPreviewFallbackTitle = pending.title
        htmlPreviewFullscreen = true
    }
    // T-imgswipe-4f446d83: replace previous single-image preview state with a
    // gallery (list + start index) so callers can pass sibling images (input
    // chip row, message attachments, file-browser dir contents). Single-image
    // taps still work — they pass a 1-item list.
    var previewImageGallery by remember {
        mutableStateOf<Pair<List<com.openminis.app.ui.components.ImageGalleryItem>, Int>?>(null)
    }
    // Video links from chat go through MinisFullscreenVideoPlayer rather than
    // FilePreviewScreen → InlineVideoPlayer. The inline player wraps a bare
    // VideoView with an anchored MediaController and never starts playback,
    // so a tap on an mp4 link rendered as a black surface until the user
    // happened to tap again to surface the controller. The fullscreen player
    // auto-starts on prepared, has a built-in scrubber + play/pause, and an
    // onError listener so failures actually log instead of silently blanking.
    var previewVideoFile by remember { mutableStateOf<java.io.File?>(null) }
    // T-pwa-2: long-press on an HTML attachment chip opens the
    // "Add to Home Screen" sheet for that attachment.
    var webAppSheetTarget by remember { mutableStateOf<InputAttachment?>(null) }
    val urlClickHandler = remember<(String) -> Unit>(viewModel) {
        { url ->
            // Pass the current session id so `minis://attachments/...` resolves
            // against this chat's session directory rather than whichever
            // session booted its PRoot shell most recently (which is what
            // the global bindMounts map would answer).
            when (val action = ChatLinkResolver.resolve(url, viewModel.currentSessionId, context)) {
                is ChatLinkAction.DeepLink -> ChatLinkResolver.dispatchDeepLink(context, url)
                is ChatLinkAction.SandboxFile -> {
                    when {
                        action.item.isImageFile -> {
                            // Single image — caption = filename. Sibling
                            // collection from markdown context is not
                            // plumbed here (iOS does cross-session
                            // assistant images via fingerprint).
                            previewImageGallery = listOf(
                                com.openminis.app.ui.components.ImageGalleryItem(
                                    model = action.item.file,
                                    caption = action.item.name,
                                ),
                            ) to 0
                        }
                        action.item.isVideoFile -> previewVideoFile = action.item.file
                        // T146: HTML files take the immersive web-preview path
                        // (iOS-style 90% bottom sheet + fullscreen toggle)
                        // instead of FilePreviewScreen's plain fullscreen
                        // Scaffold. snake_game.html and similar generated
                        // pages need browser controls to feel right.
                        action.item.isHtmlFile -> openHtmlPreview(action.item.file, action.item.name)
                        // T279: route through the NavHost FILE_PREVIEW destination
                        // (same path as user-bubble attachments and "Browse Chat Files")
                        // so FilePreviewScreen inherits the Activity's edge-to-edge
                        // window setup. The previous in-place Dialog wrapper had
                        // its own Window without enableEdgeToEdge, painting the
                        // platform default scrim on the status / nav bars.
                        else -> onPreviewAttachment(action.item)
                    }
                }
                is ChatLinkAction.SandboxFolder -> onBrowseChatFolder(action.linuxPath)
                is ChatLinkAction.ExternalApp ->
                    // [T-android-user-initiated-scheme-dispatch] The user
                    // tapped this link in a chat message — dispatch whatever
                    // scheme it carries.
                    com.openminis.app.ui.browser.BrowserExternalSchemeHandler
                        .handle(
                            context,
                            action.url,
                            com.openminis.app.ui.browser.BrowserExternalSchemeHandler
                                .Origin.USER_INITIATED,
                        )
                is ChatLinkAction.Web -> previewUrl = action.url
            }
        }
    }

    // Auto-present the in-app preview when a shell tool's stdout emits an
    // OSC MinisOpenURL marker (via /usr/local/bin/minis-open). The broker is
    // populated by ChatViewModel's shell lineCallback; forwarding the URL
    // into `urlClickHandler` routes it exactly like a chat-link tap —
    // http(s)/about → UrlPreviewSheet, minis:// deep links → DeepLinkHandler,
    // minis://<host>/<path> → in-app file preview by extension.
    // [FEAT-261111-08] Moved out with the session ownership: a URL from a
    // chat that is not on screen waits for it, `--float` opens as an icon.
    com.openminis.app.ui.floating.MinisOpenChatConsumer(sessionId, urlClickHandler)

    // [T-android-markdown-image-gallery-cross-message] Collect every
    // `![alt](src)` markdown image emitted by any assistant message in the
    // current windowed view, in chronological order, then open the paged
    // ImageGalleryViewer positioned at the tapped image. Mirrors iOS
    // AIChatView.handleMarkdownImageTap (AIChatView.swift:2082). The regex
    // matches the standard inline image form; tool-block content stays
    // untouched (toolBlocks live in a separate AssistantBlock list, not
    // in `content`). Video/audio extensions are filtered out so the gallery
    // only contains still images. Resolution of `minis://` → host File is
    // deferred to the gallery's Coil model — Coil's MinisImageFetcher walks
    // the same session-aware resolver we use for inline rendering.
    val markdownImageTapHandler = remember<(String, String) -> Unit>(messages, sessionId) {
        handler@{ tappedMessageId, tappedUrl ->
            val imageRegex = Regex("!\\[([^\\]]*)\\]\\(([^)\\s]+)\\)")
            data class Ref(val messageId: String, val source: String, val title: String)
            val refs = mutableListOf<Ref>()
            for (msg in messages) {
                if (msg.role != "assistant") continue
                val content = msg.content
                if (content.isEmpty()) continue
                for (m in imageRegex.findAll(content)) {
                    val alt = m.groupValues.getOrNull(1).orEmpty()
                    val src = m.groupValues.getOrNull(2).orEmpty()
                    if (src.isEmpty()) continue
                    val pathPart = src.substringBefore('?').substringBefore('#')
                    val ext = pathPart.substringAfterLast('.', "").lowercase()
                    // Skip non-image media so the gallery stays still-image only,
                    // matching iOS minisVideoExtensions / minisAudioExtensions.
                    if (ext in setOf("mp4", "mov", "avi", "mkv", "webm",
                                     "mp3", "wav", "aac", "flac", "ogg", "m4a")) continue
                    val title = alt.ifEmpty { pathPart.substringAfterLast('/').ifEmpty { src } }
                    refs.add(Ref(msg.id, src, title))
                }
            }
            if (refs.isEmpty()) {
                // Defensive: tap arrived for a URL that isn't in the visible
                // window (compacted away, just deleted, etc.). Fall back to
                // the single-item URL handler so the user still sees the
                // tapped image rather than swallowing the tap silently.
                urlClickHandler(tappedUrl)
                return@handler
            }
            val startIndex = refs.indexOfFirst { it.messageId == tappedMessageId && it.source == tappedUrl }
                .takeIf { it >= 0 }
                ?: refs.indexOfFirst { it.source == tappedUrl }.takeIf { it >= 0 }
                ?: 0
            val items = refs.map { ref ->
                // Resolve minis://... / file:// / /abs → host File so Coil
                // doesn't have to re-walk PRootKernel for every page swipe.
                // Falls back to the raw URL string when resolution misses —
                // AsyncImage will route it through MinisImageFetcher anyway.
                val resolved = resolveMdMediaFile(context, ref.source, sessionId)
                com.openminis.app.ui.components.ImageGalleryItem(
                    model = resolved ?: ref.source,
                    caption = ref.title,
                )
            }
            previewImageGallery = items to startIndex
        }
    }

    CompositionLocalProvider(
        LocalBrowserTabPool provides viewModel.browserTabPool,
        LocalMarkdownFontScale provides markdownFontScale,
        LocalToolPreviewEnabled provides toolPreviewEnabled,
        LocalToolPreviewTrailing provides toolPreviewTrailing,
        LocalPreviewTuck provides previewTuck,
        LocalMarkdownUrlClickHandler provides urlClickHandler,
        LocalMarkdownImageTapHandler provides markdownImageTapHandler,
        // [T-android-usage-capsule-blank-tap] Tapping blank space in any
        // assistant text block toggles that message's usage capsule, the way
        // iOS does. Provided here so every text shard in the list picks it up.
        LocalMarkdownBlankTapHandler provides remember(viewModel) {
            { msgId: String -> viewModel.toggleUsageCapsule(msgId.substringBefore('#')) }
        },
        // [T-414-usage-tap-band] #414: only a blank tap within five lines of
        // text above the capsule reveals it (UsageTapBand). The registry holds
        // where each reply's final text ends.
        LocalUsageTapBandRegistry provides remember(viewModel) { UsageTapBandRegistry() },
        // Route markdown media resolution through this chat's session so
        // minis://attachments/* lookups don't rely on the global bindMounts
        // map (which is last-writer-wins across sessions).
        // [FIX-261116-B-Android] The real id once a new chat has one: with the
        // draft key an image the agent had just written resolved against the
        // draft's empty folder and did not show until the chat was reopened.
        LocalMarkdownSessionId provides ChatViewModelStore.rememberPersistedId(sessionId),
        // [FEAT-261111-08] Controls the floating icons keep clear of.
        com.openminis.app.ui.floating.LocalFloatingObstacles provides
            remember(sessionId) { com.openminis.app.ui.floating.FloatingObstacleRegistry() },
    ) {
    Scaffold(
        containerColor = ChatColors.background,
        contentWindowInsets = WindowInsets(0),
        // The app bar keeps its old indentation to keep this diff small.
        // [FEAT-261115-11] A Column so a registered top banner sits under the
        // bar and the content is padded below both; with none registered the
        // host emits nothing and the bar measures as before.
        topBar = { androidx.compose.foundation.layout.Column {
            // [UI-261103-06] Row and bar heights from the font in use.
            val titleRows = rememberChatTitleRows()
            TopAppBar(
                title = {
                    // iOS-style centered layout: "Minis" + group row + provider·model row
                    Box(
                        modifier = Modifier.fillMaxWidth(),
                        contentAlignment = Alignment.Center,
                    ) {
                        val noFontPad = androidx.compose.ui.text.TextStyle(
                            platformStyle = androidx.compose.ui.text.PlatformTextStyle(includeFontPadding = false),
                        )
                        // Fallback pulse animation (iOS: 3× red pulse on model switch)
                        val fallbackTrigger by viewModel.fallbackTrigger.collectAsState()
                        // [T-navbar-failed-tint-residue] Keyed on the view model:
                        // in the two-pane layout this screen is re-bound to
                        // another chat in place, and an unkeyed alpha carried a
                        // half-finished flash into it. See runFallbackPulse.
                        val fallbackPulseAlpha = remember(viewModel) { androidx.compose.animation.core.Animatable(0f) }
                        // [T-android-fallback-pulse-replay] Only pulse for a
                        // fallback that happens while this screen is on show.
                        //
                        // `fallbackTrigger` is a monotonic counter that is never
                        // reset, and ChatViewModel is reused across visits to a
                        // session (ChatViewModelStore caches up to 4 normal /
                        // 6 child VMs), so a session that fell back during an
                        // EARLIER turn hands us a non-zero value the moment the
                        // screen is composed. `LaunchedEffect(key)` runs on
                        // first composition as well as on change, so the old
                        // `== 0` guard only suppressed sessions that had never
                        // fallen back at all: re-entering a session that had
                        // recovered onto a working model replayed the red pulse
                        // every time, reading as "it is switching models again"
                        // when nothing was happening. (The model itself was
                        // restored correctly from the persisted binding's
                        // `lastEntryId` — this was purely the animation.)
                        //
                        // iOS does not have the bug because `.onChange(of:)`
                        // ignores the initial value; baselining the counter at
                        // first composition reproduces that semantic. Keyed on
                        // `viewModel` so re-binding this composable to another
                        // session's VM re-takes the baseline.
                        val fallbackPulseBaseline = remember(viewModel) {
                            viewModel.fallbackTrigger.value
                        }
                        LaunchedEffect(viewModel, fallbackTrigger) {
                            runFallbackPulse(fallbackTrigger, fallbackPulseBaseline, fallbackPulseAlpha.asPulseAlpha())
                        }
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            modifier = Modifier
                                // [FIX-261104-08] Blank until the session's own
                                // title and model are read, not the Soul name
                                // and "No model selected" first.
                                .shownWhen(viewModel.headerReady)
                                // [UI-261108-02] The fallback pulse is drawn
                                // 24dp wider on each side than the block, so it
                                // keeps its old breathing room without taking
                                // layout width. It used to be a 32dp
                                // horizontal padding, invisible except during a
                                // pulse, which cut the title's width by 48dp
                                // and ellipsized long titles while wide gaps
                                // still showed beside them (Pixel 6: 235dp of
                                // a 411dp bar for the title).
                                .drawBehind {
                                    val a = 0.35f * fallbackPulseAlpha.value
                                    if (a <= 0f) return@drawBehind
                                    val out = 24.dp.toPx()
                                    drawRoundRect(
                                        color = Color.Red.copy(alpha = a),
                                        topLeft = androidx.compose.ui.geometry.Offset(-out, 0f),
                                        size = androidx.compose.ui.geometry.Size(size.width + 2 * out, size.height),
                                        cornerRadius = androidx.compose.ui.geometry.CornerRadius(10.dp.toPx()),
                                    )
                                }
                                // [T-android-topbar-shrink] vertical 4dp→2dp.
                                // Combined with the expandedHeight drop below,
                                // closes the dead-space gap between the model
                                // name row and the TopAppBar bottom edge that
                                // T-topbar-model-row-clip's 76dp overshoot left
                                // behind.
                                .padding(horizontal = 8.dp, vertical = 2.dp),
                        ) {
                            // Nav title: current session title when one
                            // exists and the toggle is on, else fall back to
                            // the Soul name (matches the input placeholder
                            // "Message <SoulName>"), then to app_name
                            // ("Minis") as the terminal fallback.
                            // Tap opens the same SessionEditSheet used from
                            // the session list — drafts return null from
                            // loadSessionEntity so the sheet stays closed.
                            // SoulStore.cachedMetadata is the same source the
                            // input placeholder uses (see ~line 3581), so
                            // soul renames in Soul Settings reflect here live.
                            val topBarSoul by com.openminis.app.agent.SoulStore
                                .cachedMetadata.collectAsState()
                            val displayTitle = when {
                                showChatTitlePill
                                    && sessionTitle.isNotBlank()
                                    && sessionTitle != "New Chat" -> sessionTitle
                                topBarSoul.name.isNotBlank() -> topBarSoul.name
                                else -> stringResource(R.string.app_name)
                            }
                            Text(
                                text = displayTitle,
                                fontSize = CHAT_TITLE_SIZE,
                                lineHeight = titleRows.title,
                                fontWeight = FontWeight.SemiBold,
                                color = ChatColors.primaryText,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                style = noFontPad,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(6.dp))
                                    .clickable {
                                        coroutineScope.launch {
                                            editingSession = viewModel.loadSessionEntity()
                                        }
                                    }
                                    // [UI-261108-02] 1dp less below: the title
                                    // sat 8dp above the group row, which read
                                    // as detached (group to model row is 4.6dp).
                                    .padding(start = 4.dp, end = 4.dp, top = 2.dp, bottom = 1.dp),
                            )
                            // Model picker subtitle: green dot + group +
                            // provider/model. Tap opens the model picker —
                            // separated from the title above so tapping the
                            // title rows opens the rename sheet instead.
                            Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(6.dp))
                                    // [T-android-modelpicker-stuck-ripple] Own the
                                    // interaction source so the press can be
                                    // released explicitly. Opening the picker
                                    // sheet puts a modal window over this row, so
                                    // the pointer's UP never reaches the clickable:
                                    // Compose emits PressInteraction.Press with no
                                    // matching Release and the ripple stays lit
                                    // behind the sheet — still there after the
                                    // sheet closes, reading as a permanent grey
                                    // highlight on the title bar.
                                    .clickable(
                                        interactionSource = modelPickerInteraction,
                                        indication = ripple(),
                                    ) { showModelPicker = true }
                                    .padding(horizontal = 4.dp, vertical = 1.dp),
                            ) {
                                // Line 1: green dot + the active group OR
                                // model name + dropdown arrow
                                // (iOS: "● Default ⌄" / "● GPT-6 Astra ⌄")
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                                ) {
                                    // [T-quota-low-dot] green / yellow (the current
                                    // model's quota or balance is low) / orange
                                    // (signed out).
                                    com.openminis.app.ui.quota.ModelQuotaStatusDot(
                                        isAuthed = modelName.isNotEmpty(),
                                        activeEntryId = viewModel.activeEntryId,
                                        providerRepository = providerRepository,
                                    )
                                    // T-android-topbar-group-name-fallback:
                                    // _selectedGroupName is empty during the
                                    // brief window before loadSession's group
                                    // resolve runs, or whenever a binding
                                    // resolve fails. Falling straight to the
                                    // "Default" badge string masks the
                                    // active group's real name (e.g. the
                                    // onboarding-created "Default Models" or
                                    // any user-renamed group). Insert a real
                                    // fallback chain: collected VM value →
                                    // active/default group name from the live
                                    // config → terminal badge string. Mirrors
                                    // the #476 TopBar title fallback pattern
                                    // (commit b4c88775).
                                    //
                                    // [T-android-group-resolve-skip-uncredentialed]
                                    // ...but only while a group is ACTUALLY
                                    // bound. This chain used to run
                                    // unconditionally, so a session that failed
                                    // to resolve its group — and was therefore
                                    // running on a model from the new-chat
                                    // default chain, unrelated to any group —
                                    // still displayed the default group's name.
                                    // The header then contradicted the model
                                    // line right below it and made a real
                                    // routing failure read as normal operation,
                                    // which is what made that bug hard to spot.
                                    // Mirrors iOS, which keys the group glyph
                                    // off the binding (`isGroupBound`) rather
                                    // than off a name lookup.
                                    //
                                    // [T-android-topbar-manual-entry-name] What
                                    // this row shows when NO group is bound.
                                    // Returning "" there dropped the label and
                                    // the chevron both, so picking a model by
                                    // hand (which is exactly what unbinds the
                                    // group) left a bare green dot with no text
                                    // beside it — the row went blank precisely
                                    // when the user had just made an explicit
                                    // choice, and the only way back to the
                                    // picker was tapping an unlabelled dot.
                                    //
                                    // iOS renders one always-populated label
                                    // here: the group's name when bound, the
                                    // MODEL's name on a direct-entry pick, and
                                    // "No model selected" when nothing resolves
                                    // (SessionModelPicker.displayName(for:)),
                                    // marking the group case with an extra
                                    // stack glyph rather than by swapping the
                                    // text out. Match that chain so the row
                                    // always names something.
                                    val groupNameDisplay = selectedGroupName.ifEmpty {
                                        if (selectedGroupId == null) {
                                            // Direct-entry pick: name the model
                                            // that is actually in effect.
                                            modelName
                                        } else {
                                            val defaultGroupId = providerRepository.defaultPrimaryGroupId
                                            // The full word, not the picker's
                                            // model_picker_default_badge: that
                                            // one is abbreviated in some locales
                                            // to fit its capsule ("Predet.").
                                            availableGroups.firstOrNull { it.id == defaultGroupId }?.name
                                                ?: stringResource(R.string.common_default)
                                        }
                                    }.ifEmpty {
                                        // Nothing bound and no model resolved
                                        // yet. Still name the state instead of
                                        // collapsing to a dot, so the picker
                                        // keeps a visible, tappable label.
                                        stringResource(R.string.model_picker_no_model_selected)
                                    }
                                    if (groupNameDisplay.isNotEmpty()) {
                                        // [T-android-topbar-manual-entry-name]
                                        // Row 1 now names a model as readily as
                                        // a group, so the two cases would read
                                        // identically without this. iOS marks
                                        // the group case with a stack glyph
                                        // ahead of the label; Layers is the
                                        // same stand-in the model pickers here
                                        // already use for `square.stack.3d.up`.
                                        if (selectedGroupId != null) {
                                            Icon(
                                                Icons.Default.Layers,
                                                contentDescription = null,
                                                tint = ChatColors.secondaryText,
                                                modifier = Modifier.size(10.dp),
                                            )
                                        }
                                        Text(
                                            text = groupNameDisplay,
                                            fontSize = CHAT_GROUP_SIZE,
                                            lineHeight = titleRows.group,
                                            fontWeight = FontWeight.Medium,
                                            color = ChatColors.primaryText.copy(alpha = CHAT_BAR_GROUP_TEXT_ALPHA),
                                            maxLines = 1,
                                            style = noFontPad,
                                        )
                                        Icon(
                                            Icons.Default.KeyboardArrowDown,
                                            contentDescription = null,
                                            tint = ChatColors.secondaryText,
                                            modifier = Modifier.size(14.dp),
                                        )
                                    }
                                }
                                // Line 2: "provider · model" (iOS: "MiniMax ·
                                // MiniMax-M2.7") + the thinking-level badge laid
                                // out as a Row of two SEPARATE tappable siblings
                                // (mirrors iOS AIChatView row-2 HStack).
                                //
                                // [T-android-thinking-badge-navbar] Gesture
                                // separation: the whole subtitle Column above owns
                                // `clickable { showModelPicker = true }`, so a tap
                                // on the model text still opens the model picker.
                                // The badge declares its OWN `clickable` (see
                                // ThinkingLevelBadge), and in Compose the innermost
                                // clickable consumes the down/up events — so a tap
                                // that lands on the badge opens the thinking sheet
                                // and never bubbles up to the Column's model-picker
                                // handler. Two hit targets, zero gesture conflict,
                                // no pointerInput plumbing needed.
                                //
                                // Sizing: the model text takes `weight(1f, fill =
                                // false)` so it truncates first (Ellipsis) when the
                                // navbar is narrow; the badge has no weight, so it
                                // keeps its intrinsic width and always renders in
                                // full — the level label never gets clipped.
                                if (providerName.isNotEmpty() || modelName.isNotEmpty()) {
                                    val thinkingLevelBadgeState by viewModel.thinkingLevel.collectAsState()
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        // [T-codex-fast-mode] Speed badge ahead of the
                                        // resolved model name, shown only while a
                                        // faster tier is on AND the active model is
                                        // eligible (iOS 9e3c76ef row-3 placement).
                                        // [T-speed-tier-icons] Outline bolt for
                                        // Fast, solid bolt for Ultrafast.
                                        // displayedSpeedTier is already STANDARD for
                                        // an ineligible model, and FAST where
                                        // Ultrafast falls back.
                                        val navSpeedTier by viewModel.displayedSpeedTier.collectAsState()
                                        SpeedTierNavBadge(navSpeedTier)
                                        Text(
                                            text = if (providerName.isNotEmpty() && modelName.isNotEmpty()) {
                                                "$providerName · $modelName"
                                            } else {
                                                modelName.ifEmpty { providerName }
                                            },
                                            fontSize = CHAT_MODEL_SIZE,
                                            lineHeight = titleRows.model,
                                            color = ChatColors.primaryText.copy(alpha = CHAT_BAR_MODEL_TEXT_ALPHA),
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            style = noFontPad,
                                            // Yield first when space is tight; the
                                            // badge to the right stays intrinsic.
                                            modifier = Modifier.weight(1f, fill = false),
                                        )
                                        // Show the badge whenever thinking is on,
                                        // and ALSO when it's Off but the active
                                        // model supports deep thinking (iOS
                                        // parity, e6bd75efc): the icon + "Off"
                                        // pill is then a discoverable tap target
                                        // for enabling thinking via the level
                                        // sheet. The Off pill is gated on
                                        // currentModelSupportsReasoning so
                                        // non-reasoning models don't grow a dead
                                        // toggle; an enabled level still shows
                                        // unconditionally (user may have opted in
                                        // on an unknown-capability model).
                                        if (viewModel.availableThinkingLevels.isNotEmpty() &&
                                            (
                                                thinkingLevelBadgeState.isEnabled ||
                                                    viewModel.currentModelSupportsReasoning
                                            )
                                        ) {
                                            ThinkingLevelBadge(
                                                level = thinkingLevelBadgeState,
                                                onClick = { showThinkingLevelSheet = true },
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                navigationIcon = {
                    // [T-android-tablet-split] See `isTwoPane`.
                    if (!isTwoPane) {
                        IconButton(onClick = onBack) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                        }
                    } else if (onToggleSidebar != null) {
                        // [T-android-tablet-sidebar-collapse] The slot the back
                        // arrow vacates in two-pane becomes the sidebar toggle.
                        //
                        // ONE glyph for both states — the list icon, meaning
                        // "the session list", with the action stated in the
                        // content description instead.
                        //
                        // A directional chevron was tried for the expanded
                        // state and is wrong here: this is the slot that used
                        // to hold the back arrow, so a leading chevron reads as
                        // "go back" — precisely the meaning two-pane removed.
                        // Swapping the glyph on toggle also makes the control
                        // look like two different buttons rather than one
                        // switch. A stable icon whose accessible label changes
                        // is both clearer and honest about what it targets.
                        //
                        // `Menu` rather than `List`, which this first used.
                        // List draws a bulleted list — dots plus rules — whose
                        // ink sat high and left in the 24dp box (measured 41x23
                        // px with its mass above centre), so it read as a small
                        // mark floating above the ⋮ at the other end of this
                        // same bar. Menu's three full-width bars fill the box
                        // symmetrically and optically centre against it; both
                        // glyphs now share a baseline to the pixel. Menu is
                        // also the conventional sidebar-toggle icon.
                        //
                        // [T-android-split-toggle-align] Two corrections, both
                        // measured on a Mate Pad against the SESSION LIST's
                        // toolbar rather than this bar's own ⋮ — the toggle sits
                        // hard against the pane seam, so the icons it is read
                        // beside are the list's Schedule/Terminal, not the
                        // kebab at the far end of this bar. Aligned only to the
                        // kebab, it measured 8px shorter and 3.5px lower than
                        // its actual neighbours.
                        //
                        // 1. `offset(y = 2.dp)`: this bar is 60dp (see
                        //    expandedHeight below — sized for the 3-row title
                        //    and NOT reducible without re-triggering
                        //    T-topbar-model-row-clip), while the list's bar is
                        //    M3's default 64dp. A TopAppBar centres its
                        //    navigation icon in its OWN height, so the 4dp
                        //    difference put this glyph 2dp above the list's row.
                        //    Offsetting by half the delta lands it on the list's
                        //    baseline while leaving the taller bar intact.
                        //
                        // 2. `size(28.dp)`: Menu's three bars ink only ~12 of
                        //    their 24dp viewport (bars at y=6/11/16), where the
                        //    circular Schedule and boxy Terminal fill ~20 of
                        //    theirs. At a matched box size Menu therefore reads
                        //    markedly lighter and smaller. Scaling the box to
                        //    28dp brings its ink to ~14dp, closing most of the
                        //    optical gap. The IconButton's 48dp touch target is
                        //    unchanged, so this is purely visual weight.
                        IconButton(
                            onClick = onToggleSidebar,
                            modifier = Modifier.offset(y = 2.dp),
                        ) {
                            Icon(
                                Icons.Filled.Menu,
                                contentDescription = stringResource(
                                    if (sidebarCollapsed) {
                                        R.string.chat_show_sidebar
                                    } else {
                                        R.string.chat_hide_sidebar
                                    },
                                ),
                                modifier = Modifier.size(28.dp),
                            )
                        }
                    }
                },
                actions = {
                    // iOS: "..." circle button → dropdown menu
                    Box {
                        IconButton(onClick = { showChatMenu = true }) {
                            Icon(Icons.Default.MoreVert, contentDescription = "More")
                        }
                        MinisMenu(
                            expanded = showChatMenu,
                            onDismissRequest = { showChatMenu = false },
                            // [UI-261103-04] A long chat menu stops at 60% of the window and scrolls.
                            heightFraction = 0.6f,
                        ) {
                            // [T-android-memory-enabled-minisconfig] Gate the
                            // "Memories in Session" item below on the session's
                            // live memoryEnabled — when memory is off the entry
                            // disappears, consistent with the per-session gating
                            // of the memory_get / memory_write tools and the
                            // system-prompt injection.
                            val menuMemoryEnabled by viewModel.memoryEnabled.collectAsState()
                            // [T-android-menu-icons-ios] Every row's icon goes
                            // through MenuItemIcon (one size, Outlined only) and
                            // follows the iOS SF Symbol for the same item, so the
                            // column reads as one set instead of a mix of filled
                            // and outlined glyphs of different weights.
                            // [T-new-chat-menu-entry] New Chat — first item
                            // (iOS parity: square.and.pencil at the top of the
                            // "..." menu). Streaming sessions confirm first.
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_new_chat)) },
                                onClick = {
                                    showChatMenu = false
                                    if (isStreaming) {
                                        showNewChatStopDialog = true
                                    } else {
                                        onNewChat()
                                    }
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.EditSquare)
                                },
                            )
                            // [T-multi-select-share] Share Chat… beside New Chat (iOS
                            // groups them), disabled while the chat has nothing to share.
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_share_share_chat)) },
                                enabled = messages.isNotEmpty(),
                                onClick = {
                                    showChatMenu = false
                                    openSharePicker(null)
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.IosShare)
                                },
                            )
                            // [T-in-chat-search] Search in Chat, after Share Chat…
                            // as in the iOS "…" menu.
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_search_in_chat)) },
                                enabled = messages.isNotEmpty(),
                                onClick = {
                                    showChatMenu = false
                                    chatSearch.activate()
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Search)
                                },
                            )
                            MinisMenuDivider()
                            // Clear Chat (iOS parity, red)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_clear_chat), color = MaterialTheme.colorScheme.error) },
                                onClick = {
                                    showChatMenu = false
                                    showClearChatDialog = true
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Delete, tint = MaterialTheme.colorScheme.error)
                                },
                            )
                            MinisMenuDivider()
                            // Open Terminal (iOS parity) — session-bound, starts in /var/minis
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_open_terminal)) },
                                onClick = {
                                    showChatMenu = false
                                    onOpenTerminal()
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Terminal)
                                },
                            )
                            // Open Browser (iOS parity)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_open_browser)) },
                                onClick = {
                                    showChatMenu = false
                                    viewModel.toggleBrowserSheet()
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Language)
                                },
                            )
                            // Browse Chat Files (iOS parity) — opens file browser at /var/minis
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_browse_chat_files)) },
                                onClick = {
                                    showChatMenu = false
                                    onBrowseChatFiles()
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Folder)
                                },
                            )
                            MinisMenuDivider()
                            // Session Skills (iOS parity)
                            if (skillRepository != null) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.session_skills_title)) },
                                    onClick = {
                                        showChatMenu = false
                                        showSkillsSheet = true
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Extension)
                                    },
                                )
                            }
                            // [T-mcp-integration-android] MCPs in Session, next to Skills.
                            if (mcpRepository != null) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.session_mcps_title)) },
                                    onClick = {
                                        showChatMenu = false
                                        showMcpsSheet = true
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Handyman)
                                    },
                                )
                            }
                            // Session Memory (iOS parity)
                            if (memoryRepository != null && menuMemoryEnabled) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.session_memory_title)) },
                                    onClick = {
                                        showChatMenu = false
                                        viewModel.toggleMemorySheet()
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Psychology)
                                    },
                                )
                            }
                            // [PAR-261104-01] Speak Responses, after the session rows as on iOS.
                            SpeakResponsesMenuItem()
                            MinisMenuDivider()
                            // Token Usage (iOS parity)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.settings_token_usage)) },
                                onClick = {
                                    showChatMenu = false
                                    showTokenUsageSheet = true
                                },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.Tag)
                                },
                            )
                            // Enhanced Cache (iOS parity, commit 57aaf122):
                            // 1-hour Anthropic cache TTL. Only shown for the
                            // official Anthropic API (not relays / other
                            // providers) — showEnhancedCacheToggle recomputes on
                            // model/provider switch. First enable prompts a
                            // one-time extra-billing confirmation.
                            val showEnhancedCache by viewModel.showEnhancedCacheToggle.collectAsState()
                            val enhancedCacheOn by viewModel.enhancedCacheEnabled.collectAsState()
                            if (showEnhancedCache) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_menu_enhanced_cache)) },
                                    onClick = {
                                        if (enhancedCacheOn) {
                                            viewModel.setEnhancedCacheEnabled(false)
                                        } else if (viewModel.isEnhancedCacheConfirmed()) {
                                            viewModel.setEnhancedCacheEnabled(true)
                                        } else {
                                            showChatMenu = false
                                            showEnhancedCacheDialog = true
                                        }
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.History)
                                    },
                                    trailingIcon = {
                                        SettingsSwitch(
                                            checked = enhancedCacheOn,
                                            onCheckedChange = {
                                                if (enhancedCacheOn) {
                                                    viewModel.setEnhancedCacheEnabled(false)
                                                } else if (viewModel.isEnhancedCacheConfirmed()) {
                                                    viewModel.setEnhancedCacheEnabled(true)
                                                } else {
                                                    showChatMenu = false
                                                    showEnhancedCacheDialog = true
                                                }
                                            },
                                        )
                                    },
                                )
                            }
                            // [T-codex-fast-mode] Fast Mode (iOS parity,
                            // fb671083 + 838ba929): shown when the active model
                            // is a gpt-family model served through the
                            // Responses path (useResponsesAPI instance or Codex
                            // OAuth). App-level persisted toggle; while on, the
                            // Responses body carries service_tier="priority"
                            // (≈1.5x faster at 2x credit burn on the ChatGPT
                            // subscription) and the nav model row shows a bolt
                            // badge. Sits next to Enhanced Cache — both are
                            // model-invocation controls (iOS 09944220 grouping).
                            //
                            // [T-speed-tier] On a model that also offers
                            // Ultrafast the switch becomes a "Speed ›" row that
                            // opens a Standard / Fast / Ultrafast submenu and
                            // shows the current tier. Everywhere else the row
                            // stays exactly the old single switch.
                            val showFastMode by viewModel.showFastModeToggle.collectAsState()
                            val showUltrafast by viewModel.showUltrafastOption.collectAsState()
                            val shownSpeedTier by viewModel.displayedSpeedTier.collectAsState()
                            val fastModeOn = shownSpeedTier != com.openminis.app.data.SpeedTier.STANDARD
                            if (showFastMode && showUltrafast) {
                                DropdownMenuItem(
                                    // [T-android-ultrafast-align] Named after the
                                    // feature ("Fast Mode"), as on iOS 43b3f006f;
                                    // the tiers inside keep their names.
                                    text = { Text(stringResource(R.string.chat_menu_fast_mode_tier)) },
                                    onClick = {
                                        showChatMenu = false
                                        showSpeedMenu = true
                                    },
                                    // [T-speed-tier-icons] The entry is a
                                    // speedometer (iOS `speedometer`); the
                                    // trailing text names the tier, no icon.
                                    leadingIcon = {
                                        MenuItemIcon(com.openminis.app.ui.components.SpeedTierIcons.Speedometer)
                                    },
                                    trailingIcon = {
                                        Row(verticalAlignment = Alignment.CenterVertically) {
                                            Text(
                                                speedTierLabel(shownSpeedTier),
                                                style = MaterialTheme.typography.bodyMedium,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                            )
                                            Icon(
                                                Icons.Default.ChevronRight,
                                                contentDescription = null,
                                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                                modifier = Modifier.size(18.dp),
                                            )
                                        }
                                    },
                                )
                            } else if (showFastMode) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_menu_fast_mode)) },
                                    onClick = { viewModel.setFastModeEnabled(!fastModeOn) },
                                    // [T-speed-tier-icons] Fast = outline bolt,
                                    // the same glyph as its submenu row.
                                    leadingIcon = {
                                        MenuItemIcon(com.openminis.app.ui.components.SpeedTierIcons.BoltOutline)
                                    },
                                    trailingIcon = {
                                        SettingsSwitch(
                                            checked = fastModeOn,
                                            onCheckedChange = { viewModel.setFastModeEnabled(it) },
                                        )
                                    },
                                )
                            }
                            // Auto Compact: app-level persisted toggle mirroring
                            // iOS `autoCompactEnabled`. On → crossing the
                            // compact threshold before a send compacts silently
                            // and sends; off → the user is asked first. Lives
                            // beside Fast Mode because both are model-invocation
                            // controls the user flips mid-conversation.
                            val autoCompactOn by viewModel.autoCompactEnabled.collectAsState()
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.chat_menu_auto_compact)) },
                                onClick = { viewModel.setAutoCompactEnabled(!autoCompactOn) },
                                leadingIcon = {
                                    MenuItemIcon(MenuSymbols.CloseFullscreen)
                                },
                                trailingIcon = {
                                    SettingsSwitch(
                                        checked = autoCompactOn,
                                        onCheckedChange = { viewModel.setAutoCompactEnabled(it) },
                                    )
                                },
                            )
                            // T287: debug-only crash trigger so the user can verify
                            // ACRA/native crash log generation (T283). Throws a
                            // RuntimeException from the click handler — the
                            // uncaught-exception handler catches it and writes
                            // a crash-<stamp>.log under filesDir/logs/.
                            if (BuildConfig.DEBUG) {
                                MinisMenuDivider()
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            stringResource(R.string.debug_trigger_crash_menu),
                                            color = MaterialTheme.colorScheme.error,
                                        )
                                    },
                                    onClick = {
                                        showChatMenu = false
                                        throw RuntimeException(
                                            "Debug crash triggered by user (T287)",
                                        )
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(
                                            MenuSymbols.BugReport,
                                            tint = MaterialTheme.colorScheme.error,
                                        )
                                    },
                                )
                            }
                        }
                        // [T-speed-tier] Speed submenu: three mutually exclusive
                        // tiers, the current one checked. Anchored like the chat
                        // menu it came from.
                        MinisMenu(
                            expanded = showSpeedMenu,
                            onDismissRequest = { showSpeedMenu = false },
                        ) {
                            val currentTier by viewModel.displayedSpeedTier.collectAsState()
                            for (tier in com.openminis.app.data.SpeedTier.entries) {
                                DropdownMenuItem(
                                    text = { Text(speedTierLabel(tier)) },
                                    onClick = {
                                        viewModel.setSpeedTier(tier)
                                        showSpeedMenu = false
                                    },
                                    leadingIcon = { SpeedTierMenuGlyph(tier) },
                                    trailingIcon = {
                                        if (tier == currentTier) {
                                            Icon(
                                                Icons.Default.Check,
                                                contentDescription = null,
                                                tint = MaterialTheme.colorScheme.primary,
                                                modifier = Modifier.size(18.dp),
                                            )
                                        }
                                    },
                                )
                            }
                        }
                    }
                },
                windowInsets = WindowInsets.statusBars,
                colors = androidx.compose.material3.TopAppBarDefaults.topAppBarColors(
                    // [UI-261101-07] ChatTopBarScrim, under the bar, is the fade.
                    containerColor = Color.Transparent,
                    scrolledContainerColor = Color.Transparent,
                ),
                // [T-android-topbar-shrink] 76dp → 68dp. The earlier
                // T-topbar-model-row-clip fix bumped 60dp → 76dp to give the
                // 3-row title (14sp/lh17 + 12sp/lh14 + 11sp/lh13 ≈ 44sp text
                // + 4dp+2dp+1dp vertical padding ≈ 51dp on mdpi, mid-60s on
                // xxhdpi) room to breathe — but overshot, leaving visible
                // dead-space below the model row. This trim pairs with the
                // outer Column's vertical-padding drop (4dp→2dp above):
                // budget is now ~44sp text + 2dp+2dp+1dp ≈ 49dp typical,
                // ~58-62dp at xxhdpi 2.625× rounding. 68dp keeps a 6-10dp
                // safety margin so the model name still fits at any
                // user-configured font scale on xhdpi/xxhdpi without
                // re-clipping (T-topbar-model-row-clip regression check).
                // Font sizes + lineHeights stay untouched per spec.
                //
                // [UI-261031-01, GH #509] ...but the margin only held up to
                // about 110%: at a 125% system font the three line heights
                // (19sp + 14sp + 13sp = 46sp) alone grow by ~12dp, and the
                // provider/model row and thinking badge were cut off along
                // their bottom edge. Grow the bar by exactly what those 46sp
                // gain over 46dp at the current font scale (non-linear on
                // Android 14+, hence sp.toDp rather than a multiply), so
                // 100% stays at 68dp.
                //
                // [UI-261101-07] 68dp -> 60dp. Messages now fade out behind
                // the bar, so its empty space reads as lost screen: measured on
                // a Pixel 6 the title's ink is 46dp of the 68dp. Checked for
                // clipping at 100% and 125% system font.
                //
                // Per row, not 46.sp in one go: font scaling is non-linear, so
                // the small rows grow by more than their sum would.
                //
                // [UI-261103-06] The rows' heights now come from the font in
                // use (rememberChatTitleRows): 60dp at 100% on Roboto as
                // before, taller where the system font needs more.
                expandedHeight = titleRows.barHeight,
            )
            com.openminis.app.ui.ext.TopBannerHost()
        } },
        snackbarHost = { SnackbarHost(snackbarHostState) },
    ) { padding ->
        // [T-android-scroll-fab-content-inset] The chat pane's own width, used
        // below to inset the scroll buttons to the capped content column.
        var chatPaneWidthPx by remember { mutableStateOf(0) }
        val chatBackdrop = rememberChatBackdrop()
        val composerInset = remember { ChatComposerInset() }
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .imePadding()
                .onGloballyPositioned { chatPaneWidthPx = it.size.width },
        ) {
        Column(
            modifier = Modifier.fillMaxSize(),
        ) {
            // Dismiss keyboard when the USER scrolls the messages. Gated on
            // `isUserDragging` (a real finger drag) rather than
            // `listState.isScrollInProgress` — the latter is also true during
            // the streaming auto-follow's programmatic glide, so the old code
            // hid the keyboard + cleared focus on every streaming tick, which
            // closed the IME mid-stream and dropped the user's in-flight
            // keystroke. [T-android-composer-input-blocked-while-streaming]
            LaunchedEffect(isUserDragging) {
                if (isUserDragging) {
                    // [FIX-261022-07 #472] Not while the IME is dictating:
                    // hiding it ends the voice session (Gboard logs
                    // stopVoiceInput reason SHUTDOWN right after our hide), and
                    // a dictating user scrolls up to look at what they are
                    // answering. See ImeDictation.
                    if (ImeDictation.recordingActive(context)) {
                        AppLogger.debug("ScrollFollow", "drag keeps the keyboard: audio recording active (IME voice typing)")
                        return@LaunchedEffect
                    }
                    // Not releaseComposerAfterSend(): this is scroll-to-dismiss,
                    // a direct request to get the keyboard out of the way, and
                    // it must obey even with a hardware keyboard attached (the
                    // user may be scrolling back to read something).
                    keyboardController?.hide()
                    focusManager.clearFocus()
                }
            }

            // Messages + scroll-to-bottom button
            Box(modifier = Modifier.weight(1f)) {
                var toolBarHeightPx by remember { mutableStateOf(0) }
                // [T-p2-agent-callback] Synthetic delegate block behind a tapped
                // callback card; hosted at this stable scope so the sheet survives
                // LazyColumn item disposal.
                var callbackDetailBlock by remember { mutableStateOf<AssistantBlock?>(null) }
                val density = LocalDensity.current
                val toolBarHeightDp = with(density) { toolBarHeightPx.toDp() }
                // T166 / T170 / T173: bottomReserve must clear the visible
                // top of the floating tool-status overlay. Layout primitives
                // come from FloatingToolStatusBar:
                //   - status bar height = 38 dp
                //   - thumbnail floats over the bar with overhang = 27 dp
                //   - thumbnail TOP = bar top - overhang = 65 dp above the
                //     input bar's upper edge (which is also the LazyColumn
                //     bottom edge under reverseLayout).
                //
                // `onGloballyPositioned` on the wrapper Box reports ~98 dp
                // because it includes wrapper padding(bottom=6) + horizontal
                // padding insets + shadow allowance — none of which are
                // *visually occluding* the LazyColumn. Using the measured
                // value + 8 dp left a ~25 dp gap above the thumbnail (red
                // box in the user's report).
                //
                // Pin to the visual constant: thumbnail height (65 dp) + a
                // visual buffer (18 dp) so the latest row's bottom has clear
                // breathing room above the thumbnail top.
                //
                // T174: an earlier version gated reserve on `toolBarHeightPx
                // > 0`, but `onGloballyPositioned` fires asynchronously after
                // the first floating-bar layout pass; for one frame after
                // toolBlocks appeared the reserve evaluated the small
                // default (28 dp) and the just-arrived user bubble landed
                // beneath the bar. Logcat showed the inverse glitch too:
                // `toolBarHeightPx=258 toolBarHeightDp=0 reserve=28` — the
                // px state and the dp/reserve values come from different
                // recomposition snapshots. Drive the reserve directly off
                // the same predicate used for *whether* the floating bar is
                // emitted (`hasFloatingTools` below) so reserve and bar
                // visibility flip on the same frame.
                // [T-android-chat-cannot-scroll-bottom-many-tools]
                // Bug (user report): with 7+ tools the user couldn't scroll the
                // last messages above the floating tool status bar.
                //
                // Asymmetry between the bar's render condition and its
                // bottomReserve gate: [lastToolBlocks] (drives whether to
                // mount FloatingToolStatusBar) merges `messages` with the
                // streaming-side-channel `streamingById`, so during a live
                // turn the in-flight tool's toolStatus shows up there →
                // bar renders. [hasFloatingTools] (drives bottomReserve)
                // only read `messages`, which the streaming architecture
                // intentionally leaves stable during a turn — so the
                // in-flight tool is invisible to this predicate → reserve
                // collapsed to 20dp while a 65dp+6dp floating bar covered
                // the bottom of the LazyColumn. The new arrivals (status
                // pill, "Minis is thinking" indicator, inline retry banner) landed
                // behind the bar with no way to scroll them into view.
                //
                // Fix: also subscribe to streamingById so the predicate
                // matches the bar's actual mount condition. The bar's
                // mount uses `lastToolBlocks.isNotEmpty()` over the merged
                // view; we mirror that semantically by checking the same
                // filter on both sources.
                // [T-android-session-entering-dots] Entering a session whose
                // rows are not loaded yet showed an empty chat area until the
                // whole history snapped in. Like iOS (AIChatView
                // SessionLoadingCard), a centred "…" stands in, fading out as
                // the list fades in. Only on entry: a reload with rows on
                // screen never shows it.
                val sessionLoadedForDots by viewModel.sessionLoadedState.collectAsState()
                val enteringSession = showSessionEnteringIndicator(
                    isDraft = viewModel.isDraftSession,
                    sessionLoaded = sessionLoadedForDots,
                    messagesEmpty = messages.isEmpty(),
                    safeMode = com.openminis.app.crash.CrashFrequencyDetector.isSafeMode(),
                )
                // Starts at its first target, so a session whose rows are
                // already in memory draws at full opacity with no fade.
                val listEntryAlpha by androidx.compose.animation.core.animateFloatAsState(
                    targetValue = if (enteringSession) 0f else 1f,
                    animationSpec = tween(SessionEnteringDots.EXIT_MS),
                    label = "listEntryAlpha",
                )
                val streamingById by viewModel.streamingById.collectAsState()
                val hasFloatingTools = remember(messages, streamingById) {
                    val merged = if (streamingById.isEmpty()) messages
                                 else mergeStreamingOverlay(messages, streamingById)
                    // [T-android-toolbar-reserve-compaction] The bar's own
                    // predicate, compaction cut included.
                    hasFloatingToolBarBlocks(merged)
                }
                // Halve the breathing room above the input bar in both
                // states — felt too sparse before. The thumbnail's 65dp
                // physical height is preserved (it has to clear the
                // floating overlay).
                //
                // T245: buffer raised 9dp → 14dp so the gap between the
                // last LazyColumn tool row and the floating thumbnail's
                // top reads at least as loose as the inter-tool spacing
                // (each ToolCallPill carries padding(vertical = 3.dp) +
                // LazyColumn spacedBy(2.dp) = ~8dp inter-tool gap; the
                // 9dp buffer combined with the floating bar's internal
                // overhang was visually tighter than 8dp). 14dp also
                // matches the no-tool branch — single visual constant
                // for "row-bottom → bottom chrome" breathing room.
                // [T-bottom-occluded 0a6d3c92] No-tools branch bumped from
                // 14dp → 20dp to give the last message bubble a comfortable
                // gap above the composer's top edge. With 14dp the trailing
                // line sat too close to the composer shadow / rounded edge
                // (user reported "the bottom of the text is slightly clipped"). The floating-tools branch
                // already reserves visualOverlayHeight (65dp) + buffer and
                // was not part of the report; keep its +14 buffer.
                // [T-android-toolbar-gap] Measured from what is actually
                // drawn: the thumbnail's top with Tool preview ON, the bar's
                // own top with it OFF. Pinning to the 65dp thumbnail in both
                // states left a 27dp-larger gap above a preview-less bar.
                // The gap above the overlay's visible top is the same 8dp
                // either way (ON: 6 + 65 + 8 = 79dp, the reserve it always
                // had). It reads the same state the bar's LocalToolPreviewEnabled
                // is fed from, so the reserve and the bar change in the same
                // frame; a toggle
                // re-pins through LaunchedEffect(bottomReserve) below.
                // [PAR-261101-20] Trailing thumbnail: a last line ending short
                // of it runs down beside it. A 250 ms look, not a layout hook,
                // since a running shell command lays nothing out at all.
                // [UI-261101-10] The resume banner and the compact progress are
                // list rows below the reply, not in flatItems: a tail measured
                // above them would leave them under the thumbnail, Resume included.
                val rowBelowReply = canResume || compactProgress != null
                val previewTuckActive = hasFloatingTools && toolPreviewEnabled && toolPreviewTrailing && !rowBelowReply
                // [FIX-261116-11] The tail row decides while it is measured how
                // much room it keeps above the thumbnail (previewTuckSpace), so
                // the list's own padding no longer changes with the tuck.
                PreviewTuckDriver(previewTuck, previewTuckActive, viewModel.isStreaming)
                val bottomReserve =
                    if (hasFloatingTools) {
                        FloatingToolBarMetrics.visibleTop(toolPreviewEnabled && !previewTuckActive) +
                            FloatingToolBarMetrics.ROW_GAP
                    } else 20.dp
                // [T-android-reserve-anchor] The reserve is the reversed list's
                // bottom contentPadding, which sits BEFORE every item: when it
                // grows (the floating tool bar appears with a turn's first
                // tool call) every visible row moves up by the difference.
                // Following users are re-pinned below; a user who scrolled up
                // to read history got shifted ~59dp with nothing to undo it.
                // Offset the change in the same pass (requestScrollToItem
                // applies at the next measure, so no frame shows the shift).
                // Read without observation: this composable must not
                // recompose on every scroll tick.
                val reservePx = with(LocalDensity.current) { bottomReserve.roundToPx() }
                val lastReservePx = remember(sessionId) { intArrayOf(-1) }
                if (lastReservePx[0] >= 0 && reservePx != lastReservePx[0]) {
                    val delta = reservePx - lastReservePx[0]
                    androidx.compose.runtime.snapshots.Snapshot.withoutReadObservation {
                        if (userScrolledAway && !isNearBottom.value) {
                            listState.requestScrollToItem(
                                listState.firstVisibleItemIndex,
                                (listState.firstVisibleItemScrollOffset + delta).coerceAtLeast(0),
                            )
                        }
                    }
                }
                lastReservePx[0] = reservePx
                // T174: when bottomReserve changes (toolbar appearing /
                // disappearing or thumbnail height shift), re-pin to bottom
                // if we are currently following. Without this, the new
                // contentPadding is honoured for layout but reverseLayout
                // won't actively scroll the list — items can wind up below
                // the viewport's new bottom edge until the next streaming
                // delta triggers a follow. iOS does the same in V3:54-68
                // when contentInset.bottom changes.
                LaunchedEffect(bottomReserve) {
                    // [T-android-send-no-autoscroll-behind-preview] Send-grace
                    // bypass: within SEND_FOLLOW_GRACE_MS of a user message
                    // append the isNearBottom gate is waived — the user JUST
                    // sent (userScrolledAway was explicitly reset), but the
                    // freshly-inserted user/thinking rows leave the live
                    // anchor transiently "not at bottom", which used to skip
                    // this pin and strand the new rows behind the floating
                    // tool bar when the reserve grew. All gates stay in force
                    // outside the grace window, so the C2 stream-end
                    // protections are untouched (a stream end is never
                    // within 2s of the user's send).
                    val sinceSendMs = System.currentTimeMillis() - lastUserAppendMs
                    val sendGrace = lastUserAppendMs > 0L && sinceSendMs in 0..SEND_FOLLOW_GRACE_MS
                    if (!userScrolledAway && (isNearBottom.value || sendGrace)) {
                        val reason = if (!isNearBottom.value) "send-grace" else "near-bottom"
                        tracedScrollToItem("reserve-change/$reason", 0, 0)
                    }
                }
                // T120: removed three streaming-time LaunchedEffects that
                // each called scrollToItem(0) on every chunk:
                //   - LE(bottomReserve): toolbar resize re-snap
                //   - LE(lastToolCount): per-tool-pill follow
                //   - LE(lastAwaiting):  thinking-indicator follow
                // They fired several times per second during streaming and
                // turned every layout pass into a scroll command, fighting
                // reverseLayout's native bottom-anchor behavior. With
                // reverseLayout=true Compose already keeps the visual
                // bottom pinned when the list is at offset 0; if the user
                // scrolled away, the JumpToBottom FAB is the explicit
                // affordance to return.

                // Flatten each message into multiple LazyColumn items so that older blocks
                // (text / tool pills / thinking) are frozen LazyList items while only the
                // last streaming block changes height. This keeps scroll-hovering stable:
                // LazyListState anchors on a stable item key + pixel offset, and inserting
                // or growing the trailing item never disturbs earlier items.
                //
                // T94: long sessions (hundreds of messages, deep tool chains) made the
                // flatten step expensive enough to stall composition on the main thread —
                // every streaming token recomposed the parent and re-ran the O(N · blocks)
                // walk inside `remember`, producing visible jank and ANRs on slower
                // devices. Run the flatten on Dispatchers.Default and publish the result
                // through a snapshot-state field so the LazyColumn renders the previous
                // frame's list while the next one computes. Keyed on `sessionId` so a
                // chat-switch resets the cache; LaunchedEffect(messages) reruns the
                // computation on every new emission.
                var flatItems by remember(sessionId) {
                    mutableStateOf<List<FlatChatItem>>(emptyList())
                }
                // [T-android-stream-grow-reveal] Spots live-reply rows that
                // appear while following; see the flatten pass below.
                val growRevealTracker = remember(sessionId) { StreamGrowRevealTracker() }
                SideEffect { voiceScreenItems.items = flatItems }
                // [T-android-coldload-offmain-parse] Composition-snapshot
                // prewarmer (captures the markdown palette) used by the
                // flatten effect below to warm the parse caches for the
                // viewport-candidate fragments off-main.
                val prewarmMarkdown = rememberMarkdownPrewarmer()
                // [T-android-jank-diag-logging] Cold-open one-line summary
                // state: emitted ONCE per session open at the first
                // firstItem.placed; prewarmMs is filled by the parallel
                // prewarm when (if) it has finished by then, else -1.
                var lastColdPrewarmMs by remember(sessionId) { mutableStateOf(-1L) }
                var coldOpenSummaryEmitted by remember(sessionId) { mutableStateOf(false) }
                val screenMountAtMs = remember(sessionId) { System.currentTimeMillis() }
                // [T-android-row-keys-stable] Messages seen live on this
                // screen keep one row per paragraph for good, so a reply's
                // row keys never change under a reader (see
                // LiveMessageTracker). Outlives the messages-keyed effect.
                val liveMessageTracker = remember(sessionId) { LiveMessageTracker() }
                // T-streaming-side-channel: messages-level changes (new
                // message, retry, etc.) AND streamingById deltas both feed
                // buildFlatChatItems, but we subscribe to streamingById
                // INSIDE LaunchedEffect (not at top-level) so per-token
                // emissions don't recompose the surrounding ChatScreen
                // scope. The flatten still runs per token (cheap-ish; ran
                // before too), but the rebuild stays off the main UI
                // composable's invalidation list.
                LaunchedEffect(messages, sessionId) {
                    // [T-android-stream-pipeline-incremental] Frozen/live split.
                    //
                    // `messages` is CONSTANT within this effect (the effect is
                    // keyed on it and the streaming turn writes high-frequency
                    // fields into the streamingById side-channel, never the
                    // canonical list). So the rows for every message BEFORE the
                    // first streamed one (= the frozen prefix) can be computed
                    // ONCE per effect lifetime and reused by reference on every
                    // tick. Per tick we only rebuild the live suffix (usually a
                    // single message). Pre-split, every 80ms tick re-flattened
                    // ALL messages (1146 rows on the ANR-loop session), re-ran
                    // splitMarkdownIntoBlockTexts over every frozen message,
                    // and allocated the whole row set fresh — the 130–180MB/s
                    // GC storm and the 100s builds in minis-2026-06-10.log.
                    //
                    // Row-for-row equivalence with the old full build holds by
                    // construction: buildFlatChatItems' neighbor lookbacks
                    // (precededByUser / isResumeContinuation) only ever read
                    // EARLIER messages, the live suffix is built against the
                    // full merged list with fromIndex (lookbacks cross the
                    // boundary), and dedupe continuity is preserved via
                    // seedKeys. Frozen rows are the same instances every tick,
                    // so LazyColumn's key+equals skip path sees ZERO change.
                    //
                    // Throttle (unchanged): conflate() + sample(80) keeps UI
                    // publication at ~12fps regardless of token rate.
                    var frozenRows: List<FlatChatItem> = emptyList()
                    var frozenKeys: Set<String> = emptySet()
                    var frozenSplitIdx = -1
                    var streamWasActive = false
                    // [T-android-stream-pipeline-incremental] Flush the perf
                    // turn when this effect is CANCELLED mid-turn: the
                    // turn-end drain emits `_messages` FIRST (restarting this
                    // messages-keyed effect) and clears the side-channel
                    // after, so the cancelled collector never sees the
                    // empty-stream tick that would fire turnEnd — without the
                    // finally, same-session turns accumulate forever and no
                    // [StreamPerf] summary is ever emitted.
                    try {
                    kotlinx.coroutines.flow.combine(
                        kotlinx.coroutines.flow.flowOf(messages),
                        viewModel.streamingById,
                        // [T-port-fold-tools] Re-fold on a toggle, the setting,
                        // or the user coming back to the bottom.
                        toolFold.changes,
                        // [PAR-261117-01] Display order: an inserted prompt
                        // stands where it was delivered, the ones still
                        // waiting last. Everything below reads this one list.
                    ) { msgs, stream, _ -> toolFold.queuedOrder.apply(msgs) to stream }
                        .conflate()
                        // [PERF-261210-03] Not sample(): its ticker never stops.
                        .throttleLatest(80L)
                        .collect { (msgs, stream) ->
                            val tickStartNs = System.nanoTime()
                            if (stream.isNotEmpty() && !streamWasActive) {
                                streamWasActive = true
                                com.openminis.app.diagnostics.StreamPerfMonitor.turnStart(sessionId)
                            }
                            // First message carrying a live overlay; everything
                            // before it is frozen. Empty stream → whole list is
                            // frozen (covers cold open and post-drain ticks).
                            // Both builds below must use the same snapshot.
                            val liveIds = liveMessageTracker.update(msgs, stream.keys)
                            val splitIdx = if (stream.isEmpty()) {
                                msgs.size
                            } else {
                                val i = msgs.indexOfFirst { stream.containsKey(it.id) }
                                if (i < 0) msgs.size else i
                            }
                            val frozenReused = splitIdx == frozenSplitIdx
                            if (!frozenReused) {
                                val tBuildStart = System.nanoTime()
                                val wasEmptyPre = flatItems.isEmpty()
                                // [T-android-perf-logging] Mark the start of a
                                // full (first / non-streaming) build so the
                                // gap to buildFlatChatItems.firstBuild bounds
                                // the construction cost in isolation.
                                if (wasEmptyPre && stream.isEmpty()) {
                                    com.openminis.app.diagnostics.PerfLongCtx.step(
                                        sessionId,
                                        "buildFlatChatItems.start",
                                        "msgCount=${msgs.size}",
                                    )
                                }
                                val rows = withContext(Dispatchers.Default) {
                                    // [T-android-flatitems-sublist-cme] Pass a
                                    // SNAPSHOT COPY, not msgs.subList(...). A
                                    // subList is a live VIEW backed by msgs and
                                    // shares its modCount; building off-main
                                    // (Dispatchers.Default) while msgs is
                                    // concurrently replaced — and the nested
                                    // messages.subList(idx+1, …).all{} inside
                                    // buildFlatChatItems iterating that view —
                                    // threw ConcurrentModificationException from
                                    // a later frame's SubList.equals. Copying
                                    // severs the view so it can't comodify.
                                    buildFlatChatItems(msgs.take(splitIdx), sessionId, liveMessageIds = liveIds)
                                }
                                val buildMs = (System.nanoTime() - tBuildStart) / 1_000_000
                                frozenRows = rows
                                frozenKeys = rows.mapTo(HashSet()) { it.key }
                                frozenSplitIdx = splitIdx
                                // [T-android-coldload-offmain-parse] Parallel
                                // viewport prewarm: block-parse + inline-warm
                                // the newest (viewport-candidate) markdown
                                // fragments off-main so the first frame's rows
                                // compose as cache HITs. Deliberately launched
                                // in PARALLEL with the flatItems publish, not
                                // before it — blocking the publish would add
                                // the parse latency to time-to-first-frame,
                                // the exact thing this task removes; rows the
                                // prewarm hasn't reached yet just take the
                                // placeholder-then-swap path in
                                // MarkdownBlockBody. Cold/full builds only
                                // (stream empty) — live ticks never get here.
                                if (stream.isEmpty() && rows.isNotEmpty()) {
                                    val prewarmRowLimit = 16
                                    val prewarmCharBudget = 96_000
                                    val raws = mutableListOf<String>()
                                    var charSum = 0
                                    for (item in rows.asReversed()) {
                                        if (raws.size >= prewarmRowLimit || charSum >= prewarmCharBudget) break
                                        val raw = (item as? FlatChatItem.AssistantMarkdownBlock)?.rawText ?: continue
                                        raws.add(raw)
                                        charSum += raw.length
                                    }
                                    if (raws.isNotEmpty()) {
                                        launch(Dispatchers.Default) {
                                            val tPrewarmNs = System.nanoTime()
                                            prewarmMarkdown(raws)
                                            val prewarmMs = (System.nanoTime() - tPrewarmNs) / 1_000_000
                                            lastColdPrewarmMs = prewarmMs
                                            com.openminis.app.diagnostics.PerfLongCtx.step(
                                                sessionId,
                                                "coldPrewarm.done",
                                                "rows=${raws.size} chars=$charSum prewarmMs=$prewarmMs",
                                            )
                                        }
                                    }
                                }
                                // Only emit on the first non-streaming build per
                                // session (cheap reentry-path marker) or whenever
                                // build takes >50 ms (i.e. real work).
                                if ((wasEmptyPre || buildMs >= 50) && stream.isEmpty()) {
                                    com.openminis.app.diagnostics.PerfLongCtx.step(
                                        sessionId,
                                        if (wasEmptyPre) "buildFlatChatItems.firstBuild"
                                        else "buildFlatChatItems.slow",
                                        "msgCount=${msgs.size} rowCount=${rows.size} buildMs=$buildMs",
                                    )
                                    // [T-android-perf-logging] Low-memory risk
                                    // flag: a very high row count is the single
                                    // biggest contributor to cold-open GC
                                    // pressure.
                                    if (rows.size > 3000) {
                                        com.openminis.app.diagnostics.PerfLongCtx.step(
                                            sessionId,
                                            "buildFlatChatItems.highRowCount",
                                            "rowCount=${rows.size} threshold=3000 msgCount=${msgs.size}",
                                        )
                                    }
                                }
                            }
                            // Live suffix: only the streamed message(s). Built
                            // against the merged FULL list so neighbor lookbacks
                            // across the frozen/live boundary stay correct.
                            // sessionId = null keeps the hot path log-free.
                            val liveRows = if (splitIdx >= msgs.size) {
                                emptyList()
                            } else {
                                withContext(Dispatchers.Default) {
                                    val merged = mergeStreamingOverlay(msgs, stream)
                                    buildFlatChatItems(merged, null, fromIndex = splitIdx, seedKeys = frozenKeys, liveMessageIds = liveIds)
                                }
                            }
                            val builtRows = if (liveRows.isEmpty()) frozenRows else frozenRows + liveRows
                            // [T-in-chat-search] The rows BEFORE folding, so a
                            // match inside a folded run is found too.
                            chatSearch.onRows(builtRows)
                            // [T-port-fold-tools] Fold runs of consecutive tool
                            // calls into "Ran N tools" rows. Off: the same list.
                            flatItems = toolFold.fold(
                                builtRows,
                                msgs,
                                if (stream.isEmpty()) emptyList() else streamingOverlaySubset(msgs, stream),
                            )
                            // [T-user-ask-resolved-expand] A fold row the user just
                            // tapped stays where it was: its position is requested
                            // for the same remeasure that applies the new rows.
                            toggleAnchor.restoreRow(flatItems)
                            // [T-android-stream-grow-reveal] Rows of the live reply
                            // that just appeared while following stay on screen: the
                            // list re-pins to the new bottom row instead of the key
                            // anchor leaving it below the viewport for the follow
                            // loop to chase. Requested here, in the pass that assigns
                            // flatItems, so it applies to the very measure that first
                            // places the new rows (LazyColumn reads them straight
                            // from state, possibly before this screen recomposes).
                            run {
                                val live = if (viewModel.isStreaming.value) {
                                    msgs.lastOrNull { it.role == "assistant" }?.id?.substringBefore('#')
                                } else {
                                    null
                                }
                                val pinned = !userScrolledAway &&
                                    listState.firstVisibleItemIndex == 0 &&
                                    listState.firstVisibleItemScrollOffset == 0
                                val pin = growRevealTracker.onRows(
                                    flatItems.map { StreamGrowRevealTracker.Row(it.key, it.growOwnerMessageId()) },
                                    live,
                                    pinned,
                                )
                                if (pin) listState.requestScrollToItem(0, 0)
                            }
                            // [T-android-fab-up-anr] Publish where each user
                            // bubble sits so scrollToPreviousUserTurn can find
                            // an off-screen target without scrolling onto it.
                            // Built here because this is the only place the
                            // flattened list exists; the walk is O(rows) over a
                            // list we just built, on the same background pass.
                            //
                            // EVERY row's key, not just user bubbles: the
                            // lookup below also needs a visible row to measure
                            // the leading-item offset from, and a viewport
                            // deep inside one long assistant turn may contain
                            // no user bubble at all.
                            flatRowIndexByKey.value = buildMap {
                                flatItems.forEachIndexed { idx, row -> put(row.key, idx) }
                            }
                            com.openminis.app.diagnostics.StreamJitterProbe.flatten(
                                ms = (System.nanoTime() - tickStartNs) / 1_000_000,
                                frozenReused = frozenReused,
                                frozen = frozenRows.size,
                                live = liveRows.size,
                                streamEmpty = stream.isEmpty(),
                            )
                            com.openminis.app.diagnostics.StreamPerfMonitor.tick(
                                flattenNanos = System.nanoTime() - tickStartNs,
                                frozenReused = frozenReused,
                                frozenRows = frozenRows.size,
                                liveRows = liveRows.size,
                            )
                            if (stream.isEmpty() && streamWasActive) {
                                streamWasActive = false
                                com.openminis.app.diagnostics.StreamPerfMonitor.turnEnd()
                            }
                        }
                    } finally {
                        // Effect cancelled (turn-end drain emit / session
                        // switch / screen dispose) — flush the open turn.
                        if (streamWasActive) {
                            com.openminis.app.diagnostics.StreamPerfMonitor.turnEnd()
                        }
                    }
                }
                // T304: when a new tool-use item appears at the trailing
                // edge (head of flatItems with reverseLayout=true), pin
                // back to the bottom so the just-arrived tool card is
                // visible above the floating Computer overlay + composer.
                //
                // The streaming-content snapshotFlow (LE around L798) does
                // detect `m.toolBlocks.size` growth, but it fires on the
                // raw `messages` model — and the LazyColumn renders the
                // async-flattened `flatItems`. The scroll can run BEFORE
                // flatItems repopulates with the new tool item, so item 0
                // is still the previous trailing item; the new tool block
                // ends up appended below the visible viewport. Pinning
                // again keyed on `flatItems` head fixes the race without
                // disturbing T281/T282 (those still own user-send and
                // resume scroll). userScrolledAway is honoured so users
                // reading history aren't yanked back.
                // [T-android-send-no-autoscroll-behind-preview] Key of the
                // trailing tool/typing row we last pinned for — dedupes the
                // pin to once per new row across flatten publishes.
                var lastTrailingPinKey by remember(sessionId) { mutableStateOf<String?>(null) }
                LaunchedEffect(flatItems) {
                    // Pin once per new trailing tool/typing row, key-deduped,
                    // not on every flatten publish, so streaming tool-arg
                    // ticks don't fight the user. flatItems is oldest-first
                    // (rendered via asReversed()), so the newest row is at
                    // the end.
                    val newest = flatItems.lastOrNull() ?: return@LaunchedEffect
                    // [T-android-queued-bubble-behind-toolbar] UserBubble is in
                    // the accept-list too, for the queued ("candidate") message
                    // the user sends WHILE a turn is streaming.
                    //
                    // enqueuePrompt() appends the bubble to `_messages` without
                    // going through the normal send path, so the only scrolls it
                    // gets are the two position-0 pins (SEND-PATH/* and
                    // LE(messages.size)USER-SEND-SNAP). Those fire — the logs
                    // show all three landing `idx=0 off=0` — but position 0
                    // under reverseLayout is the LazyColumn's own bottom edge,
                    // which the floating tool bar (65dp thumbnail + overhang)
                    // covers. contentPadding.bottom already reserves that space
                    // via bottomReserve, yet the reserve does NOT change here:
                    // a tool bar was already on screen before the enqueue, so
                    // hasFloatingTools stays true and LE(bottomReserve) never
                    // re-fires (verified: zero `reserve-change` events at the
                    // enqueue moment). The bubble is laid out inside the
                    // reserved band and stays half-occluded.
                    //
                    // This effect re-pins AFTER flatItems republishes with the
                    // new row measured, which is exactly the missing step: the
                    // earlier pins ran against a flatItems that did not yet
                    // contain the bubble. Restricting it to isQueued keeps
                    // ordinary user sends (already handled by the send path,
                    // and never appended mid-stream) off this path.
                    val isQueuedBubble =
                        newest is FlatChatItem.UserBubble && newest.message.isQueued
                    if (newest !is FlatChatItem.AssistantToolUse &&
                        newest !is FlatChatItem.AssistantTyping &&
                        !isQueuedBubble
                    ) return@LaunchedEffect
                    if (newest.key == lastTrailingPinKey) return@LaunchedEffect
                    if (userScrolledAway) return@LaunchedEffect
                    if (listState.isScrollInProgress) return@LaunchedEffect
                    val sinceInterrupt = System.currentTimeMillis() - lastInterruptMs
                    if (sinceInterrupt < 1000L) return@LaunchedEffect
                    // Pin fires when EITHER (a) we're inside the send-grace
                    // window (the original "freshly sent, snap the typing
                    // row up" case), OR (b) the agent loop is actively
                    // streaming AND the user hasn't manually scrolled away.
                    // History readers fail (b) on userScrolledAway.
                    val sinceSendForPin = System.currentTimeMillis() - lastUserAppendMs
                    val sendGrace = lastUserAppendMs > 0L && sinceSendForPin <= SEND_FOLLOW_GRACE_MS
                    val streamingActive = viewModel.isStreaming.value && !userScrolledAway
                    if (!sendGrace && !streamingActive) return@LaunchedEffect
                    lastTrailingPinKey = newest.key
                    tracedScrollToItem("trailing-row/${newest.contentType}", 0, 0)
                }
                // [T-in-chat-search] Scroll to the current result: a fresh query's
                // newest match, or a next / previous step (a refresh after new
                // content emits nothing, so streaming never moves the reader).
                // A match inside a folded tool run opens the run first (expand,
                // never toggle) and waits for its rows. The row's top lands a
                // little below the top bar (ChatSearchJumpMath).
                LaunchedEffect(chatSearch) {
                    chatSearch.navigations.collect { match ->
                        val key = match.key.rowKey
                        // [T-in-chat-search-jump-offset] Up to two conditional
                        // items (compact progress, resume banner) sit ahead of
                        // items(), so a row's lazy index is its distance from
                        // the newest flat row PLUS those leading items. They
                        // are measured from what is on screen, like
                        // scrollToPreviousUserTurn does: ignoring them landed
                        // every jump one row off whenever either was shown.
                        fun lazyIndex(): Int? {
                            val i = flatItems.indexOfFirst { it.key == key }
                            if (i < 0) return null
                            val visible = listState.layoutInfo.visibleItemsInfo
                            visible.firstOrNull { it.key == key }?.let { return it.index }
                            val lastFlat = flatItems.size - 1
                            val lead = visible.firstNotNullOfOrNull { info ->
                                val k = info.key as? String ?: return@firstNotNullOfOrNull null
                                val fi = flatItems.indexOfFirst { it.key == k }
                                if (fi < 0) null else info.index - (lastFlat - fi)
                            }?.coerceAtLeast(0) ?: 0
                            return (lastFlat - i) + lead
                        }
                        var idx = lazyIndex()
                        if (idx == null) {
                            val row = chatSearch.rowFor(key)
                            val mid = row?.foldMessageId()
                            val bid = row?.foldBlockId()
                            val run = if (mid != null && bid != null) toolFold.runKeyContaining(mid, bid) else null
                            if (run != null) toolFold.expand(run)
                            // [FEAT-261112-04] Also without a fold to open: a
                            // jump right after older messages were loaded can
                            // arrive a frame before the list holds its row.
                            if (run != null || row != null) {
                                idx = kotlinx.coroutines.withTimeoutOrNull(1_500) {
                                    snapshotFlow { lazyIndex() }.filterNotNull().first()
                                }
                            }
                        }
                        val target = idx ?: run {
                            com.openminis.app.logging.AppLogger.info("ChatSearch", "[ChatSearch] navigate: row not shown key=${key.take(48)}")
                            return@collect
                        }
                        // [FIX-261025-08] A jump is the reader leaving the
                        // bottom, like the jump-to-previous-turn button: without
                        // this, while a reply streamed the follow loop saw a
                        // reader still "at the bottom" and glided the list back
                        // within ~0.1 s, undoing the jump (and the ReadingAnchor
                        // stayed off, since it keys on userScrolledAway).
                        userScrolledAway = true
                        lastInterruptMs = System.currentTimeMillis()
                        listState.scrollToItem(target)
                        // [FIX-261107-19] Land the row's top a fixed share
                        // below the top bar, measured from the top edge, not
                        // as 60% of a viewport the keyboard may be shrinking
                        // (that hid the first result under the bar).
                        val info = listState.layoutInfo
                        val row = info.visibleItemsInfo.firstOrNull { it.index == target }
                        if (row != null) {
                            listState.scrollBy(
                                com.openminis.app.ui.chat.search.ChatSearchJumpMath.landingScrollDelta(
                                    itemOffset = row.offset,
                                    itemSize = row.size,
                                    viewportEndOffset = info.viewportEndOffset,
                                    afterContentPadding = info.afterContentPadding,
                                ),
                            )
                        } else if (info.viewportSize.height > 0) {
                            listState.scrollBy(-(info.viewportSize.height * 0.6f))
                        }
                    }
                }
                // messageId → isCompactedHistory map. Used to fade entire
                // assistant-row clusters (header + text + tool pills) at
                // render time — mirrors iOS isCompactedHistory opacity(0.5).
                // The lookup uses the underlying message id stripped of any
                // dedupe suffix (`id#2`) added by buildFlatChatItems.
                val grayedMap = remember(messages) {
                    messages.associate { it.id to it.isCompactedHistory }
                }
                fun originalMessageId(id: String): String =
                    id.substringBefore('#')
                fun FlatChatItem.isCompacted(): Boolean = when (this) {
                    is FlatChatItem.UserBubble -> grayedMap[originalMessageId(message.id)] == true
                    is FlatChatItem.AgentCallbackCard -> grayedMap[originalMessageId(message.id)] == true
                    is FlatChatItem.ScheduledTaskCardItem -> grayedMap[originalMessageId(message.id)] == true
                    is FlatChatItem.AssistantHeader -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantText -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantMarkdownBlock -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantThinking -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantToolUse -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantToolGroup -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantInfo -> false  // system rows never grayed
                    is FlatChatItem.AssistantTyping -> false
                    is FlatChatItem.AssistantError -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantUsage -> grayedMap[originalMessageId(messageId)] == true
                    is FlatChatItem.AssistantLegacyContent -> grayedMap[originalMessageId(messageId)] == true
                }
                // [PAR-261115-01] The last message's latest tool row: only its
                // capsules can give way to the trailing thumbnail (iOS
                // FIX-261115-16). A new tool row, or a reply / prompt after it,
                // moves or clears it on the next flatten.
                val latestToolRowKey = remember(flatItems) { PreviewTuckRule.latestToolRowKey(flatItems) }
                // [T-android-stream-grow-reveal] The reply whose rows glide
                // open over 0.2 s while it streams (see StreamGrowReveal.kt).
                val growLiveMessageId = if (isStreaming) {
                    messages.lastOrNull { it.role == "assistant" }?.id?.let(::originalMessageId)
                } else {
                    null
                }
                // SelectionContainer must wrap the WHOLE LazyColumn — placing
                // it per-item breaks long-press because items get disposed
                // when scrolled out and the selection registrar/detector goes
                // with them. One outer SelectionContainer registers each Text
                // child as it enters composition, and the long-press gesture
                // detector lives at this stable scope. Mirrors Compose's
                // recommended LazyColumn + selection pattern.
                //
                // The custom LocalTextToolbar replaces the system Copy bar
                // with a 3-button popup (Copy / Copy Markdown / Copy Rich
                // Text); the latter two read from the bounds registry which
                // each AssistantMessageView updates via onGloballyPositioned.
                val messageBounds = remember { MessageBoundsRegistry() }
                // [T-selection-add-to-input] Toolbar's "Add to Chat Input"
                // action funnels the selected substring back into the
                // composer via the same StateFlow that the TextField is
                // bound to. Capture `viewModel` by reference so the
                // toolbar instance survives recomposition without
                // re-creation.
                // [T-add-to-input-focus] After append, request focus on the
                // composer + pop the soft keyboard so the user can keep
                // typing without an extra tap. Keyboard `show()` is best-effort
                // (controller may be null pre-attach); focus is guarded against
                // FocusRequester-not-attached the same way the auto-focus path
                // elsewhere in this file is.
                // MinisTextKit selection controller — declared BEFORE the
                // markdown toolbar so the toolbar can read table actions off it
                // ([T-android-markdown-table-copy-actions]). Hoisted ABOVE the
                // LazyColumn so item dispose can't kill the selection: when a
                // shard scrolls out of viewport it deregisters its TextShard,
                // but the (messageId, shardId, charOffset) endpoints stay valid;
                // scrolling back in re-registers the shard and the highlight
                // redraws automatically.
                val selectionController = remember { SelectionController() }
                // [T-android-selection-offscreen-order] (GH#296) Give the
                // selection the chat's document order, so a selection whose
                // start scrolled off-screen (the handle's edge auto-scroll)
                // still orders, highlights and copies in full. Reuses the
                // row-index map the flatten pass already publishes; read at
                // call time, so it always reflects the current rows.
                DisposableEffect(selectionController, flatRowIndexByKey) {
                    selectionController.documentOrder = chatDocumentOrder { flatRowIndexByKey.value }
                    onDispose { selectionController.documentOrder = null }
                }
                // [T-android-selection-readaloud] Player backing the selection
                // toolbar's "Read Aloud". Screen-scoped and independent of the
                // voice panel's own player (that one only exists while voice
                // mode is active), so reading a selection works any time. Built
                // lazily on first use — an unused ChatScreen never binds a TTS
                // engine — and shut down with the screen.
                val selectionReader = remember { LazyReadAloudPlayer(context) }
                DisposableEffect(selectionReader) {
                    onDispose { selectionReader.shutdown() }
                }
                // [T-android-readaloud-stop-stale] A reply the user asked to be
                // read aloud keeps playing while the next turn is being
                // generated — desirable during thinking, but once the new reply
                // starts producing text the stale audio must yield or the two
                // overlap. The ViewModel signals on the first text delta; the
                // player is screen-scoped, so the stop happens here.
                LaunchedEffect(viewModel, selectionReader) {
                    viewModel.stopStaleReadAloud.collect { selectionReader.stop() }
                }
                val markdownToolbar = remember(context, messageBounds, viewModel, inputFocusRequester, keyboardController, selectionController, selectionReader, chatSearch) {
                    MinisMarkdownTextToolbar(
                        context = context,
                        registry = messageBounds,
                        onAddToInput = { snippet ->
                            viewModel.appendToInputText(snippet)
                            try {
                                inputFocusRequester.requestFocus()
                            } catch (_: IllegalStateException) {
                                // FocusRequester not yet attached — composer
                                // will gain focus on next user tap.
                            }
                            keyboardController?.show()
                        },
                        onReadAloud = { snippet -> selectionReader.speak(snippet) },
                        // [T-android-readaloud-selection-vs-reply] Whole-reply
                        // replay, hidden while streaming via isStreamingNow.
                        onReadFromStart = { fullText -> selectionReader.speak(fullText) },
                        isStreamingNow = { viewModel.isStreaming.value },
                        selectionController = selectionController,
                        onShareChat = { messageId -> openSharePicker(messageId) },
                        // [T-in-chat-search] The selection becomes the query.
                        onSearchInChat = { text -> chatSearch.activate(text) },
                    )
                }
                // Wrap any callback that truncates / replaces / removes rows from
                // the message list. Hiding the toolbar + clearing focus tears down
                // the SelectionManager's pending toolbar update before the
                // SelectionContainer subtree gets reshuffled — without this,
                // notifySelectionUpdateEnd → updateSelectionToolbar → getContentRect
                // → sort hits stale LayoutCoordinates and crashes with
                // "layouts are not part of the same hierarchy".
                val safeMutate: (() -> Unit) -> Unit = { block ->
                    markdownToolbar.hide()
                    focusManager.clearFocus()
                    block()
                }
                // Hoist slash-menu state up so the LazyColumn pointerInput
                // tap-spy below can react to it. The popup itself, declared
                // further down near the composer, reads viewModel.showSlashMenu
                // again — both subscriptions snap to the same StateFlow.
                val slashMenuOpen by viewModel.showSlashMenu.collectAsState()
                // T4: mirror state hoist for the mention picker so the chat-list
                // tap-spy can dismiss it the same way as the slash popup.
                val mentionMenuOpenForSpy by viewModel.showMentionMenu.collectAsState()
                // Intercept back press to dismiss slash/mention menus before
                // navigating away from the chat screen.
                androidx.activity.compose.BackHandler(
                    enabled = slashMenuOpen || mentionMenuOpenForSpy
                ) {
                    if (slashMenuOpen) {
                        viewModel.setInputText(viewModel.dismissSlashMenu(inputText))
                    }
                    if (mentionMenuOpenForSpy) {
                        viewModel.dismissMentionMenu()
                    }
                }
                // (selectionController declared above, before markdownToolbar.)
                androidx.compose.runtime.CompositionLocalProvider(
                    LocalMessageBoundsRegistry provides messageBounds,
                    androidx.compose.ui.platform.LocalTextToolbar provides markdownToolbar,
                    LocalMinisSelectionController provides selectionController,
                ) {
                // Hoisted out of AlwaysStretchOverscrollBox lambda so
                // SelectionDragTracker (which lives outside the lambda) can
                // read the LazyColumn's window-space root coords for edge
                // auto-scroll calculations.
                var listRootCoords by remember { mutableStateOf<androidx.compose.ui.layout.LayoutCoordinates?>(null) }
                toggleAnchor.listCoords = { listRootCoords }
                toggleAnchor.setInsets(LocalDensity.current, padding.calculateTopPadding(), chatListBottomPadding(bottomReserve), composerInset)
                readingAnchor.hiddenBelowPx = { composerInset.px }
                // [Perf][LongCtx] T-android-long-ctx-reentry-perf:
                // fires once per session when the LazyColumn first reports
                // a layout. Combined with `buildFlatChatItems.firstBuild`
                // (above) and `lazyColumn.firstItem.placed` (below) this
                // tells us whether the bottleneck is row-list build,
                // initial list measure, or per-row composition.
                val perfFirstLayoutFired = remember(sessionId) { java.util.concurrent.atomic.AtomicBoolean(false) }
                // [T-android-scroll-jank-perf-log] The two newest-row
                // breadcrumbs below mean "first composition" / "first
                // placement" of that row, but fired on EVERY recomposition
                // (each streamed token) and EVERY layout pass (each scroll
                // frame): a /proc/self/status read plus a synchronized,
                // flushed log-file write on the main thread per frame. A 120 Hz
                // field log (HUAWEI MNA-AL00, file logging + Verbose on) held
                // 4750 such lines, up to 82 a second, with frames stretching to
                // 16-40 ms whenever the log was busy. Each row now logs each
                // breadcrumb once.
                val perfNewestLogged = remember(sessionId) { java.util.concurrent.ConcurrentHashMap.newKeySet<String>() }
                Box {
                // [UI-261101-07] On this box, not the list: the stretch
                // overscroll clips what it draws to the box it is applied to.
                AlwaysStretchOverscrollBox(
                    Modifier
                        .extendBeyondParent(padding.calculateTopPadding()) { composerInset.px }
                        .chatBackdropSource(chatBackdrop),
                ) { sharedEffect ->
                LazyColumn(
                    state = listState,
                    reverseLayout = true,
                    // T30: when no tool status bar is rendered, a small bottom
                    // padding keeps the latest message off the composer's
                    // top edge so the conversation breathes. Reuses the same
                    // bottomReserve when the toolbar is present.
                    // Tuned so the visible gap to the composer's outer edge is ~18dp.
                    //
                    // [T-android-chat-first-message-top-padding] top reduced
                    // 12dp → 4dp. Under reverseLayout this top padding sits at
                    // the VISUAL top, so the first message's gap below the model
                    // title bar was top(12) + the first bubble's own top(4) =
                    // 16dp (≈44px @ 440dpi) — looser than needed. 4dp here +
                    // the bubble's 4dp = 8dp (≈22px), tighter but still a clear
                    // breath under the title bar. Bottom padding and inter-
                    // message spacing are untouched.
                    //
                    // [UI-261108-12] No room is kept for the floating scheduled
                    // pill: it overlays the list and the messages scroll under
                    // it. Reserving its height (UI-261101-05) left a pill-tall
                    // blank between the bar and the oldest message.
                    contentPadding = chatListPadding(
                        // [UI-261101-07] The list starts behind the top bar.
                        top = 4.dp + padding.calculateTopPadding(),
                        // [UI-261101-14] And ends behind the composer's bottom corners.
                        bottomReserve = bottomReserve,
                        inset = composerInset,
                    ),
                    modifier = Modifier
                        .fillMaxWidth()
                        // [T-android-session-entering-dots] Fades the first
                        // rows in under the leaving dots; 1f at all other times.
                        .graphicsLayer { alpha = listEntryAlpha }
                        // [T-android-userask-edge-bounce] See childScrollWatch.
                        .nestedScroll(childScrollWatch)
                        // [T-android-chat-max-content-width] Cap the reading
                        // measure on a wide window, mirroring iOS
                        // AIChatView.maxContentWidth (900pt when the horizontal
                        // size class is regular, uncapped when compact). Without
                        // it, a tablet stretches every bubble and code block the
                        // full pane width and lines get too long to track.
                        // Applied to the LazyColumn rather than to each row so
                        // messages, tool cards and dividers all share one
                        // measure and stay vertically aligned.
                        // `wrapContentWidth` centres the capped column inside
                        // the pane. `align` is unavailable here — the enclosing
                        // AlwaysStretchOverscrollBox passes a plain lambda, not
                        // a BoxScope.
                        .wrapContentWidth(Alignment.CenterHorizontally)
                        .widthIn(max = CHAT_MAX_CONTENT_WIDTH)
                        .padding(horizontal = 16.dp)
                        // [#472] A shorter / taller list (keyboard, composer)
                        // leaves a scrolled-away reader's text where it was.
                        .then(readingAnchor.viewportModifier)
                        .onGloballyPositioned {
                            listRootCoords = it
                            if (perfFirstLayoutFired.compareAndSet(false, true)) {
                                val info = listState.layoutInfo
                                com.openminis.app.diagnostics.PerfLongCtx.step(
                                    sessionId,
                                    "lazyColumn.firstLayout",
                                    "totalItems=${info.totalItemsCount} visibleItems=${info.visibleItemsInfo.size} viewport=${info.viewportSize.width}x${info.viewportSize.height}",
                                )
                            }
                        }
                        .minisTextKitSelectionGesture(
                            controller = selectionController,
                            listState = listState,
                            rootCoordinates = { listRootCoords },
                            // Chat LazyColumn is reverseLayout=true; auto-
                            // scroll sign needs to flip so dragging toward
                            // the bottom edge reveals NEWER messages (lower
                            // index) rather than jumping backward.
                            reverseLayout = true,
                        )
                        // T29 dismiss-on-tap spy. Only active while the slash
                        // popup is showing. awaitFirstDown(requireUnconsumed=false,
                        // pass=Initial) lets us see the tap *before* any child
                        // gesture (LazyColumn scroll, message long-press) without
                        // consuming it — the gesture continues to its real
                        // handler. We close the menu on the very first finger
                        // down anywhere inside the chat list, exactly like
                        // tapping outside an iOS popover.
                        .pointerInput(slashMenuOpen, mentionMenuOpenForSpy) {
                            if (!slashMenuOpen && !mentionMenuOpenForSpy) return@pointerInput
                            awaitEachGesture {
                                awaitFirstDown(
                                    requireUnconsumed = false,
                                    pass = androidx.compose.ui.input.pointer.PointerEventPass.Initial,
                                )
                                if (slashMenuOpen) {
                                    viewModel.setInputText(viewModel.dismissSlashMenu(inputText))
                                }
                                if (mentionMenuOpenForSpy) {
                                    viewModel.dismissMentionMenu()
                                }
                            }
                        },
                    // T303: anchor items to the visual bottom so a newly
                    // streamed tool card / typing indicator that arrives
                    // before older items have shifted up still lands inside
                    // the visible area. Without this, reverseLayout's
                    // default arrangement (anchored to viewportStart) leaves
                    // a gap at the bottom of the list when the bottom item
                    // is just-inserted with offset=0 — the new card renders
                    // behind the composer and `gap = vpEnd - itemBottom`
                    // hits ~1300 px while listState still reports
                    // firstVisible=0, firstOffset=0 (logged as the "tool on
                    // screen but not pushed into view" repro on Pixel 4a).
                    verticalArrangement = Arrangement.spacedBy(2.dp, Alignment.Bottom),
                    overscrollEffect = sharedEffect,
                ) {
                    // T13 Resume banner — placed BEFORE items() so reverseLayout
                    // renders it at the visual bottom of the list (just below
                    // the last assistant message). Mirrors iOS resumeBanner in
                    // CollectionViewMessageListV3.swift:360. Hidden while
                    // streaming or when an error banner is showing.
                    //
                    // T114: also hide when the last assistant message carries
                    // a message-level error — the inline Retry banner already
                    // covers that turn, and showing both at once is confusing
                    // (Resume on a turn that hit rate-limit would just retrace
                    // into the same failure).
                    val lastAssistantHasError = messages
                        .lastOrNull { it.role == "assistant" }
                        ?.error
                        ?.isNotBlank() == true
                    // [T-android-compact-progress] Live compaction status, so a
                    // long-running compact reads as "working" rather than
                    // "hung". Sits above the resume banner because the two are
                    // mutually exclusive in practice (compaction blocks sends).
                    compactProgress?.let { progress ->
                        item(key = "__compact_progress__", contentType = "compact_progress") {
                            CompactProgressIndicator(
                                progress = progress,
                                onCancel = { viewModel.cancelCompact() },
                            )
                        }
                    }
                    if (canResume && !isStreaming && error == null && !lastAssistantHasError) {
                        item(key = "__resume_banner__", contentType = "resume_banner") {
                            ResumeBanner(onResume = {
                                viewModel.resume()
                                // T282: same dual-scroll trick as the regular
                                // send paths (T281). Resume kicks off a fresh
                                // stream, so the "Minis is thinking" indicator
                                // mounts a frame or two later — pin once now,
                                // then again after 100ms so the indicator
                                // doesn't land below the fold.
                                userScrolledAway = false
                                coroutineScope.launch {
                                    tracedScrollToItem("RESUME-BANNER/initial", 0, 0)
                                    kotlinx.coroutines.delay(100)
                                    tracedScrollToItem("RESUME-BANNER/settle", 0, 0)
                                }
                            })
                        }
                    }
                    items(
                        items = flatItems.asReversed(),
                        key = { it.key },
                        contentType = { it.contentType },
                    ) { item ->
                        // [Perf][LongCtx] T-android-long-ctx-reentry-perf:
                        // the newest message (index 0 in reverseLayout) is
                        // the first row painted in the viewport — its
                        // onPlaced is the moment the user actually sees
                        // content. SideEffect fires on first composition
                        // (before measure); onPlaced fires after layout.
                        if (item == flatItems.lastOrNull()) {
                            androidx.compose.runtime.SideEffect {
                                // [T-android-jankdiag] Counted, not logged.
                                com.openminis.app.diagnostics.JankDiag.onNewestRowRecompose()
                                if (perfNewestLogged.add("compose:${item.key}")) {
                                    com.openminis.app.diagnostics.PerfLongCtx.step(
                                        sessionId,
                                        "lazyColumn.firstItem.compose",
                                    )
                                }
                            }
                        }
                        // [Perf][LongCtx] aggregate compose-count tracker.
                        // Each row that enters composition during the reentry
                        // burst increments the per-session counter. When the
                        // 10th and 50th rows hit, emit one line each carrying
                        // the wall-time since `lazyColumn.firstLayout` plus
                        // the row's class — gives a "per-N-rows compose
                        // budget" signal without per-row log spam.
                        com.openminis.app.diagnostics.PerfLongCtx.maybeReportRowComposed(
                            sessionId,
                            item::class.java.simpleName,
                        )
                        // 0.4f matches iOS .opacity(0.5) closely once Compose's
                        // sRGB compositing is factored in. Renders below normal
                        // intensity but the message stays selectable + readable.
                        val rowAlpha = if (item.isCompacted()) 0.4f else 1f
                        // [T-HANG-DIAG] log on first composition of any item
                        // whose content is large enough to be a likely hang
                        // suspect. SideEffect runs after the first successful
                        // composition; if rendering stalls on the way to that
                        // SideEffect, we'll see the LAUNCH-RENDER line for it
                        // immediately followed by the watchdog's HANG dump
                        // and the missing FINISH-RENDER tells us this is the
                        // item that locked up the layout pass. Gated on size
                        // so normal turns don't spam the log.
                        val tHangDiagLen = remember(item.key) {
                            when (item) {
                                is FlatChatItem.UserBubble -> item.message.content.length
                                is FlatChatItem.AssistantText -> item.messageMarkdown.length
                                else -> 0
                            }
                        }
                        if (tHangDiagLen >= 50_000) {
                            androidx.compose.runtime.SideEffect {
                                println(
                                    "[T-HANG-DIAG] LAUNCH-RENDER key=${item.key} " +
                                        "type=${item::class.java.simpleName} len=$tHangDiagLen",
                                )
                            }
                            androidx.compose.runtime.DisposableEffect(item.key) {
                                onDispose {
                                    println("[T-HANG-DIAG] FINISH-RENDER key=${item.key} (composed → disposed)")
                                }
                            }
                        }
                        val isNewestItem = item == flatItems.lastOrNull()
                        val isTuckTail = item == PreviewTuckRule.tailItem(flatItems) { originalMessageId(it) in revealedUsageIds }
                        // [PAR-261115-01] Only this row's capsules can give way to the thumbnail.
                        val isLatestToolRow = item.key == latestToolRowKey
                        val growOwner = if (growLiveMessageId == null) null else item.growOwnerMessageId()
                        // [#443] Outermost, so it sees the height the list
                        // places (including the grow glide's).
                        val rowHold = remember(item.key) { readingAnchor.RowHold(item.key) }
                        CompositionLocalProvider(
                            LocalPreviewTuckTail provides isTuckTail,
                            LocalPreviewTuckLatestTool provides isLatestToolRow,
                        ) {
                        Box(
                            modifier = Modifier
                                .previewTuckRow()
                                .then(rowHold.modifier)
                                .previewTuckSpace()
                                .then(
                                    if (growOwner != null && growOwner == growLiveMessageId) {
                                        Modifier.streamGrowReveal()
                                    } else {
                                        Modifier
                                    },
                                )
                                .alpha(rowAlpha)
                                .then(
                                    if (isNewestItem) {
                                        Modifier.onPlaced {
                                            if (perfNewestLogged.add("placed:${item.key}")) {
                                                com.openminis.app.diagnostics.PerfLongCtx.step(
                                                    sessionId,
                                                    "lazyColumn.firstItem.placed",
                                                    "size=${it.size.width}x${it.size.height}",
                                                )
                                            }
                                            // [T-android-jank-diag-logging]
                                            // One quotable line per session
                                            // open, after the first frame's
                                            // newest row has laid out.
                                            if (!coldOpenSummaryEmitted) {
                                                coldOpenSummaryEmitted = true
                                                com.openminis.app.diagnostics.JankDiag.openStable(
                                                    sessionId, messages.size, flatItems.size, lastColdPrewarmMs,
                                                )
                                                val totalChars = messages.sumOf { m -> m.content.length }
                                                val maxChars = messages.maxOfOrNull { m -> m.content.length } ?: 0
                                                AppLogger.info(
                                                    "JankDiag",
                                                    "[JankDiag] coldOpen summary session=$sessionId msgs=${messages.size} rows=${flatItems.size} " +
                                                        "totalChars=$totalChars maxChars=$maxChars prewarmMs=$lastColdPrewarmMs " +
                                                        "sinceMountMs=${System.currentTimeMillis() - screenMountAtMs} " +
                                                        "hangCount=${com.openminis.app.diagnostics.HangDetector.currentHangCount(context)}",
                                                )
                                                // [T-android-content-perf-diag] Per-large-message structural
                                                // fingerprint so a future hang report maps straight to "which
                                                // message, what structure" without re-querying the DB. Gated at
                                                // 5000 chars — small messages never drive a render hang.
                                                // [#426] Only the newest CONTENT_DIAG_COLD_OPEN_MAX large
                                                // messages (the ones on and near the first screen): this runs on
                                                // the main thread, and over a whole long session it took ~0.35 s
                                                // per long reply (INV-261028-01 repro.md).
                                                val diagMax = com.openminis.app.diagnostics.CONTENT_DIAG_COLD_OPEN_MAX
                                                var diagLogged = 0
                                                var diagSkipped = 0
                                                for (idx in messages.indices.reversed()) {
                                                    val m = messages[idx]
                                                    if (m.content.length < com.openminis.app.diagnostics.CONTENT_DIAG_MIN_CHARS) continue
                                                    if (diagLogged >= diagMax) { diagSkipped++; continue }
                                                    diagLogged++
                                                    val s = com.openminis.app.diagnostics.ContentDiag.summarize(m.content)
                                                    AppLogger.info(
                                                        "Perf",
                                                        "[Perf][ContentDiag] session=$sessionId msgIdx=$idx role=${m.role} " +
                                                            "streaming=${m.isStreaming} ${s.asLogFields()}",
                                                    )
                                                }
                                                if (diagSkipped > 0) {
                                                    AppLogger.info(
                                                        "Perf",
                                                        "[Perf][ContentDiag] session=$sessionId olderLargeMessagesSkipped=$diagSkipped",
                                                    )
                                                }
                                            }
                                        }
                                    } else {
                                        Modifier
                                    },
                                ),
                        ) {
                        // [T-in-chat-search] This row's key + the current highlight for its Texts.
                        com.openminis.app.ui.chat.search.ChatSearchRowScope(chatSearch, item.key) {
                        when (item) {
                            is FlatChatItem.UserBubble -> {
                                // User bubbles intentionally don't register
                                // MinisTextKit shards — long-press on a user
                                // bubble shows its own action menu (Copy /
                                // Retry / Edit) instead of starting text
                                // selection, matching iOS UX.
                                UserMessageBubble(
                                message = item.message,
                                // [T-android-candidate-bubble-gap] extra top
                                // gap when this bubble directly follows another
                                // user bubble (back-to-back candidate sends).
                                precededByUser = item.precededByUser,
                                replyBlankDp = item.replyBlankDp,
                                // [T-in-chat-search]
                                onSearchInChat = { chatSearch.activate() },
                                onCopy = {
                                    val clipboard = context.getSystemService(android.content.Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
                                    clipboard.setPrimaryClip(android.content.ClipData.newPlainText("message", item.message.content))
                                },
                                // T119: pass null while a turn is in flight so
                                // the long-press menu hides Retry; once the
                                // stream stops (cancel or natural end) the
                                // option reappears. Gating execution alone
                                // wasn't enough — users still saw a tappable
                                // Retry that silently no-op'd.
                                onRetry = if (isStreaming) null else ({
                                    coroutineScope.launch {
                                        tracedScrollToItem("RETRY-FROM-MSG", 0, 0)
                                    }
                                    safeMutate { viewModel.retryFromMessage(item.message.id) }
                                }),
                                // [T-android-delete-from-here] Gated while
                                // streaming for the same reason as Retry:
                                // truncating rows under a live agent loop
                                // leaves agentHistory describing messages that
                                // no longer exist. Opens a confirmation rather
                                // than cutting straight away — there is no undo.
                                onDeleteFromHere = if (isStreaming) null else ({
                                    deleteFromHereTargetId = item.message.id
                                }),
                                // [T-android-compact-above] iOS parity: long-press
                                // a user bubble to summarize everything above it.
                                // Gated on isStreaming like the actions above —
                                // compactAll() refuses mid-turn, so offering the
                                // entry there would only surface an error notice.
                                onCompactAbove = if (isStreaming) null else ({
                                    compactAboveTargetId = item.message.id
                                }),
                                // T187: long-press → Edit pulls the user message
                                // text into the composer; the next send truncates
                                // from this turn (inclusive) before persisting
                                // the edited content. Gated on isStreaming the
                                // same way Retry is.
                                onEdit = if (isStreaming || item.message.isQueued) null else ({
                                    val prefill = viewModel.editMessage(item.message.id)
                                    if (prefill != null) {
                                        viewModel.setInputText(prefill)
                                        coroutineScope.launch {
                                            tracedScrollToItem("EDIT-MSG", 0, 0)
                                        }
                                        inputFocusRequester.requestFocus()
                                    }
                                }),
                                onWithdraw = if (item.message.isQueued) {
                                    { safeMutate { viewModel.withdrawQueuedMessage(item.message.id) } }
                                } else null,
                                // [T-multi-select-share] Share Chat… with this round preselected.
                                // Queued bubbles offer it too, as on iOS; a queued message is
                                // not selectable, so the picker opens with nothing selected.
                                onShareChat = { openSharePicker(originalMessageId(item.message.id)) },
                                onPreviewFile = { uri, name ->
                                    // T150: turn the persisted file:// URI back
                                    // into a FileItem and hand off to the host
                                    // navigator (FilePreviewScreen). Mirrors
                                    // FileBrowser's onPreviewFile contract so
                                    // both entry points share one screen.
                                    val file = uri.path?.let { java.io.File(it) }
                                    if (file != null && file.exists()) {
                                        onPreviewAttachment(
                                            com.openminis.app.ui.sandbox.FileItem(
                                                file = file,
                                                name = name,
                                                isDirectory = false,
                                                isSymlink = false,
                                                size = file.length(),
                                                modifiedMs = file.lastModified(),
                                            )
                                        )
                                    } else if (AttachmentFileState.isMissing(uri)) {
                                        // [FIX-261121-07] The card's file was
                                        // removed (it has one copy, in the
                                        // uploads folder): say so instead of
                                        // doing nothing.
                                        android.widget.Toast.makeText(
                                            context,
                                            context.getString(R.string.attachment_file_missing),
                                            android.widget.Toast.LENGTH_SHORT,
                                        ).show()
                                    }
                                },
                            )
                            } // close UserBubble SideEffect + UserMessageBubble block
                            is FlatChatItem.AssistantHeader -> AssistantHeader()
                            is FlatChatItem.AssistantText -> BoundsTrackedBlock(
                                messageId = item.messageId,
                                slotKey = "text:${item.block.id}",
                                markdown = item.messageMarkdown,
                            ) {
                                // T-android-gc-storm-issue17: collapse oversized frozen
                                // assistant text before feeding the markdown parser, which
                                // is the GC-storm hotspot for legacy sessions.
                                LargeContentGuard(
                                    content = item.block.content,
                                    isStreaming = item.isStreaming,
                                    stableKey = "text:${item.messageId}:${item.block.id}",
                                ) {
                                    SideEffect {
                                        selectionController.rememberMessageMarkdown(item.messageId, item.messageMarkdown)
                                    }
                                    StreamingMarkdownText(
                                        content = item.block.content,
                                        isStreaming = item.isStreaming,
                                        shardId = TextShardId(
                                            messageId = item.messageId,
                                            shardId = "text:${item.block.id}",
                                        ),
                                    )
                                }
                            }
                            is FlatChatItem.AssistantMarkdownBlock -> BoundsTrackedBlock(
                                messageId = item.messageId,
                                slotKey = "mdblock:${item.parentBlockId}:${item.blockIndex}",
                                markdown = item.messageMarkdown,
                            ) {
                                // [T-414-usage-tap-band] Rows of the reply's final
                                // text block carry the capsule's tap band.
                                UsageTapBandRowScope(
                                    messageId = item.messageId,
                                    inFinalTextBlock = item.inFinalTextBlock,
                                    isLastRow = item.isLastBlockOfMessage,
                                ) {
                                LargeContentGuard(
                                    content = item.rawText,
                                    isStreaming = item.isStreaming,
                                    stableKey = "mdblock:${item.messageId}:${item.parentBlockId}:${item.blockIndex}",
                                ) {
                                    SideEffect {
                                        selectionController.rememberMessageMarkdown(item.messageId, item.messageMarkdown)
                                    }
                                    MarkdownBlock(
                                        rawText = item.rawText,
                                        isStreaming = item.isStreaming,
                                        shardId = TextShardId(
                                            messageId = item.messageId,
                                            shardId = "mdblock:${item.parentBlockId}:${item.blockIndex}",
                                        ),
                                    )
                                }
                                }
                            }
                            is FlatChatItem.AssistantThinking -> {
                                // T300: hide Deep Thinking block when the user
                                // currently has thinking turned off — even if
                                // a forced-reasoning model (e.g. xAI Grok 4.x
                                // via OpenRouter) still streams reasoning_-
                                // content. Snapshot on the message wins so
                                // toggling the level after a turn finishes
                                // doesn't retro-hide an already-visible block;
                                // legacy DB-restored messages (snapshot=null)
                                // follow the chat's current level.
                                val effectiveLevel = item.messageThinkingLevel
                                    ?: viewModel.thinkingLevel.value
                                if (effectiveLevel.isEnabled) {
                                    // [T-android-thinking-auto-collapse] Use
                                    // `isLastBlockOverall` (not `isLast` =
                                    // last-thinking-only) so the block flips
                                    // to !isStreaming the moment a sibling
                                    // text/tool_use arrives — that's the
                                    // edge ThinkingBlock's LaunchedEffect
                                    // hooks for auto-collapse, matching iOS
                                    // ThinkingBlockView semantics.
                                    ThinkingBlock(
                                        block = item.block,
                                        isStreaming = item.isLastBlockOverall && item.messageIsStreaming,
                                        isLast = item.isLast,
                                    )
                                }
                            }
                            // [T-android-scheduled-task-card] A fired scheduled
                            // task reads as a card, not as a user bubble.
                            is FlatChatItem.ScheduledTaskCardItem -> ScheduledTaskCard(
                                marker = item.marker,
                                hostSessionId = viewModel.currentSessionId, // [T-port-sched-pill-visible] real id, not the draft route id
                            )
                            // [T-p2-delegate-render] A helper block gets its
                            // own card; everything else keeps the pill.
                            is FlatChatItem.AgentCallbackCard -> AgentCallbackCard(
                                callback = item.callback,
                                onTap = { callbackDetailBlock = item.callback.syntheticBlock() },
                                // [PAR-261117-01] The newest of a folded run of progress reports.
                                fold = toolFold.progress.folds[item.key],
                                onToggleFold = { toolFold.progress.toggle(item.callback.jobId) },
                            )
                            // [T-android-subagent-control-capsule] A control call
                            // (status/steer/cancel/resume) is the model managing
                            // agents it already started, so it does NOT get a
                            // delegation card — that would duplicate the run it
                            // acted on. It gets the ordinary tool capsule
                            // instead: same metrics as every other tool, and
                            // tappable, so the arguments it sent (a steer's text
                            // above all) are readable in the detail sheet.
                            // Replaces the bespoke one-line row, which read as a
                            // section divider and could not be opened.
                            // [T-port-fold-tools] A folded run; tap opens / closes it.
                            is FlatChatItem.AssistantToolGroup -> ToolGroupRow(item) {
                                // [T-user-ask-resolved-expand] Remember where the row is, then open / shut it.
                                toggleAnchor.captureRow(item.key, flatItems)
                                toolFold.toggle(item.runKey)
                            }
                            is FlatChatItem.AssistantToolUse -> if (item.block.toolName == com.openminis.app.agent.userask.UserAskPromptText.TOOL_NAME) {
                                // [T-port-user-ask] A question card; a call that
                                // never became a question shows as a plain pill.
                                CompositionLocalProvider(LocalChatToggleAnchor provides toggleAnchor) {
                                    UserAskBlock(item.block) {
                                        ToolCallPill(item.block, allToolBlocks = item.allToolBlocks, onOpenDetail = { viewModel.openToolDetail(it) })
                                    }
                                }
                            } else if (
                                com.openminis.app.agent.jobs.HelperRunner.isSubAgentToolName(item.block.toolName) &&
                                helperControlSummary(item.block) != null
                            ) {
                                ToolCallPill(
                                    item.block,
                                    allToolBlocks = item.allToolBlocks,
                                    onOpenDetail = { viewModel.openToolDetail(it) },
                                )
                            } else if (com.openminis.app.agent.jobs.HelperRunner.isSubAgentToolName(item.block.toolName)) HelperToolBlock(
                                block = item.block,
                                onOpenDetail = { viewModel.openToolDetail(it) },
                                // Stop the AGENT (child), not the parent's stream:
                                // through the registry so the runner reads CANCELLED.
                                onStop = {
                                    // [T-android-stop-sibling-subagent] Stop the whole
                                    // fan-out, not just this card's job: the siblings are
                                    // the same piece of work and the user cannot see them.
                                    // [T-subagent-detail-rich] Shared with the detail
                                    // card's Stop (stopSubAgentByUser).
                                    com.openminis.app.agent.jobs.HelperRunner.childSessionIdFrom(item.block.content)
                                        ?.let { stopSubAgentByUser(context, it, "user-stop-block") }
                                },
                                // [T-android-neverstarted-not-running] A block
                                // whose delegation died on the queue can be run
                                // from the card. Shown only for that phase —
                                // HelperToolBlock decides, not this call site.
                                onStart = {
                                    val started = viewModel.startNeverStartedDelegation(item.block)
                                    if (!started) {
                                        android.widget.Toast.makeText(
                                            context,
                                            context.getString(R.string.helper_start_failed),
                                            android.widget.Toast.LENGTH_SHORT,
                                        ).show()
                                    }
                                },
                                // [T-android-subagent-card-resume] An interrupted
                                // run can be restarted from its card, as on iOS.
                                // Shown only for that status; HelperToolBlock
                                // decides. Queued and refused say so, since the
                                // card itself does not change for either.
                                onResume = {
                                    val outcome = viewModel.resumeInterruptedFromCard(item.block)
                                    val note = when (outcome) {
                                        ChatViewModel.CardResume.STARTED -> null
                                        ChatViewModel.CardResume.QUEUED -> R.string.helper_resume_queued
                                        ChatViewModel.CardResume.REFUSED -> R.string.helper_resume_failed
                                    }
                                    note?.let {
                                        android.widget.Toast.makeText(
                                            context, context.getString(it), android.widget.Toast.LENGTH_SHORT,
                                        ).show()
                                    }
                                    outcome != ChatViewModel.CardResume.REFUSED
                                },
                            ) else ToolCallPill(
                                block = item.block,
                                allToolBlocks = item.allToolBlocks,
                                onRetry = if (item.isLastCancelled && !isStreaming && !canResume) ({ safeMutate { viewModel.retryLast() } }) else null,
                                // [T-android-stop-late-write] Per-tool stop:
                                // a block of the running turn stops that turn;
                                // a leftover from an earlier turn cancels only
                                // itself and never the reply that is live now.
                                // The button only renders while the block is
                                // RUNNING/STREAMING (ToolCallPill
                                // `isRunning && onStop != null`).
                                onStop = { viewModel.stopTool(item.block.id) },
                                onOpenTerminalWithCommand = onOpenTerminalWithCommand,
                                // T261: route detail open through ViewModel so
                                // the sheet is hoisted out of LazyColumn item
                                // scope (otherwise the sheet snaps shut when
                                // the pill scrolls off-screen and Compose
                                // disposes the item).
                                onOpenDetail = { viewModel.openToolDetail(it) },
                                // [T-android-rerun-from-tool-block-position]
                                // Re-run cuts at THIS tool_use block: keep the
                                // blocks before it in the same turn, drop it +
                                // everything after, then regenerate. The block
                                // id (== tool_use id for a tool_use block) is
                                // the stable anchor. Gated off while streaming
                                // (mutating an in-flight turn corrupts agent
                                // state, same rule as Retry on the user bubble).
                                // safeMutate tears down the selection toolbar
                                // before the truncation reshuffles the list.
                                onRerunFromHere = if (!isStreaming) ({
                                    coroutineScope.launch {
                                        tracedScrollToItem("RERUN-FROM-TOOL", 0, 0)
                                    }
                                    safeMutate { viewModel.rerunFromToolBlock(item.messageId, item.block.id) }
                                }) else null,
                                onCopyDetails = {
                                    val text = formatToolDetailsForClipboard(item.block)
                                    val cb = context.getSystemService(android.content.Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
                                    cb.setPrimaryClip(android.content.ClipData.newPlainText("tool", text))
                                    android.widget.Toast.makeText(
                                        context,
                                        context.getString(R.string.tool_longpress_copied_toast),
                                        android.widget.Toast.LENGTH_SHORT,
                                    ).show()
                                },
                                // [T-in-chat-search]
                                onSearchInChat = { chatSearch.activate() },
                            )
                            is FlatChatItem.AssistantInfo -> FallbackInfoBlock(
                                block = item.block,
                                // Only the compact-divider info block should
                                // surface a "Revert Compact" button on its
                                // detail sheet — other info rows (slash
                                // notices, fallback notices) have nothing
                                // to revert.
                                onRevert = if (item.block.toolName == "compact") {
                                    { viewModel.revertCompact() }
                                } else null,
                                // [FEAT-261121-05] Retry on the notice of a
                                // compaction that failed, while it is offered.
                                retry = compactRetryAction(viewModel, item.block.id),
                            )
                            is FlatChatItem.AssistantTyping -> {
                                // [T-android-retry-badge] "↻ n/3" before "… is thinking"
                                // while an automatic retry runs; tap lists the retries.
                                val retryAttempt by viewModel.autoRetryAttempt.collectAsState()
                                // [PAR-261111-04] "/max" of the ladder that is running.
                                val retryMax by viewModel.autoRetryMax.collectAsState()
                                // [FIX-261104-12] (#521) Only this chat's wait.
                                val firstTokenWait by viewModel.firstTokenWait.collectAsState()
                                TypingIndicator(
                                    retryAttempt = retryAttempt,
                                    retryMax = retryMax,
                                    onRetryBadgeClick = { retrySheetSnapshot = viewModel.retryLog.value },
                                    firstTokenWaitSeconds = firstTokenWait
                                        ?.takeIf { it.first == viewModel.currentSessionId }?.second ?: 0,
                                )
                            }
                            // [T-android-usage-capsule-time] Same composable the
                            // classic renderer uses, so the two paths cannot drift.
                            // [T-android-usage-capsule-style] Hidden until the
                            // user taps the blank strip at the end of the reply,
                            // matching iOS. The item still occupies its slot so
                            // there is something to tap; only the capsule inside
                            // it fades in and out.
                            is FlatChatItem.AssistantUsage -> {
                                val msgId = originalMessageId(item.messageId)
                                val shown = msgId in revealedUsageIds
                                // [T-android-usage-capsule-blank-tap-margin]
                                // Dismiss-only, exact bounds (UsageCapsuleRow):
                                // hidden, the zero-height row used to catch taps
                                // ~24dp above it through the 48dp touch-target
                                // expansion and reveal the capsule beside the
                                // reply's last line, bypassing every rule.
                                UsageCapsuleRow(
                                    shown = shown,
                                    onToggle = { viewModel.toggleUsageCapsule(msgId) },
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    androidx.compose.animation.AnimatedVisibility(
                                        visible = shown,
                                        enter = androidx.compose.animation.fadeIn(),
                                        exit = androidx.compose.animation.fadeOut(),
                                    ) {
                                        UsageCapsule(usage = item.usage, completedAt = item.completedAt)
                                    }
                                }
                            }
                            is FlatChatItem.AssistantError -> InlineErrorBanner(
                                error = item.error,
                                onRetry = {
                                    coroutineScope.launch { tracedScrollToItem("INLINE-RETRY-LAST", 0, 0) }
                                    safeMutate { viewModel.retryLast() }
                                },
                            )
                            is FlatChatItem.AssistantLegacyContent -> BoundsTrackedBlock(
                                messageId = item.messageId,
                                slotKey = "legacy",
                                markdown = item.messageMarkdown,
                            ) {
                                // [T-414-usage-tap-band] A legacy reply's content is
                                // its only text and is drawn last: one row, the
                                // capsule's anchor.
                                UsageTapBandRowScope(messageId = item.messageId, inFinalTextBlock = true, isLastRow = true) {
                                LargeContentGuard(
                                    content = item.content,
                                    isStreaming = item.isStreaming,
                                    stableKey = "legacy:${item.messageId}",
                                ) {
                                    SideEffect {
                                        selectionController.rememberMessageMarkdown(item.messageId, item.messageMarkdown)
                                    }
                                    StreamingMarkdownText(
                                        content = item.content,
                                        isStreaming = item.isStreaming,
                                        shardId = TextShardId(
                                            messageId = item.messageId,
                                            shardId = "legacy",
                                        ),
                                    )
                                }
                                }
                            }
                        }
                        } // ChatSearchRowScope
                        } // Box (alpha wrapper)
                        } // LocalPreviewTuckTail
                    }
                    // [T-android-larky-longsession-followup] "Load older
                    // messages" header — placed AFTER items() so under
                    // reverseLayout it sits at the VISUAL TOP of the list.
                    // Only emitted when the session has trimmed older messages
                    // behind the window; tapping bumps the cap by
                    // VISIBLE_MESSAGE_CAP_STEP and the FlatChat pipeline
                    // rebuilds with the wider slice. The item key is stable so
                    // LazyListState's anchor (firstVisibleItem) survives the
                    // re-emission and the user keeps their scroll position
                    // relative to the message they were reading.
                    if (hasOlderMessages) {
                        item(key = "__load_older_messages__", contentType = "load_older") {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 12.dp)
                                    .clip(RoundedCornerShape(16.dp))
                                    .clickable { viewModel.loadOlderMessages() }
                                    .padding(vertical = 8.dp, horizontal = 12.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = stringResource(R.string.chat_load_older_messages),
                                    color = ChatColors.secondaryText,
                                    style = MaterialTheme.typography.bodySmall,
                                )
                            }
                        }
                    }
                }
                } // AlwaysStretchOverscrollBox
                // Under reverseLayout "forward" is toward older messages, the visual top.
                ChatTopBarScrim(
                    padding.calculateTopPadding(),
                    ChatColors.background,
                    ChatColors.separator.copy(alpha = ChatColors.separator.alpha * CHAT_BAR_HAIRLINE_STRENGTH),
                    chatBackdrop,
                ) {
                    chatTopBarContentBehind(listState.layoutInfo.totalItemsCount, listState.canScrollForward)
                }
                // SelectionDragTracker bridges gesture-published dragIntent
                // with listState scroll observation — that's what keeps the
                // selection extending across newly-scrolled-in shards when
                // the user's finger is stationary in the edge auto-scroll
                // zone (the inline pointer loop can't see those because
                // it only fires on pointer events).
                SelectionDragTracker(
                    controller = selectionController,
                    listState = listState,
                    listRootCoordinates = { listRootCoords },
                    reverseLayout = true,
                    // [UI-261101-08] The drag's edges are the readable part of
                    // the list, not the parts behind the top bar and composer.
                    edgeInsetsPx = {
                        with(density) { padding.calculateTopPadding().toPx() to composerInset.px.toFloat() }
                    },
                )
                MinisMarkdownTextToolbarHost(markdownToolbar)
                // MinisTextKit floating toolbar — driven by selectionController.
                MinisSelectionToolbarHost(
                    controller = selectionController,
                    // Clamp the menu's vertical position inside the
                    // LazyColumn's viewport in window coords, so it can't
                    // float above the chat header or below the composer /
                    // navigation bar. Computed lazily so the menu picks up
                    // re-layout (rotation, IME show/hide, etc.) without us
                    // having to recompose this composable.
                    contentViewportBounds = {
                        val coords = listRootCoords
                        if (coords != null && coords.isAttached) {
                            val origin = coords.positionInWindow()
                            androidx.compose.ui.geometry.Rect(
                                left = origin.x,
                                // [UI-261101-07] The list starts behind the top bar.
                                top = origin.y + with(density) { padding.calculateTopPadding().toPx() },
                                right = origin.x + coords.size.width,
                                bottom = origin.y + coords.size.height - composerInset.px,
                            )
                        } else null
                    },
                    actions = SelectionToolbarActions(
                        // Resolve the parent message's joined markdown via
                        // the bounds registry — only when the selection sits
                        // within a single message (cross-message selections
                        // return null and the markdown / rich-text buttons
                        // are hidden).
                        resolveSelectionMarkdown = {
                            // Use the controller's own cached
                            // message-markdown — survives both endpoint
                            // shards scrolling off-screen, unlike the rect-
                            // based MessageBoundsRegistry lookup whose
                            // entries are removed on shard dispose.
                            selectionController.selectionMessageMarkdown()
                        },
                        onAddToInput = { snippet ->
                            viewModel.appendToInputText(snippet)
                            try { inputFocusRequester.requestFocus() } catch (_: IllegalStateException) {}
                            keyboardController?.show()
                        },
                        // [T-android-selection-readaloud] Speak the selection
                        // through the same screen-scoped lazy player the
                        // Compose-SelectionContainer toolbar uses.
                        onReadAloud = { snippet -> selectionReader.speak(snippet) },
                        // [T-android-readaloud-selection-vs-reply] Replay the
                        // whole message the selection belongs to.
                        //
                        // Suppressed while a reply is streaming, matching iOS
                        // (CollectionViewMessageListV3.swift:328 — "whole-reply
                        // replay is suppressed while this reply is still
                        // streaming"). Reading a half-arrived answer from the
                        // start would narrate a text that is still growing, and
                        // the user would hear it stop mid-thought. "Read
                        // Selection" stays available throughout, because a
                        // range the user could select is a range that already
                        // exists.
                        onReadFromStart = if (isStreaming) null else {
                            { fullText -> selectionReader.speak(fullText) }
                        },
                        // [T-multi-select-share] Last item of the selection bar.
                        onShareChat = { messageId -> openSharePicker(messageId) },
                    ),
                )
                // iOS-style selection handle dots, one at each endpoint.
                MinisSelectionHandlesHost(
                    controller = selectionController,
                    listState = listState,
                    reverseLayout = true,
                )
                } // Box (selection scope)
                } // CompositionLocalProvider

                // [T-android-session-entering-dots] Entry "…". Fades in after a
                // short delay so a session that opens at once never flashes it.
                androidx.compose.animation.AnimatedVisibility(
                    visible = enteringSession,
                    modifier = Modifier.align(Alignment.Center),
                    enter = fadeIn(tween(SessionEnteringDots.ENTER_MS, delayMillis = SessionEnteringDots.ENTER_DELAY_MS)),
                    exit = fadeOut(tween(SessionEnteringDots.EXIT_MS)) +
                        scaleOut(tween(SessionEnteringDots.EXIT_MS), targetScale = 0.92f),
                ) {
                    SessionEnteringDots()
                }

                // Floating tool status bar — shows only actual tool calls (not text/thinking/info).
                // Matches iOS: filter on toolStatus != nil (text blocks have toolStatus = null).
                //
                // T-streaming-side-channel-tool-blocks: derive lastToolBlocks
                // from a state that combines messages + streamingById INSIDE
                // a LaunchedEffect (not via a top-level collectAsState read),
                // so streaming-tick churn stays off the ChatScreen invalidation
                // list. Without including streamingById, a tool pill clicked
                // mid-turn is missing from lastToolBlocks → ToolDetailSheet
                // never opens (and its sentinel LaunchedEffect immediately
                // closes the detail state because the id "doesn't exist").
                var lastToolBlocks by remember { mutableStateOf<List<AssistantBlock>>(emptyList()) }
                LaunchedEffect(messages) {
                    kotlinx.coroutines.flow.combine(
                        kotlinx.coroutines.flow.flowOf(messages),
                        viewModel.streamingById,
                    ) { msgs, stream ->
                        val merged = if (stream.isEmpty()) msgs else mergeStreamingOverlay(msgs, stream)
                        floatingToolBarBlocks(merged)
                    }.collect { lastToolBlocks = it }
                }
                val allToolBlocks = lastToolBlocks
                // [T-p2-agent-series] The agent block is just another entry of
                // the floating tool bar (its background block stays RUNNING);
                // the standalone capsule is gone.
                if (lastToolBlocks.isNotEmpty() && !voiceEditNeedsToolRow) {
                    Box(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            // [T-android-chat-max-content-width] The tool status
                            // bar is part of the conversation column, so it
                            // takes the same cap as the message list and the
                            // composer. Without it the bar alone spanned the
                            // full pane while everything above and below it was
                            // capped, so on a tablet it visibly overhung both.
                            //
                            // ORDER MATTERS: widthIn must come BEFORE
                            // fillMaxWidth. fillMaxWidth pins the incoming
                            // MIN width to the full pane as well as the max, so
                            // a widthIn placed after it is raised back up by
                            // that min and does nothing — which is exactly how
                            // the first attempt at this failed. Declared first,
                            // widthIn narrows the constraint and fillMaxWidth
                            // then fills the already-narrowed one.
                            //
                            // BottomCenter on the parent centres the result, so
                            // no extra alignment is needed.
                            .widthIn(max = CHAT_MAX_CONTENT_WIDTH)
                            .fillMaxWidth()
                            .onGloballyPositioned { toolBarHeightPx = it.size.height }
                            .padding(horizontal = 12.dp)
                            .padding(bottom = FloatingToolBarMetrics.WRAPPER_BOTTOM_PADDING)
                            // [FEAT-261111-08] The tool status bar, by its own frame.
                            .floatingObstacle("toolBar"),
                    ) {
                        Column {
                        FloatingToolStatusBar(
                            toolBlocks = lastToolBlocks,
                            // [T-android-stop-late-write] Same per-tool stop
                            // as the message-list pill, for the shown block.
                            onStop = { blockId -> viewModel.stopTool(blockId) },
                            onOpenTerminalWithCommand = onOpenTerminalWithCommand,
                            // T261: route detail open through the same VM
                            // state as in-list pills so both surfaces share
                            // one always-mounted sheet instance.
                            onOpenDetail = { viewModel.openToolDetail(it) },
                            backdrop = chatBackdrop,
                        )
                        }
                    }
                } else {
                    SideEffect { toolBarHeightPx = 0 }
                }

                // [T-android-tts-capsule] Floating speech-player control for
                // "Read replies" TTS — expand/compact capsule with mute, model
                // switch and speed cycling. Mounted LAST in this Box so it
                // draws above the list, the FABs and the floating tool bar
                // (iOS mounts its SpeechPlayerControl at app root; chat-screen
                // scope is the Android first pass).
                // [T-android-tts-capsule-avoid] toolBarHeightPx is the same
                // measurement bottomReserve uses — the capsule lifts above the
                // floating tool bar instead of covering its trailing edge.
                // [T-android-tts-capsule-avoid-fabs] The scroll FABs share the
                // capsule's bottom-end corner and OVERLAPPED it (user report:
                // capsule stacked on the jump-to-user-message / scroll-to-
                // bottom buttons). Mirror their exact placement math — same
                // visibility predicates, same base offsets as the FAB blocks
                // below — so the capsule clears the TOP of whatever part of
                // the FAB stack is currently visible, and drops back when the
                // FABs hide. This is the Android stand-in for iOS's
                // protectedRects: derived from the same layout constants
                // instead of measured rects, which keeps it deterministic.
                val upFabVisible = messages.isNotEmpty() && !isNearBottom.value
                val downFabVisible =
                    userScrolledAway && contentOverflows.value && messages.isNotEmpty()
                val fabBaseDp = if (lastToolBlocks.isNotEmpty()) 80.dp else 8.dp
                val fabStackTopDp = when {
                    upFabVisible -> fabBaseDp + 46.dp + 36.dp
                    downFabVisible -> fabBaseDp + 36.dp
                    else -> 0.dp
                }
                com.openminis.app.ui.chat.voice.SpeechPlayerCapsule(
                    bottomObstructionPx = toolBarHeightPx,
                    additionalObstructionDp = fabStackTopDp,
                    onEditProvider = onEditProviderClick,
                    backdrop = chatBackdrop,
                )

                // T261: tool-detail sheet hoisted out of LazyColumn item
                // scope. Visibility driven by ViewModel state so streaming /
                // pill-disposal / new-tool emissions can't snap it shut.
                // existence guard auto-closes the sheet when the underlying
                // block disappears (T258 retry-preserve removes in-flight
                // tools, clearChat, etc.). Reuses lastToolBlocks (already
                // computed above) so we don't traverse messages twice.
                val selectedToolDetailId by viewModel.selectedToolDetailId.collectAsState()
                LaunchedEffect(selectedToolDetailId, lastToolBlocks) {
                    val id = selectedToolDetailId ?: return@LaunchedEffect
                    if (lastToolBlocks.none { it.id == id }) viewModel.closeToolDetail()
                }
                val selectedToolBlock = selectedToolDetailId?.let { id ->
                    lastToolBlocks.firstOrNull { it.id == id }
                }
                // [T-agent-tool-sheet-unified] The agent block is a tool like
                // any other: every entry point opens the same ToolDetailSheet
                // (HelperDetailContent inside); the child transcript is reached
                // from the sheet's chat-bubble button.
                if (selectedToolBlock != null) {
                    val initialIdx = lastToolBlocks
                        .indexOfFirst { it.id == selectedToolBlock.id }
                        .coerceAtLeast(0)
                    ToolDetailSheet(
                        toolBlocks = lastToolBlocks,
                        initialIndex = initialIdx,
                        onDismiss = { viewModel.closeToolDetail() },
                        onOpenTerminalWithCommand = onOpenTerminalWithCommand,
                        onOpenBrowserForUrl = { url ->
                            viewModel.closeToolDetail()
                            viewModel.openBrowserSheetForUrl(url)
                        },
                        onOpenAgentTranscript = { childId ->
                            viewModel.closeToolDetail()
                            onOpenAgentTranscript(childId)
                        },
                    )
                }
                // [T-p2-agent-callback] A tapped callback card opens the same
                // sheet over a synthetic delegate block carrying its payload.
                callbackDetailBlock?.let { block ->
                    ToolDetailSheet(
                        toolBlocks = listOf(block),
                        initialIndex = 0,
                        onDismiss = { callbackDetailBlock = null },
                        onOpenAgentTranscript = { childId ->
                            callbackDetailBlock = null
                            onOpenAgentTranscript(childId)
                        },
                    )
                }

                // [T-android-scroll-fab-content-inset] Keep the two scroll
                // buttons on the conversation's right edge, not the pane's.
                //
                // They are BottomEnd-aligned in the same Box as the message
                // list, so a fixed end padding pins them to whatever the pane
                // happens to be. Once the content gained a 900dp cap and
                // centred itself, that left them stranded far outside the text
                // on a tablet. Adding back half the leftover width puts them on
                // the column's edge instead, so they track it at any pane
                // width.
                //
                // Zero on a phone: the pane is narrower than the cap, leftover
                // is 0, and the padding stays the original 12dp.
                val fabEndInset = with(LocalDensity.current) {
                    val leftover = chatPaneWidthPx.toDp() - CHAT_MAX_CONTENT_WIDTH
                    if (leftover > 0.dp) leftover / 2 else 0.dp
                }

                // Scroll-to-bottom FAB (iOS: circle chevron.down, bottom-right)
                // T138 phase 2 v3: show on user-scroll intent, not transient
                // layout state. Otherwise the FAB flickers whenever multi-tool
                // emissions briefly bump the bottom item off-screen during
                // re-anchoring.
                //
                // T170: gate also on `contentOverflows` so short sessions
                // (one Q+A on a tall screen) never flash the FAB if an IME
                // animation produces a synthetic drag-stop. iOS gets this
                // for free via `maxOffset > 0`; Compose needs the explicit
                // check.
                // [T-android-scrollbtn-turn-walk] Floating up-button. Visibility
                // is now the SHARED `!isNearBottom` condition (iOS dcdec3c5),
                // replacing the separate isFarFromTop && isFarFromBottom
                // middle-region gate: both floating buttons now appear together
                // on the same signal, which is what the iOS refactor converged
                // on. Sits ABOVE the scroll-to-bottom button (same BottomEnd
                // anchor, extra bottom padding = down-button height 36dp + 10dp
                // spacing). Tapping walks BACK one user turn at a time rather
                // than jumping to the oldest message.
                if (messages.isNotEmpty() && !isNearBottom.value) {
                    val upBaseBottom = if (lastToolBlocks.isNotEmpty()) 80.dp else 8.dp
                    ChatGlassCircleButton(
                        backdrop = chatBackdrop,
                        // Matches iOS's `arrow.up.to.line`: an arrow at a top line
                        // reads as "jump to a top anchor" for the turn-walk, and
                        // keeps this button distinct from the down chevron.
                        icon = Icons.Default.VerticalAlignTop,
                        contentDescription = "Scroll to previous message",
                        onClick = {
                            // [T-android-updown-fab-asymmetry] Arm the same flag a
                            // finger-drag would. The down-button is gated on
                            // `userScrolledAway`, which ONLY the drag handlers set
                            // — and `scrollToPreviousUserTurn` moves the viewport
                            // with `listState.scrollToItem` (instant, not
                            // animated), so `isScrollInProgress` never toggles and
                            // the fling-settle re-arm below never runs either.
                            // Result: walking up with this button left the user
                            // far from the bottom with NO way back except a manual
                            // drag. Measured (ScrollFAB2 trace):
                            //   up=true down=false | nearBottom=false scrolledAway=false
                            // The down-button already does the symmetric reset
                            // (`userScrolledAway = false`); this is its mirror.
                            userScrolledAway = true
                            coroutineScope.launch { scrollToPreviousUserTurn() }
                        },
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .padding(end = 12.dp + fabEndInset, bottom = upBaseBottom + 46.dp)
                            .floatingObstacle("scrollUp"),
                    )
                }

                if (userScrolledAway && contentOverflows.value && messages.isNotEmpty()) {
                    val fabBottomPadding = if (lastToolBlocks.isNotEmpty()) 80.dp else 8.dp
                    ChatGlassCircleButton(
                        backdrop = chatBackdrop,
                        icon = Icons.Default.KeyboardArrowDown,
                        contentDescription = "Scroll to bottom",
                        onClick = {
                            // [T-android-scroll-fab-down-stuck] Clear the
                            // scrolled-away intent SYNCHRONOUSLY on tap — that
                            // alone hides the FAB (its gate is userScrolledAway).
                            // Don't rely on the at-bottom auto-reset LE
                            // (`isNearBottom && userScrolledAway → false`): on a
                            // long reverseLayout session scrollToItem(0,0) can
                            // settle on a non-zero firstVisibleItemIndex while
                            // unmeasured items resolve (logged: FAB-DOWN tap left
                            // firstIdx=41/60, canBwd=false), so isNearBottom stays
                            // false, the auto-reset never fires, and the FAB was
                            // stuck visible. The user tapped "go to bottom" — the
                            // intent is unambiguous, so reset directly.
                            userScrolledAway = false
                            // [T-android-scrollbtn-turn-walk] Jumping to the
                            // bottom resets the up-button's turn-walk (iOS does
                            // the same in its forceScrollToBottom handler).
                            lastJumpedUserId = null
                            coroutineScope.launch {
                                tracedScrollToItem("FAB-DOWN", 0, 0)
                                // Second pin after a frame: the first scroll may
                                // land short while late-measuring items shift the
                                // true bottom; re-issue once layout settles.
                                kotlinx.coroutines.delay(100)
                                tracedScrollToItem("FAB-DOWN/settle", 0, 0)
                            }
                        },
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .padding(end = 12.dp + fabEndInset, bottom = fabBottomPadding)
                            .floatingObstacle("scrollDown"),
                    )
                }

                // [PAR-261101-16] Pending questions in this chat. A browse
                // action like the up button, so it sets userScrolledAway: the
                // bottom pin would otherwise snap the list straight back.
                PendingAskJumpButton(
                    sessionId = viewModel.currentSessionId,
                    rows = { flatRowIndexByKey.value },
                    viewportTop = {
                        val info = listState.layoutInfo
                        // [UI-261101-07] A row wholly behind the top bar is off screen.
                        val belowBar = info.viewportEndOffset - info.afterContentPadding
                        info.visibleItemsInfo
                            .filter { it.offset < belowBar }
                            .mapNotNull { (it.key as? String)?.let(flatRowIndexByKey.value::get) }
                            .minOrNull() ?: Int.MAX_VALUE
                    },
                    onJump = { card ->
                        val info = listState.layoutInfo
                        val rows = flatRowIndexByKey.value
                        val lastFlat = (rows.size - 1).coerceAtLeast(0)
                        val lead = info.visibleItemsInfo.firstNotNullOfOrNull { item ->
                            (item.key as? String)?.let(rows::get)?.let { flat -> item.index - (lastFlat - flat) }
                        } ?: 0
                        userScrolledAway = true
                        coroutineScope.launch {
                            tracedScrollToItem("ASK-JUMP", (lastFlat - card.flat + lead).coerceAtLeast(0), 0)
                            // Row 0 sits on the bottom edge in a reversed list;
                            // lift the card clear of the composer and the bar.
                            runCatching {
                                listState.scrollBy(-listState.layoutInfo.viewportSize.height / 3f)
                            }
                        }
                    },
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(top = 8.dp, end = 12.dp + fabEndInset)
                        .floatingObstacle("pendingAsk"),
                )

                // T51 / T185: the "Move to…" capsule was previously rendered
                // here, on top of the message list. After the user actually
                // sends the share-injected turn, the capsule was overlapping
                // the user-message bubble area and obscuring attachment chips.
                // Moved to the composer's top-right corner — see the Box
                // overlay around the input Column below, mirroring iOS
                // AIChatView.swift:1817 (.overlay(alignment: .topTrailing)).

                // T-chat-title-pill: sticky session title overlay. Sits
                // above the LazyColumn (top-center), animates in once the

                // [UI-261101-05] The scheduled-task pill floats over the list:
                // in the top bar slot it added its height to the opaque bar and
                // took that much from the reading area on every scroll position.
                // [UI-261108-12] It takes no layout space at all now - the list
                // reserves nothing for it, so messages pass under the capsule
                // (opaque, shadowed, so it stays readable) and no blank is left
                // at the top whether it is shown or not.
                //
                // [T-port-sched-pill-visible] The REAL session id, read when the
                // pill composes. A new chat opens as a "__new__…" draft and gets
                // its id on the first message, while `sessionId` here stays the
                // draft id - so the pill matched no task in a chat started fresh.
                // [PAR-261117-01] With the running sub agents' pill beside it.
                TopPillRow(
                    currentSessionId = { viewModel.currentSessionId },
                    onJumpToRow = { chatSearch.jumpToRow(it) },
                    rows = { chatSearch.publishedRows() },
                    modifier = Modifier.align(Alignment.TopCenter).floatingObstacle("scheduledPill"),
                )
                // [PAR-261118-01] The first New Chat's tip about the folders (iOS EmptyChatDirectoryTimeline).
                EmptyChatWorkspaceHint(
                    sessionId = sessionId,
                    messagesEmpty = messages.isEmpty(),
                    chatRepository = chatRepository,
                    onBrowse = onBrowseChatFiles,
                    modifier = Modifier.align(Alignment.Center),
                )
            }

            // T-chat-title-pill-edit: reuse SessionEditSheet from the session
            // list (same composable, exposed `internal`) so title + category
            // edits from the in-chat pill are visually + behaviourally
            // identical to the home-screen long-press flow.
            editingSession?.let { session ->
                com.openminis.app.ui.sessions.SessionEditSheet(
                    session = session,
                    loadRecentCategories = { viewModel.recentSessionCategories() },
                    onDismiss = { editingSession = null },
                    onSave = { newTitle, newCategory ->
                        viewModel.updateTitleAndCategory(newTitle, newCategory)
                        editingSession = null
                    },
                )
            }

            // [T-android-slash-popup-width] The composer's laid-out width, read
            // back by the slash / mention popups below so they line up with it.
            var composerWidthPx by remember { mutableStateOf(0) }

            // ─── Input area (iOS-style: rounded box with text + buttons below) ───
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    // [T-android-chat-max-content-width] Same cap and centring
                    // as the message list, so the composer stays aligned with
                    // the conversation instead of spanning a wide pane on its
                    // own. iOS applies maxContentWidth to both for this reason
                    // (AIChatView: the ComposerSurface and the list share it).
                    .wrapContentWidth(Alignment.CenterHorizontally)
                    .widthIn(max = CHAT_MAX_CONTENT_WIDTH)
                    // [T-android-slash-popup-width] Publish the composer's real
                    // laid-out width so the slash / mention popups can match it.
                    // A Popup is a separate window: `fillMaxWidth` inside one
                    // fills the WINDOW, not the anchor, so without this the menu
                    // spans the whole tablet — starting under the session list
                    // and running past the composer's right edge.
                    //
                    // MUST come AFTER widthIn/wrapContentWidth. A modifier
                    // measures the node as constrained by the modifiers BEFORE
                    // it, so placed above the cap this reported the full pane
                    // width and the popup faithfully matched the wrong number —
                    // which is exactly how the first attempt at this fix still
                    // looked broken.
                    .onGloballyPositioned { composerWidthPx = it.size.width }
                    // [FEAT-261111-08] Floating icons stay above the composer.
                    .floatingObstacle("composer", FloatingObstacleRegistry.Kind.BOTTOM)
                    .navigationBarsPadding()
                    .padding(horizontal = 12.dp)
                    .padding(top = 2.dp, bottom = 8.dp)
                    .measureChatComposerInset(composerInset),
            ) {
                // T13 banner moved INSIDE the LazyColumn so it renders at the
                // visual end of the message list (mirrors iOS — see the
                // banner item before items() in the LazyColumn block above).

                // Slash-command menu (mirrors iOS slashCommandMenu) — rendered as
                // a Popup so it overlays content (tool status bar, chat list)
                // instead of pushing them up. Anchored above the composer via
                // PopupProperties so its bottom edge sits just above this Column.
                // Tap-outside dismisses via dismissOnClickOutside.
                val showSlashMenu by viewModel.showSlashMenu.collectAsState()
                val filteredSlashCommands = remember(
                    showSlashMenu,
                    viewModel.slashFilter.collectAsState().value,
                    viewModel.memoryEnabled.collectAsState().value,
                    viewModel.thinkingLevel.collectAsState().value,
                ) { viewModel.filteredSlashCommands() }

                if (showSlashMenu && filteredSlashCommands.isNotEmpty()) {
                    val thinkingLevelState by viewModel.thinkingLevel.collectAsState()
                    val thinkingSupported = viewModel.currentModelSupportsReasoning
                    val memoryOnState by viewModel.memoryEnabled.collectAsState()
                    androidx.compose.ui.window.Popup(
                        popupPositionProvider = remember {
                            object : androidx.compose.ui.window.PopupPositionProvider {
                                override fun calculatePosition(
                                    anchorBounds: androidx.compose.ui.unit.IntRect,
                                    windowSize: androidx.compose.ui.unit.IntSize,
                                    layoutDirection: androidx.compose.ui.unit.LayoutDirection,
                                    popupContentSize: androidx.compose.ui.unit.IntSize,
                                ): androidx.compose.ui.unit.IntOffset {
                                    // Anchor: top-edge of the composer column. Place
                                    // the popup so its bottom sits 12dp above that edge.
                                    // T301: bumped from 6dp — at 6dp the panel was
                                    // visually glued to the composer; 12dp gives a
                                    // clear breathing gap matching the iOS spacing.
                                    val gap = 12
                                    val x = ((anchorBounds.left + anchorBounds.right - popupContentSize.width) / 2)
                                        .coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0))
                                    val y = (anchorBounds.top - popupContentSize.height - gap)
                                        .coerceAtLeast(0)
                                    return androidx.compose.ui.unit.IntOffset(x, y)
                                }
                            }
                        },
                        onDismissRequest = {
                            viewModel.setInputText(viewModel.dismissSlashMenu(inputText))
                        },
                        properties = androidx.compose.ui.window.PopupProperties(
                            focusable = false,
                            dismissOnBackPress = true,
                            // dismissOnClickOutside=false: with focusable=false the popup
                            // never receives focus, so the system "click outside" detector
                            // can't tell a tap on the BasicTextField below from a tap on
                            // the chat list — flipping this off would dismiss the popup
                            // every time the IME caret was moved. Dismiss is driven from
                            // the chat list / topbar tap-spy below instead, which lets
                            // the input field keep focus while still closing the menu
                            // when the user clearly looks elsewhere.
                            dismissOnClickOutside = false,
                        ),
                    ) {
                        // [T-slash-picker-fixed-height port from iOS 73f1b94a]
                        // Locked popup height = 4 rows × 46dp + 8dp = 192dp.
                        // Short lists show empty space below the last row;
                        // long lists scroll inside the same frame with a
                        // visible scroll indicator. Prevents installed
                        // Skills + built-ins from pushing the menu past
                        // the input bar / off the top of the screen.
                        val slashListState = androidx.compose.foundation.lazy.rememberLazyListState()
                        Box(
                            modifier = Modifier
                                // [T-android-slash-popup-width] Match the
                                // composer, not the window. A Popup is its own
                                // window, so fillMaxWidth here filled the whole
                                // tablet; the menu began under the session list
                                // and overhung the composer's right edge. Fall
                                // back to fillMaxWidth only until the first
                                // measurement arrives (width 0 would collapse
                                // the panel on the very first frame).
                                .then(
                                    if (composerWidthPx > 0) {
                                        Modifier.width(
                                            with(LocalDensity.current) { composerWidthPx.toDp() },
                                        )
                                    } else {
                                        Modifier.fillMaxWidth()
                                    },
                                )
                                .padding(horizontal = 12.dp)
                                // T240: keep a thin visible border instead of the
                                // diffuse 8dp halo that bled out past the panel edge.
                                .chatPanelSurface(3.dp),
                        ) {
                            androidx.compose.foundation.lazy.LazyColumn(
                                state = slashListState,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    // [T-android-slash-picker-fontscale] Defaults
                                    // match this list's own row (14sp/11sp text,
                                    // 7dp padding, 18dp icon).
                                    .height(slashPickerHeight())
                                    .verticalScrollbar(slashListState),
                            ) {
                            itemsIndexed(filteredSlashCommands, key = { _, c -> c.id }) { index, cmd ->
                                // Section divider between builtins and
                                // installed Skills (mirrors iOS divider
                                // at the first skill row). Drawn as the
                                // top of the skill row, not between every
                                // row — keeps the menu visually grouped
                                // without splitting every command.
                                if (cmd.isSkill && index > 0 && !filteredSlashCommands[index - 1].isSkill) {
                                    HorizontalDivider(
                                        thickness = 0.5.dp,
                                        color = ChatColors.toolBorder,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                                    )
                                }
                                val isThinking = cmd.id == "thinking"
                                val isThinkingActive = isThinking && thinkingLevelState.isEnabled && thinkingSupported
                                val titleColor = if (isThinkingActive) ChatColors.sendButton else ChatColors.primaryText
                                val subtitleColor = if (isThinking && !thinkingSupported) {
                                    ChatColors.secondaryText
                                } else if (isThinkingActive) {
                                    ChatColors.sendButton.copy(alpha = 0.7f)
                                } else ChatColors.secondaryText
                                val iconTint = if (isThinkingActive) ChatColors.sendButton else ChatColors.primaryText
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .let {
                                            if (!isThinking) {
                                                it.clickable {
                                                    // [T-android-slash-menu-clears-input] Pass the
                                                    // LIVE input so an action command keeps the
                                                    // user's body text instead of wiping it.
                                                    viewModel.setInputText(viewModel.executeSlashCommand(cmd, inputText))
                                                    // For Skill rows, "/<name> "
                                                    // is a typing aid — the user
                                                    // still needs to type
                                                    // arguments. Bring the IME
                                                    // back up + grab focus so
                                                    // they can keep typing
                                                    // without an extra tap on
                                                    // the composer.
                                                    // [T-android-mcp-slash-refocus] MCP rows fill
                                                    // "/<server> " the same way, so they need the
                                                    // same focus + IME restore (iOS treats both
                                                    // kinds alike); reading isSkill alone left the
                                                    // keyboard down after an MCP tap.
                                                    if (cmd.isSkill || cmd.isMcp) {
                                                        try {
                                                            inputFocusRequester.requestFocus()
                                                        } catch (_: IllegalStateException) {
                                                            // FocusRequester not attached yet.
                                                        }
                                                        keyboardController?.show()
                                                    }
                                                }
                                            } else if (thinkingSupported) {
                                                it.clickable {
                                                    val newLevel = if (thinkingLevelState.isEnabled) ThinkingLevel.OFF else ThinkingLevel.MEDIUM
                                                    viewModel.setThinkingLevel(newLevel)
                                                }
                                            } else it
                                        }
                                        // [T-android-slash-menu-density] Tighter
                                        // vertical padding (10→7) so slash rows
                                        // read as compact as iOS, not sparse.
                                        .padding(horizontal = 14.dp, vertical = 7.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Icon(
                                        imageVector = cmd.icon,
                                        contentDescription = null,
                                        tint = iconTint,
                                        modifier = Modifier.size(18.dp),
                                    )
                                    Spacer(modifier = Modifier.width(10.dp))
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(
                                            text = "/${cmd.title.lowercase()}",
                                            fontSize = 14.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            color = titleColor,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                        // Cap to one line + ellipsis (mirrors
                                        // iOS T-slash-picker-product-rules
                                        // 051896e2). Long Skill descriptions
                                        // would otherwise stretch the row,
                                        // breaking the locked 4-row band and
                                        // crowding the menu visually.
                                        Text(
                                            text = cmd.subtitle,
                                            fontSize = 11.sp,
                                            color = subtitleColor,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    if (cmd.id == "memory") {
                                        Icon(
                                            imageVector = if (memoryOnState) Icons.Default.CheckCircle else Icons.Default.Block,
                                            contentDescription = null,
                                            tint = if (memoryOnState) ChatColors.sendButton else ChatColors.secondaryText,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                    if (isThinking && thinkingSupported) {
                                        ThinkingLevelPicker(
                                            current = thinkingLevelState,
                                            // [T-android-thinking-level-arch] Only
                                            // offer tiers the bound model supports.
                                            availableLevels = viewModel.availableThinkingLevels,
                                            onSelect = { level -> viewModel.setThinkingLevel(level) },
                                        )
                                    }
                                }
                            }
                            }
                        }
                    }
                }

                // T4: @ file-mention picker — same anchoring + tap-spy
                // contract as the slash popup (mutually exclusive in the VM,
                // so they never both render). Reuses Popup so the bar over
                // the composer is consistent and respects IME inset.
                val showMentionMenu by viewModel.showMentionMenu.collectAsState()
                val mentionEntries by viewModel.mentionEntries.collectAsState()
                val isMentionScanning by viewModel.isMentionScanning.collectAsState()
                val mentionSelectedIndex by viewModel.mentionSelectedIndex.collectAsState()
                if (showMentionMenu) {
                    androidx.compose.ui.window.Popup(
                        popupPositionProvider = remember {
                            object : androidx.compose.ui.window.PopupPositionProvider {
                                override fun calculatePosition(
                                    anchorBounds: androidx.compose.ui.unit.IntRect,
                                    windowSize: androidx.compose.ui.unit.IntSize,
                                    layoutDirection: androidx.compose.ui.unit.LayoutDirection,
                                    popupContentSize: androidx.compose.ui.unit.IntSize,
                                ): androidx.compose.ui.unit.IntOffset {
                                    val gap = 6
                                    val x = ((anchorBounds.left + anchorBounds.right - popupContentSize.width) / 2)
                                        .coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0))
                                    val y = (anchorBounds.top - popupContentSize.height - gap)
                                        .coerceAtLeast(0)
                                    return androidx.compose.ui.unit.IntOffset(x, y)
                                }
                            }
                        },
                        onDismissRequest = { viewModel.dismissMentionMenu() },
                        properties = androidx.compose.ui.window.PopupProperties(
                            focusable = false,
                            dismissOnBackPress = true,
                            // Same rationale as the slash popup: dismissOnClickOutside=false
                            // because the input field below the popup sits in the
                            // "outside" region (focusable=false → caret moves still
                            // count as outside). The chat-list tap-spy that drives
                            // dismissSlashMenu also dismisses this menu via
                            // dismissMentionMenu(); see the LazyColumn pointerInput.
                            dismissOnClickOutside = false,
                        ),
                    ) {
                        Column(
                            modifier = Modifier
                                // [T-android-slash-popup-width] Same as the
                                // slash menu — match the composer, not the
                                // popup's own window.
                                .then(
                                    if (composerWidthPx > 0) {
                                        Modifier.width(
                                            with(LocalDensity.current) { composerWidthPx.toDp() },
                                        )
                                    } else {
                                        Modifier.fillMaxWidth()
                                    },
                                )
                                .padding(horizontal = 12.dp)
                                .chatPanelSurface(8.dp),
                        ) {
                            if (mentionEntries.isEmpty()) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(horizontal = 12.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    if (isMentionScanning) {
                                        androidx.compose.material3.CircularProgressIndicator(
                                            modifier = Modifier.size(14.dp),
                                            strokeWidth = 1.5.dp,
                                            color = ChatColors.secondaryText,
                                        )
                                        Spacer(modifier = Modifier.width(8.dp))
                                    }
                                    Text(
                                        text = stringResource(
                                            if (isMentionScanning) R.string.mention_scanning
                                            else R.string.mention_no_match
                                        ),
                                        fontSize = 13.sp,
                                        color = ChatColors.secondaryText,
                                    )
                                }
                            } else {
                                // [T-slash-picker-fixed-height port from iOS 73f1b94a]
                                // Mention picker shares the slash picker's
                                // locked 192dp height (4 rows × 46dp + 8dp)
                                // so both popups have the same band on screen.
                                val mentionListState = androidx.compose.foundation.lazy.rememberLazyListState()
                                // Keep the highlighted row visible when the user
                                // navigates with a hardware keyboard. iOS gets this
                                // for free from SwiftUI's List/scrollTo binding;
                                // mimic it explicitly here.
                                LaunchedEffect(mentionSelectedIndex, mentionEntries.size) {
                                    val idx = mentionSelectedIndex
                                    if (idx in mentionEntries.indices) {
                                        mentionListState.animateScrollToItem(idx)
                                    }
                                }
                                LazyColumn(
                                    state = mentionListState,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        // [T-android-slash-picker-fontscale] Same
                                        // clipping applies here — this list shares
                                        // the band height but has its OWN row
                                        // metrics (13sp/11sp, 8dp padding, 16dp
                                        // icon), so it passes them rather than
                                        // inheriting the slash row's.
                                        .height(
                                            slashPickerHeight(
                                                titleSp = 13.sp,
                                                subtitleSp = 11.sp,
                                                verticalPadding = 8.dp,
                                                iconSize = 16.dp,
                                            ),
                                        )
                                        .verticalScrollbar(mentionListState),
                                ) {
                                    itemsIndexed(mentionEntries, key = { _, e -> e.linuxPath }) { i, entry ->
                                        val isSelected = i == mentionSelectedIndex
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .background(
                                                    if (isSelected) {
                                                        MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)
                                                    } else {
                                                        Color.Transparent
                                                    },
                                                )
                                                .clickable {
                                                    val (newText, newCaret) = viewModel.selectMention(
                                                        entry,
                                                        currentText = inputFieldValue.text,
                                                        currentCaret = inputFieldValue.selection.end,
                                                    )
                                                    viewModel.setInputText(newText)
                                                    inputFieldValue = androidx.compose.ui.text.input.TextFieldValue(
                                                        text = newText,
                                                        selection = androidx.compose.ui.text.TextRange(newCaret),
                                                    )
                                                }
                                                .padding(horizontal = 12.dp, vertical = 8.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            // Single doc icon for every entry — the scope/mount
                                            // capsule on the right already labels what bucket
                                            // this is (workspace / skills / shared / memory /
                                            // <mountName>). iOS varies the icon per scope but
                                            // we keep it uniform here so the row stays
                                            // visually consistent at small sizes on Pixel 4a.
                                            Icon(
                                                imageVector = Icons.Default.Description,
                                                contentDescription = null,
                                                tint = ChatColors.secondaryText,
                                                modifier = Modifier.size(16.dp),
                                            )
                                            Spacer(modifier = Modifier.width(10.dp))
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text(
                                                    text = entry.basename,
                                                    fontSize = 13.sp,
                                                    fontWeight = FontWeight.Medium,
                                                    color = ChatColors.primaryText,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                Text(
                                                    text = entry.displayPath,
                                                    fontSize = 11.sp,
                                                    color = ChatColors.secondaryText,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            Spacer(modifier = Modifier.width(6.dp))
                                            // Scope / mount badge — matches iOS capsule.
                                            Text(
                                                text = entry.mountName ?: entry.scope.displayLabel,
                                                fontSize = 10.sp,
                                                fontWeight = FontWeight.Medium,
                                                color = ChatColors.secondaryText,
                                                modifier = Modifier
                                                    .background(
                                                        ChatColors.toolCapsuleBg,
                                                        RoundedCornerShape(8.dp),
                                                    )
                                                    .padding(horizontal = 6.dp, vertical = 2.dp),
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // T185: Move-to-session capsule mirrors iOS
                // AIChatView.swift:1816 (.overlay(alignment: .topTrailing))
                // on the input card. We render it as the first child of the
                // composer Column, right-aligned, so it visually sits inside
                // the input card's top-right corner — Compose doesn't have a
                // free overlay primitive that doesn't need a Box wrapper,
                // and an in-flow Row at the top with Arrangement.End is the
                // cleanest equivalent.
                val shareInjected by viewModel.hasInjectedShareContent.collectAsState()
                // [T-android-moveto-empty-content] Only while there is something
                // to move: removing the shared attachments (or the text) left the
                // capsule over an empty composer, and "moving" that emptiness
                // carried it into the next chat. Same gate as iOS
                // hasMovableShareContent [T-ios-moveto-empty-content].
                val showMoveCapsule = shareInjected && hasMovableShareContent(inputText, attachments.size)
                // Mirrors iOS swipe-up-to-send: drag the input bar upward —
                // if it holds text, a floating send-arrow + "Release to send"
                // capsule track the finger; releasing past `swipeArmFraction`
                // sends. With empty text + collapsed keyboard, releasing
                // activates the keyboard instead. Box wraps the existing
                // composer Column so the gesture + overlay live in the same
                // coordinate space without disturbing the bar's own layout.
                Box(modifier = Modifier
                    .fillMaxWidth()
                    .pointerInput(Unit) {
                        // [PAR-261101-14] A pull on the voice transcript reaches
                        // us as nested scroll, which carries no position.
                        awaitEachGesture {
                            do {
                                val event = awaitPointerEvent(androidx.compose.ui.input.pointer.PointerEventPass.Initial)
                                event.changes.firstOrNull()?.let { composerTouch[0] = it.position }
                            } while (event.changes.any { it.pressed })
                        }
                    }
                    .pointerInput(Unit) {
                        val slop = viewConfiguration.touchSlop
                        awaitEachGesture {
                            val down = awaitFirstDown(requireUnconsumed = false)
                            // [T-in-chat-search] The search bar sits over the
                            // hidden composer: a swipe on it must not send the
                            // draft that is still in the (invisible) field.
                            if (chatSearch.isActive) return@awaitEachGesture
                            var totalDx = 0f
                            var totalDy = 0f
                            var claimed = false
                            var lastPos = down.position
                            verticalDrag(down.id) { change ->
                                val delta = change.positionChange()
                                totalDx += delta.x
                                totalDy += delta.y
                                lastPos = change.position
                                if (!claimed) {
                                    // Wait until a clearly vertical drag of
                                    // at least `slop` px before claiming.
                                    // Below that the TextField / list still
                                    // get the events (taps, text scroll, …).
                                    if (kotlin.math.abs(totalDy) < slop) return@verticalDrag
                                    if (kotlin.math.abs(totalDy) <= kotlin.math.abs(totalDx)) return@verticalDrag
                                    claimed = true
                                }
                                change.consume()
                                if (totalDy < 0) {
                                    // Swiping up. Show hint only when there
                                    // is text to send; otherwise keep the
                                    // overlay hidden and defer keyboard
                                    // activation to onEnd.
                                    // [T-voice-send-waits-for-asr] Owed voice
                                    // text counts: the swipe finishes it.
                                    // [PAR-261111-03] So does an attachment
                                    // alone (ComposerSendRules).
                                    val hasText = ComposerSendRules.hasSendable(
                                        viewModel.inputText.value,
                                        viewModel.attachments.value.size,
                                        com.openminis.app.ui.chat.voice.VoiceSendGate.owesText(),
                                    )
                                    if (hasText) {
                                        val newProgress = (-totalDy / swipeThresholdPx).coerceIn(0f, 1f)
                                        if (newProgress >= swipeArmFraction && sendSwipeProgress < swipeArmFraction) {
                                            swipeHaptics.performHapticFeedback(
                                                androidx.compose.ui.hapticfeedback.HapticFeedbackType.LongPress,
                                            )
                                        }
                                        sendSwipeProgress = newProgress
                                        sendSwipeLocation = lastPos
                                    } else if (sendSwipeProgress != 0f) {
                                        sendSwipeProgress = 0f
                                    }
                                } else if (sendSwipeProgress != 0f) {
                                    // Reversed direction; clear any hint.
                                    sendSwipeProgress = 0f
                                }
                            }
                            // Drag ended (finger up or pointer cancel).
                            // [PAR-261111-03] Attachments alone are sendable:
                            // the swipe sends them instead of opening the keyboard.
                            val hasText = ComposerSendRules.hasSendable(
                                viewModel.inputText.value,
                                viewModel.attachments.value.size,
                                com.openminis.app.ui.chat.voice.VoiceSendGate.owesText(),
                            )
                            val swipedUp = claimed && totalDy < 0 &&
                                kotlin.math.abs(totalDy) > kotlin.math.abs(totalDx)
                            if (swipedUp && hasText) {
                                if (sendSwipeProgress >= swipeArmFraction) {
                                    // T-drag-send-queue: route through the
                                    // shared send-or-enqueue handler so a
                                    // drag-to-send during streaming enqueues
                                    // the prompt instead of being dropped —
                                    // matches the send-button tap path which
                                    // already enqueues mid-stream via
                                    // viewModel.sendMessage → enqueuePrompt.
                                    performSendOrEnqueue(viewModel.inputText.value)
                                }
                                sendSwipeProgress = 0f
                            } else if (swipedUp && !hasText && !inputFocused) {
                                // Empty input + collapsed keyboard -> bring
                                // up the keyboard. If the keyboard is
                                // already open, do nothing so a stray drag
                                // doesn't re-trigger anything.
                                inputFocusRequester.requestFocus()
                                keyboardController?.show()
                                sendSwipeProgress = 0f
                            } else if (ComposerSendRules.dragDismissesKeyboard(
                                    claimed, totalDx, totalDy, inputFocused, lastPos.y, size.height.toFloat(),
                                )
                            ) {
                                // [PAR-261114-01] Dragged down off the composer
                                // onto the keyboard: put it away (iOS).
                                keyboardController?.hide()
                                focusManager.clearFocus()
                                sendSwipeProgress = 0f
                            } else {
                                sendSwipeProgress = 0f
                            }
                        }
                    },
                ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        // [T-in-chat-search] Hidden while searching but kept in
                        // the layout (iOS ChatSearchComposerHider), so the list's
                        // bottom inset does not jump; no touches, no a11y.
                        .then(
                            if (chatSearch.isActive) {
                                Modifier
                                    .alpha(0f)
                                    .clearAndSetSemantics { }
                                    .pointerInput(Unit) {
                                        awaitPointerEventScope {
                                            while (true) {
                                                awaitPointerEvent(androidx.compose.ui.input.pointer.PointerEventPass.Initial)
                                                    .changes.forEach { it.consume() }
                                            }
                                        }
                                    }
                            } else Modifier,
                        )
                        // [UI-261101-14] Glass, as iOS's ComposerSurface: no hand-drawn
                        // shadows, the rim lifts it.
                        .chatGlass(chatBackdrop, RoundedCornerShape(20.dp), GLASS_COMPOSER)
                        // [T-android-context-usage-hint] Ambient inner glow
                        // along the card's inside edge once the context window
                        // is under pressure. Applied to the composer CARD (not
                        // the text field) so it reads as the whole input
                        // glowing, and drawn as a paint pass only — no layout,
                        // no touch interception, so the caret, the +/mic/send
                        // buttons and every hit target are untouched. The
                        // radius matches the card's own 20.dp corner above.
                        //
                        // Reads `contextUsage`, which refreshes on every usage
                        // chunk, so the colour tracks pressure live rather
                        // than only at the end of a turn. Reduce-motion turns
                        // off the critical breathing, same as the placeholder
                        // crossfade honours it.
                        .contextUsageGlow(
                            tier = contextUsage?.tier ?: ContextUsage.Tier.NORMAL,
                            cornerRadius = 20.dp,
                            animate = !animationsDisabled(context),
                        )
                        .padding(top = if (attachments.isNotEmpty()) 8.dp else 4.dp),
                ) {
                    // T185: Move-to capsule lives INSIDE the composer card,
                    // pinned 8dp from the top-right corner, mirroring iOS
                    // AIChatView.swift:1816 (.overlay(alignment: .topTrailing)
                    // padding(.top, 6).padding(.trailing, 10)). A Popup
                    // keeps it out of the composer's layout flow so the
                    // attachment row + text field still own the full
                    // vertical rhythm.
                    if (showMoveCapsule) {
                        // T185: align Move-to right edge with the
                        // attachment row + button row (both 12dp). The
                        // anchorBounds rect is in px, so convert via
                        // LocalDensity rather than treating the constant
                        // as dp directly.
                        val popupDensity = androidx.compose.ui.platform.LocalDensity.current
                        val rightInsetPx = with(popupDensity) { 12.dp.roundToPx() }
                        val topInsetPx = with(popupDensity) { 6.dp.roundToPx() }
                        androidx.compose.ui.window.Popup(
                            popupPositionProvider = remember(rightInsetPx, topInsetPx) {
                                object : androidx.compose.ui.window.PopupPositionProvider {
                                    override fun calculatePosition(
                                        anchorBounds: androidx.compose.ui.unit.IntRect,
                                        windowSize: androidx.compose.ui.unit.IntSize,
                                        layoutDirection: androidx.compose.ui.unit.LayoutDirection,
                                        popupContentSize: androidx.compose.ui.unit.IntSize,
                                    ): androidx.compose.ui.unit.IntOffset {
                                        val x = (anchorBounds.right - popupContentSize.width - rightInsetPx)
                                            .coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0))
                                        val y = (anchorBounds.top + topInsetPx).coerceAtLeast(0)
                                        return androidx.compose.ui.unit.IntOffset(x, y)
                                    }
                                }
                            },
                            onDismissRequest = {},
                            properties = androidx.compose.ui.window.PopupProperties(
                                focusable = false,
                                dismissOnBackPress = false,
                                dismissOnClickOutside = false,
                            ),
                        ) {
                            androidx.compose.material3.Surface(
                                shape = androidx.compose.foundation.shape.CircleShape,
                                // Mirrors iOS .ultraThinMaterial — solid-
                                // looking pill against the input bg.
                                // Without a hairline border the capsule
                                // washed out into the input card on the
                                // light theme, which is why it stopped
                                // reading as a pill.
                                color = MaterialTheme.colorScheme.surfaceVariant,
                                shadowElevation = 0.dp,
                                tonalElevation = 0.dp,
                                border = androidx.compose.foundation.BorderStroke(
                                    0.5.dp,
                                    ChatColors.thumbnailBorder,
                                ),
                                modifier = Modifier.clickable { composerMove.openPicker() },
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    modifier = Modifier.padding(start = 8.dp, end = 12.dp, top = 2.dp, bottom = 2.dp),
                                ) {
                                    // arrow.right.circle look-alike: an
                                    // outlined ring around a → glyph.
                                    Box(
                                        modifier = Modifier
                                            .size(15.dp)
                                            .border(
                                                1.dp,
                                                ChatColors.secondaryText,
                                                CircleShape,
                                            ),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Icon(
                                            Icons.AutoMirrored.Filled.ArrowForward,
                                            contentDescription = null,
                                            modifier = Modifier.size(10.dp),
                                            tint = ChatColors.secondaryText,
                                        )
                                    }
                                    Spacer(Modifier.width(6.dp))
                                    Text(
                                        "Move to…",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = ChatColors.secondaryText,
                                    )
                                }
                            }
                        }
                    }
                    // Attachment thumbnails inside the box (iOS: 64×64 squares)
                    // [T-android-paste-placeholder] One chip per folded paste,
                    // above the attachment row. Same 12dp gutter so the two
                    // rows share the composer's left edge.
                    if (pastedTexts.isNotEmpty()) {
                        LazyRow(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            items(pastedTexts, key = { it.id }) { pasted ->
                                PastedTextChip(
                                    pasted = pasted,
                                    onRemove = {
                                        // Remove the marker from the composer
                                        // in the SAME edit that drops the
                                        // buffer entry, so the two can never
                                        // disagree. Anchored on the exact
                                        // literal, so neighbouring text and
                                        // other ids are untouched — deleting
                                        // #2 cannot disturb #20, because the
                                        // trailing ']' makes the match exact.
                                        val marker = pasted.placeholder
                                        val cur = inputFieldValue.text
                                        val at = cur.indexOf(marker)
                                        if (at >= 0) {
                                            val stripped =
                                                cur.substring(0, at) +
                                                    cur.substring(at + marker.length)
                                            inputFieldValue =
                                                androidx.compose.ui.text.input.TextFieldValue(
                                                    text = stripped,
                                                    selection =
                                                        androidx.compose.ui.text.TextRange(at),
                                                )
                                            viewModel.setInputText(stripped)
                                        }
                                        viewModel.removePastedText(pasted.id)
                                    },
                                )
                            }
                        }
                    }
                    if (attachments.isNotEmpty()) {
                        LazyRow(
                            modifier = Modifier
                                .fillMaxWidth()
                                // T185: 12dp horizontal so the row's left
                                // edge lines up with the +/slash button
                                // column and the typed text below.
                                .padding(horizontal = 12.dp),
                            // The chip itself now bakes in 8dp of trailing
                            // visual room for the remove badge that spills
                            // past the top-right; no extra spacedBy needed.
                            horizontalArrangement = Arrangement.spacedBy(0.dp),
                        ) {
                            items(attachments, key = { it.id }) { attachment ->
                                // T-pwa-2: long-press menu only appears for
                                // .html / .htm attachments. The menu lives in
                                // a Box that anchors to the chip; the sheet
                                // itself is hosted at screen level (see
                                // webAppSheetTarget).
                                val isHtmlAttachment = attachment.fileName
                                    .substringAfterLast('.', "")
                                    .lowercase()
                                    .let { it == "html" || it == "htm" }
                                var webAppMenuExpanded by remember(attachment.id) { mutableStateOf(false) }
                                Box {
                                AttachmentChip(
                                    attachment = attachment,
                                    onRemove = { viewModel.removeAttachment(attachment.id) },
                                    // TODO(webapp-hidden): long-press opened
                                    // the WebApp "Add to Home Screen" menu —
                                    // disabled while entry point is hidden.
                                    // Re-enable by restoring `if (isHtmlAttachment)`.
                                    // [FEAT-261116-08] Long press: "Move to..."
                                    // (the whole draft, not this one file).
                                    onLongClick = { composerMove.chipMenuFor = attachment.id },
                                    onClick = {
                                        // Mirror iOS InputAttachmentTile
                                        // (AIChatView.swift:3699) which
                                        // .sheet's an AttachmentPreviewView
                                        // routed by file type. Images go
                                        // through the in-app fullscreen
                                        // viewer; non-image files take the
                                        // in-app FilePreviewScreen when we
                                        // hold a host file path, falling
                                        // back to the system viewer for
                                        // foreign content:// URIs.
                                        if (attachment.isImage) {
                                            // Collect every image chip in
                                            // the composer row so the user
                                            // can swipe through them.
                                            val imageChips = attachments.filter { it.isImage }
                                            val startIdx = imageChips.indexOfFirst { it.id == attachment.id }
                                                .coerceAtLeast(0)
                                            previewImageGallery = imageChips.map { ic ->
                                                com.openminis.app.ui.components.ImageGalleryItem(
                                                    model = ic.uri,
                                                    caption = ic.fileName,
                                                )
                                            } to startIdx
                                        } else {
                                            // T162: shares funnel through
                                            // addAttachmentFromStagedShare,
                                            // which moves the file into
                                            // filesDir/share_inbound/<uuid>-
                                            // <name> and returns a
                                            // Uri.fromFile() URI. Handing
                                            // that file:// URI directly to
                                            // Intent.ACTION_VIEW raises
                                            // FileUriExposedException on
                                            // API 24+ and crashed the app
                                            // on the user's first chip tap.
                                            // Route file:// chips into the
                                            // in-app FilePreviewScreen via
                                            // the host onPreviewAttachment
                                            // callback (same path the user-
                                            // bubble chip uses); leave
                                            // content:// chips on the
                                            // system viewer because we
                                            // don't have a host path for
                                            // those.
                                            val uri = attachment.uri
                                            val asFile = if (uri.scheme == "file") {
                                                uri.path?.let { java.io.File(it) }
                                            } else null
                                            if (asFile != null && asFile.exists()) {
                                                onPreviewAttachment(
                                                    com.openminis.app.ui.sandbox.FileItem(
                                                        file = asFile,
                                                        name = attachment.fileName,
                                                        isDirectory = false,
                                                        isSymlink = false,
                                                        size = asFile.length(),
                                                        modifiedMs = asFile.lastModified(),
                                                    )
                                                )
                                            } else {
                                                val intent = android.content.Intent(
                                                    android.content.Intent.ACTION_VIEW,
                                                ).apply {
                                                    setDataAndType(uri, attachment.mimeType)
                                                    addFlags(
                                                        android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION,
                                                    )
                                                }
                                                try {
                                                    context.startActivity(intent)
                                                } catch (_: android.content.ActivityNotFoundException) {
                                                    android.widget.Toast.makeText(
                                                        context,
                                                        "No app available to open this attachment.",
                                                        android.widget.Toast.LENGTH_SHORT,
                                                    ).show()
                                                }
                                            }
                                        }
                                    },
                                )
                                // [FEAT-261116-08] Anchored to this chip.
                                ComposerMoveChipMenu(composerMove, attachment.id)
                                // TODO(webapp-hidden): WebApp / "Add to Home
                                // Screen" entry point temporarily hidden —
                                // feature not yet validated/complete. Re-enable
                                // by removing `false &&` from the guard below.
                                if (false && isHtmlAttachment) {
                                    com.openminis.app.ui.components.MinisMenu(
                                        expanded = webAppMenuExpanded,
                                        onDismissRequest = { webAppMenuExpanded = false },
                                    ) {
                                        DropdownMenuItem(
                                            text = { Text(stringResource(R.string.webapp_add_to_home)) },
                                            leadingIcon = {
                                                MenuItemIcon(MenuSymbols.AppShortcut)
                                            },
                                            onClick = {
                                                webAppMenuExpanded = false
                                                webAppSheetTarget = attachment
                                            },
                                        )
                                    }
                                }
                                }
                            }
                        }
                        Spacer(modifier = Modifier.height(6.dp))
                    }

                    // While a voice session is active, the TextField is
                    // replaced by a live waveform + partial-transcription
                    // preview (matches iOS `inputFieldOrWaveform`). Recognized
                    // text is already delta-appended into `inputText` by the
                    // mic button's callback, so when recording ends the field
                    // shows the full recognized string automatically.
                    val recSttState by com.openminis.app.speech.SpeechRecognitionManager
                        .state.collectAsState()
                    val recIsRecording = recSttState == com.openminis.app.speech.RecognitionState.RECORDING ||
                        recSttState == com.openminis.app.speech.RecognitionState.STARTING ||
                        recSttState == com.openminis.app.speech.RecognitionState.FINISHING
                    // [T-android-voice-panel] Inline voice mode replaces the text
                    // field with the panel (mirrors iOS inputFieldOrWaveform →
                    // InlineVoiceInputView). The legacy in-composer waveform
                    // branch below only serves captures started OUTSIDE the
                    // panel (none today, kept as a safety net).
                    if (com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive) {
                        // [T-readaloud-volume-bar] The read-aloud volume is no
                        // longer a standing row here: it opens above the TTS
                        // capsule from its speaker (SpeechPlayerCapsule).
                        com.openminis.app.ui.chat.voice.InlineVoiceInputPanel(
                            providerRepository = providerRepository,
                            inputText = inputText,
                            onInputTextChange = { text ->
                                viewModel.setInputText(text)
                                viewModel.updateSlashMenuState(text)
                            },
                            ensureMicPermission = { ensureMicPermissionFlow() },
                            // [T-android-correction-context-wiring] Feed AI
                            // correction the live conversation context. Reads the
                            // FULL message list (not the windowed uiMessages) so
                            // older turns still contribute rare-term grounding;
                            // evaluated lazily at correction time.
                            conversationContextProvider = { screen ->
                                com.openminis.app.speech.correction.VoiceCorrection
                                    .buildConversationContext(context, viewModel.messages.value, screen)
                            },
                            // [T-android-voice-viewport-context] What is on
                            // screen when correction starts (the list renders
                            // with reverseLayout = true).
                            captureScreen = {
                                captureVoiceScreenSnapshot(listState, voiceScreenItems.items, reverseLayout = true)
                            },
                            // [T-android-context-usage-hint] Same generation
                            // stream the composer uses; the panel gives it a
                            // timed slot rather than the composer's
                            // focus-driven lifecycle.
                            contextUsageHint = contextUsageHint,
                            onEditProvider = onEditProviderClick,
                            onPaste = pasteIntoComposer,
                            onToolPreviewYield = { voiceEditNeedsToolRow = it },
                            onSendPull = { px ->
                                val hasText = ComposerSendRules.hasSendable(
                                    viewModel.inputText.value,
                                    viewModel.attachments.value.size,
                                    com.openminis.app.ui.chat.voice.VoiceSendGate.owesText(),
                                )
                                val progress = if (hasText) (px / swipeThresholdPx).coerceIn(0f, 1f) else 0f
                                if (progress >= swipeArmFraction && sendSwipeProgress < swipeArmFraction) {
                                    swipeHaptics.performHapticFeedback(
                                        androidx.compose.ui.hapticfeedback.HapticFeedbackType.LongPress,
                                    )
                                }
                                sendSwipeProgress = progress
                                sendSwipeLocation = composerTouch[0]
                            },
                            onSendPullEnd = {
                                val armed = sendSwipeProgress >= swipeArmFraction
                                sendSwipeProgress = 0f
                                if (armed) performSendOrEnqueue(viewModel.inputText.value)
                            },
                        )
                    } else if (recIsRecording) {
                        val levels by com.openminis.app.speech.SpeechRecognitionManager
                            .audioLevels.collectAsState()
                        val partial by com.openminis.app.speech.SpeechRecognitionManager
                            .recognizedText.collectAsState()
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp, vertical = 8.dp),
                        ) {
                            AudioWaveformView(
                                levels = levels,
                                barColor = Color.Red.copy(alpha = 0.75f),
                                heightDp = 28,
                            )
                            if (partial.isNotBlank()) {
                                Spacer(modifier = Modifier.height(6.dp))
                                Text(
                                    text = partial,
                                    fontSize = 14.sp,
                                    color = ChatColors.secondaryText,
                                    maxLines = 2,
                                )
                            }
                        }
                    } else
                    // Text field (iOS: placeholder "Message Minis", no border)
                    run {
                        val interactionSource = remember { MutableInteractionSource() }
                        // [T-android-composer-placeholder-rotation] Which entry
                        // of the placeholder pool is showing, and whether the
                        // composer has ever been focused in this session.
                        //
                        // rememberSaveable, not remember: a config change
                        // (rotation, dark-mode toggle, font-scale change)
                        // otherwise resets the index to the default AND clears
                        // the first-focus flag, so the next tap would re-run
                        // first-focus logic and the hint the user was reading
                        // would snap back.
                        var placeholderIndex by rememberSaveable {
                            mutableIntStateOf(ComposerPlaceholderRotation.DEFAULT_INDEX)
                        }
                        var composerHasFocusedBefore by rememberSaveable { mutableStateOf(false) }
                        // [T-android-context-usage-hint] Owns whether the
                        // usage line currently holds the placeholder, and the
                        // one protected focus gain. Plain `remember`, not
                        // rememberSaveable: the line is a transient nudge tied
                        // to a reply that just landed, and restoring it after
                        // process death would re-announce a figure from before
                        // the app was killed.
                        val usageLifecycle = remember { ContextUsageHintLifecycle() }
                        // Adopt each new generation. `present` is idempotent
                        // per generation, so recompositions cannot resurrect a
                        // line the user already retired by typing.
                        val activeUsageHint = contextUsageHint
                        LaunchedEffect(activeUsageHint?.generation) {
                            val candidate = activeUsageHint ?: return@LaunchedEffect
                            // Never steal the placeholder while the user has a
                            // draft — the line would be invisible behind their
                            // text and would then "appear" on clearing it.
                            if (inputFieldValue.text.isNotEmpty()) return@LaunchedEffect
                            usageLifecycle.present(candidate)
                        }
                        // Retire on typing. Reads the live field so an IME
                        // commit retires the line on the same frame it lands.
                        LaunchedEffect(inputFieldValue.text.isEmpty()) {
                            usageLifecycle.onTextChanged(inputFieldValue.text)
                        }
                        // TalkBack pins the placeholder — see the picker's
                        // accessibility note. Read live rather than cached so
                        // enabling the screen reader mid-session takes effect.
                        val screenReaderEnabled = rememberScreenReaderEnabled()
                        // [T-port-composer-hint-carousel] The usage line's
                        // context / quota pages take turns every 5 s for 3
                        // rounds, then settle on the context page.
                        val usagePage = rememberHintCarouselPage(
                            usageLifecycle.hint,
                            composerEmpty = inputFieldValue.text.isEmpty(),
                            screenReaderOn = screenReaderEnabled,
                        )
                        // [T-android-context-usage-second-focus] Shared tail of
                        // a "composer visit": rotate the placeholder when the
                        // usage line did not claim this visit for itself.
                        //
                        // Hoisted because there are now TWO triggers (the
                        // focus edge and IME visibility) and they must not
                        // drift apart.
                        val onComposerVisit: (Boolean) -> Unit = { shouldRotate ->
                            if (shouldRotate) {
                                placeholderIndex = ComposerPlaceholderRotation.nextIndex(
                                    current = placeholderIndex,
                                    hasFocusedBefore = composerHasFocusedBefore,
                                    sessionHasMessages = messages.isNotEmpty(),
                                    screenReaderOn = screenReaderEnabled,
                                    randomIndex = { bound -> kotlin.random.Random.nextInt(bound) },
                                    // [T-port-composer-hint-carousel] The usage
                                    // pages of the latest figures are entries too.
                                    poolSize = ComposerPlaceholderPool.size(contextUsageHint),
                                )
                                composerHasFocusedBefore = true
                            }
                        }
                        // [T-android-context-usage-second-focus] Drive the
                        // visit off IME VISIBILITY, not only the `isFocused`
                        // rising edge.
                        //
                        // The back key hides the keyboard without clearing
                        // Compose focus (verified on a Pixel 4a:
                        // `mInputShown=false` with the field still focused),
                        // so after the first visit no second rising edge is
                        // ever produced and the usage line stayed protected
                        // forever. Keyboard visibility is what actually tracks
                        // "the user came back", and it covers every dismissal
                        // route rather than the subset a focus edge sees.
                        //
                        // The focus-edge path above is KEPT, not replaced: with
                        // a hardware keyboard attached the IME never becomes
                        // visible at all, and that path is then the only signal
                        // a visit happened. Both funnel through the same
                        // lifecycle, whose `hasProtectedFirstFocus` flag makes
                        // a doubled trigger harmless — the first call consumes
                        // the protection, the second retires, and the ordering
                        // between them does not matter.
                        val imeVisible = WindowInsets.isImeVisible
                        LaunchedEffect(imeVisible) {
                            if (imeVisible) onComposerVisit(usageLifecycle.onImeShown())
                        }
                        // [FEAT-261105-14] Typed text takes each paragraph's own
                        // direction and aligns to its start (Arabic right,
                        // others left); an empty field follows the app language,
                        // so an ar/fa caret starts on the right.
                        val composerAppRtl = com.openminis.app.i18n.appLanguageIsRtl()
                        val mergedTextStyle = MaterialTheme.typography.bodyMedium.copy(
                            fontSize = 16.5.sp * chatInputFontScale,
                            color = MaterialTheme.colorScheme.onSurface,
                            textDirection = com.openminis.app.i18n.ContentDirection.fieldDirection(composerAppRtl),
                            textAlign = TextAlign.Start,
                        )
                        // [T-android-enter-to-send-broken] Live read of the
                        // "Return key sends" preference. Bound here (not
                        // captured at BasicTextField construction) so a
                        // toggle in Settings reflects on the next IME
                        // commit without recomposing the chat tree.
                        // [T-send-longpress-return-mode] Observable now: the
                        // Send button's long-press chooser flips this pref
                        // while the composer is open, and a plain read would
                        // not recompose — Enter handling and the IME action
                        // (ImeOptions change ⇒ CoreTextField restarts input)
                        // must switch the moment the user picks a row.
                        val sendOnEnter by rememberReturnKeySendsMessage(context)
                        // Shared "Enter pressed → send" body used by BOTH
                        // the hardware-keyboard onKeyEvent path AND the
                        // soft-keyboard KeyboardActions.onSend below.
                        // Pre-fix only the onKeyEvent path existed and
                        // most soft IMEs (Gboard, Sogou, MIUI) never
                        // route an Enter through onKeyEvent under
                        // ImeAction.Default — they just inserted a '\n'
                        // and the preference appeared not to work. We
                        // now flip imeAction to Send when the toggle is
                        // on, so the IME shows the send icon AND fires
                        // onSend; this lambda is the single source of
                        // truth for what "press Enter to send" means.
                        val performEnterSend: () -> Boolean = handler@{
                            // [T-voice-send-waits-for-asr] Same gate as the
                            // button: finish owed voice text first.
                            if (deferSendUntilVoiceFinished()) return@handler true
                            if (inputText.isBlank() && attachments.isEmpty()) return@handler false
                            // Intercept slash commands so "/compact" et al.
                            // run locally instead of being sent as a chat
                            // turn. Mirrors iOS performSend().
                            if (viewModel.tryExecuteInputAsSlashCommand(inputText)) {
                                viewModel.setInputText("")
                                releaseComposerAfterSend()
                                return@handler true
                            }
                            // T160: snapshot → clear state + IME →
                            // sendMessage. Same ordering as the send-
                            // button click; finishComposingText fires
                            // when focus drops so any IME composing
                            // buffer is committed/dropped before the
                            // empty inputText becomes visible.
                            val toSend = inputText
                            lastSendTimeMs = System.currentTimeMillis()
                            viewModel.setInputText("")
                            releaseComposerAfterSend()
                            viewModel.sendMessage(toSend)
                            noteSendForInputModePref()
                            userScrolledAway = false
                            coroutineScope.launch {
                                tracedScrollToItem("SEND-PATH(keyboard-imeAction)/initial", 0, 0)
                                kotlinx.coroutines.delay(100)
                                tracedScrollToItem("SEND-PATH(keyboard-imeAction)/settle", 0, 0)
                            }
                            true
                        }
                        // [FIX-261122-01] (#601) The keyboard is told, when it attaches,
                        // whether the first letter should be a capital; see WithInitialCapsMode.
                        WithInitialCapsMode {
                        BasicTextField(
                            value = inputFieldValue,
                            onValueChange = { tfv ->
                                // T217-2: drop IME residue commits in 300ms post-send window.
                                // finishComposingText (fired by clearFocus on send) makes
                                // voice/Pinyin IMEs replay their pending candidate through
                                // onValueChange after we cleared inputText.
                                val now = System.currentTimeMillis()
                                if (now - lastSendTimeMs < 300L && tfv.text.isNotEmpty()) {
                                    return@BasicTextField
                                }
                                // [T-android-voice-correction] Capability #3:
                                // learn from select-and-replace edits. When the
                                // PREVIOUS value had a non-empty selection and
                                // this change swapped that span for different
                                // text, the user deliberately replaced something
                                // they had already written — the same shape as
                                // fixing a transcript, so the recorder applies
                                // the identical phonetic admission test and
                                // discards anything that reads as a rewrite.
                                //
                                // Silent background capture: consent-gated,
                                // fire-and-forget, no UI. Deliberately NOT
                                // firing on ordinary typing, which is
                                // append-only and carries no correction signal.
                                captureSelectionReplacement(context, inputFieldValue, tfv)
                                // [T-android-enter-to-send-multiline] Root cause:
                                // the composer is a multi-line BasicTextField
                                // (maxLines=6 ⇒ EditorInfo carries
                                // TYPE_TEXT_FLAG_MULTI_LINE, confirmed inputType
                                // 0x28001 in dumpsys input_method). In multi-line
                                // mode soft IMEs (Gboard/LatinIME, Sogou, MIUI)
                                // render Enter as a newline and IGNORE
                                // IME_ACTION_SEND — so KeyboardActions.onSend
                                // never fires and the "Return key sends" pref
                                // looked inert. The IME commits the Enter as a
                                // plain '\n' through onValueChange (not through
                                // onKeyEvent / a KEYCODE_ENTER), so the only
                                // place to catch it for soft keyboards is here.
                                //
                                // Detect a single '\n' freshly inserted into the
                                // text (one Enter keypress) and convert it to a
                                // send. Guarded to a single added newline so a
                                // paste containing newlines is NOT swallowed —
                                // those increase the count by >1 and fall through
                                // to the normal multi-line edit. Hardware-keyboard
                                // Enter / Shift+Enter still go through onKeyEvent
                                // below (Shift+Enter inserts a newline there and
                                // never reaches the send path).
                                if (sendOnEnter && !showMentionMenu) {
                                    val oldText = inputFieldValue.text
                                    val newText = tfv.text
                                    val addedNewline = newText.length == oldText.length + 1 &&
                                        newText.count { it == '\n' } == oldText.count { it == '\n' } + 1
                                    if (addedNewline) {
                                        val caret = tfv.selection.end
                                        // The inserted char sits just before the
                                        // caret; confirm it is the newline so we
                                        // don't misfire on an unrelated 1-char edit
                                        // that happens to keep newline parity.
                                        if (caret in 1..newText.length &&
                                            newText[caret - 1] == '\n'
                                        ) {
                                            performEnterSend()
                                            return@BasicTextField
                                        }
                                    }
                                }
                                // [T-android-paste-placeholder] Fold a large
                                // single-shot insertion into a `[Pasted#N]`
                                // marker before anything else sees it.
                                //
                                // Detected by length jump rather than by
                                // intercepting paste: Compose's BasicTextField
                                // exposes no paste hook, and the alternative
                                // (swapping in an AndroidView/EditText to
                                // override onTextContextMenuItem) would put the
                                // @-mention and slash-command logic below onto a
                                // different text pipeline. A jump test costs
                                // nothing and covers every source — long-press
                                // Paste, hardware Ctrl+V, and IME bulk commit —
                                // because all three surface as one big value
                                // change.
                                //
                                // Placed BEFORE `inputFieldValue = tfv` and the
                                // mention/slash updates on purpose: those must
                                // see the SHORT text. Letting them run on the
                                // raw paste first would make the @-picker scan a
                                // 50 KB string and could pop the slash menu on a
                                // '/' buried in pasted content.
                                // [T-android-paste-oversize] The size split
                                // lives INSIDE the stash lambda rather than
                                // beside this call, because foldLongPasteIfNeeded
                                // is what locates the inserted run — branching
                                // outside would mean re-deriving that prefix/
                                // suffix diff and keeping two copies of it in
                                // step.
                                //
                                // Returning "" for the file case is what removes
                                // the pasted text from the field entirely: the
                                // fold substitutes the marker for the run, so an
                                // empty marker deletes it. That is the intent —
                                // the content is now a chip in the attachment
                                // row, and leaving a stray literal behind would
                                // send it twice.
                                //
                                // If the write fails the text is stashed as an
                                // ordinary placeholder instead, so an unwritable
                                // cache degrades to the old behaviour rather
                                // than losing what the user pasted.
                                val value = foldLongPasteIfNeeded(
                                    old = inputFieldValue,
                                    new = tfv,
                                    stash = stashPaste,
                                )
                                inputFieldValue = value
                                if (inputText != value.text) {
                                    viewModel.setInputText(value.text)
                                    viewModel.updateSlashMenuState(value.text)
                                }
                                // Drive the @ mention picker on every keystroke
                                // and selection change — caret position alone
                                // can flip the active token's filter (e.g. user
                                // moves cursor without typing). VM filters out
                                // the slash-menu-priority case and any
                                // non-mention caret state.
                                viewModel.updateMentionMenuState(
                                    text = value.text,
                                    caret = value.selection.end,
                                )
                            },
                            modifier = Modifier
                                // [FEAT-261116-08] "Move to..." in the input's
                                // long-press menu, after the system's items.
                                .composerMoveMenuItem(composerMove)
                                .fillMaxWidth()
                                .heightIn(min = 25.dp)
                                .focusRequester(inputFocusRequester)
                                .onFocusChanged {
                                    // [T-android-composer-placeholder-rotation]
                                    // Advance the placeholder on the focus-GAIN
                                    // edge only. Guarding on the previous value
                                    // matters: onFocusChanged also fires on
                                    // focus loss and on recompositions that
                                    // re-report the same state, and rotating on
                                    // those would swap the hint while the user
                                    // is typing or dismissing the keyboard.
                                    if (it.isFocused && !inputFocused) {
                                        // [T-android-context-usage-hint] The
                                        // usage line gets the first focus.
                                        // After a reply the keyboard may
                                        // auto-raise (a Minis setting), and
                                        // that focus must not swap away a
                                        // figure the user has not read yet;
                                        // the user's own first tap is
                                        // indistinguishable from it and gets
                                        // the same grace. The SECOND focus
                                        // retires the line and hands the label
                                        // back to the rotation below.
                                        onComposerVisit(usageLifecycle.onFocusGained())
                                    }
                                    inputFocused = it.isFocused
                                }
                                .onKeyEvent { event ->
                                    // T-at-filepicker-keyboard: while the @-mention
                                    // menu is open, hardware Up/Down navigates the
                                    // list and Return commits the highlighted entry.
                                    // Falls through to the normal Return-send path
                                    // when there are no mention candidates so the
                                    // user isn't stuck if the menu is empty.
                                    // [T-android-slash-tab-complete] Tab fills in
                                    // the highlighted slash command — the shell
                                    // convention, and the reason a user types
                                    // "/andr" then reaches for Tab rather than
                                    // the mouse.
                                    //
                                    // The slash menu has no selection cursor
                                    // (unlike the mention menu, which tracks one
                                    // for its arrow keys), so "highlighted" is
                                    // the first row — the same one the list is
                                    // already scrolled to and the one the user
                                    // is looking at.
                                    //
                                    // Claimed BEFORE the mention block and the
                                    // Enter handling below so Tab never falls
                                    // through to focus traversal, which would
                                    // move focus out of the composer and leave
                                    // the menu open behind it.
                                    if (showSlashMenu &&
                                        event.type == KeyEventType.KeyDown &&
                                        event.key == Key.Tab
                                    ) {
                                        val first = filteredSlashCommands.firstOrNull()
                                        if (first != null) {
                                            val newText = viewModel.executeSlashCommand(first, inputText)
                                            viewModel.setInputText(newText)
                                            // Caret to the end: executeSlashCommand
                                            // leaves "/<name> " for a Skill, and the
                                            // point of completing is to keep typing
                                            // arguments right after it.
                                            inputFieldValue = androidx.compose.ui.text.input.TextFieldValue(
                                                text = newText,
                                                selection = androidx.compose.ui.text.TextRange(newText.length),
                                            )
                                            return@onKeyEvent true
                                        }
                                    }
                                    if (showMentionMenu && event.type == KeyEventType.KeyDown) {
                                        when (event.key) {
                                            Key.DirectionUp -> {
                                                viewModel.mentionMenuUp()
                                                return@onKeyEvent true
                                            }
                                            Key.DirectionDown -> {
                                                viewModel.mentionMenuDown()
                                                return@onKeyEvent true
                                            }
                                            // [T-android-slash-tab-complete] Tab
                                            // completes here too, so the two
                                            // menus answer the same key the same
                                            // way. This one HAS a selection
                                            // cursor, so Tab takes the selected
                                            // row rather than the first.
                                            Key.Enter, Key.Tab -> {
                                                val result = viewModel.executeSelectedMention(
                                                    currentText = inputFieldValue.text,
                                                    currentCaret = inputFieldValue.selection.end,
                                                )
                                                if (result != null) {
                                                    val (newText, newCaret) = result
                                                    viewModel.setInputText(newText)
                                                    inputFieldValue = androidx.compose.ui.text.input.TextFieldValue(
                                                        text = newText,
                                                        selection = androidx.compose.ui.text.TextRange(newCaret),
                                                    )
                                                    return@onKeyEvent true
                                                }
                                                // Menu open but no candidates → fall
                                                // through to Return-send / newline.
                                                //
                                                // [T-android-slash-tab-complete]
                                                // ...but only for Enter. Tab must
                                                // still be swallowed: falling
                                                // through would hand it to the
                                                // Enter handling below and SEND
                                                // the message, which is not
                                                // remotely what Tab means.
                                                if (event.key == Key.Tab) return@onKeyEvent true
                                            }
                                            Key.Escape -> {
                                                viewModel.dismissMentionMenu()
                                                return@onKeyEvent true
                                            }
                                            else -> Unit
                                        }
                                    }
                                    // Return-key behavior is user-configurable
                                    // (Appearance → Return Key, default Newline =
                                    // iOS shipping default). Shift+Enter always
                                    // inserts a newline regardless of the setting,
                                    // mirroring iOS hardware-keyboard semantics.
                                    // [T-android-enter-to-send-broken] Hardware-
                                    // keyboard path. Soft IME route goes through
                                    // KeyboardActions.onSend below.
                                    // [FIX-261123-02] Modifiers follow the
                                    // setting like Windows: in Newline mode
                                    // Ctrl/Meta+Enter sends, in Send mode it
                                    // inserts a newline (ComposerReturnKey.kt).
                                    if (event.type != KeyEventType.KeyDown ||
                                        (event.key != Key.Enter && event.key != Key.NumPadEnter)
                                    ) return@onKeyEvent false
                                    when (composerReturnAction(
                                        sendsOnReturn = sendOnEnter,
                                        shift = event.isShiftPressed,
                                        ctrl = event.isCtrlPressed,
                                        meta = event.isMetaPressed,
                                        alt = event.isAltPressed,
                                        composing = inputFieldValue.composition != null,
                                    )) {
                                        ComposerReturnAction.SEND -> performEnterSend()
                                        // Newline mode, Enter / Shift / Alt: the
                                        // field's own newline, as before.
                                        ComposerReturnAction.NEWLINE -> if (!sendOnEnter &&
                                            !event.isCtrlPressed && !event.isMetaPressed
                                        ) {
                                            false
                                        } else {
                                            // Inserted here so the Send-mode
                                            // single-'\n' detector in
                                            // onValueChange does not turn it
                                            // into a send.
                                            val next = inputFieldValue.withInsertedNewline()
                                            inputFieldValue = next
                                            viewModel.setInputText(next.text)
                                            true
                                        }
                                        ComposerReturnAction.PASS_THROUGH -> false
                                    }
                                },
                            textStyle = mergedTextStyle,
                            cursorBrush = androidx.compose.ui.graphics.SolidColor(MaterialTheme.colorScheme.primary),
                            maxLines = 6,
                            // [T-android-enter-to-send-broken] When the
                            // user has Return-Key=Send turned on, ask the
                            // IME for the Send action so it (a) shows the
                            // send glyph instead of "Enter" and (b)
                            // actually invokes KeyboardActions.onSend
                            // instead of silently inserting '\n'. With
                            // Default, Gboard / Sogou / MIUI etc. never
                            // routed Enter through onKeyEvent so the
                            // preference appeared inert.
                            // [FIX-261122-01] (OpenMinis/OpenMinis#601) Ask
                            // the keyboard to capitalise the first letter
                            // of a sentence, as every other chat app's
                            // message field does. Compose's default is
                            // None, and this field never set it, so no
                            // keyboard (Gboard, Samsung, ...) capitalised
                            // anything here. Sentences only shifts a
                            // letter typed at the start of the text or
                            // after ". " / "? " / "! "; a draft that
                            // starts with "/" or "@" is not touched.
                            keyboardOptions = KeyboardOptions(
                                capitalization = KeyboardCapitalization.Sentences,
                                imeAction = if (sendOnEnter) ImeAction.Send else ImeAction.Default,
                            ),
                            keyboardActions = KeyboardActions(
                                onSend = { performEnterSend() },
                            ),
                            interactionSource = interactionSource,
                            decorationBox = { innerTextField ->
                                OutlinedTextFieldDefaults.DecorationBox(
                                    value = inputText,
                                    innerTextField = innerTextField,
                                    enabled = true,
                                    singleLine = false,
                                    visualTransformation = androidx.compose.ui.text.input.VisualTransformation.None,
                                    interactionSource = interactionSource,
                                    placeholder = {
                                        // [T-android-placeholder-single-line, port iOS 19e1d61f]
                                        // Single-line composer placeholder. The
                                        // parenthetical "(@ to mention files)"
                                        // is folded into the same line as
                                        // "Message <SoulName>" at the same font
                                        // size and color — iOS collapsed the
                                        // two-line variant (#421/#425/#426) into
                                        // a single hint because users read the
                                        // smaller hint row as a separate UI
                                        // element rather than placeholder text.
                                        // SoulStore.cachedMetadata stays the
                                        // source for the Soul-customized name
                                        // so renames in Soul Settings reflect
                                        // here live.
                                        val soulName by com.openminis.app.agent.SoulStore
                                            .cachedMetadata.collectAsState()
                                        // [T-android-composer-placeholder-rotation]
                                        // Crossfade between hints. Reduce-motion
                                        // (animator scale 0) skips the fade and
                                        // swaps instantly — matching the iOS
                                        // Reduce Motion branch.
                                        val fadeMs = if (animationsDisabled(context)) 0 else 220
                                        // [T-android-context-usage-hint] While
                                        // the usage line owns the label it
                                        // replaces the rotation entry. Keyed
                                        // on the generation (negated so it can
                                        // never collide with a pool index), so
                                        // the crossfade also animates the
                                        // hand-back when the line retires.
                                        val shownHint = usageLifecycle.hint
                                        // [T-port-composer-hint-carousel] One
                                        // key per (generation, page), so each
                                        // page turn cross-fades. Usage entries
                                        // of the focus rotation draw the same
                                        // way, from the latest figures.
                                        // [FEAT-261105-14] Under ar/fa the placeholder sits on
                                        // the right, where the caret of the empty field is.
                                        Crossfade(
                                            targetState = shownHint?.let { -1 - (it.generation * 2 + usagePage) }
                                                ?: placeholderIndex,
                                            animationSpec = tween(durationMillis = fadeMs),
                                            label = "composerPlaceholder",
                                            modifier = if (composerAppRtl) Modifier.fillMaxWidth() else Modifier,
                                        ) { key ->
                                            Box(
                                                modifier = if (composerAppRtl) Modifier.fillMaxWidth() else Modifier,
                                                contentAlignment = if (composerAppRtl) Alignment.TopEnd else Alignment.TopStart,
                                            ) {
                                            val poolPage = ComposerPlaceholderPool.usagePage(key, contextUsageHint)
                                            if (key < 0 && shownHint != null) {
                                                UsageHintPageText(
                                                    hint = shownHint,
                                                    page = shownHint.pages().getOrElse((-1 - key) % 2) { UsageHintPage.CONTEXT },
                                                    fontSize = 16.5.sp * chatInputFontScale,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.25f),
                                                )
                                            } else if (poolPage != null && contextUsageHint != null) {
                                                UsageHintPageText(
                                                    hint = contextUsageHint!!,
                                                    page = poolPage,
                                                    fontSize = 16.5.sp * chatInputFontScale,
                                                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.25f),
                                                )
                                            } else {
                                                Text(
                                                    composerPlaceholderText(
                                                        ComposerPlaceholderPool.textIndex(key),
                                                        soulName.name,
                                                    ),
                                                    color = MaterialTheme.colorScheme.onSurface
                                                        .copy(alpha = 0.25f),
                                                    fontSize = 16.5.sp * chatInputFontScale,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            }
                                        }
                                    },
                                    colors = OutlinedTextFieldDefaults.colors(
                                        focusedBorderColor = Color.Transparent,
                                        unfocusedBorderColor = Color.Transparent,
                                        focusedContainerColor = Color.Transparent,
                                        unfocusedContainerColor = Color.Transparent,
                                    ),
                                    // T7: vertical 10dp → 7dp (≈ −15%) to slim the
                                    // chat composer. Settings TextFields keep
                                    // Material3 default padding — those are
                                    // 1-shot config inputs, not the daily-
                                    // friction surface the user wants tightened.
                                    // T185: 12dp horizontal lines the
                                    // typed text up with the +/slash and
                                    // mic/send icon-button row below
                                    // (Modifier.padding(horizontal = 12.dp)
                                    // there) and the attachment chip row
                                    // (also 12dp). 16dp left an unaligned
                                    // jog where the text started further
                                    // right than every other composer
                                    // element.
                                    contentPadding = PaddingValues(
                                        horizontal = 12.dp,
                                        vertical = 7.dp,
                                    ),
                                )
                            },
                        )
                        }
                    }

                    // Button row below text field (iOS layout: + / ... mic send)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            // T185: 12dp horizontal lines the +/slash and
                            // mic/send icon-button column up with the
                            // attachment row + textfield + Move-to popup.
                            .padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        // Left: + button (iOS: 34×34 circle, secondary bg)
                        Box {
                            InputCircleButton(
                                onClick = { showAttachMenu = true },
                            ) {
                                Icon(
                                    Icons.Default.Add,
                                    contentDescription = "Attach",
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                            MinisMenu(
                                expanded = showAttachMenu,
                                onDismissRequest = { showAttachMenu = false },
                            ) {
                                // iOS parity: Take Photo / Choose Photos & Videos / Add File
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_attach_take_photo)) },
                                    leadingIcon = { MenuItemIcon(MenuSymbols.CameraAlt) },
                                    onClick = {
                                        showAttachMenu = false
                                        val granted = ContextCompat.checkSelfPermission(
                                            context,
                                            android.Manifest.permission.CAMERA,
                                        ) == PackageManager.PERMISSION_GRANTED
                                        if (granted) {
                                            launchCamera()
                                        } else {
                                            cameraPermissionLauncher.launch(android.Manifest.permission.CAMERA)
                                        }
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_attach_choose_photos_videos)) },
                                    leadingIcon = { MenuItemIcon(MenuSymbols.PhotoLibrary) },
                                    onClick = {
                                        showAttachMenu = false
                                        mediaPickerLauncher.safeLaunchPicker(
                                            androidx.activity.result.PickVisualMediaRequest(
                                                ActivityResultContracts.PickVisualMedia.ImageAndVideo,
                                            ),
                                            context,
                                            "ChatScreen",
                                        )
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.chat_attach_add_file)) },
                                    leadingIcon = { MenuItemIcon(MenuSymbols.Description) },
                                    onClick = {
                                        showAttachMenu = false
                                        // OpenMultipleDocuments takes a mime-
                                        // type array; "*/*" stays the wildcard.
                                        filePickerLauncher.safeLaunchPicker(arrayOf("*/*"), context, "ChatScreen")
                                    },
                                )
                            }
                        }

                        Spacer(modifier = Modifier.width(8.dp))

                        // Left: "/" slash command button (iOS: italic /, bold)
                        InputCircleButton(onClick = {
                            if (viewModel.showSlashMenu.value) {
                                viewModel.setInputText(viewModel.dismissSlashMenu(inputText))
                            } else {
                                viewModel.setInputText(viewModel.showSlashMenuOverInput(inputText))
                            }
                        }) {
                            Text(
                                "/",
                                fontSize = 20.sp,
                                fontWeight = FontWeight.Bold,
                                fontStyle = FontStyle.Italic,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }

                        // T187: Exit Edit Mode pill, only while editingMessageId
                        // is non-null. Tap clears the edit flag + composer text
                        // without truncating history. iOS parity:
                        // AIChatView.swift L1586 editExitButton.
                        val editingId by viewModel.editingMessageId.collectAsState()
                        if (editingId != null) {
                            Spacer(modifier = Modifier.width(8.dp))
                            Surface(
                                shape = RoundedCornerShape(16.dp),
                                color = ChatColors.inputBg,
                                modifier = Modifier.clickable {
                                    viewModel.cancelEdit()
                                    viewModel.setInputText("")
                                },
                            ) {
                                Text(
                                    text = stringResource(R.string.chat_edit_exit_button),
                                    style = MaterialTheme.typography.labelMedium,
                                    color = ChatColors.secondaryText,
                                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                                )
                            }
                        }

                        Spacer(modifier = Modifier.weight(1f))

                        // Right: Mic button — only renders when a speech engine
                        // is actually available on this device (handles the
                        // AOSP / HarmonyOS / GMS-free case).
                        val sttAvailable by com.openminis.app.speech.SpeechRecognitionManager
                            .isAvailable.collectAsState()
                        val sttState by com.openminis.app.speech.SpeechRecognitionManager
                            .state.collectAsState()
                        val sttLocale by com.openminis.app.speech.SpeechRecognitionManager
                            .locale.collectAsState()
                        var showLangSheet by remember { mutableStateOf(false) }
                        // While recording, a tappable 2-letter language pill
                        // appears to the left of the mic button. Outside a
                        // session the mic button's own badge stays hidden and
                        // the pill is not rendered — matches iOS.
                        if (sttAvailable && !com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive &&
                            (sttState == com.openminis.app.speech.RecognitionState.RECORDING ||
                                sttState == com.openminis.app.speech.RecognitionState.STARTING)
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(38.dp)
                                    .background(ChatColors.inputIconBg, CircleShape)
                                    .border(0.5.dp, ChatColors.inputIconBorder, CircleShape)
                                    .clip(CircleShape)
                                    .clickable { showLangSheet = true },
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = sttLocale.language.uppercase().take(2),
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.Bold,
                                    color = ChatColors.primaryText,
                                )
                            }
                            Spacer(modifier = Modifier.width(6.dp))
                        }
                        if (showLangSheet) {
                            SpeechLanguagePickerSheet(onDismiss = { showLangSheet = false })
                        }
                        // Extracted so the app-icon "voice chat" quick action
                        // (DeepLinkCoordinator.ChatAction.START_VOICE) can
                        // fire the same flow on first compose without
                        // duplicating the 3-stage permission dance.
                        val triggerVoiceInput: () -> Unit = lambda@{
                            // [T-android-voice-panel] The mic button now toggles
                            // the INLINE VOICE PANEL (mirrors iOS MicButton →
                            // voiceInputActive). Capture start/stop lives inside
                            // the panel; this button only enters/exits the mode.
                            if (com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive) {
                                // Exit voice → keyboard. Keep the transcript: the
                                // composer mirrors it (iOS keyboard-text-carry).
                                if (com.openminis.app.speech.SpeechRecognitionManager.state.value !=
                                    com.openminis.app.speech.RecognitionState.IDLE
                                ) {
                                    com.openminis.app.speech.SpeechRecognitionManager.stopRecording()
                                }
                                com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive = false
                                ComposerInputModePrefs.save(context, voice = false)
                                voiceUsedSinceClear = false
                            } else {
                                // [T-android-voice-entry-always-available]
                                // Entering voice mode is an explicit retry — give
                                // every engine a fresh start so a past transient
                                // failure (mic was busy, permission since granted,
                                // provider since configured) doesn't keep the
                                // feature dead for the rest of the process.
                                com.openminis.app.speech.SpeechRecognitionManager
                                    .clearDegradationAndRefresh()
                                voiceUsedSinceClear = true
                                com.openminis.app.ui.chat.voice.VoiceModePrefs.enteredFromText = true
                                com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive = true
                            }
                        }

                        // App-icon quick action: when the user launched via
                        // `minis://action/voice_chat`, auto-fire the mic on
                        // first compose. Consumed exactly once so re-entering
                        // the chat later does NOT re-trigger.
                        //
                        // [T-android-voice-entry-always-available] Gated on the
                        // STRUCTURAL check, not the sttAvailable runtime probe.
                        // The probe is false on ROMs without a system speech
                        // service (ColorOS et al.), which made this shortcut a
                        // silent no-op there — while the mic button itself had
                        // already moved to hasMicrophoneHardware. Entering the
                        // panel without a live engine is fine: the panel owns
                        // the "no engine → here's how to configure one" story.
                        LaunchedEffect(Unit) {
                            if (!com.openminis.app.speech.SpeechRecognitionManager
                                    .hasMicrophoneHardware
                            ) {
                                return@LaunchedEffect
                            }
                            val pending = com.openminis.app.deeplink.DeepLinkCoordinator
                                .pendingChatAction.value
                            if (pending == com.openminis.app.deeplink.DeepLinkCoordinator
                                    .ChatAction.START_VOICE
                            ) {
                                com.openminis.app.deeplink.DeepLinkCoordinator
                                    .consumePendingChatAction()
                                triggerVoiceInput()
                            }
                        }

                        // [T-android-remove-auto-enter-voice] Auto-enter-voice on
                        // cold launch / new chat removed (was ec95451a). The
                        // composer now always starts in text mode; voice is only
                        // entered when the user taps the mic button below.
                        // [T-android-voice-panel] "Read replies" TTS toggle —
                        // shown only while the voice panel is active (mirrors
                        // iOS readAloudToolbarToggle, 2-state on Android).
                        // [T-android-edit-readreplies-hide] Hidden while message
                        // edit mode is active: the Exit-Edit pill lives in the
                        // same bottom row, and both capsules plus their spacers
                        // overflow the constrained width and render overlapped
                        // (iOS af9f3d3e parity).
                        if (com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive && editingId == null) {
                            // [T-android-tts-capsule] Source of truth is the
                            // GLOBAL VoiceOutputState (same "readReplies" pref
                            // key as before), shared with the floating
                            // speech-player capsule — so the pill reflects the
                            // capsule's mute/close actions too. Mirrors iOS
                            // readAloudToolbarToggle's three states:
                            //   active → muted → off → active …
                            LaunchedEffect(Unit) {
                                com.openminis.app.speech.VoiceOutputState.init(context)
                            }
                            val ttsEnabled by com.openminis.app.speech.VoiceOutputState
                                .isEnabled.collectAsState()
                            val ttsMuted by com.openminis.app.speech.VoiceOutputState
                                .isMuted.collectAsState()
                            val readReplies = ttsEnabled && !ttsMuted
                            // [FIX-261104-15] The pill only switches "Read
                            // replies"; the reading itself runs in the view
                            // model (startReplyReadAloud), so it works with
                            // the panel closed and is not shut down when the
                            // panel goes away.
                            // [T-android-read-replies-pill-metrics] Sizing mirrors
                            // iOS readAloudToolbarToggle: 10/6 padding around a
                            // 5pt-spaced icon+label, on a capsule that HUGS its
                            // content (iOS pins it with .fixedSize()).
                            //
                            // Two Compose-specific corrections are needed to land
                            // on the same result:
                            //  • wrapContentWidth() + centered arrangement — this
                            //    pill sits between weight(1f) spacers, so without
                            //    hugging it absorbs slack and the un-arranged Row
                            //    packed icon+text against the start edge, which is
                            //    what read as "not horizontally centered".
                            //  • the label's line height is pinned to the font size
                            //    and its font padding disabled. Compose Text
                            //    otherwise reserves the font's full ascent/descent
                            //    leading on top of the 6dp padding, making the pill
                            //    visibly taller than iOS's for the same numbers.
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.Center,
                                modifier = Modifier
                                    .wrapContentWidth()
                                    .clip(RoundedCornerShape(50))
                                    .background(
                                        if (ttsEnabled) MaterialTheme.colorScheme.primary.copy(alpha = 0.15f)
                                        else ChatColors.secondaryText.copy(alpha = 0.10f),
                                    )
                                    .clickable {
                                        // iOS tap-cycle (readAloudToolbarToggle):
                                        // active → mute (capsule stays visible);
                                        // muted → fully off (capsule hides);
                                        // off → on, un-muted.
                                        val s = com.openminis.app.speech.VoiceOutputState
                                        when {
                                            ttsEnabled && !ttsMuted -> s.setMuted(true)
                                            ttsEnabled && ttsMuted -> s.setEnabled(false)
                                            else -> { s.setMuted(false); s.setEnabled(true) }
                                        }
                                    }
                                    .padding(horizontal = 10.dp, vertical = 6.dp),
                            ) {
                                Icon(
                                    if (readReplies) Icons.AutoMirrored.Filled.VolumeUp else Icons.AutoMirrored.Filled.VolumeOff,
                                    contentDescription = null,
                                    modifier = Modifier.size(14.dp),
                                    tint = if (ttsEnabled) MaterialTheme.colorScheme.primary else ChatColors.secondaryText,
                                )
                                Spacer(modifier = Modifier.width(5.dp))
                                Text(
                                    stringResource(R.string.voice_panel_read_replies),
                                    // Metrics live IN the style, not as separate
                                    // Text parameters: passing `style =` replaces
                                    // the merged style, so a lineHeight given
                                    // alongside it can be lost.
                                    //
                                    // includeFontPadding=false drops the font's
                                    // ascent/descent slack that Compose otherwise
                                    // adds on top of the 6dp padding — that slack
                                    // was what made the pill overshoot its
                                    // siblings. lineHeight is pinned to 1.25× the
                                    // font size (a normal text leading) and
                                    // centered, so the label occupies a
                                    // predictable box and the 6dp padding reads
                                    // evenly above and below.
                                    style = LocalTextStyle.current.copy(
                                        fontSize = 13.sp,
                                        lineHeight = 16.25.sp,
                                        platformStyle = PlatformTextStyle(includeFontPadding = false),
                                        lineHeightStyle = LineHeightStyle(
                                            alignment = LineHeightStyle.Alignment.Center,
                                            trim = LineHeightStyle.Trim.None,
                                        ),
                                    ),
                                    color = if (ttsEnabled) MaterialTheme.colorScheme.primary else ChatColors.secondaryText,
                                )
                            }
                            // [T-android-read-replies-pill-metrics] Balancing
                            // spacer. There is a weight(1f) spacer BEFORE the
                            // pill but the trailing side only had a fixed 8dp,
                            // so all the row's slack collected on the left and
                            // pushed the pill right of the bar's centre (measured
                            // +59px on a 1080px screen). Matching weights on both
                            // sides centre it between the leading (+, /) and
                            // trailing (keyboard, mic/send) button groups.
                            Spacer(modifier = Modifier.weight(1f))
                        }

                        // [T-android-voice-entry-always-available] The voice /
                        // keyboard toggle is ALWAYS shown. It used to be gated on
                        // `sttAvailable`, a runtime probe — so when the active
                        // engine degraded mid-session the button disappeared while
                        // `isVoiceActive` stayed true, leaving the user inside the
                        // voice panel with no way back to the keyboard (the toggle
                        // IS this button). Gating an escape hatch on the health of
                        // the thing you're escaping from is the bug.
                        //
                        // Existence now depends only on a structural fact —
                        // microphone hardware. "No speech service", "engine
                        // degraded" and "no ASR provider configured" are all
                        // RECOVERABLE states, explained inside the panel with a
                        // link to the relevant settings rather than by silently
                        // removing the control.
                        if (com.openminis.app.speech.SpeechRecognitionManager.hasMicrophoneHardware) {
                            MicButton(
                                isRecording = !com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive &&
                                    (sttState == com.openminis.app.speech.RecognitionState.RECORDING ||
                                        sttState == com.openminis.app.speech.RecognitionState.STARTING),
                                localeBadge = null,
                                onClick = { triggerVoiceInput() },
                                onLongClick = { showLangSheet = true },
                                isVoiceActive = com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive,
                            )
                        }

                        Spacer(modifier = Modifier.width(8.dp))

                        // Right: 3-state Send / Enqueue / Stop button (mirrors iOS sendButton).
                        //   • streaming + hasText  → SEND (routes through viewModel.sendMessage,
                        //     which dispatches to enqueuePrompt since _isStreaming is true).
                        //     Visual feedback for the queued prompt comes from the dashed
                        //     bubble that ChatViewModel.enqueuePrompt appends to the message
                        //     list — no extra button badge needed (matches iOS).
                        //   • streaming + !hasText → STOP (cancel current run).
                        //   • !streaming           → SEND (full color when hasText, dimmed
                        //     when empty; same as before).
                        // T180: an attachments-only send (no caption) is a
                        // valid message — mirrors iOS where !attachments.isEmpty
                        // satisfies the composer's send guard. Without this an
                        // image-only "look at this" send is impossible.
                        // [T-voice-send-waits-for-asr] Voice mode has captured
                        // speech that is not text yet. Send must be tappable
                        // then — tapping it is how the user says "I'm done" —
                        // even though the composer may still be empty; the tap
                        // finishes recognition and then sends or enqueues.
                        val voiceOwesText = com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive &&
                            (sttState != com.openminis.app.speech.RecognitionState.IDLE ||
                                com.openminis.app.ui.chat.voice.VoiceSendGate.isFinishingForSend)
                        val hasContent = ComposerSendRules.hasSendable(inputText, attachments.size, voiceOwesText)
                        // [T-android-showstop-subagent] "Is this conversation
                        // working" is not "is this VM streaming". Once the
                        // parent delegates, it stops streaming and waits for the
                        // callback — sub agents are burning tokens, the cards
                        // are visibly spinning, and the Stop button vanished,
                        // leaving no way to halt any of it. Same blind spot A6
                        // fixed in the sidebar (d94cfdf57); this is the composer
                        // half, reusing the primitive that commit added.
                        //
                        // The StateFlow, not hasAgentWork(): a synchronous read
                        // inside composition would not recompose when the work
                        // starts or ends, so the button would appear late and
                        // linger after everything stopped.
                        //
                        // [FIX-261124-06] The list spinner's set: own loop, sub
                        // agents, or a scheduled fire being run. A chat only
                        // waiting for its scheduled task shows no Stop (as on
                        // Windows); its task is paused or cancelled from the
                        // scheduled-task card at the top of the chat.
                        val spinningSessions by com.openminis.app.service.SessionActivityTracker
                            .spinningSessions.collectAsState()
                        val sessionBusy = isStreaming ||
                            viewModel.currentSessionId in spinningSessions
                        val showStop = sessionBusy && !hasContent
                        if (showStop) {
                            // [T-scheduled-active-session-android] Stop also turns
                            // off this chat's scheduled tasks; ask first when
                            // there is one to lose, as iOS does
                            // ([T-scheduled-stop-confirm]). A plain "stop the
                            // reply" stays immediate.
                            // [T-stop-choice] Replaces that warning: with sub
                            // agents or scheduled tasks to lose, ask what to stop.
                            var stopChoice by remember { mutableStateOf<StopSummary?>(null) }
                            var stopChoiceTurn by remember { mutableStateOf<Long?>(null) }
                            // [T-stop-confirm] "Stop this task?" - the turn it
                            // was opened for, so its Stop never ends the next.
                            var confirmStop by remember { mutableStateOf(false) }
                            var confirmStopTurn by remember { mutableStateOf<Long?>(null) }
                            // [FIX-261108-12] The whole-wait set, as the
                            // processing set above reads it.
                            val scheduledOnly = !isStreaming &&
                                viewModel.currentSessionId in
                                com.openminis.app.service.SessionActivityTracker.waitingSessions.collectAsState().value
                            // [T-stop-mode-longpress] Tap stops (or asks first);
                            // long-press picks Stop Immediately / Confirm Before
                            // Stopping, like the Send button's Return-key chooser.
                            ComposerStopButton(
                                lockedUntil = viewModel.stopTapLockedUntil.collectAsState().value,
                                contentDescription = if (scheduledOnly) {
                                    stringResource(R.string.chat_stop_scheduled_tasks)
                                } else {
                                    "Stop"
                                },
                                onStop = {
                                    // [T-stop-confirm] Read at tap time so a
                                    // change in Settings applies at once.
                                    val confirmEnabled = com.openminis.app.ui.settings.getAppearancePrefs(context)
                                        .getBoolean(StopConfirmPolicy.SETTINGS_KEY, StopConfirmPolicy.DEFAULT_ENABLED)
                                    val summary = viewModel.stopSummary()
                                    when (StopConfirmPolicy.onTap(summary.hasBackground, confirmEnabled)) {
                                        StopConfirmPolicy.TapAction.CHOOSE_SCOPE -> {
                                            stopChoiceTurn = viewModel.liveTurnToken()
                                            stopChoice = summary
                                        }
                                        StopConfirmPolicy.TapAction.CONFIRM_STOP -> {
                                            confirmStopTurn = viewModel.liveTurnToken()
                                            confirmStop = true
                                        }
                                        StopConfirmPolicy.TapAction.STOP_NOW -> viewModel.stopByUser()
                                    }
                                },
                            )
                            if (confirmStop) {
                                MinisAlertDialog(
                                    onDismissRequest = { confirmStop = false },
                                    title = stringResource(R.string.chat_stop_confirm_title),
                                    text = stringResource(R.string.chat_stop_confirm_message),
                                    confirmText = stringResource(R.string.chat_stop_confirm_stop),
                                    dismissText = stringResource(R.string.chat_stop_confirm_keep_running),
                                    isDestructive = true,
                                    onConfirm = {
                                        confirmStop = false
                                        // The turn may have ended while the dialog
                                        // was up (and a queued prompt started).
                                        if (StopConfirmPolicy.confirmStillApplies(confirmStopTurn, viewModel.liveTurnToken(), sessionBusy)) {
                                            viewModel.stopByUser()
                                        } else {
                                            com.openminis.app.logging.AppLogger.info(
                                                "ChatScreen", "[StopConfirm] Stop tapped after the task ended; ignored",
                                            )
                                        }
                                    },
                                )
                            }
                            stopChoice?.let { summary ->
                                StopChoiceDialog(
                                    summary = summary,
                                    // Only this chat's own turn has a current
                                    // tool; with background work alone the
                                    // choice is Stop All or keep running.
                                    canStopToolOnly = stopChoiceTurn != null,
                                    onDismiss = { stopChoice = null },
                                    onToolOnly = {
                                        stopChoice = null
                                        // Never the next turn's tools.
                                        if (StopConfirmPolicy.confirmStillApplies(stopChoiceTurn, viewModel.liveTurnToken(), sessionBusy)) {
                                            viewModel.stopCurrentToolOnly()
                                        } else {
                                            com.openminis.app.logging.AppLogger.info(
                                                "ChatScreen", "[StopChoice] Stop Current Tool Only tapped after the turn ended; ignored",
                                            )
                                        }
                                    },
                                    onStopAll = {
                                        stopChoice = null
                                        // Everything this chat runs, whichever
                                        // turn is live now.
                                        viewModel.stopByUser()
                                    },
                                )
                            }
                        } else {
                            // Streaming with content → Send-into-queue; Idle with content → Send.
                            // Idle without text or attachments → disabled.
                            val canActivate = hasContent
                            // [T-send-longpress-return-mode] Extracted to
                            // ComposerSendButton so long-press can open the
                            // Return-key chooser — including on the grey
                            // button, which the old clickable(enabled=false)
                            // made gesture-dead. Tap semantics are unchanged:
                            // only sends when canActivate.
                            ComposerSendButton(
                                canActivate = canActivate,
                                busy = com.openminis.app.ui.chat.voice.VoiceModePrefs.isVoiceActive &&
                                    com.openminis.app.ui.chat.voice.VoiceSendGate.isFinishingForSend,
                                onSend = {
                                    // T-drag-send-queue: route through the
                                    // shared send-or-enqueue handler. Same
                                    // semantics as before: slash short-
                                    // circuit, snapshot text, clear input
                                    // + focus, then sendMessage (which
                                    // routes to enqueuePrompt when
                                    // _isStreaming is true), then re-pin
                                    // the list to index 0 with a 100ms
                                    // re-pin to catch the late-mounting
                                    // "thinking" indicator.
                                    performSendOrEnqueue(inputText)
                                },
                            )
                        }
                    }
                }
                // [T-in-chat-search] The search bar, in the composer's place,
                // over the hidden card (same Box, so the same height slot).
                if (chatSearch.isActive) {
                    com.openminis.app.ui.chat.search.ChatSearchBar(
                        controller = chatSearch,
                        modifier = Modifier.align(Alignment.BottomCenter),
                    )
                }
            }
                // --- Swipe-to-send floating hint (extracted helper) ---
                SwipeToSendHint(
                    progress = sendSwipeProgress,
                    armFraction = swipeArmFraction,
                    location = sendSwipeLocation,
                    hoverAbovePx = swipeHapticOffsetPx,
                    arrowHalfPx = swipeArrowHalfPx,
                    // While streaming, sendMessage() routes the prompt
                    // through enqueuePrompt() instead — surface that in
                    // the hint so the user knows the gesture still works
                    // mid-stream (mirrors the send-button's send/enqueue
                    // toggle, since on Android there's no separate visual
                    // state for the queued case).
                    isEnqueue = isStreaming,
                )
            } // end swipe-to-send Box wrapping the composer Column

            // [FEAT-261116-08] The chat picker, the Append / Replace / Cancel
            // question and the "Moved to ..." bar with Undo. The share
            // capsule, the input's long-press menu and an attachment's
            // long-press menu all open the same picker.
            ComposerMoveUi(composerMove, sessionId, chatRepository)

            // Pre-send context gate (iOS "Context Near Capacity" alert).
            // Raised when the compact threshold is crossed and auto-compact is
            // OFF; with it on the ViewModel compacts silently and never gets
            // here. Three actions, matching iOS:
            //   Send Anyway                  — skip compaction entirely
            //   Compact & Send               — compact this once, pref untouched
            //   Compact & Enable Auto-Compact— compact AND opt in, so the
            //                                  threshold stops prompting from
            //                                  now on (iOS T-chat-auto-compact-opt-in)
            val showCompactBeforeSend by viewModel.showCompactBeforeSendPrompt.collectAsState()
            if (showCompactBeforeSend) {
                MinisAlertDialog(
                    // Back-gesture / scrim dismissal must NOT silently drop the
                    // user's text — cancelCompactBeforeSend puts it back in the
                    // composer.
                    onDismissRequest = { viewModel.cancelCompactBeforeSend() },
                    title = stringResource(R.string.context_near_capacity_title),
                    text = stringResource(R.string.context_near_capacity_message),
                    confirmText = stringResource(R.string.context_compact_and_send),
                    onConfirm = { viewModel.compactAndSendPending() },
                    dismissText = stringResource(R.string.context_send_anyway),
                    onDismiss = { viewModel.sendPendingWithoutCompacting() },
                    neutralText = stringResource(R.string.context_compact_and_enable_auto),
                    onNeutral = {
                        viewModel.compactAndSendPending(alsoEnableAutoCompact = true)
                    },
                )
            }

            // T137: Clear Chat confirmation. Wipes messages + agent history +
            // compact markers; the session row, workspace files, attachments,
            // and offload payloads are intentionally preserved (iOS parity).
            if (showClearChatDialog) {
                MinisAlertDialog(
                    onDismissRequest = { showClearChatDialog = false },
                    title = stringResource(R.string.chat_menu_clear_chat),
                    text = stringResource(R.string.chat_clear_dialog_body),
                    confirmText = stringResource(R.string.chat_clear_dialog_confirm),
                    isDestructive = true,
                    onConfirm = {
                        viewModel.clearChat()
                        viewModel.setInputText("")
                        showClearChatDialog = false
                    },
                )
            }
            // [T-android-delete-from-here] Confirm before truncating. The cut
            // removes the tapped message AND everything after it with no undo,
            // so the body states how many messages that actually is — "delete
            // from here" alone doesn't convey whether it's one message or
            // forty. Counting from the live list keeps it accurate even if the
            // conversation grew while the menu was open.
            deleteFromHereTargetId?.let { targetId ->
                val affected = remember(targetId, messages) {
                    val idx = messages.indexOfFirst { it.id == targetId }
                    if (idx < 0) 0 else messages.size - idx
                }
                MinisAlertDialog(
                    onDismissRequest = { deleteFromHereTargetId = null },
                    title = stringResource(R.string.chat_longpress_delete_from_here),
                    text = pluralStringResource(
                        R.plurals.chat_delete_from_here_dialog_body,
                        affected,
                        affected,
                    ),
                    confirmText = stringResource(R.string.chat_delete_from_here_confirm),
                    isDestructive = true,
                    onConfirm = {
                        viewModel.deleteFromMessage(targetId)
                        deleteFromHereTargetId = null
                    },
                )
            }
            // [T-android-compact-above] Compaction replaces the history above
            // this point with a generated summary; the original turns stop
            // being sent to the model and there is no undo, so it confirms
            // first the way Delete From Here does.
            compactAboveTargetId?.let { targetId ->
                MinisAlertDialog(
                    onDismissRequest = { compactAboveTargetId = null },
                    title = stringResource(R.string.chat_longpress_compact_above),
                    text = stringResource(R.string.chat_compact_above_dialog_body),
                    confirmText = stringResource(R.string.chat_compact_above_confirm),
                    isDestructive = true,
                    onConfirm = {
                        viewModel.compactBefore(targetId)
                        compactAboveTargetId = null
                    },
                )
            }
            // [T-multi-select-share] The share picker (and, from it, the preview).
            com.openminis.app.ui.chat.share.ChatShareDebugHost(sessionId, viewModel, openSharePicker)
            shareRequest?.let { request ->
                com.openminis.app.ui.chat.share.ChatShareSelectionDialog(
                    request = request,
                    onDismiss = { shareRequest = null },
                )
            }
            // [T-new-chat-menu-entry] Streaming guard for the menu's New Chat:
            // confirm → stop the running task, then navigate to a fresh draft;
            // dismiss → stay in the current chat.
            // [T-stop-choice] With sub agents or scheduled tasks running, leaving
            // asks the same question as Stop: end only the current turn (they
            // keep running and report back to this chat) or everything.
            val newChatStopChoice = remember(showNewChatStopDialog) {
                if (showNewChatStopDialog) viewModel.stopSummary().takeIf { it.hasBackground } else null
            }
            if (newChatStopChoice != null) {
                StopChoiceDialog(
                    summary = newChatStopChoice,
                    canStopToolOnly = true,
                    onDismiss = { showNewChatStopDialog = false },
                    onToolOnly = {
                        showNewChatStopDialog = false
                        viewModel.stopCurrentToolOnly()
                        onNewChat()
                    },
                    onStopAll = {
                        showNewChatStopDialog = false
                        viewModel.stopByUser()
                        onNewChat()
                    },
                    title = stringResource(R.string.chat_menu_new_chat),
                    toolOnlyText = stringResource(R.string.chat_new_chat_stop_turn_only),
                    stopAllText = stringResource(R.string.chat_new_chat_stop_all),
                    body = stringResource(R.string.chat_new_chat_stop_dialog_body),
                )
            } else if (showNewChatStopDialog) {
                MinisAlertDialog(
                    onDismissRequest = { showNewChatStopDialog = false },
                    title = stringResource(R.string.chat_menu_new_chat),
                    text = stringResource(R.string.chat_new_chat_stop_dialog_body),
                    confirmText = stringResource(R.string.chat_new_chat_stop_dialog_confirm),
                    isDestructive = true,
                    onConfirm = {
                        showNewChatStopDialog = false
                        viewModel.cancelStream()
                        onNewChat()
                    },
                )
            }
            // [T-android-enhanced-cache] One-time extra-billing confirmation
            // before the first enable. Accepting records the durable ack and
            // turns the toggle on; subsequent enables skip the dialog.
            if (showEnhancedCacheDialog) {
                MinisAlertDialog(
                    onDismissRequest = { showEnhancedCacheDialog = false },
                    title = stringResource(R.string.chat_menu_enhanced_cache),
                    text = stringResource(R.string.enhanced_cache_dialog_body),
                    confirmText = stringResource(R.string.enhanced_cache_dialog_confirm),
                    onConfirm = {
                        viewModel.confirmAndEnableEnhancedCache()
                        showEnhancedCacheDialog = false
                    },
                )
            }
        }
        // [FEAT-261111-08] The chat's floating icons, above everything in this pane.
        FloatingIconLayer(chatBackdrop)
        }
    }

    // Browser bottom sheet
    if (showBrowserSheet) {
        BrowserSheet(
            tabPool = viewModel.browserTabPool,
            onDismiss = { viewModel.dismissBrowserSheet() },
        )
    }

    // Session Token Usage bottom sheet
    if (showTokenUsageSheet) {
        TokenUsageSheet(
            viewModel = viewModel,
            onDismiss = { showTokenUsageSheet = false },
        )
    }

    // Memory bottom sheet
    if (showMemorySheet && memoryRepository != null) {
        SessionMemorySheet(
            memoryRepository = memoryRepository,
            toolRecords = memoryToolRecords,
            onDismiss = { viewModel.dismissMemorySheet() },
            onRevokeRecord = { record -> viewModel.revokeMemoryRecord(record) },
            onSaveRecord = { record, newContent -> viewModel.replaceMemoryRecord(record, newContent) },
        )
    }

    // Session Skills bottom sheet
    if (showSkillsSheet && skillRepository != null) {
        SessionSkillsSheet(
            skillRepository = skillRepository,
            sessionId = sessionId,
            onDismiss = { showSkillsSheet = false },
        )
    }

    // [T-mcp-integration-android] MCPs-in-Session sheet.
    if (showMcpsSheet && mcpRepository != null) {
        SessionMcpsSheet(
            mcpRepository = mcpRepository,
            sessionId = sessionId,
            onDismiss = { showMcpsSheet = false },
        )
    }

    // [T-android-thinking-badge-navbar] Thinking-level sheet opened by tapping
    // the navbar thinking badge. Mirrors iOS ThinkingLevelSheetView: an Off row
    // plus every level the current model supports, each selectable.
    if (showThinkingLevelSheet) {
        val currentThinkingLevel by viewModel.thinkingLevel.collectAsState()
        ThinkingLevelSheet(
            currentLevel = currentThinkingLevel,
            availableLevels = viewModel.availableThinkingLevels,
            onSelect = { level ->
                viewModel.setThinkingLevel(level)
                showThinkingLevelSheet = false
            },
            onDismiss = { showThinkingLevelSheet = false },
        )
    }

    // Model Picker bottom sheet
    if (showModelPicker) {
        val config by providerRepository.config.collectAsState()
        val activeEntryId by viewModel.activeEntryId.collectAsState()

        // When the user picks a model whose output is image/audio/video, defer
        // the actual binding behind a confirmation dialog — those models can't
        // drive an Agent loop, so we steer the user toward a text-output model
        // (or, if they really want it, hint at adding it as a tool inside an
        // Agent loop instead).
        var pendingNonTextSelection by remember {
            mutableStateOf<PendingNonTextSelection?>(null)
        }
        val resolveImageLabel = stringResource(R.string.model_picker_modality_image)
        val resolveAudioLabel = stringResource(R.string.model_picker_modality_audio)
        val resolveVideoLabel = stringResource(R.string.model_picker_modality_video)
        fun nonTextLabelFor(model: LLMModel): String? {
            val mods = model.outputModalities?.map { it.lowercase() } ?: emptyList()
            return when {
                "image" in mods -> resolveImageLabel
                "audio" in mods -> resolveAudioLabel
                "video" in mods -> resolveVideoLabel
                else -> null
            }
        }
        fun entryById(entryId: String): ModelEntry? =
            config.modelEntries.firstOrNull { it.id == entryId }
        // [FEAT-261125-40] Recent manual picks, resolved against the current
        // config (gone / hidden / switched-off models are skipped).
        val recentStore = com.openminis.app.data.RecentModelsStore.get(androidx.compose.ui.platform.LocalContext.current)
        val recentKeys by recentStore.keys.collectAsState()
        val recentEntries = remember(recentKeys, config) { com.openminis.app.data.RecentModels.resolve(recentKeys, config) }

        ModelPickerSheet(
            groups = availableGroups,
            selectedGroupId = selectedGroupId,
            activeEntryId = activeEntryId,
            defaultPrimaryGroupId = config.defaultPrimaryGroupId,
            config = config,
            providerRepository = providerRepository,
            onSelectGroup = { groupId ->
                val group = availableGroups.firstOrNull { it.id == groupId }
                val firstEntry = group?.memberEntryIds?.firstNotNullOfOrNull(::entryById)
                val label = firstEntry?.model?.let(::nonTextLabelFor)
                if (label != null) {
                    pendingNonTextSelection = PendingNonTextSelection.Group(
                        groupId = groupId,
                        modelDisplayName = firstEntry.model.displayName,
                        modalityLabel = label,
                    )
                } else {
                    viewModel.selectGroup(groupId)
                    showModelPicker = false
                }
            },
            onSelectGroupEntry = { groupId, entryId ->
                val entry = entryById(entryId)
                val label = entry?.model?.let(::nonTextLabelFor)
                if (entry != null && label != null) {
                    pendingNonTextSelection = PendingNonTextSelection.GroupEntry(
                        groupId = groupId,
                        entryId = entryId,
                        modelDisplayName = entry.model.displayName,
                        modalityLabel = label,
                    )
                } else {
                    viewModel.selectGroupEntry(groupId, entryId)
                    showModelPicker = false
                }
            },
            onSelectEntry = { entryId ->
                val entry = entryById(entryId)
                val label = entry?.model?.let(::nonTextLabelFor)
                if (entry != null && label != null) {
                    pendingNonTextSelection = PendingNonTextSelection.Entry(
                        entryId = entryId,
                        modelDisplayName = entry.model.displayName,
                        modalityLabel = label,
                    )
                } else {
                    viewModel.selectEntry(entryId)
                    // [FEAT-261125-40] A tap in the picker: the only place a pick is recorded.
                    entry?.let(recentStore::recordManual)
                    showModelPicker = false
                }
            },
            recentEntries = recentEntries,
            onDismiss = { showModelPicker = false },
            // [T-android-modelpicker-group-edit] Close the picker first, then
            // navigate — pushing the management screen on top of an open bottom
            // sheet leaves the sheet lingering behind it on back.
            onEditGroups = {
                showModelPicker = false
                reopenModelPickerOnResume()
                onModelGroupsClick()
            },
            onEditProvider = { instanceId ->
                showModelPicker = false
                reopenModelPickerOnResume()
                onEditProviderClick(instanceId)
            },
        )

        pendingNonTextSelection?.let { pending ->
            MinisAlertDialog(
                onDismissRequest = { pendingNonTextSelection = null },
                title = stringResource(R.string.model_picker_non_text_warning_title),
                text = stringResource(
                    R.string.model_picker_non_text_warning_body,
                    pending.modelDisplayName,
                    pending.modalityLabel,
                    pending.modalityLabel,
                ),
                confirmText = stringResource(R.string.model_picker_non_text_warning_use_anyway),
                dismissText = stringResource(R.string.model_picker_non_text_warning_choose_other),
                onConfirm = {
                    when (val sel = pending) {
                        is PendingNonTextSelection.Group -> viewModel.selectGroup(sel.groupId)
                        is PendingNonTextSelection.GroupEntry ->
                            viewModel.selectGroupEntry(sel.groupId, sel.entryId)
                        is PendingNonTextSelection.Entry -> {
                            viewModel.selectEntry(sel.entryId)
                            // [FEAT-261125-40] Confirmed in the picker: still a manual pick.
                            entryById(sel.entryId)?.let(recentStore::recordManual)
                        }
                    }
                    pendingNonTextSelection = null
                    showModelPicker = false
                },
            )
        }
    }

    // Offload permission dialog
    OffloadPermissionDialog()

    // URL preview sheet — shown when a markdown link is tapped
    previewUrl?.let { url ->
        com.openminis.app.ui.components.UrlPreviewSheet(
            url = url,
            onDismiss = { previewUrl = null },
            // [FEAT-261111-08] Float: the page goes to its icon, same WebView.
            onFloat = com.openminis.app.ui.floating.FloatingEntry.webFloater,
        )
    }

    // T146: immersive HTML preview — bottom sheet (90% height) by default,
    // with a Fullscreen button that swaps to a Dialog-based fullscreen
    // surface using the SAME WebViewHolder so the page never reloads.
    htmlPreviewHolder?.let { holder ->
        val onFullDismiss = {
            holder.destroy()
            htmlPreviewHolder = null
            htmlPreviewFallbackTitle = ""
            htmlPreviewFullscreen = false
        }
        // [FEAT-261111-08] Float hands the holder to the floating item (no
        // destroy): the icon reopens this form on the same page.
        val onFloatHtml: (() -> Unit)? = if (com.openminis.app.ui.floating.FloatingEntry.canFloat) {
            {
                if (com.openminis.app.ui.floating.FloatingEntry.floatWeb(
                        holder, isHtml = true, fullscreen = htmlPreviewFullscreen, title = htmlPreviewFallbackTitle,
                    )
                ) {
                    htmlPreviewHolder = null
                    htmlPreviewFallbackTitle = ""
                    htmlPreviewFullscreen = false
                }
            }
        } else null
        if (htmlPreviewFullscreen) {
            com.openminis.app.ui.preview.WebPreviewFullscreenScreen(
                holder = holder,
                fallbackTitle = htmlPreviewFallbackTitle,
                onCollapseToSheet = {
                    holder.detach()
                    htmlPreviewFullscreen = false
                },
                onDismiss = onFullDismiss,
                onFloat = onFloatHtml,
            )
        } else {
            com.openminis.app.ui.preview.WebPreviewBottomSheet(
                holder = holder,
                fallbackTitle = htmlPreviewFallbackTitle,
                pinSessionId = sessionId,
                onExpandFullscreen = {
                    holder.detach()
                    htmlPreviewFullscreen = true
                },
                onDismiss = onFullDismiss,
                onFloat = onFloatHtml,
            )
        }
    }

    // T279: sandbox file preview is now routed through the NavHost
    // FILE_PREVIEW destination via onPreviewAttachment (see line ~1103),
    // matching how user-bubble attachments and "Browse Chat Files" already work.
    // The old in-place Dialog wrapper here was the source of the gray
    // status/nav bars — a Compose Dialog creates its own Window that
    // doesn't inherit MainActivity's enableEdgeToEdge, so the platform
    // default scrim painted over the bars regardless of what
    // FilePreviewScreen itself did.

    // Fullscreen image gallery — tapped image link from chat markdown or
    // composer chip. Pager-backed so multi-image messages support iOS-
    // style swipe between images. Single-image case is a 1-item list.
    previewImageGallery?.let { (items, startIdx) ->
        com.openminis.app.ui.components.ImageGalleryViewer(
            items = items,
            startIndex = startIdx,
            onDismiss = { previewImageGallery = null },
            onFloat = if (com.openminis.app.ui.floating.FloatingEntry.canFloat) {
                { page -> if (com.openminis.app.ui.floating.FloatingEntry.floatImages(items, page)) previewImageGallery = null }
            } else null,
        )
    }

    // Fullscreen video player — tapped video link (mp4/mov/m4v/…) from chat
    // markdown. Reuses the same dialog player as the markdown-rendered
    // ![](minis://...) syntax so behaviour is consistent regardless of how
    // the LLM emitted the reference.
    previewVideoFile?.let { file ->
        // [FEAT-261111-08] On a shared player when it may float (same player in
        // its icon, no reload); the old player when floating is off.
        com.openminis.app.ui.floating.ChatVideoPreview(
            file = file,
            sessionId = sessionId,
            onDismiss = { previewVideoFile = null },
        )
    }

    // [FEAT-261111-08] A floating item's original preview, reopened from its icon.
    com.openminis.app.ui.floating.FloatingPreviewHost()

    // T-pwa-2: Add-to-Home-Screen sheet, hosted at screen level so it can
    // outlive the chip that triggered it (the chip Box may scroll out of
    // composition while the sheet is up).
    webAppSheetTarget?.let { target ->
        com.openminis.app.webapp.AddToHomeSheet(
            source = com.openminis.app.webapp.WebAppSource.ChatAttachment(
                uri = target.uri,
                fileName = target.fileName,
                sessionId = sessionId,
                sessionTitle = null,
            ),
            onDismiss = { webAppSheetTarget = null },
        )
    }
    } // CompositionLocalProvider
}

// [T-android-split-chat] UserMessageBubble / UserAttachmentList /
// FileAttachmentTile / fileIconFor / ImageGalleryDialog moved verbatim to
// ChatUserMessageUI.kt.
// [T-android-split-chat] FlatChatItem / mergeStreamingOverlay / buildFlatChatItems
// moved verbatim to ChatFlatItems.kt (now internal).

// [T-android-split-chat] AssistantHeader / AssistantMessageView /
// BoundsTrackedBlock / InlineErrorBanner / ToolStopButton /
// formatToolDetailsForClipboard / ToolCallPill / ThinkingBlock moved verbatim
// to ChatAssistantMessageUI.kt.

// ─── Tool Detail Bottom Sheet (iOS: ToolLiveSheet — nav bar + content + bottom bar) ──

// [T-android-split-chat] ToolDetailSheet + helpers (extractShellCommand,
// extractPartialJsonString, chunkToolOutput, initialRevealChunks,
// LazyRevealToolText, EditorCard) moved verbatim to ChatToolDetailUI.kt.
// [T-android-split-chat] AttachmentChip / InputCircleButton / MicButton /
// ToolPreviewThumbnail / FloatingToolStatusBar / ThinkingLevelPicker moved
// verbatim to ChatComposerWidgets.kt.

// [T-android-split-chat] createCameraOutputUri / getFileName /
// PendingNonTextSelection moved verbatim to ChatScreenHelpers.kt (now internal).


// [T-android-split-chat] fuzzyMatch / ModelPickerSheet / providerDotColor moved
// verbatim to ChatModelPickerSheet.kt (ModelPickerSheet now internal).

// [T-android-split-chat] BorderedMarkdownTable / FallbackInfoBlock /
// CompactSummarySheet / parseInlineMarkdown / rememberBrowserLiveSnapshot /
// ResumeBanner / SwipeToSendHint moved verbatim to ChatMiscViews.kt.
// Sun May 24 11:01:25 CST 2026

/**
 * [T-android-thinking-badge-navbar] Compact thinking-level pill shown on the
 * navbar's "provider · model" line (iOS AIChatView.thinkingLevelBadge parity).
 *
 * Deliberately smaller than the 11sp model-name text next to it — a 9dp
 * lightbulb + 9sp level label — so it reads as secondary auxiliary info and
 * never crowds out the model name. Uses [Icons.Default.Lightbulb], the same
 * glyph the `/thinking` slash command uses.
 *
 * Colors mirror iOS AIChatView.thinkingLevelBadge exactly — a NEUTRAL look, not
 * an accent one. iOS uses `foregroundStyle(secondaryText)` on a
 * `Capsule().fill(Color.secondary.opacity(0.10))` background; the Compose
 * equivalents are `onSurfaceVariant` (secondary grey) for the icon+label and
 * `onSurface.copy(alpha = 0.08f)` (a faint translucent grey) for the capsule.
 * We deliberately do NOT use `primary` / `primaryContainer` / the app's blue
 * thinking accent here: the badge is passive status ("thinking is on, at this
 * level"), not a call-to-action, so a blue highlight would over-emphasize it
 * and clash with the grey "provider · model" text it sits beside. Both colors
 * are theme tokens, so the badge adapts to light/dark automatically.
 *
 * Also mounted when thinking is Off on a reasoning-capable model (iOS parity,
 * e6bd75efc): the pill then reads icon + "Off" as a tap target for enabling
 * deep thinking. The icon is dimmed to 0.4 alpha in that state, matching the
 * Off-row convention in [ThinkingLevelSheet].
 *
 * It carries its OWN clickable (which consumes the tap) so a tap on the badge
 * opens the thinking-level sheet instead of the model picker owned by the
 * enclosing subtitle Column — see the call site for the full gesture-separation
 * rationale.
 */
@Composable
private fun ThinkingLevelBadge(
    level: com.openminis.app.data.model.ThinkingLevel,
    onClick: () -> Unit,
) {
    val context = LocalContext.current
    // Secondary grey for icon + label (iOS secondaryText parity) — no accent.
    val badgeColor = MaterialTheme.colorScheme.onSurfaceVariant
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(2.dp),
        modifier = Modifier
            .clip(RoundedCornerShape(50))
            // Faint translucent-grey capsule (iOS Color.secondary.opacity(0.10)).
            .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f))
            // Own clickable → consumes the tap, opens the thinking sheet.
            .clickable(onClick = onClick)
            .padding(horizontal = 5.dp, vertical = 1.dp),
    ) {
        Icon(
            imageVector = Icons.Default.Lightbulb,
            contentDescription = null,
            // Dimmed in the Off state (sheet Off-row convention) so "Off" reads
            // as "thinking disabled" at a glance.
            tint = if (level.isEnabled) badgeColor else badgeColor.copy(alpha = 0.4f),
            modifier = Modifier.size(9.dp),
        )
        Text(
            text = level.localizedName(context),
            fontSize = 9.sp,
            lineHeight = 11.sp,
            fontWeight = FontWeight.Medium,
            color = badgeColor,
            maxLines = 1,
        )
    }
}

/**
 * [T-android-thinking-badge-navbar] Bottom-sheet thinking-level selector opened
 * from [ThinkingLevelBadge]. Mirrors iOS ThinkingLevelSheetView: an Off row
 * followed by every level the current model supports; the active level shows a
 * trailing check. Selecting any row calls [onSelect] (which also dismisses).
 */
@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
@Composable
private fun ThinkingLevelSheet(
    currentLevel: com.openminis.app.data.model.ThinkingLevel,
    availableLevels: List<com.openminis.app.data.model.ThinkingLevel>,
    onSelect: (com.openminis.app.data.model.ThinkingLevel) -> Unit,
    onDismiss: () -> Unit,
) {
    // Off is always offered (turns thinking off); availableLevels already
    // excludes Off, so prepend it. De-dup defensively in case a caller ever
    // includes it.
    val rows = remember(availableLevels) {
        listOf(com.openminis.app.data.model.ThinkingLevel.OFF) +
            availableLevels.filter { it != com.openminis.app.data.model.ThinkingLevel.OFF }
    }
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(modifier = Modifier.fillMaxWidth().padding(bottom = 12.dp)) {
            Text(
                text = stringResource(R.string.thinking_level_sheet_title),
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = ChatColors.primaryText,
                modifier = Modifier.padding(horizontal = 20.dp, vertical = 8.dp),
            )
            HorizontalDivider(color = ChatColors.toolBorder, thickness = 0.5.dp)
            val context = LocalContext.current
            rows.forEach { level ->
                // "Off selected" = the current level is disabled; otherwise an
                // exact match.
                val isSelected = if (level == com.openminis.app.data.model.ThinkingLevel.OFF) {
                    !currentLevel.isEnabled
                } else {
                    currentLevel == level
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { onSelect(level) }
                        .padding(horizontal = 20.dp, vertical = 14.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Lightbulb,
                        contentDescription = null,
                        tint = ChatColors.thinking.copy(
                            alpha = if (level == com.openminis.app.data.model.ThinkingLevel.OFF) 0.4f else 1f,
                        ),
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(12.dp))
                    Text(
                        text = level.localizedName(context),
                        fontSize = 15.sp,
                        color = ChatColors.primaryText,
                        modifier = Modifier.weight(1f),
                    )
                    if (isSelected) {
                        Icon(
                            imageVector = Icons.Default.Check,
                            contentDescription = null,
                            tint = ChatColors.thinking,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
        }
    }
}



/** [T-speed-tier] UI name of a speed tier. */
@Composable
private fun speedTierLabel(tier: com.openminis.app.data.SpeedTier): String = stringResource(
    when (tier) {
        com.openminis.app.data.SpeedTier.STANDARD -> R.string.chat_speed_standard
        com.openminis.app.data.SpeedTier.FAST -> R.string.chat_speed_fast
        com.openminis.app.data.SpeedTier.ULTRAFAST -> R.string.chat_speed_ultrafast
    },
)

/**
 * [T-speed-tier-icons] Leading glyph of a Speed submenu row, at the menu's
 * standard icon size: speedometer / outline bolt / solid bolt (iOS
 * `speedometer` / `bolt` / `bolt.fill`). Monochrome in the menu's content color.
 */
@Composable
private fun SpeedTierMenuGlyph(tier: com.openminis.app.data.SpeedTier) {
    MenuItemIcon(com.openminis.app.ui.components.SpeedTierIcons.forTier(tier))
}

/**
 * [T-codex-fast-mode] Nav-bar speed badge ahead of the model name (iOS
 * 9e3c76ef row-3 placement). [T-speed-tier-icons] One monochrome bolt: outline
 * for Fast, solid for Ultrafast (iOS `bolt` / `bolt.fill`); the orange circle
 * and the Ultrafast double bolt are gone. Nothing for Standard. The tier name
 * is its content description, so TalkBack reads "Fast" / "Ultrafast".
 */
@Composable
private fun SpeedTierNavBadge(tier: com.openminis.app.data.SpeedTier, textSize: TextUnit = 11.sp) {
    if (tier == com.openminis.app.data.SpeedTier.STANDARD) return
    // [T-android-ultrafast-align] The bolt is no taller than the capital letters
    // of the model name beside it (iOS 43b3f006f: scaled to the font's cap
    // height). A fixed 12dp box drew a bolt taller than the 11sp text. The cap
    // height is measured from the text size, so it follows the font scale; the
    // Row keeps the bolt vertically centred on the text.
    val density = LocalDensity.current
    val boxDp = remember(density, textSize) {
        val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
            this.textSize = with(density) { textSize.toPx() }
        }
        val bounds = android.graphics.Rect()
        paint.getTextBounds("H", 0, 1, bounds)
        val ink = kotlin.math.ceil(bounds.height().toFloat())
        with(density) { com.openminis.app.ui.components.SpeedTierIcons.boltBoxForInk(ink).toDp() }
    }
    Icon(
        com.openminis.app.ui.components.SpeedTierIcons.forTier(tier),
        contentDescription = speedTierLabel(tier),
        tint = Color(0xFFFF9500),
        modifier = Modifier.size(boxDp),
    )
}

/**
 * [T-android-moveto-empty-content] Whether the composer holds share content
 * worth moving: non-blank text or at least one attachment. Port of iOS
 * AIChatView.hasMovableShareContent.
 */
internal fun hasMovableShareContent(inputText: String, attachmentCount: Int): Boolean =
    inputText.isNotBlank() || attachmentCount > 0

/**
 * [FEAT-261121-05] The Retry of [blockId]'s row, when that row is the failed
 * compaction's notice still offering it.
 */
@Composable
private fun compactRetryAction(viewModel: ChatViewModel, blockId: String): CompactRetryAction? {
    val offer by viewModel.compactRetryOffer.collectAsState()
    if (offer?.noticeId != blockId) return null
    val compacting by viewModel.isCompacting.collectAsState()
    val streaming by viewModel.isStreaming.collectAsState()
    return CompactRetryAction(busy = compacting, enabled = !compacting && !streaming, onClick = { viewModel.retryFailedCompact() })
}
