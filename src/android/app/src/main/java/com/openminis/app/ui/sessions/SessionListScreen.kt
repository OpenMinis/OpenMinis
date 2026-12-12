package com.openminis.app.ui.sessions

import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import kotlinx.coroutines.withTimeoutOrNull
import androidx.compose.material.icons.outlined.FilterList
import androidx.compose.material.icons.automirrored.outlined.ManageSearch
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.runtime.produceState
import com.openminis.app.data.SessionCategoryCatalog
import android.content.Context
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.outlined.Bolt
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.DriveFileMove
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.FolderOff
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.QuestionMark
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.outlined.AddComment
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.FolderOff
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.BarChart
import androidx.compose.material.icons.outlined.Book
import androidx.compose.material.icons.outlined.Brush
import androidx.compose.material.icons.outlined.Calculate
import androidx.compose.material.icons.outlined.CalendarMonth
import androidx.compose.material.icons.outlined.ChecklistRtl
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.Schedule
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Favorite
import androidx.compose.material.icons.outlined.Forum
import androidx.compose.material.icons.outlined.Layers
import androidx.compose.material.icons.outlined.GridView
import androidx.compose.material.icons.outlined.BugReport
import androidx.compose.material.icons.outlined.Dns
import androidx.compose.material.icons.outlined.Hub
import androidx.compose.material.icons.outlined.Smartphone
import androidx.compose.material.icons.outlined.Verified
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.Map
import androidx.compose.material.icons.outlined.MoreHoriz
import androidx.compose.material.icons.outlined.Palette
import androidx.compose.material.icons.outlined.Payments
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Translate
import android.content.Intent
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material3.TextButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Surface
import com.openminis.app.ui.components.MinisAlertDialog
import com.openminis.app.ui.components.MinisOutlinedButton
import com.openminis.app.ui.components.MinisMenu
import com.openminis.app.ui.components.MinisMenuDivider
import com.openminis.app.ui.components.SectionDesign
import com.openminis.app.ui.components.SectionTextField
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.Badge
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.FloatingActionButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.withFrameNanos
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.ui.draganddrop.toAndroidDragEvent
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.runtime.State
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.material.icons.outlined.MarkChatRead
import androidx.compose.material.icons.outlined.MarkChatUnread
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.foundation.Canvas
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import com.openminis.app.service.SessionActivityTracker
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ShaderBrush
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.R
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderEntity
import com.openminis.app.ui.chat.CHAT_BAR_HAIRLINE_STRENGTH
import com.openminis.app.ui.chat.ChatBackdrop
import com.openminis.app.ui.chat.ChatTopBarScrim
import com.openminis.app.ui.chat.chatTopBarContentBehind
import com.openminis.app.ui.chat.GLASS_STRONG_TINT_ALPHA
import com.openminis.app.ui.chat.GLASS_OUTLINED_BUTTON
import com.openminis.app.ui.chat.GLASS_OUTLINED_TINTED_BUTTON
import com.openminis.app.ui.chat.chatBackdropSource
import com.openminis.app.ui.chat.extendBeyondParent
import com.openminis.app.ui.chat.chatGlass
import com.openminis.app.ui.chat.rememberChatBackdrop
import com.openminis.app.ui.theme.ChatColors
import com.openminis.app.ui.theme.minisFabColor
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.data.repository.ProviderRepository
import kotlin.math.roundToInt
import com.openminis.app.data.repository.SessionSearch
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import java.util.Calendar
import java.util.Date
import java.util.concurrent.TimeUnit
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.rememberDecorativeTick
import com.openminis.app.ui.components.decorativePhase
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawBehind
import com.openminis.app.ui.components.MenuSymbols
import com.openminis.app.ui.components.MenuItemIcon

// FAB color — use shared theme values

internal data class CategoryStyle(val icon: ImageVector, val color: Color)

// The categories of iOS sessionCategoryIcon (SessionRow.swift)
internal fun categoryStyle(category: String?): CategoryStyle {
    return when (category?.lowercase()) {
        "code"         -> CategoryStyle(Icons.Outlined.Code, Color(0xFFF09A37))
        "writing"      -> CategoryStyle(Icons.Outlined.Description, Color(0xFF3478F6))
        "research"     -> CategoryStyle(Icons.Outlined.Language, Color(0xFF30B0C7))
        "analysis"     -> CategoryStyle(Icons.Outlined.BarChart, Color(0xFF5856D6))
        "creative"     -> CategoryStyle(Icons.Outlined.Brush, Color(0xFFFF2D55))
        "chat"         -> CategoryStyle(Icons.Outlined.Forum, Color(0xFF34C759))
        "math"         -> CategoryStyle(Icons.Outlined.Calculate, Color(0xFF9B59B6))
        "translation"  -> CategoryStyle(Icons.Outlined.Translate, Color(0xFF00BCD4))
        "health"       -> CategoryStyle(Icons.Outlined.Favorite, Color(0xFFFF3B30))
        "finance"      -> CategoryStyle(Icons.Outlined.Payments, Color(0xFF00C7BE))
        "travel"       -> CategoryStyle(Icons.Outlined.Map, Color(0xFFF09A37))
        "education"    -> CategoryStyle(Icons.Outlined.Book, Color(0xFF3478F6))
        "design"       -> CategoryStyle(Icons.Outlined.Palette, Color(0xFFFF2D55))
        "productivity" -> CategoryStyle(Icons.Outlined.CalendarMonth, Color(0xFFFFCC00))
        "support"      -> CategoryStyle(Icons.Outlined.Settings, Color(0xFF8B6914))
        "other"        -> CategoryStyle(Icons.Outlined.GridView, Color(0xFF8E8E93))
        // [FEAT-261113-06] As iOS sessionCategoryIcon: colours away from the
        // ones already used twice (orange, blue, pink) and from each other.
        "bug"          -> CategoryStyle(Icons.Outlined.BugReport, Color(0xFFFF3B30))
        "review"       -> CategoryStyle(Icons.Outlined.Verified, Color(0xFF34C759))
        "devops"       -> CategoryStyle(Icons.Outlined.Dns, Color(0xFF30B0C7))
        "device"       -> CategoryStyle(Icons.Outlined.Smartphone, Color(0xFF00BCD4))
        "agent"        -> CategoryStyle(Icons.Outlined.Hub, Color(0xFF5856D6))
        else           -> CategoryStyle(Icons.Outlined.Forum, Color(0xFF8E8E93))
    }
}

// Date period for section grouping (matching iOS)
private enum class DatePeriod(val label: String) {
    PINNED("Pinned"),     // labels are i18n'd at render time via sectionLabelFor
    TODAY("Today"),
    YESTERDAY("Yesterday"),
    THIS_WEEK("This Week"),
    THIS_MONTH("This Month"),
    EARLIER("Earlier"),
}

/**
 * Map a session's updatedAt timestamp to its display bucket. Mirrors iOS
 * `ContentView.groupedSessions`:
 *   - Today / Yesterday: calendar-day match
 *   - This Week: within the last 7 days (rolling window, not current week)
 *   - This Month: within the last 30 days (rolling window, NOT current calendar month)
 *   - Earlier: everything else
 */
private fun datePeriod(timestamp: Long): DatePeriod {
    val now = Calendar.getInstance()
    val cal = Calendar.getInstance().apply { time = Date(timestamp) }

    if (cal.get(Calendar.YEAR) == now.get(Calendar.YEAR) &&
        cal.get(Calendar.DAY_OF_YEAR) == now.get(Calendar.DAY_OF_YEAR)
    ) return DatePeriod.TODAY

    val yesterday = Calendar.getInstance().apply { add(Calendar.DAY_OF_YEAR, -1) }
    if (cal.get(Calendar.YEAR) == yesterday.get(Calendar.YEAR) &&
        cal.get(Calendar.DAY_OF_YEAR) == yesterday.get(Calendar.DAY_OF_YEAR)
    ) return DatePeriod.YESTERDAY

    val diffDays = TimeUnit.MILLISECONDS.toDays(now.timeInMillis - timestamp)
    if (diffDays < 7) return DatePeriod.THIS_WEEK

    // iOS uses `monthAgo = now - 1 month` (rolling window). A calendar-month
    // match would push e.g. a March 30 session into "Earlier" on April 2 —
    // iOS still shows it in "This Month" until May 2.
    val monthAgo = Calendar.getInstance().apply { add(Calendar.MONTH, -1) }.timeInMillis
    if (timestamp > monthAgo) return DatePeriod.THIS_MONTH

    return DatePeriod.EARLIER
}

/**
 * [T-android-session-grouping] One rendered group block: a user-created group
 * plus the sessions filed into it.
 *
 * Holds session IDS, not session objects — the list differ re-evaluates this on
 * every emission, so the value must stay cheap to compare. (iOS learned the
 * same lesson as `SidebarGroup`; a `List<ChatSessionEntity>` here deep-compares
 * long message strings on every tick.)
 *
 * `ids` is EMPTY while collapsed, but [totalCount] keeps the real number so the
 * card can still say "5 chats".
 */
/**
 * [T-android-group-pause-badge-restamp] How recently a session must have
 * ENTERED its badge state for that badge to pass through to the collapsed
 * group card. 24h, matching iOS's `freshCornerBadgeSessionIds(within: 24*3600)`.
 */
private const val GROUP_BADGE_FRESH_WINDOW_MS = 24L * 60L * 60L * 1000L

data class FolderGroupBlock(
    val folder: FolderEntity,
    val ids: List<String>,
    val totalCount: Int,
    val isCollapsed: Boolean,
    val latestUpdatedAt: Long,
    /** Newest member's title — iOS folderSectionHeader's "N chats · title" summary line. */
    val summaryTitle: String? = null,
    /** [PAR-261117-01] Every member, shown or not: what the header's circle selects in select mode. */
    val memberIds: List<String> = emptyList(),
    /**
     * [T-android-group-pause-badge-restamp] Any member carrying a FRESH corner
     * badge (entered within the last 24h). Rendered on the card icon ONLY while
     * the group is collapsed — expanded members carry their own row badges, and
     * a header copy would leave the user guessing which row it refers to.
     * Mirrors iOS `SidebarGroup.anyPaused`.
     *
     * The freshness window is a GROUP-CARD filter only: session rows keep
     * rendering their badge unfiltered at any age. It exists so a pause from
     * days ago stops flagging its whole group forever.
     */
    val anyPaused: Boolean = false,
    /**
     * [T-android-group-running-ring] Any member currently running its agent
     * loop. Drives the comet round the group tile's edge (GroupLoadingBorder,
     * UI-261023-03), so a task started inside a group stays visible after the
     * group is folded shut.
     * Mirrors iOS `SidebarGroup.anyActive` (ContentView.swift:4771).
     *
     * Unlike [anyPaused] there is no freshness window: "running" is live state
     * that ends on its own, so it can never go stale.
     */
    val anyActive: Boolean = false,
    /**
     * [FIX-261124-08] Any member only waiting for its own scheduled task
     * (SessionActivityTracker.awaitingScheduleSessions). Drives the still
     * clock badge on the group tile, ONLY while the group is collapsed - open,
     * the member rows show their own clocks - like [anyPaused]. Shown beside
     * the [anyActive] comet (both can be true); the answer-card and paused
     * badges win the corner.
     */
    val anyAwaitingSchedule: Boolean = false,
    /**
     * [T-folder-pages] Members of an open folder not in [ids] because they
     * are past the pages shown; drives the "Show N more (M left)" row. Display
     * only: [totalCount], the badges and the summary still read every member.
     */
    val hiddenCount: Int = 0,
    /**
     * [T-folder-pages] Pages on screen, reveal included (iOS
     * `SidebarGroup.pagesShown`). "Show more" counts from this, not from the
     * stored count, so a tap after a reveal always adds a page.
     */
    val pagesShown: Int = 1,
    /**
     * [PAR-261022-02] The members the group tile shows, WeChat style: the
     * [MEMBER_TILE_MAX] most recently updated, newest first (sub agent chats
     * are not members). Empty for an empty group, which shows the group glyph.
     */
    val tileMembers: List<FolderTileMember> = emptyList(),
    /**
     * [UI-261023-03] The category of the most recently updated working member
     * (a chat before a sub agent), whose avatar colour tints the loading
     * comet. Null when nothing is working or that member has no category.
     */
    val activeCategory: String? = null,
    /**
     * [UI-261023-07] Any member has an unread reply (SessionUnreadStore).
     * Drawn on the tile's top-right corner while the group is collapsed;
     * open, the member rows show their own dots. Mirrors iOS
     * `SidebarGroup.anyUnread`.
     */
    val anyUnread: Boolean = false,
    /**
     * [PAR-261028-04] Any member has a user_ask card waiting for an answer
     * (UserAskCenter.awaitingSessionIds). Drawn at the paused badge's corner
     * while the group is collapsed, winning over it; no 24h window - an open
     * card with no timeout still counts. Mirrors iOS
     * `SidebarGroup.anyAwaitingAnswer`.
     */
    val anyAwaitingAnswer: Boolean = false,
)

/** [PAR-261022-02] One cell of a group tile: a member's icon. */
data class FolderTileMember(val category: String?)

/** [PAR-261022-02] Members a group tile shows (four stay legible at 44dp; WeChat shows nine). */
internal const val MEMBER_TILE_MAX = 4

/**
 * [T-android-session-grouping] Partition sessions into group blocks + the
 * ungrouped remainder.
 *
 * Ordering rules, ported from iOS `computeGroupedSessionIDs`:
 *  - Input arrives `updated_at DESC`, so first-encounter order over the filed
 *    sessions IS the groups' activity order — no separate sort needed.
 *  - Pinned groups float above unpinned as a STABLE PARTITION, not a re-sort,
 *    so activity order survives inside each half.
 *  - **Group membership outranks pin for PLACEMENT**: a pinned session that is
 *    also filed renders inside its group, not in the Pinned bucket. Otherwise
 *    filing a pinned session looks like a no-op — the write lands but the row
 *    never moves. The pin itself is untouched: pinned members sort first inside
 *    the group and keep their pin glyph.
 *  - A `folder_id` pointing at a group we don't have renders as UNGROUPED
 *    rather than vanishing. There is no FK, so this is a normal state.
 *  - Empty groups render only while they are still plausibly WANTED: pinned
 *    (an explicit "keep this in front of me"), or created recently enough that
 *    the user is still filing into them. See [emptyGroupIsStillRelevant].
 */
/**
 * [T-android-empty-group-visibility] Whether a group with no members is still
 * worth a row.
 *
 * Two failure modes pull in opposite directions, and both are real:
 *
 *  - Show every empty group and deleting the last chat in one leaves a "ghost"
 *    the user cannot get rid of by the obvious means.
 *  - Hide every empty group and a group VANISHES the moment its last session
 *    moves out — which reads as data loss, and makes a group the user just
 *    created invisible before they can file anything into it.
 *
 * `isPinned` alone (the previous rule) is the wrong axis: it answers "does the
 * user want this at the top", not "is this group still live". A user who never
 * pins anything loses a group they created five seconds ago.
 *
 * The honest distinction is INTENT, approximated by age. A group created
 * recently is one the user is still setting up, so it stays visible and
 * droppable. A long-standing group that has drained to empty is the ghost case.
 * Pinning remains an explicit override in both directions.
 */
internal fun emptyGroupIsStillRelevant(
    folder: FolderEntity,
    nowMs: Long,
): Boolean = folder.isPinned || (nowMs - folder.createdAt) < EMPTY_GROUP_GRACE_MS

/**
 * How long a freshly created, still-empty group keeps its row. Long enough to
 * create a group and file chats into it across a couple of sittings; short
 * enough that a drained group does not linger for a whole day.
 */
internal const val EMPTY_GROUP_GRACE_MS: Long = 60L * 60L * 1000L

// `internal` so the accordion invariant can be tested for real rather than by
// matching source text — see SessionGroupAccordionTest.
internal fun partitionByFolder(
    sessions: List<ChatSessionEntity>,
    folders: List<FolderEntity>,
    /**
     * [T-android-groups-collapsed-on-launch] The one open group, or null for
     * all collapsed (the state on every cold start). An id naming a group
     * that is not in this render opens nothing.
     */
    expandedFolderId: String?,
    /**
     * Session ids carrying a corner badge entered within the last 24h,
     * snapshotted ONCE by the caller (iOS computes `freshCornerIds` the same
     * way, once per grouping pass, rather than entering the store per member).
     */
    freshBadgedIds: Set<String> = emptySet(),
    /** Ids whose agent loop is running — see [FolderGroupBlock.anyActive]. */
    activeSessionIds: Set<String> = emptySet(),
    /** [UI-261023-07] Ids with an unread reply — see [FolderGroupBlock.anyUnread]. */
    unreadIds: Set<String> = emptySet(),
    /** [PAR-261028-04] Ids waiting for a user_ask answer — see [FolderGroupBlock.anyAwaitingAnswer]. */
    awaitingIds: Set<String> = emptySet(),
    /** [FIX-261124-08] Ids only waiting for their scheduled task — see [FolderGroupBlock.anyAwaitingSchedule]. */
    awaitingScheduleIds: Set<String> = emptySet(),
    /** Injected so the empty-group recency rule is testable without a clock. */
    nowMs: Long = System.currentTimeMillis(),
    /**
     * [T-folder-pages] Pages the user opened per folder ("Show more" taps),
     * absent = the first page. Only the open folder is read.
     */
    folderPages: Map<String, Int> = emptyMap(),
    /**
     * [T-folder-pages] Select mode lists every member, so select-all covers
     * the whole folder (iOS: paging is display-only and off while selecting).
     */
    showAllMembers: Boolean = false,
    /**
     * [T-folder-pages] Rows that must stay visible: the session open in the
     * detail pane. The open folder widens to the page holding one.
     */
    revealIds: Set<String> = emptySet(),
    /**
     * [T-search-folder-expand] A search result set is on screen: every folder
     * in it opens with its matching members (no accordion, the saved open
     * folder is not read or touched), and an empty folder shows only when its
     * NAME matched ([searchMatchedFolderIds]).
     */
    searchResultsActive: Boolean = false,
    searchMatchedFolderIds: Set<String> = emptySet(),
    /** [T-search-folder-pages] Pages per folder in the result set, absent = the first 20. */
    searchFolderPages: Map<String, Int> = emptyMap(),
    /** [T-search-folder-collapse] Result folders the user folded for this search (unsaved). */
    searchCollapsedFolderIds: Set<String> = emptySet(),
    /**
     * [PAR-261117-01] Non-null in select mode outside a result set: the
     * folders opened there. The saved open folder is not read.
     */
    selectExpandedFolderIds: Set<String>? = null,
): Pair<List<FolderGroupBlock>, List<ChatSessionEntity>> {
    if (folders.isEmpty()) return emptyList<FolderGroupBlock>() to sessions

    val byId = folders.associateBy { it.id }
    val members = LinkedHashMap<String, MutableList<ChatSessionEntity>>()
    val ungrouped = mutableListOf<ChatSessionEntity>()

    for (s in sessions) {
        val fid = s.folderId
        // Presence check against the loaded map — never a DB constraint.
        if (fid != null && byId.containsKey(fid)) {
            members.getOrPut(fid) { mutableListOf() }.add(s)
        } else {
            ungrouped.add(s)
        }
    }

    // First-encounter order = activity order. Empty groups are appended only
    // when they are still plausibly wanted — see [emptyGroupIsStillRelevant].
    val ordered = members.keys.toMutableList()
    for (f in folders) {
        if (f.id in members) continue
        // [T-search-folder-expand] In a result set an empty card is noise -
        // unless the folder's name is itself the match.
        val shown = if (searchResultsActive) f.id in searchMatchedFolderIds else emptyGroupIsStillRelevant(f, nowMs)
        if (shown) ordered.add(f.id)
    }

    // [T-android-group-accordion] At most ONE group is open at a time, and
    // [T-android-groups-collapsed-on-launch] only one the user opened: there
    // is no fallback that picks a group on their behalf. The old rules (an
    // inverse "collapsed" set whose empty state unfolded everything, then a
    // restored preference with an activity-order fallback) all ended with the
    // app choosing a group to open at launch; the user wants none open.
    val openId = expandedFolderId?.takeIf { it in ordered }

    val blocks = ordered.mapNotNull { fid ->
        val folder = byId[fid] ?: return@mapNotNull null
        val m = members[fid].orEmpty()
        // [T-search-folder-collapse] In a result set a folder is open unless the
        // user folded it for this search; the saved open folder is not read.
        val collapsed = when {
            searchResultsActive -> fid in searchCollapsedFolderIds
            selectExpandedFolderIds != null -> SelectModeFolders.collapsed(fid, selectExpandedFolderIds)
            else -> fid != openId
        }
        // Pinned members first, stable partition — the pin is a display
        // affordance inside the group, not a reason to leave it.
        val displayOrdered = m.filter { it.pinnedAt != null } + m.filter { it.pinnedAt == null }
        // [T-folder-pages] First page(s) only, widened to hold a revealed row.
        // [T-search-folder-pages] A result folder pages its matches 20 at a
        // time too (iOS: before the select-mode check, as there).
        val pages = if (collapsed) 1 else if (searchResultsActive) maxOf(1, searchFolderPages[fid] ?: 1) else FolderPages.revealing(
            index = displayOrdered.indexOfFirst { it.id in revealIds }.takeIf { it >= 0 },
            stored = folderPages[fid] ?: 1,
        )
        val (shown, hidden) = if (collapsed || (showAllMembers && !searchResultsActive)) displayOrdered.size to 0
            else FolderPages.page(displayOrdered.size, pages)
        FolderGroupBlock(
            folder = folder,
            ids = if (collapsed) emptyList() else displayOrdered.take(shown).map { it.id },
            totalCount = m.size,
            memberIds = displayOrdered.map { it.id },
            isCollapsed = collapsed,
            hiddenCount = hidden,
            pagesShown = pages,
            // Recency order (not display order) — this means "newest activity".
            latestUpdatedAt = m.firstOrNull()?.updatedAt ?: folder.updatedAt,
            summaryTitle = m.firstOrNull()?.title,
            // Early-exiting hash lookups over the pre-built snapshot — never a
            // per-member entry into the badge store.
            anyPaused = freshBadgedIds.isNotEmpty() && m.any { it.id in freshBadgedIds },
            anyActive = activeSessionIds.isNotEmpty() && m.any { it.id in activeSessionIds },
            anyUnread = unreadIds.isNotEmpty() && m.any { it.id in unreadIds },
            anyAwaitingAnswer = awaitingIds.isNotEmpty() && m.any { it.id in awaitingIds },
            anyAwaitingSchedule = awaitingScheduleIds.isNotEmpty() && m.any { it.id in awaitingScheduleIds },
            tileMembers = m.asSequence()
                .filter { !it.isChild }
                .sortedByDescending { it.updatedAt }
                .take(MEMBER_TILE_MAX)
                .map { FolderTileMember(it.category) }
                .toList(),
            activeCategory = if (activeSessionIds.isEmpty()) null else m.asSequence()
                .filter { it.id in activeSessionIds }
                // Same "newest" as the tile; a chat wins over a sub agent.
                .sortedWith(compareBy<ChatSessionEntity> { it.isChild }.thenByDescending { it.updatedAt })
                .firstOrNull()?.category,
        )
    }

    val pinnedFirst = blocks.filter { it.folder.isPinned } + blocks.filter { !it.folder.isPinned }
    return pinnedFirst to ungrouped
}

private fun groupSessionsByDate(sessions: List<ChatSessionEntity>): List<Pair<DatePeriod, List<ChatSessionEntity>>> {
    val pinned = sessions.filter { it.pinnedAt != null }.sortedByDescending { it.pinnedAt }
    val unpinned = sessions.filter { it.pinnedAt == null }
    val grouped = unpinned.groupBy { datePeriod(it.updatedAt) }
    val result = mutableListOf<Pair<DatePeriod, List<ChatSessionEntity>>>()
    if (pinned.isNotEmpty()) {
        result.add(DatePeriod.PINNED to pinned)
    }
    for (period in DatePeriod.entries) {
        if (period == DatePeriod.PINNED) continue
        grouped[period]?.let { result.add(period to it) }
    }
    return result
}

private fun relativeDate(context: Context, timestamp: Long): String {
    val now = System.currentTimeMillis()
    val diff = now - timestamp
    val seconds = TimeUnit.MILLISECONDS.toSeconds(diff)
    val minutes = TimeUnit.MILLISECONDS.toMinutes(diff)
    val hours = TimeUnit.MILLISECONDS.toHours(diff)

    if (seconds < 60) return context.getString(R.string.time_just_now)
    if (minutes < 60) return context.getString(R.string.time_minutes_ago, minutes.toInt())
    if (hours < 24) return context.getString(R.string.time_hours_ago, hours.toInt())

    val dateCal = Calendar.getInstance().apply { time = Date(timestamp) }
    val yesterdayCal = Calendar.getInstance().apply { add(Calendar.DAY_OF_YEAR, -1) }
    if (dateCal.get(Calendar.YEAR) == yesterdayCal.get(Calendar.YEAR) &&
        dateCal.get(Calendar.DAY_OF_YEAR) == yesterdayCal.get(Calendar.DAY_OF_YEAR)
    ) {
        return context.getString(R.string.time_yesterday)
    }

    val days = TimeUnit.MILLISECONDS.toDays(diff)
    if (days < 7) {
        // T172: device-locale weekday names via java.text.DateFormatSymbols.
        val dayNames = java.text.DateFormatSymbols(java.util.Locale.getDefault()).weekdays
        return dayNames[dateCal.get(Calendar.DAY_OF_WEEK)]
    }

    val month = dateCal.get(Calendar.MONTH) + 1
    val day = dateCal.get(Calendar.DAY_OF_MONTH)
    return "$month/$day"
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class, androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
fun SessionListScreen(
    chatRepository: ChatRepository,
    providerRepository: ProviderRepository,
    onSessionClick: (String) -> Unit,
    onNewChat: (String) -> Unit,
    onSettingsClick: () -> Unit,
    onAddProviderClick: () -> Unit = {},
    onSelectModelsClick: () -> Unit = {},
    onRestoreBackupClick: () -> Unit = {},
    onTerminalClick: () -> Unit = {},
    onRootfsClick: () -> Unit = {},
    // [T-android-scheduled-tasks-design] Entry to the scheduled-tasks list.
    onScheduledTasksClick: () -> Unit = {},
    /**
     * [FEAT-261126-02] Long-press > Schedule > <mode>: open the new-task editor
     * for that chat in that mode. Null hides the Schedule submenu.
     */
    onScheduleSession: ((sessionId: String, kind: com.openminis.app.ui.scheduled.ScheduledTargetKind) -> Unit)? = null,
    /** [FEAT-261021-07] A network pill under the title: opens that Settings > Network page (a route). */
    onNetworkPageClick: (String) -> Unit = {},
    /**
     * [T-android-tablet-split] The session currently shown in the detail pane,
     * highlighted in the list. Non-null only in two-pane (tablet) mode — in
     * single-pane the list is never on screen next to a chat, so there is
     * nothing to reflect and the parameter stays null, leaving phone rendering
     * byte-identical to before.
     *
     * Deliberately NOT read from the nav back stack: in two-pane mode the
     * detail pane is owned by the ListDetail pane navigator, not by a NavHost
     * entry, so the back stack does not know what the detail is showing.
     *
     * A draft ("__new__…") id never matches a persisted row, so a new chat
     * highlights nothing — which is the intended behaviour (iOS parity: the
     * list has no selection until the draft is saved).
     */
    selectedSessionId: String? = null,
    /** [PAR-261101-13] What the empty detail column should say. */
    onDetailPlaceholderKind: (com.openminis.app.ui.navigation.SplitDetailPlaceholderKind) -> Unit = {},
    /**
     * [FIX-261127-03] The session rows as drawn, in sidebar order (Pinned as
     * drawn, open folders' shown rows, date groups). The two-pane scaffold
     * picks from it where to land when the shown chat is deleted.
     */
    onVisibleSessions: (List<com.openminis.app.ui.navigation.DeleteLanding.Row>) -> Unit = {},
    /**
     * [T-android-draft-placeholder-row] Id of an unsaved draft the detail pane
     * is showing. Renders a synthetic "New Chat / No messages yet" row at the
     * top so the two-pane list always has a row matching the chat on screen.
     *
     * The row is a pure view construct with no database backing: a session is
     * created only by `ChatViewModel.ensureSession()` on the first send, so an
     * abandoned draft simply stops being passed here and the row disappears —
     * nothing to clean up. Mirrors iOS `ContentView.displaySessions`, which
     * prepends the same placeholder in split mode.
     */
    draftPlaceholderId: String? = null,
) {
    val context = LocalContext.current
    // T46: hoist VM ownership to the NavBackStackEntry's ViewModelStore so
    // [searchQuery] / [isSearchActive] survive navigation. The previous
    // `remember {}` scoping tied the VM to the composable's lifetime — pushing
    // to chat detail destroyed it, then pop-back rebuilt a fresh VM with
    // empty search state. Mirrors iOS where ContentView's `@State searchText`
    // survives a NavigationLink push because the parent view never unmounts.
    val viewModel: SessionListViewModel = androidx.lifecycle.viewmodel.compose.viewModel(
        factory = SessionListViewModel.factory(chatRepository, providerRepository, context),
    )
    val persistedSessions by viewModel.displayedSessions.collectAsState()
    // [T-android-draft-placeholder-row] Prepend the synthetic draft row. Built
    // here rather than in the ViewModel precisely because it must never reach
    // the database or the repository's flows — it exists for exactly as long
    // as the detail pane holds an unsaved draft, and vanishes on its own when
    // the user switches away without sending. Mirrors iOS displaySessions.
    val sessions = remember(persistedSessions, draftPlaceholderId) {
        val draftId = draftPlaceholderId
        if (draftId == null || persistedSessions.any { it.id == draftId }) {
            persistedSessions
        } else {
            val now = System.currentTimeMillis()
            listOf(
                com.openminis.app.data.db.ChatSessionEntity(
                    id = draftId,
                    // Left null so the row falls through to the same
                    // "New Chat" default a titleless persisted session uses.
                    title = null,
                    modelId = "",
                    createdAt = now,
                    updatedAt = now,
                    folderId = null,
                ),
            ) + persistedSessions
        }
    }
    val isInitialLoadComplete by viewModel.isInitialLoadComplete.collectAsState()
    val isSearchActive by viewModel.isSearchActive.collectAsState()
    val searchQuery by viewModel.searchQuery.collectAsState()
    val isSearching by viewModel.isSearching.collectAsState()
    val searchSnippets by viewModel.searchSnippets.collectAsState()
    val isSelecting by viewModel.isSelecting.collectAsState()
    val selectedIds by viewModel.selectedIds.collectAsState()
    val regeneratingIds by viewModel.regeneratingIds.collectAsState()
    val providerConfig by providerRepository.config.collectAsState()
    val hasProviders = providerConfig.instances.isNotEmpty()
    val hasGroups = providerConfig.modelGroups.isNotEmpty()
    // [T-android-startup-config-stall] Provider config now loads off-thread, so
    // for a brief startup window `providerConfig` is the empty placeholder.
    // Gate the onboarding/list render on this too (alongside the sessions
    // initial-load flag) so an existing user with providers but zero sessions
    // doesn't flash the "add a provider" onboarding before the real config emits.
    val configLoaded by providerRepository.configLoaded.collectAsState()
    val scope = rememberCoroutineScope()
    val isDark = ChatColors.isDark

    // [T-android-search-focus-sticky] When the user opens search but types
    // nothing (or only whitespace) and then navigates into a chat, the
    // VM-backed search state survives the navigation, so on return the search
    // bar is still open and focused — the user has to manually tap the X to
    // close it. Collapse search BEFORE navigating when the query is blank;
    // keep it (query + results) when there's a real query so returning lands
    // back on the same search. Collapsing flips isSearchActive false, which
    // removes the search TextField from composition and releases its focus.
    fun exitSearchIfQueryBlank() {
        if (viewModel.isSearchActive.value && viewModel.searchQuery.value.isBlank()) {
            viewModel.searchQuery.value = ""
            viewModel.isSearchActive.value = false
        }
    }

    // [T-android-new-chat-shortcut] Ctrl/⌘+F, raised at the split scaffold's
    // root so it fires from either pane. Opening the search is all that is
    // needed — the field takes focus on its own when it enters composition
    // (see the LaunchedEffect on the search TextField).
    //
    // `drop(1)` skips the counter's current value: collecting a StateFlow
    // replays it immediately, which would spring the search open every time
    // this screen recomposed into view after any earlier shortcut press.
    val searchRequests = com.openminis.app.ui.navigation.SessionSearchRequest.requests
    LaunchedEffect(Unit) {
        searchRequests.drop(1).collect {
            viewModel.isSearchActive.value = true
        }
    }
    // Wrapped navigation callbacks: run the search-collapse check first, then
    // navigate. Used everywhere a session tap / new-chat creation navigates.
    // [T-session-paused-badge-active-false-positive] Do NOT clear the PAUSED
    // badge on open: merely opening an interrupted session does not resolve it.
    // The badge is now driven by ChatViewModel's canResume flow — it clears only
    // when the interruption is actually resolved (Resume tapped / new message
    // sent / loop completed), and the ChatViewModel re-asserts it on load if the
    // session is still interrupted. Clearing here just caused a flicker.
    val imeVisible = WindowInsets.isImeVisible
    val dropContext = LocalContext.current
    val onSessionClickGuarded: (String) -> Unit = { id ->
        // [PAR-261101-13] Taken here, before the push hides the keyboard: back
        // from a result raises it again only if it was up when the user left.
        viewModel.searchKeyboardOnReturn =
            if (viewModel.isSearchActive.value) imeVisible else null
        // [FEAT-261112-04] A result that quotes a message opens the chat on
        // that message; a title-only result and every open outside a search
        // leave no request, so the chat opens where it always did.
        if (viewModel.isSearchActive.value && viewModel.searchSnippets.value[id] != null) {
            com.openminis.app.ui.chat.search.ChatSearchJumpRequests.request(id, SessionSearch.searchTerms(viewModel.searchQuery.value))
        } else {
            com.openminis.app.ui.chat.search.ChatSearchJumpRequests.clear()
        }
        exitSearchIfQueryBlank()
        onSessionClick(id)
    }
    val onNewChatGuarded: (String) -> Unit = { id -> exitSearchIfQueryBlank(); onNewChat(id) }

    var showDeleteDialog by remember { mutableStateOf(false) }
    var deleteTargetId by remember { mutableStateOf<String?>(null) }
    // [T-android-session-grouping] Group management dialogs.
    var folderToRename by remember { mutableStateOf<FolderEntity?>(null) }
    var folderToDissolve by remember { mutableStateOf<FolderEntity?>(null) }
    // iOS "Delete Group & N Sessions" — pair carries the member count so the
    // confirmation can restate the consequence.
    var folderToDelete by remember { mutableStateOf<Pair<FolderEntity, Int>?>(null) }
    var showBulkDeleteDialog by remember { mutableStateOf(false) }
    // [T-android-session-multi-export] Multi-select export: progress while it
    // runs, then the summary (several sessions) before the share sheet.
    var multiExportProgress by remember { mutableStateOf<Pair<Int, Int>?>(null) }
    var multiExportResult by remember { mutableStateOf<com.openminis.app.share.SessionExporter.Result?>(null) }
    var showOverflowMenu by remember { mutableStateOf(false) }
    var editSession by remember { mutableStateOf<ChatSessionEntity?>(null) }
    var showBrowserSheet by remember { mutableStateOf(false) }
    var showBrowserSettings by remember { mutableStateOf(false) }
    val browserTabPool = remember { com.openminis.app.browser.BrowserTabPool(context) }

    // [T-android-session-grouping] Groups are pulled out FIRST; only the
    // leftovers go through date bucketing. Assembly order below is
    // Pinned → group block → date buckets, matching iOS.
    val folders by viewModel.folders.collectAsState()
    // A filtered search can show nothing, which says nothing about the history.
    val hasConversations = isSearchActive || persistedSessions.isNotEmpty() || folders.isNotEmpty()
    LaunchedEffect(isInitialLoadComplete, hasConversations) {
        onDetailPlaceholderKind(
            com.openminis.app.ui.navigation.splitDetailPlaceholderKind(isInitialLoadComplete, hasConversations),
        )
    }
    // [T-android-groups-collapsed-on-launch] In memory only: null (all
    // collapsed) on every cold start.
    val expandedFolderId by viewModel.expandedFolderId.collectAsState()
    val folderMemberCounts by viewModel.folderMemberCounts.collectAsState()
    val groupPickerRequest by viewModel.groupPickerRequest.collectAsState()
    // [T-search-folder-expand] A result set on screen (iOS searchResultsActive:
    // a real query whose results have arrived) is grouped by folder, every
    // folder in it open with its matches. Until the first results arrive the
    // group cards stay out: padding a pending result set with every group is
    // noise, not structure.
    val searchResultsReady by viewModel.searchResultsReady.collectAsState()
    val searchMatchedFolderIds by viewModel.searchMatchedFolderIds.collectAsState()
    val searchResultsActive = isSearchActive && searchQuery.isNotBlank() && searchResultsReady
    // [T-search-folder-pages] Kept apart from folderPages (the normal list's).
    val searchFolderPages by viewModel.searchFolderPages.collectAsState()
    // [T-search-folder-collapse] Folded for this search only; never saved.
    val searchCollapsedFolderIds by viewModel.searchCollapsedFolderIds.collectAsState()
    val showFolderBlock = !isSearchActive || searchQuery.isBlank() || searchResultsActive
    // [T-android-group-pause-badge-restamp] Snapshot the fresh-badge set ONCE
    // per grouping pass (iOS does the same in computeGroupedSessionIDs). The
    // set itself is the recomposition key: as badges age past the 24h window
    // the set recomputed on the next ambient refresh differs and the cards
    // re-derive — which is exactly the "picked up on the next refresh rather
    // than by a dedicated timer" semantics iOS documents. `sessionBadges` is
    // collected so a push/remove re-enters this block promptly.
    // `revision` is keyed alongside the queue map because a pure RE-STAMP
    // (badge already at the head of its queue) leaves `byId` equals-identical
    // and is therefore conflated away — yet it can flip a card from stale to
    // fresh. See SessionBadgeStore.revision.
    val sessionBadges by com.openminis.app.service.SessionBadgeStore.byId.collectAsState()
    val badgeRevision by com.openminis.app.service.SessionBadgeStore.revision.collectAsState()
    val freshBadgedIds = remember(sessionBadges, badgeRevision) {
        com.openminis.app.service.SessionBadgeStore
            .freshCornerBadgeSessionIds(GROUP_BADGE_FRESH_WINDOW_MS)
    }
    // [T-android-group-running-ring] Live running set, so a collapsed group
    // can show that one of its members is still working. Keyed into the
    // partition memo — without it the blocks would keep a stale snapshot and
    // the ring would never appear or never clear.
    // [T-android-sidebar-subagent-running] A session is working if it is
    // streaming OR it has sub agents running on its behalf. The second half is
    // invisible to the streaming tracker: a sub agent registers activity under
    // its own hidden child session id, which no row here carries, so a
    // conversation that had delegated everything out went dark while its work
    // continued.
    // [T-scheduled-active-session-android] Both halves (and a chat waiting on
    // its own scheduled task) now come from the tracker's one "processing" set.
    // [FIX-261124-06] Folder and group rings spin for work only; a chat only
    // waiting for its scheduled task does not make its folder spin.
    val activeSessionIds by SessionActivityTracker.spinningSessions.collectAsState()
    // [UI-261023-07] Chats with an unread reply, for the group tile's dot.
    val unreadIds by com.openminis.app.service.SessionUnreadStore.ids.collectAsState()
    // [PAR-261028-04] Chats with a user_ask card waiting, for the group tile.
    val awaitingIds by com.openminis.app.agent.userask.UserAskCenter.awaitingSessionIds.collectAsState()
    // [FIX-261124-08] Chats only waiting for their scheduled task, for the
    // collapsed group tile's clock badge.
    val awaitingScheduleIds by SessionActivityTracker.awaitingScheduleSessions.collectAsState()
    // [T-folder-pages] Pages per open folder. The folder block is not built in
    // search, so a search neither reads nor resets these: leaving search shows
    // the list where it was.
    val folderPages by viewModel.folderPages.collectAsState()
    // [PAR-261117-01] The folders opened in select mode; a fold of its own.
    val selectExpandedFolderIds by viewModel.selectExpandedFolderIds.collectAsState()
    val revealIds = remember(selectedSessionId) { setOfNotNull(selectedSessionId) }
    val folderPartition = remember(
        sessions, folders, expandedFolderId, showFolderBlock, freshBadgedIds, activeSessionIds, unreadIds,
        awaitingIds, awaitingScheduleIds, folderPages, isSelecting, revealIds, searchResultsActive, searchMatchedFolderIds, searchFolderPages,
        searchCollapsedFolderIds, selectExpandedFolderIds,
    ) {
        if (showFolderBlock) {
            partitionByFolder(
                sessions, folders, expandedFolderId, freshBadgedIds, activeSessionIds,
                unreadIds = unreadIds,
                awaitingIds = awaitingIds,
                awaitingScheduleIds = awaitingScheduleIds,
                folderPages = folderPages,
                showAllMembers = isSelecting,
                revealIds = revealIds,
                searchResultsActive = searchResultsActive,
                searchMatchedFolderIds = if (searchResultsActive) searchMatchedFolderIds else emptySet(),
                searchFolderPages = if (searchResultsActive) searchFolderPages else emptyMap(),
                searchCollapsedFolderIds = if (searchResultsActive) searchCollapsedFolderIds else emptySet(),
                selectExpandedFolderIds = selectExpandedFolderIds.takeIf {
                    SelectModeFolders.applies(isSelecting, searchResultsActive)
                },
            )
        } else emptyList<FolderGroupBlock>() to sessions
    }
    // [T-folder-pages] A page a reveal opened stays open once the selection
    // moves on (iOS commitRevealedFolderPages): the rows the user was looking
    // at must not vanish under them. Only the normal list builds blocks, so a
    // search or select pass is never written back.
    LaunchedEffect(folderPartition) {
        if (searchResultsActive) return@LaunchedEffect
        for (b in folderPartition.first) {
            if (!b.isCollapsed && b.pagesShown > (folderPages[b.folder.id] ?: 1)) {
                viewModel.keepFolderPages(b.folder.id, b.pagesShown)
            }
        }
    }
    val folderBlocks = folderPartition.first
    val groupedSessions = remember(folderPartition) { groupSessionsByDate(folderPartition.second) }

    // [T-android-folder-accordion-anchor] Assembly order (Pinned → groups →
    // date buckets) hoisted OUT of the LazyColumn body so the scroll-anchor
    // effect and the mini-bar can reconstruct each folder header's flat item
    // index. MUST stay in lockstep with the item builder below — same data,
    // same order, one item per header/row.
    // [PAR-261028-08] The Unread section at the top (iOS FEAT-261024-04 /
    // FEAT-261024-06 / FEAT-261025-01): mirror rows of unread chats - each
    // keeps its own row in place - then the read ones kept, dimmed. Off while
    // searching or selecting (one selectable row per chat).
    val pinnedFirst = groupedSessions.firstOrNull()?.first == DatePeriod.PINNED
    // [FEAT-261115-17] The Pinned group as drawn: its header alone while the
    // section is folded (PinnedSectionFold; never in search or selection).
    val leadingDateGroups = if (pinnedFirst) {
        PinnedSectionFold.drawn(groupedSessions.take(1), listMode = !isSearchActive && !isSelecting)
    } else emptyList()
    val trailingDateGroups = if (pinnedFirst) groupedSessions.drop(1) else groupedSessions
    // [FIX-261127-03] Same data and order as the item builder below.
    val visibleLandingRows = remember(leadingDateGroups, folderBlocks, trailingDateGroups, sessions) {
        fun row(s: ChatSessionEntity) = com.openminis.app.ui.navigation.DeleteLanding.Row(s.id, s.updatedAt)
        val byId = sessions.associateBy { it.id }
        com.openminis.app.ui.navigation.DeleteLanding.visibleOrder(
            pinned = leadingDateGroups.flatMap { it.second }.map(::row),
            folders = folderBlocks.map { b -> b.isCollapsed to b.ids.mapNotNull { byId[it] }.map(::row) },
            dated = trailingDateGroups.flatMap { it.second }.map(::row),
        )
    }
    LaunchedEffect(visibleLandingRows) { onVisibleSessions(visibleLandingRows) }

    val unreadSnapshot by com.openminis.app.service.SessionUnreadStore.state.collectAsState()
    val unreadEnabled by rememberAppearancePref { it.getBoolean(com.openminis.app.ui.settings.KEY_UNREAD_SECTION_ENABLED, true) }
    val unreadMaxVisible by rememberAppearancePref {
        it.getInt(com.openminis.app.ui.settings.KEY_UNREAD_SECTION_MAX_VISIBLE, com.openminis.app.ui.settings.UNREAD_SECTION_DEFAULT_SIZE)
    }
    val unreadCollapsed by rememberAppearancePref { it.getBoolean(com.openminis.app.ui.settings.KEY_UNREAD_SECTION_COLLAPSED, false) }
    var unreadShowAll by androidx.compose.runtime.saveable.rememberSaveable { mutableStateOf(false) }
    // [PAR-261028-09] Pinned rows + groups as drawn (a pinned group member is
    // inside its group): the section shows only above ACTIVATION_THRESHOLD.
    // Counted from the data, not from what is drawn: folding Pinned must not
    // take the section away.
    val unreadAnchorCount = (if (pinnedFirst) groupedSessions.first().second.size else 0) + folderBlocks.size
    val unreadListMode = !isSearchActive && !isSelecting
    val unreadFoldersLoaded by viewModel.foldersLoaded.collectAsState()
    // Report the gate only from the list as loaded: before the first rows and
    // groups arrive it reads as closed and would drop the kept read rows.
    if (unreadListMode && isInitialLoadComplete && unreadFoldersLoaded) {
        val retaining = unreadEnabled && UnreadPartition.isActive(unreadAnchorCount)
        LaunchedEffect(retaining) { com.openminis.app.service.SessionUnreadStore.setRetainingReadRows(retaining) }
    }
    // [FIX-261125-RECENTORDER] The chat open beside the list keeps its place
    // in Recent until it is left (RecentHold). `selectedSessionId` is set by
    // the scaffold only while both panes show, so a phone never holds. The
    // hold is captured from the snapshot behind the section ON SCREEN
    // (unreadShownSnap, updated whenever a batch is applied below), so the
    // markRead that opening the chat fires cannot leak into it.
    val unreadShownSnap = remember { arrayOf(unreadSnapshot) }
    val recentSessionIds = remember(sessions) { sessions.mapTo(HashSet()) { it.id } }
    val recentHoldId = RecentHold.holdableId(selectedSessionId, recentSessionIds)
    // Mark All as Read / Undo / the row menu's mark on the open chat take the
    // hold again from the store as it now is (RecentHold.requestRecapture).
    val recentRecapture by RecentHold.recaptures.collectAsState()
    val recentHoldState = remember { arrayOf(RecentHold.State(seenSeq = RecentHold.recaptures.value.seq)) }
    val recentHold = RecentHold.step(
        recentHoldState[0], recentHoldId, recentRecapture, unreadShownSnap[0],
        com.openminis.app.service.SessionUnreadStore.state.value,
    ).also { recentHoldState[0] = it }.frozen
    val unreadEffective = RecentHold.overlay(unreadSnapshot, recentHold)
    // [FEAT-261127-RECENT12H] Which Recent rows show depends on the clock too
    // (the last hour is never capped): recompute when the earliest row leaves
    // that hour. The 12-hour exit comes from the store's own expiry timer.
    var recentClockTick by remember { mutableIntStateOf(0) }
    if (HomeSection.RECENT) {
        val nextBoundaryMs = remember(unreadEffective, recentClockTick) {
            UnreadPartition.nextHourBoundary(
                (unreadEffective.unread.values + unreadEffective.activeAt.values).map { it / 1000.0 },
                System.currentTimeMillis() / 1000.0,
            )?.let { (it * 1000).toLong() }
        }
        LaunchedEffect(nextBoundaryMs) {
            val at = nextBoundaryMs ?: return@LaunchedEffect
            kotlinx.coroutines.delay((at - System.currentTimeMillis()).coerceAtLeast(0L) + 50L)
            recentClockTick++
        }
    }
    val unreadTarget = remember(
        sessions, folders, unreadEffective, unreadEnabled, unreadMaxVisible, unreadCollapsed, unreadShowAll,
        unreadListMode, unreadAnchorCount, recentClockTick,
    ) {
        val snap = unreadEffective
        val members = sessions.asSequence()
            .filter {
                it.id in snap.unread || it.id in snap.readAt ||
                    (HomeSection.RECENT && (it.id in snap.activeAt || it.id in snap.running))
            }
            .map { UnreadPartition.Session(it.id, it.updatedAt.toDouble(), it.pinnedAt != null, it.folderId, it.isChild) }
            .toList()
        val sectionFolders = folders.map { UnreadPartition.Folder(it.id, it.name) }
        // [FEAT-261107-09] TEMPORARILY the Recent section (HomeSection.RECENT).
        if (HomeSection.RECENT) UnreadPartition.partitionRecent(
            sessions = members,
            folders = sectionFolders,
            // Seconds, like the windows and `now` below (the order is the same).
            unread = snap.unread.mapValues { it.value / 1000.0 },
            activeAt = snap.activeAt.mapValues { it.value / 1000.0 },
            running = snap.running,
            searchActive = !unreadListMode,
            enabled = unreadEnabled,
            maxVisible = unreadMaxVisible,
            collapsed = unreadCollapsed,
            showAll = unreadShowAll,
            anchorCount = unreadAnchorCount,
            // [FEAT-261127-RECENT12H] The Android rule (12 hours, at most
            // RECENT_CAP rows, the last hour uncapped) in place of maxVisible.
            // A chat waiting for its scheduled task and the chat held open
            // beside the list (RecentHold) never age out here.
            now = System.currentTimeMillis() / 1000.0,
            keep = snap.scheduledWaiting + listOfNotNull(recentHold?.id),
        ).section
        else UnreadPartition.partition(
            sessions = members,
            folders = sectionFolders,
            unread = snap.unread.mapValues { it.value.toDouble() },
            readAt = snap.readAt.mapValues { it.value.toDouble() },
            searchActive = !unreadListMode,
            enabled = unreadEnabled,
            maxVisible = unreadMaxVisible,
            collapsed = unreadCollapsed,
            showAll = unreadShowAll,
            anchorCount = unreadAnchorCount,
        ).section
    }
    // [PAR-261028-09] What the list shows lags the target by one coalesced
    // batch (UnreadBatch): a burst of replies lands as one animated change,
    // and never under a moving finger. Search / select / the switch apply at
    // once, as does anything while the app is not in front (no one watches).
    val listState = rememberLazyListState()
    val unreadLifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    var unreadSection by remember { mutableStateOf(unreadTarget) }
    var unreadPlan by remember { mutableStateOf(UnreadBatch.Plan(emptySet(), false)) }
    var unreadBatchId by remember { mutableIntStateOf(0) }
    val unreadPendingSince = remember { longArrayOf(0L) }
    // The settings the last batch was built with: a change to the first two
    // swaps the section without motion, to the last two (the user's own fold
    // / Show N More tap) animates at once, without the coalescing wait.
    val unreadAppliedKey = remember { arrayOf<Any?>(unreadListMode, unreadEnabled, unreadCollapsed, unreadShowAll) }
    LaunchedEffect(unreadTarget) {
        // [FIX-261125-RECENTORDER] The snapshot this target was built from.
        val targetSnap = unreadEffective
        if (unreadTarget == unreadSection) {
            unreadShownSnap[0] = targetSnap
            unreadPendingSince[0] = 0L
            return@LaunchedEffect
        }
        val immediate = unreadAppliedKey[0] != unreadListMode || unreadAppliedKey[1] != unreadEnabled ||
            !unreadLifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)
        val userTap = unreadAppliedKey[2] != unreadCollapsed || unreadAppliedKey[3] != unreadShowAll
        if (!immediate && !userTap) {
            val now = android.os.SystemClock.uptimeMillis()
            if (unreadPendingSince[0] == 0L) unreadPendingSince[0] = now
            kotlinx.coroutines.delay(UnreadBatch.waitMs(unreadPendingSince[0], now))
            kotlinx.coroutines.withTimeoutOrNull(UnreadBatch.SCROLL_DEFER_MAX_MS) {
                androidx.compose.runtime.snapshotFlow { listState.isScrollInProgress }.first { !it }
            }
        }
        unreadPlan = if (immediate) UnreadBatch.Plan(emptySet(), true)
            else UnreadBatch.plan(unreadSection, unreadTarget, com.openminis.app.ui.chat.animationsDisabled(context))
        // A list resting at the top stays at the top when the section
        // appears: LazyColumn anchors on the first visible key (the Pinned
        // header), which would leave the new items above the viewport.
        val atTop = listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset == 0
        val appearing = unreadSection == null && unreadTarget != null
        unreadBatchId++
        unreadSection = unreadTarget
        unreadShownSnap[0] = targetSnap
        if (atTop && appearing) listState.requestScrollToItem(0)
        unreadAppliedKey[0] = unreadListMode
        unreadAppliedKey[1] = unreadEnabled
        unreadAppliedKey[2] = unreadCollapsed
        unreadAppliedKey[3] = unreadShowAll
        unreadPendingSince[0] = 0L
    }
    // Header + rows + "Show N More": the items the section puts above the rest.
    val unreadItemCount = unreadSection?.let { 1 + it.rows.size + (if (it.hiddenCount > 0) 1 else 0) } ?: 0
    val snackbarHostState = remember { androidx.compose.material3.SnackbarHostState() }

    val folderHeaderIndices = remember(leadingDateGroups, folderBlocks, unreadItemCount) {
        buildMap {
            // [PAR-261028-08] The Unread section's items come first.
            var idx = unreadItemCount
            leadingDateGroups.forEach { (_, rows) -> idx += 1 + rows.size }
            if (folderBlocks.isNotEmpty()) {
                idx += 1 // the "分组" section header item
                folderBlocks.forEach { b ->
                    put(b.folder.id, idx)
                    // [T-folder-pages] + the "Show N more" row while members are hidden.
                    idx += 1 + b.ids.size + (if (b.hiddenCount > 0) 1 else 0)
                }
            }
        }
    }

    // [T-android-newchat-list-autoscroll] Hoisted scroll state so the VM's
    // new-session signal can drive it. The list is ORDER BY updated_at DESC,
    // so a freshly-used session lands at index 0 (top of the TODAY bucket).
    // But the LazyColumn retains its scroll offset across navigation (open
    // chat → back), so if the user had scrolled down, the new session sits
    // above the viewport and they have to scroll up to find it (Jackson 41429).
    //
    // The new-session DETECTION lives in the VM (retained across navigation)
    // because the list composable is disposed during the chat-detail push — a
    // composable-scoped tracker would reset its baseline on pop-back and miss
    // the new session that appeared while we were in the chat. Here we just
    // collect the one-shot event and scroll, skipping it during search (which
    // reorders the list) and selection mode (so it can't fight #765 multi-select).
    // (listState is declared above, with the Unread section's batching.)
    LaunchedEffect(Unit) {
        viewModel.newTopSessionEvent.collect {
            if (!viewModel.isSearchActive.value && !viewModel.isSelecting.value) {
                listState.animateScrollToItem(0)
            }
        }
    }

    // [T-android-folder-accordion-anchor] Port of iOS toggleFolderCollapsed's
    // scroll correction. Opening folder B closes folder A (accordion); when A
    // sat ABOVE B with a long member list, A's rows vanish and B slides up —
    // often clean off the top edge, leaving the user staring at the wrong part
    // of the list. MINIMAL correction, not "scroll to top": after the
    // structural change lands (two frames — same reason iOS defers a runloop
    // turn: measuring now would read pre-collapse geometry), scroll B's header
    // back only if it actually LEFT the viewport. Expand-only — collapsing is
    // self-anchoring (the tapped header stays under the finger).
    var pendingExpandFolderId by remember { mutableStateOf<String?>(null) }
    val densityForAnchor = LocalDensity.current
    LaunchedEffect(pendingExpandFolderId) {
        val fid = pendingExpandFolderId ?: return@LaunchedEffect
        withFrameNanos {}
        withFrameNanos {}
        val key = "folder_$fid"
        val layout = listState.layoutInfo
        val item = layout.visibleItemsInfo.firstOrNull { it.key == key }
        // 8dp slack so a header sitting exactly on the boundary isn't judged
        // off-screen by a sub-pixel rounding difference.
        val slack = with(densityForAnchor) { 8.dp.toPx() }.toInt()
        val offscreen = item == null ||
            // 0, not viewportStartOffset: that one is behind the top bar.
            item.offset < -slack ||
            item.offset + item.size > layout.viewportEndOffset + slack
        if (offscreen) {
            folderHeaderIndices[fid]?.let { listState.animateScrollToItem(it) }
        }
        pendingExpandFolderId = null
    }

    // [T-android-folder-minibar] Port of iOS folderMiniBar: when an EXPANDED
    // group's header scrolls off the TOP, float a capsule with the group's
    // icon + name (tap → jump back to the header) and a circled chevron (tap
    // → collapse). Derived straight from LazyListState — no visibility probes
    // needed: header offscreen-above ⇔ the first visible item's index is past
    // the header's reconstructed index. Suppressed in select mode (iOS guard).
    val miniBarBlock by remember(folderBlocks, folderHeaderIndices, isSelecting) {
        derivedStateOf {
            if (isSelecting) return@derivedStateOf null
            // [UI-261101-12] A row wholly behind the top bar is scrolled off.
            val infos = listState.layoutInfo.visibleItemsInfo.filter { it.offset + it.size > 0 }
            val first = infos.firstOrNull()?.index ?: return@derivedStateOf null
            // [T-search-folder-minibar] The block the reader is INSIDE: its
            // header is above the viewport and its last row (or its "Show N
            // more" row) is not. Search results open every folder, so "the
            // first open folder" named and folded the wrong one; and past the
            // block's end (the date buckets) there is no folder to name.
            val block = folderBlocks.firstOrNull { b ->
                if (b.isCollapsed || b.ids.isEmpty()) return@firstOrNull false
                val headerIdx = folderHeaderIndices[b.folder.id] ?: return@firstOrNull false
                val lastIdx = headerIdx + b.ids.size + (if (b.hiddenCount > 0) 1 else 0)
                first in (headerIdx + 1)..lastIdx
            } ?: return@derivedStateOf null
            if (infos.any { it.key == "folder_${block.folder.id}" }) null else block
        }
    }

    // [T-android-scheduled-tasks-full] Live count of scheduled tasks for the
    // toolbar clock-icon badge. Observes the SharedPreferences-backed store so
    // the badge updates when tasks are added / removed without a manual refresh.
    // [T-android-scheduled-badge-enabled-only] Count only enabled tasks so the
    // badge reflects what's actually active — disabled tasks don't contribute,
    // and with none enabled the count is 0 (badge hidden by the >0 gate below).
    val scheduledTaskCount by remember {
        com.openminis.app.scheduled.ScheduledTaskStore(context).observe()
            .map { list -> list.count { it.enabled } }
    }.collectAsState(initial = 0)
    // [T-android-sched-badge-toggle] The user can hide the count from the
    // Scheduled Tasks screen's menu; the icon and its tap stay.
    val showScheduledBadge by remember {
        com.openminis.app.scheduled.ScheduledTaskStore(context).observeShowHomeBadge()
    }.collectAsState(initial = true)
    val scheduledBadgeCount = com.openminis.app.scheduled.ScheduledTaskStore
        .homeBadgeCount(scheduledTaskCount, showScheduledBadge)

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    if (isSelecting) {
                        Text(
                            if (selectedIds.isEmpty())
                                stringResource(R.string.sessionlist_select_title)
                            else
                                stringResource(R.string.sessionlist_n_selected, selectedIds.size),
                            fontWeight = FontWeight.Bold,
                            fontSize = 20.sp,
                        )
                    } else {
                        Column {
                            Text(
                                stringResource(R.string.app_name),
                                fontWeight = FontWeight.Bold,
                                fontSize = 20.sp,
                            )
                            // [FEAT-261021-07] Tailscale / proxy state; nothing when neither is set up.
                            NetworkStatusBadges(onOpen = onNetworkPageClick)
                        }
                    }
                },
                navigationIcon = {
                    if (isSelecting) {
                        MinisTextButton(onClick = { viewModel.clearSelection() }) {
                            Text(stringResource(R.string.cancel))
                        }
                    } else {
                        // [T-update-channels] Beta only: the update badge's
                        // third layer, derived - no state of its own.
                        val updateBadge by com.openminis.app.data.UpdateStateStore.hasUpdateBadge.collectAsState()
                        val updateChannel by com.openminis.app.data.UpdateStateStore.channel.collectAsState()
                        // [T-android-badge-clip] Badge outside the button's clip.
                        com.openminis.app.ui.components.BadgedIconButton(
                            onClick = onSettingsClick,
                            badge = if (com.openminis.app.data.UpdatePolicy.hasHomeBadge(updateBadge, updateChannel)) {
                                { Badge() }
                            } else {
                                null
                            },
                        ) {
                            Icon(Icons.Default.Settings, contentDescription = stringResource(R.string.sessionlist_settings))
                        }
                    }
                },
                actions = {
                    if (isSelecting) {
                        // [FIX-261025-07] Counts against the rows the list shows
                        // (search results during a search), as toggleSelectAll does.
                        val allSelected = allShownSelected(selectedIds, persistedSessions.mapTo(HashSet()) { it.id })
                        MinisTextButton(onClick = { viewModel.toggleSelectAll() }) {
                            Text(
                                stringResource(
                                    if (allSelected) R.string.sessionlist_deselect_all
                                    else R.string.sessionlist_select_all
                                )
                            )
                        }
                    } else {
                        // [T-android-scheduled-tasks-design] Scheduled-tasks entry,
                        // sits to the left of the Shell button on the home toolbar.
                        // [T-android-scheduled-tasks-full] Badge shows the count of
                        // scheduled tasks so the user can see at a glance how many
                        // are configured without opening the list.
                        // [T-android-badge-clip] The count badge used to sit INSIDE
                        // the IconButton, whose 40dp circle clip cut off its
                        // top-right corner; BadgedIconButton keeps it outside.
                        com.openminis.app.ui.components.BadgedIconButton(
                            onClick = onScheduledTasksClick,
                            badge = scheduledBadgeCount?.let { n ->
                                { com.openminis.app.ui.components.CountBadge(n) }
                            },
                        ) {
                            Icon(
                                Icons.Outlined.Schedule,
                                contentDescription = stringResource(R.string.sessionlist_scheduled_tasks),
                            )
                        }
                        // Shell menu (matching iOS trailing shell button: Terminal, Rootfs, Browser)
                        Box {
                            IconButton(onClick = { showOverflowMenu = true }) {
                                Icon(Icons.Outlined.Terminal, contentDescription = stringResource(R.string.sessionlist_shell))
                            }
                            MinisMenu(
                                expanded = showOverflowMenu,
                                onDismissRequest = { showOverflowMenu = false },
                                offset = DpOffset(0.dp, 0.dp),
                            ) {
                                if (sessions.isNotEmpty()) {
                                    DropdownMenuItem(
                                        text = { Text(stringResource(R.string.sessionlist_select_action)) },
                                        onClick = {
                                            showOverflowMenu = false
                                            viewModel.isSelecting.value = true
                                        },
                                        leadingIcon = {
                                            MenuItemIcon(MenuSymbols.ChecklistRtl)
                                        },
                                    )
                                    MinisMenuDivider()
                                }
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.sessionlist_shell_terminal)) },
                                    onClick = {
                                        showOverflowMenu = false
                                        onTerminalClick()
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Terminal)
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.sessionlist_rootfs_management)) },
                                    onClick = {
                                        showOverflowMenu = false
                                        onRootfsClick()
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Settings)
                                    },
                                )
                                MinisMenuDivider()
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.sessionlist_open_browser)) },
                                    onClick = {
                                        showOverflowMenu = false
                                        browserTabPool.ensureTabForUI()
                                        showBrowserSheet = true
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Language)
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.sessionlist_browser_settings)) },
                                    onClick = {
                                        showOverflowMenu = false
                                        showBrowserSettings = true
                                    },
                                    leadingIcon = {
                                        MenuItemIcon(MenuSymbols.Settings)
                                    },
                                )
                            }
                        }
                    }
                },
                // [UI-261101-12] ChatTopBarScrim, under the bar, is its surface.
                colors = androidx.compose.material3.TopAppBarDefaults.topAppBarColors(
                    containerColor = Color.Transparent,
                    scrolledContainerColor = Color.Transparent,
                ),
            )
        },
        // No default FAB — we draw dual FABs manually at bottom
        // [PAR-261028-08] Mark All as Read's Undo.
        snackbarHost = { androidx.compose.material3.SnackbarHost(snackbarHostState) },
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
        ) {
            // Main content — render an empty frame until the first DB
            // emission lands. Otherwise `sessions.isEmpty()` reads true for
            // the brief window before Room delivers real data and the
            // onboarding flashes on top of existing user history. Mirrors
            // iOS `didInitialLoad` on ContentView. The transition is usually
            // sub-200ms, so no spinner.
            val listBackdrop = rememberChatBackdrop()
            if (isInitialLoadComplete) Column(modifier = Modifier.fillMaxSize()) {
                // [T-search-folder-expand] A folder whose name matched is a result
                // even with no member: the list shows it rather than "no results".
                if (sessions.isEmpty() && !(searchResultsActive && folderBlocks.isNotEmpty())) {
                    if (isSearchActive && searchQuery.isNotBlank()) {
                        Box(
                            modifier = Modifier.fillMaxSize(),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = stringResource(R.string.search_no_results, searchQuery),
                                style = MaterialTheme.typography.bodyLarge,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    } else if (configLoaded) {
                        // Show the 3-step onboarding whenever there are no sessions —
                        // Step 3 (Start a Conversation) is the call-to-action after the
                        // user finishes Steps 1 and 2, so we must keep the landing
                        // visible even when hasProviders && hasGroups. Mirrors iOS
                        // ContentView.emptyState.
                        // [T-android-startup-config-stall] Gated on configLoaded so
                        // hasProviders/hasGroups reflect the real persisted config —
                        // otherwise a returning user with providers but no sessions
                        // would briefly see the "add a provider" step before the
                        // async config load emits. The list branch (sessions present)
                        // is intentionally NOT gated, so users with history still see
                        // it immediately without waiting on the config decode.
                        OnboardingLanding(
                            hasProviders = hasProviders,
                            hasGroups = hasGroups,
                            onAddProvider = onAddProviderClick,
                            onSelectModels = onSelectModelsClick,
                            onRestoreBackup = onRestoreBackupClick,
                            onStartConversation = {
                                scope.launch {
                                    val sessionId = viewModel.createNewSession()
                                    if (sessionId != null) onNewChatGuarded(sessionId)
                                }
                            },
                        )
                    }
                } else {
                    LazyColumn(
                        // [T-android-newchat-list-autoscroll] Hoisted state so
                        // the new-session autoscroll effect above can drive it.
                        state = listState,
                        // [UI-261101-12] Runs behind the top bar, as the chat's list does.
                        // [UI-261111-01] And behind the navigation bar, where
                        // HomeBottomGlass dissolves it instead of a hard cut.
                        modifier = Modifier
                            .extendBehindBars(padding.calculateTopPadding(), padding.calculateBottomPadding())
                            .chatBackdropSource(listBackdrop)
                            .fillMaxSize(),
                        // Leave space for bottom FAB row
                        contentPadding = androidx.compose.foundation.layout.PaddingValues(
                            top = padding.calculateTopPadding(),
                            bottom = homeListBottomPadding(96.dp, padding.calculateBottomPadding()),
                        ),
                    ) {
                        // T25: search-active path used to flatten the list and skip
                        // section headers entirely. Now reuses the same grouped
                        // rendering — `displayedSessions` is already filtered by
                        // the VM when active && query.isNotBlank, so the same
                        // groupSessionsByDate(sessions) computation produces
                        // header buckets over the filtered set.
                        // [T-android-session-grouping] Assembly: Pinned →
                        // groups → date buckets — pinnedFirst / leading /
                        // trailing are hoisted above the LazyColumn so the
                        // accordion anchor + mini-bar share them; keep the
                        // builder and folderHeaderIndices in lockstep.

                        // [T-android-session-grouping] Membership is "points at a
                        // group that exists", matching partitionByFolder. Hoisted
                        // out of the row so it is not rebuilt per item.
                        val existingFolderIds = folders.mapTo(HashSet()) { it.id }

                        fun androidx.compose.foundation.lazy.LazyListScope.renderSessionRows(
                            rows: List<ChatSessionEntity>,
                            // [T-android-folder-card-ios-parity] Folder members
                            // render as MIDDLE/BOTTOM segments of the group's
                            // welded container (iOS FolderMemberRowBackground);
                            // ungrouped rows stay full-bleed.
                            inFolder: Boolean = false,
                            // [T-folder-pages] False while a "Show N more" row
                            // follows: that row is the container's bottom then.
                            closesFolder: Boolean = true,
                        ) {
                            items(rows, key = { it.id }) { session ->
                                val activeQuery =
                                    if (isSearchActive && searchQuery.isNotBlank()) searchQuery else ""
                                val rowModifier = if (inFolder) {
                                    val isLast = closesFolder && session.id == rows.last().id
                                    Modifier
                                        .padding(
                                            start = LIST_GUTTER, end = LIST_GUTTER,
                                            bottom = if (isLast) 4.dp else 0.dp,
                                        )
                                        .folderSurface(
                                            segment = if (isLast) FolderSegment.BOTTOM
                                            else FolderSegment.MIDDLE,
                                            fill = folderFillColor(),
                                            edge = folderEdgeColor(),
                                        )
                                        // AFTER folderSurface so the drawn
                                        // fill/border stay outside the clip;
                                        // inside it, the row's press ripple is
                                        // shaped to the segment — square for
                                        // middles, bottom-rounded on the last
                                        // row so the highlight can't poke out
                                        // of the container's corners.
                                        .clip(
                                            if (isLast) {
                                                RoundedCornerShape(
                                                    bottomStart = 16.dp, bottomEnd = 16.dp,
                                                )
                                            } else {
                                                RoundedCornerShape(0.dp)
                                            },
                                        )
                                } else {
                                    Modifier
                                }
                                // animateItem gives the accordion its motion:
                                // member rows fade+slide over 250ms instead of
                                // popping — the iOS easeInOut(0.25) equivalent
                                // (monotonic tween on purpose; a spring's
                                // oscillation read as jitter on iOS).
                                Box(
                                    modifier = Modifier
                                        .animateItem(
                                            fadeInSpec = tween(250),
                                            fadeOutSpec = tween(250),
                                            placementSpec = tween(250),
                                        )
                                        .then(rowModifier),
                                ) {
                                SessionItemContent(
                                    session = session,
                                    isSelecting = isSelecting,
                                    selectedIds = selectedIds,
                                    onSessionClick = onSessionClickGuarded,
                                    onToggleSelect = { viewModel.toggleSelect(it) },
                                    onEnterSelect = { viewModel.enterSelection(it) },
                                    onPinToggle = { viewModel.togglePin(it) },
                                    onEditRequest = { editSession = it },
                                    onExportRequest = { s, fmt ->
                                        exportSession(context, s, chatRepository, scope, fmt)
                                    },
                                    onScheduleRequest = onScheduleSession,
                                    onRegenerateTitle = { viewModel.regenerateTitle(it) },
                                    onRegenerateIcon = { viewModel.regenerateIcon(it) },
                                    onDuplicate = { viewModel.duplicateSession(it) },
                                    onDeleteRequest = { id ->
                                        deleteTargetId = id
                                        showDeleteDialog = true
                                    },
                                    onMoveToGroup = { viewModel.requestGroupPicker(it) },
                                    onRemoveAutoFiled = { viewModel.removeAutoFiled(it) },
                                    isFiled = session.folderId != null &&
                                        session.folderId in existingFolderIds,
                                    isRegenerating = session.id in regeneratingIds,
                                    searchQuery = activeQuery,
                                    searchSnippet = searchSnippets[session.id],
                                    // Transparent so the folder container's
                                    // surface shows through member rows.
                                    //
                                    // [T-android-tablet-split] In two-pane mode
                                    // the row backing the detail pane is tinted,
                                    // giving the list the selected-row look iOS
                                    // gets free from `List(selection:)`.
                                    // primary@12% is the same treatment the
                                    // mention picker uses for its highlighted
                                    // row, so selection reads consistently.
                                    // Ordering matters: the folder-member case
                                    // stays transparent unless it is ALSO the
                                    // selected row, or a selected row inside a
                                    // group would show no highlight at all.
                                    rowBackground = when {
                                        session.id == selectedSessionId ->
                                            MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)
                                        inFolder -> Color.Transparent
                                        else -> null
                                    },
                                    isFolderMember = inFolder,
                                )
                                }
                            }
                        }

                        // [PAR-261028-08] The Unread section: header, mirror
                        // rows (keyed "unread:<id>", so a chat's own row keeps
                        // its key), and "Show N More". Keep unreadItemCount
                        // in step with these items.
                        // [PAR-261028-09] Motion per batch (UnreadBatch): a
                        // cross-fade batch has no slides, a normal one moves
                        // rows with a spring and plays each arrival once.
                        unreadSection?.let { section ->
                            val plan = unreadPlan
                            val unreadPlacement: androidx.compose.animation.core.FiniteAnimationSpec<androidx.compose.ui.unit.IntOffset>? =
                                if (plan.crossfade) null else androidx.compose.animation.core.spring(
                                    dampingRatio = 0.85f,
                                    stiffness = androidx.compose.animation.core.Spring.StiffnessMediumLow,
                                    visibilityThreshold = androidx.compose.ui.unit.IntOffset(1, 1),
                                )
                            val unreadFade = if (plan.crossfade) 150 else 200
                            item(key = "unread_header") {
                                Box(Modifier.animateItem(fadeInSpec = tween(unreadFade), fadeOutSpec = tween(unreadFade), placementSpec = unreadPlacement)) {
                                    UnreadSectionHeader(
                                        unreadCount = section.totalUnread,
                                        collapsed = section.collapsed,
                                        onToggle = {
                                            com.openminis.app.ui.settings.getAppearancePrefs(context).edit()
                                                .putBoolean(com.openminis.app.ui.settings.KEY_UNREAD_SECTION_COLLAPSED, !section.collapsed)
                                                .apply()
                                        },
                                        onMarkAllRead = {
                                            val cleared = com.openminis.app.service.SessionUnreadStore.markAllRead()
                                            // [FIX-261125-RECENTORDER] Even when the store cleared
                                            // nothing (the held open chat was the only one still
                                            // counted), the open chat's row and the count follow.
                                            RecentHold.requestRecapture(null)
                                            if (cleared.isNotEmpty()) scope.launch {
                                                snackbarHostState.currentSnackbarData?.dismiss()
                                                val result = kotlinx.coroutines.withTimeoutOrNull(5_000) {
                                                    snackbarHostState.showSnackbar(
                                                        message = context.resources.getQuantityString(R.plurals.unread_marked_all, cleared.size, cleared.size),
                                                        actionLabel = context.getString(R.string.unread_undo),
                                                        duration = androidx.compose.material3.SnackbarDuration.Indefinite,
                                                    )
                                                }
                                                if (result == androidx.compose.material3.SnackbarResult.ActionPerformed) {
                                                    com.openminis.app.service.SessionUnreadStore.restoreUnread(cleared)
                                                    RecentHold.requestRecapture(null)
                                                }
                                            }
                                        },
                                    )
                                }
                            }
                            val byId = sessions.associateBy { it.id }
                            items(section.rows, key = { it.rowId }) { row ->
                                val session = byId[row.id] ?: return@items
                                val arrival = row.id in plan.arrivals
                                Box(
                                    Modifier
                                        .animateItem(
                                            fadeInSpec = tween(unreadFade),
                                            fadeOutSpec = tween(unreadFade),
                                            placementSpec = unreadPlacement,
                                        )
                                        .unreadArrival(arrival, unreadBatchId),
                                ) {
                                    SessionItemContent(
                                        session = session,
                                        isSelecting = false,
                                        selectedIds = selectedIds,
                                        onSessionClick = onSessionClickGuarded,
                                        onToggleSelect = { viewModel.toggleSelect(it) },
                                        onEnterSelect = { viewModel.enterSelection(it) },
                                        onPinToggle = { viewModel.togglePin(it) },
                                        onEditRequest = { editSession = it },
                                        onExportRequest = { s, fmt ->
                                            exportSession(context, s, chatRepository, scope, fmt)
                                        },
                                        onScheduleRequest = onScheduleSession,
                                        onRegenerateTitle = { viewModel.regenerateTitle(it) },
                                        onRegenerateIcon = { viewModel.regenerateIcon(it) },
                                        onDuplicate = { viewModel.duplicateSession(it) },
                                        onDeleteRequest = { id ->
                                            deleteTargetId = id
                                            showDeleteDialog = true
                                        },
                                        onMoveToGroup = { viewModel.requestGroupPicker(it) },
                                        onRemoveAutoFiled = { viewModel.removeAutoFiled(it) },
                                        isFiled = session.folderId != null && session.folderId in existingFolderIds,
                                        isRegenerating = session.id in regeneratingIds,
                                        rowBackground = if (session.id == selectedSessionId) {
                                            MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)
                                        } else null,
                                        mirrorSource = row.source,
                                        mirrorRead = row.isRead,
                                        unreadDotEntrance = if (arrival) unreadBatchId else null,
                                    )
                                }
                            }
                            if (section.hiddenCount > 0) {
                                item(key = "unread_more") {
                                    Box(Modifier.animateItem(fadeInSpec = tween(unreadFade), fadeOutSpec = tween(unreadFade), placementSpec = unreadPlacement)) {
                                        UnreadShowMoreRow(hidden = section.hiddenCount, onClick = { unreadShowAll = true })
                                    }
                                }
                            }
                        }

                        leadingDateGroups.forEach { (period, periodSessions) ->
                            item(key = "header_${period.name}") {
                                // [FEAT-261115-17] Folds like Recent, outside search and selection.
                                SectionHeader(
                                    title = stringResource(R.string.sessionlist_section_pinned),
                                    collapsed = if (isSearchActive || isSelecting) null else PinnedSectionFold.collapsed,
                                    onToggle = { PinnedSectionFold.toggle() },
                                )
                            }
                            renderSessionRows(periodSessions)
                        }

                        if (folderBlocks.isNotEmpty()) {
                            item(key = "header_groups") {
                                SectionHeader(title = stringResource(R.string.group_section_header))
                            }
                            folderBlocks.forEach { block ->
                                item(key = "folder_${block.folder.id}") {
                                    Box(Modifier.animateItem(placementSpec = tween(250))) {
                                    FolderCard(
                                        block = block,
                                        searchQuery = if (searchResultsActive) searchQuery else null,
                                        // [PAR-261117-01] Select mode: the card selects the
                                        // whole folder and its arrow alone folds it.
                                        selectCount = if (SelectModeFolders.applies(isSelecting, searchResultsActive)) {
                                            SelectModeFolders.selectedCount(block.memberIds, selectedIds) to block.memberIds.size
                                        } else null,
                                        onSelectToggle = { viewModel.toggleSelectFolder(block.memberIds) },
                                        onSelectFoldToggle = { viewModel.toggleSelectFolderFold(block.folder.id) },
                                        onToggle = {
                                            // [T-search-folder-collapse] In a result set the tap
                                            // folds this folder for this search only: the saved
                                            // open folder is left alone (nothing is persisted)
                                            // and there is no accordion, so other results stay open.
                                            if (searchResultsActive) {
                                                viewModel.toggleSearchFolderCollapsed(block.folder.id)
                                                return@FolderCard
                                            }
                                            // Capture BEFORE the toggle — after it
                                            // the block still holds the old state.
                                            val willExpand = block.isCollapsed
                                            viewModel.toggleFolderCollapsed(block.folder.id)
                                            if (willExpand) {
                                                pendingExpandFolderId = block.folder.id
                                            }
                                        },
                                        onTogglePin = { viewModel.toggleFolderPin(block.folder.id) },
                                        onRename = { folderToRename = block.folder },
                                        onDissolve = { folderToDissolve = block.folder },
                                        onFilesDropped = { event ->
                                            val clip = event.clipData
                                            val uris = (0 until (clip?.itemCount ?: 0)).mapNotNull { clip?.getItemAt(it)?.uri }
                                            // Dragged text has no file to bring.
                                            if (uris.isEmpty()) return@FolderCard false
                                            val activity = generateSequence(dropContext) { (it as? android.content.ContextWrapper)?.baseContext }
                                                .filterIsInstance<android.app.Activity>().firstOrNull()
                                            val permissions = activity?.requestDragAndDropPermissions(event)
                                            viewModel.importDroppedFiles(
                                                folderId = block.folder.id,
                                                uris = uris,
                                                onCopied = { permissions?.release() },
                                            ) { sessionId ->
                                                if (sessionId == null) {
                                                    android.widget.Toast.makeText(
                                                        dropContext,
                                                        R.string.folder_drop_failed,
                                                        android.widget.Toast.LENGTH_SHORT,
                                                    ).show()
                                                } else {
                                                    onNewChatGuarded(sessionId)
                                                }
                                            }
                                            true
                                        },
                                        onNewChatInGroup = {
                                            // iOS newChatInFolder: auto-expand
                                            // first so the new session doesn't
                                            // vanish into a collapsed group.
                                            // [T-search-folder-collapse] In a result set only
                                            // reopen a folder the user folded there.
                                            if (searchResultsActive) {
                                                viewModel.reopenSearchFolder(block.folder.id)
                                            } else if (block.isCollapsed) {
                                                viewModel.toggleFolderCollapsed(block.folder.id)
                                            }
                                            val sessionId = viewModel.createNewSession(
                                                folderId = block.folder.id,
                                            )
                                            if (sessionId != null) onNewChatGuarded(sessionId)
                                        },
                                        onDeleteWithSessions = {
                                            folderToDelete = block.folder to block.totalCount
                                        },
                                    )
                                    }
                                }
                                // Collapsed groups contribute no rows; the card
                                // still reports the real member count.
                                renderSessionRows(
                                    block.ids.mapNotNull { id -> sessions.firstOrNull { it.id == id } },
                                    inFolder = true,
                                    closesFolder = block.hiddenCount == 0,
                                )
                                // [T-folder-pages] The rest, a page per tap.
                                if (block.hiddenCount > 0) {
                                    item(key = "folder_more_${block.folder.id}") {
                                        Box(Modifier.animateItem(placementSpec = tween(250))) {
                                            FolderShowMoreRow(
                                                hidden = block.hiddenCount,
                                                onClick = {
                                                    if (searchResultsActive) {
                                                        viewModel.showMoreInSearchFolder(block.folder.id, block.pagesShown)
                                                    } else {
                                                        viewModel.showMoreInFolder(block.folder.id, block.pagesShown)
                                                    }
                                                },
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        trailingDateGroups.forEach { (period, periodSessions) ->
                            item(key = "header_${period.name}") {
                                SectionHeader(title = stringResource(when (period) {
                                    DatePeriod.PINNED -> R.string.sessionlist_section_pinned
                                    DatePeriod.TODAY -> R.string.sessionlist_section_today
                                    DatePeriod.YESTERDAY -> R.string.sessionlist_section_yesterday
                                    DatePeriod.THIS_WEEK -> R.string.sessionlist_section_this_week
                                    DatePeriod.THIS_MONTH -> R.string.sessionlist_section_this_month
                                    DatePeriod.EARLIER -> R.string.sessionlist_section_earlier
                                }))
                            }
                            renderSessionRows(periodSessions)
                        }
                    }
                }
            }
            // After the list, before what floats over it, so it never dims those.
            HomeBottomGlass(
                padding.calculateBottomPadding(),
                MaterialTheme.colorScheme.background,
                listBackdrop,
            )
            ChatTopBarScrim(
                padding.calculateTopPadding(),
                MaterialTheme.colorScheme.background,
                ChatColors.separator.copy(alpha = ChatColors.separator.alpha * CHAT_BAR_HAIRLINE_STRENGTH),
                listBackdrop,
            ) { chatTopBarContentBehind(listState.layoutInfo.totalItemsCount, listState.canScrollBackward) }

            // [T-android-folder-minibar] Floating quick-nav capsule (iOS
            // folderMiniBar): appears when the expanded group's header scrolls
            // off the top. Two interaction zones — icon+name jumps back to the
            // header, the circled chevron collapses the group. Split on
            // purpose: whole-bar-collapses made "where am I" and "close this"
            // the same target.
            run {
                var lastBar by remember { mutableStateOf<FolderGroupBlock?>(null) }
                miniBarBlock?.let { lastBar = it }
                val bar = lastBar
                AnimatedVisibility(
                    visible = miniBarBlock != null,
                    enter = slideInVertically(tween(200)) { -it } + fadeIn(tween(200)),
                    exit = slideOutVertically(tween(200)) { -it } + fadeOut(tween(200)),
                    modifier = Modifier.align(Alignment.TopCenter),
                ) {
                    if (bar != null) {
                        val headerIdx = folderHeaderIndices[bar.folder.id]
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier
                                .padding(top = 8.dp, start = 24.dp, end = 24.dp)
                                .widthIn(max = 320.dp)
                                .height(48.dp)
                                .shadow(8.dp, RoundedCornerShape(24.dp))
                                .clip(RoundedCornerShape(24.dp))
                                .background(MaterialTheme.colorScheme.surfaceContainerLow)
                                .border(
                                    0.5.dp,
                                    MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f),
                                    RoundedCornerShape(24.dp),
                                )
                                .padding(start = 10.dp, end = 8.dp),
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(16.dp))
                                    .clickable(enabled = headerIdx != null) {
                                        scope.launch {
                                            headerIdx?.let { listState.animateScrollToItem(it) }
                                        }
                                    },
                            ) {
                                // The mini-bar stands in for the header, so it
                                // shows the comet like a closed group.
                                FolderMemberTile(
                                    members = bar.tileMembers,
                                    size = 30.dp,
                                    loadingColor = if (bar.anyActive) groupLoadingColor(bar.activeCategory) else null,
                                )
                                // Folder names are user data — verbatim.
                                Text(
                                    bar.folder.name,
                                    fontSize = 14.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = MaterialTheme.colorScheme.onSurface,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .size(32.dp)
                                    .clip(CircleShape)
                                    .background(
                                        MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f),
                                    )
                                    .clickable {
                                        // [T-search-folder-collapse] In a result set the
                                        // fold is for this search only.
                                        if (searchResultsActive) viewModel.toggleSearchFolderCollapsed(bar.folder.id)
                                        else viewModel.toggleFolderCollapsed(bar.folder.id)
                                    },
                            ) {
                                Icon(
                                    Icons.Default.KeyboardArrowUp,
                                    contentDescription = stringResource(R.string.group_collapse),
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                        }
                    }
                }
            }

            // Bottom area: dual FABs or selection toolbar (matching iOS fabRow / selectionToolbar)
            if (isSelecting) {
                // Selection toolbar at bottom (matching iOS: Export + Delete)
                SelectionToolbar(
                    selectedCount = selectedIds.size,
                    onExport = { format ->
                        // Displayed order, persisted rows only: the synthetic
                        // draft row was never written, so it has nothing to export.
                        val targets = persistedSessions.filter { it.id in selectedIds }
                        if (targets.isNotEmpty() && multiExportProgress == null) {
                            multiExportProgress = 0 to 0
                            scope.launch {
                                try {
                                    val result = com.openminis.app.share.SessionExporter.exportToZip(
                                        context, targets, chatRepository, format,
                                    ) { done, total ->
                                        scope.launch { multiExportProgress = done to total }
                                    }
                                    // iOS shows the summary only for several sessions.
                                    if (result.sessionCount > 1) multiExportResult = result
                                    else shareSessionExport(context, result)
                                } catch (e: kotlinx.coroutines.CancellationException) {
                                    throw e
                                } catch (t: Throwable) {
                                    android.widget.Toast.makeText(
                                        context,
                                        context.getString(R.string.export_progress_failed),
                                        android.widget.Toast.LENGTH_LONG,
                                    ).show()
                                } finally {
                                    multiExportProgress = null
                                }
                            }
                        }
                    },
                    onMove = { viewModel.requestGroupPickerForSelection() },
                    onDelete = { showBulkDeleteDialog = true },
                    modifier = Modifier.align(Alignment.BottomCenter),
                )
            } else if (hasProviders && (sessions.isNotEmpty() || isSearchActive)) {
                // Dual FAB row (matching iOS: New Chat left + Search right, or vice versa).
                // Hidden while the onboarding landing is showing — Step 3 provides the CTA.
                // T46: stay visible while search is active even when the result
                // set is empty, so the user can edit / clear the query without
                // having to rediscover the search FAB after a 0-hit query.
                DualFabRow(
                    backdrop = listBackdrop,
                    isDark = isDark,
                    isSearchActive = isSearchActive,
                    searchQuery = searchQuery,
                    isSearching = isSearching,
                    takeSearchKeyboardOnReturn = {
                        viewModel.searchKeyboardOnReturn.also { viewModel.searchKeyboardOnReturn = null }
                    },
                    hasSessions = sessions.isNotEmpty() || isSearchActive,
                    onNewChat = {
                        scope.launch {
                            val sessionId = viewModel.createNewSession()
                            if (sessionId != null) onNewChatGuarded(sessionId)
                        }
                    },
                    onNewChatWithGroup = { groupId ->
                        scope.launch {
                            val sessionId = viewModel.createNewSession(groupId = groupId)
                            if (sessionId != null) onNewChatGuarded(sessionId)
                        }
                    },
                    modelGroups = providerConfig.modelGroups,
                    onSearchToggle = {
                        if (isSearchActive) {
                            viewModel.searchQuery.value = ""
                            viewModel.isSearchActive.value = false
                        } else {
                            viewModel.isSearchActive.value = true
                        }
                    },
                    // [PAR-261117-01] A long press on the search button picks
                    // the mode and opens the search that way.
                    searchMode = viewModel.searchMode.collectAsState().value,
                    onSearchModePicked = { mode ->
                        viewModel.setSearchMode(mode)
                        viewModel.isSearchActive.value = true
                    },
                    onSearchQueryChange = { viewModel.searchQuery.value = it },
                    onSearchDismiss = {
                        viewModel.searchQuery.value = ""
                        viewModel.isSearchActive.value = false
                    },
                    modifier = Modifier.align(Alignment.BottomCenter),
                )
            }
        }
    }

    // Single delete confirmation
    if (showDeleteDialog && deleteTargetId != null) {
        MinisAlertDialog(
            onDismissRequest = {
                showDeleteDialog = false
                deleteTargetId = null
            },
            title = stringResource(R.string.sessionlist_delete_one_title),
            text = stringResource(R.string.sessionlist_delete_message),
            confirmText = stringResource(R.string.delete),
            isDestructive = true,
            onConfirm = {
                deleteTargetId?.let { viewModel.deleteSession(it) }
                showDeleteDialog = false
                deleteTargetId = null
            },
        )
    }

    // Bulk delete confirmation
    multiExportProgress?.let { (done, total) ->
        AlertDialog(
            onDismissRequest = {},
            title = { Text(stringResource(R.string.sessionlist_export)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(stringResource(R.string.export_progress_running, done, total))
                    if (total > 0) {
                        LinearProgressIndicator(
                            progress = { (done.toFloat() / total).coerceIn(0f, 1f) },
                            modifier = Modifier.fillMaxWidth(),
                        )
                    } else {
                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    }
                }
            },
            confirmButton = {},
        )
    }
    multiExportResult?.let { result ->
        SessionExportSummaryDialog(
            result = result,
            onShare = {
                multiExportResult = null
                shareSessionExport(context, result)
            },
            onDismiss = { multiExportResult = null },
        )
    }

    if (showBulkDeleteDialog) {
        MinisAlertDialog(
            onDismissRequest = { showBulkDeleteDialog = false },
            title = stringResource(R.string.sessionlist_delete_n_title, selectedIds.size),
            confirmText = stringResource(R.string.delete),
            isDestructive = true,
            onConfirm = {
                viewModel.deleteSelected()
                showBulkDeleteDialog = false
            },
        )
    }

    // ─── Session groups ────────────────────────────────────────────────────
    // [T-android-session-grouping]

    groupPickerRequest?.let { request ->
        // [T-android-group-ai-suggest] Suggestion state lives on the VM, not
        // in the sheet, so an in-flight request survives recomposition (and
        // the sheet's own remembered state being torn down).
        val suggesting by viewModel.groupSuggesting.collectAsState()
        val suggestFailed by viewModel.groupSuggestFailed.collectAsState()
        val suggestion by viewModel.groupSuggestion.collectAsState()
        // [T-android-group-picker-recent] Most recently active group first, in
        // the picker only; the list above keeps its own group order.
        val lastActivity by viewModel.folderLastActivity.collectAsState()
        val pickerFolders = remember(folders, lastActivity) { groupPickerOrder(folders, lastActivity) }
        GroupPickerSheet(
            folders = pickerFolders,
            memberCounts = folderMemberCounts,
            sessionCount = request.sessionIds.size,
            anyFiled = request.anyFiled,
            onChoose = { viewModel.applyGroupChoice(it) },
            onDismiss = { viewModel.dismissGroupPicker() },
            suggesting = suggesting,
            suggestFailed = suggestFailed,
            suggestion = suggestion,
            onSuggest = { viewModel.suggestGroup() },
        )
    }

    folderToRename?.let { folder ->
        // Both fields are SEEDED from the current group. The rename always
        // writes the description through, so an unseeded field would silently
        // wipe a description the user never touched.
        var name by remember(folder.id) { mutableStateOf(folder.name) }
        var desc by remember(folder.id) { mutableStateOf(folder.description.orEmpty()) }
        // [FEAT-261108-18] No per-group auto-grouping switch here any more:
        // only the global one exists (the group picker's first row, Settings).
        // A plain AlertDialog rather than MinisAlertDialog: this one needs two
        // text fields, and MinisAlertDialog is a title/text/buttons component.
        // Widening it for a single caller would push layout complexity into
        // every other dialog in the app.
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { folderToRename = null },
            title = { Text(stringResource(R.string.group_rename)) },
            text = {
                Column {
                    // SectionTextField is built for settings screens: it draws
                    // NO border and uses horizontal contentPadding = 0, because
                    // there its parent (SettingsCardBlock) supplies both the
                    // 16dp inset and the card surface that bounds it. A dialog
                    // has neither, so used bare the glyphs sat flush against
                    // the fill and the two fields read as one block. Wrap each
                    // one the way a settings card would, plus a hairline border
                    // so the input edge is visible on the dialog's own surface.
                    DialogTextFieldFrame {
                        SectionTextField(
                            value = name,
                            onValueChange = { name = it },
                            placeholder = stringResource(R.string.group_name_hint),
                        )
                    }
                    Spacer(Modifier.height(12.dp))
                    DialogTextFieldFrame {
                        SectionTextField(
                            value = desc,
                            onValueChange = { desc = it.take(FolderEntity.DESC_MAX_CHARS) },
                            placeholder = stringResource(R.string.group_desc_hint),
                        )
                    }
                }
            },
            confirmButton = {
                MinisTextButton(onClick = {
                    viewModel.renameFolder(folder.id, name, desc)
                    folderToRename = null
                }) { Text(stringResource(R.string.common_save)) }
            },
            dismissButton = {
                MinisTextButton(onClick = { folderToRename = null }) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }

    folderToDissolve?.let { folder ->
        val count = folderMemberCounts[folder.id] ?: 0
        MinisAlertDialog(
            onDismissRequest = { folderToDissolve = null },
            title = stringResource(R.string.group_dissolve_confirm_title),
            // Spells out that nothing is deleted — dissolve is deliberately NOT
            // styled destructive, because it touches no user data.
            text = stringResource(R.string.group_dissolve_confirm_message, count),
            confirmText = stringResource(R.string.group_dissolve),
            onConfirm = {
                viewModel.dissolveFolder(folder.id)
                folderToDissolve = null
            },
        )
    }

    // iOS "Delete Group & N Sessions" confirmation — the one destructive
    // folder action, so isDestructive here where dissolve deliberately isn't.
    folderToDelete?.let { (folder, count) ->
        MinisAlertDialog(
            onDismissRequest = { folderToDelete = null },
            title = stringResource(R.string.group_delete_confirm_title),
            text = stringResource(R.string.group_delete_confirm_message, count),
            confirmText = stringResource(R.string.delete),
            isDestructive = true,
            onConfirm = {
                viewModel.deleteFolderWithSessions(folder.id)
                folderToDelete = null
            },
        )
    }

    // Edit Title & Category sheet (matching iOS SessionEditSheet)
    editSession?.let { session ->
        // Track the live DB-backed row for this session so a Regenerate-Title
        // run (which writes title/category to the DB) flows back into the sheet
        // without the user reopening it. displayedSessions observes the DB.
        val liveSession = sessions.firstOrNull { it.id == session.id } ?: session
        SessionEditSheet(
            session = session,
            liveSession = liveSession,
            isRegenerating = session.id in regeneratingIds,
            onRegenerate = { viewModel.regenerateTitle(session.id) },
            loadRecentCategories = { viewModel.recentSessionCategories() },
            onDismiss = { editSession = null },
            onSave = { title, category ->
                viewModel.updateTitleAndCategory(session.id, title, category)
                editSession = null
            },
        )
    }

    // Browser sheet
    if (showBrowserSheet) {
        com.openminis.app.ui.browser.BrowserSheet(
            tabPool = browserTabPool,
            onDismiss = { showBrowserSheet = false },
        )
    }

    // Browser Settings sheet
    if (showBrowserSettings) {
        com.openminis.app.ui.browser.BrowserSettingsSheet(
            tabPool = browserTabPool,
            onDismiss = { showBrowserSettings = false },
        )
    }
}

// ─── Dual FAB Row (matching iOS fabRow) ─────────────────────────────────────

/** Persisted preference key for FAB order swap. */
private const val PREF_FAB_SWAPPED = "fab_swapped"

@Composable
private fun DualFabRow(
    isDark: Boolean,
    isSearchActive: Boolean,
    searchQuery: String,
    isSearching: Boolean,
    /** Non-null once, on the way back from a search result. */
    takeSearchKeyboardOnReturn: () -> Boolean?,
    hasSessions: Boolean,
    onNewChat: () -> Unit,
    onNewChatWithGroup: (String) -> Unit,
    modelGroups: List<com.openminis.app.data.model.ModelGroup>,
    onSearchToggle: () -> Unit,
    onSearchQueryChange: (String) -> Unit,
    onSearchDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    backdrop: ChatBackdrop? = null,
    /** [PAR-261117-01] The mode in use (the field's placeholder) and a pick from the long-press menu. */
    searchMode: SessionSearchMode = SessionSearchMode.FULL_TEXT,
    onSearchModePicked: (SessionSearchMode) -> Unit = {},
) {
    val context = LocalContext.current
    val prefs = remember { context.getSharedPreferences("ui_prefs", Context.MODE_PRIVATE) }
    var isSwapped by remember { mutableStateOf(prefs.getBoolean(PREF_FAB_SWAPPED, false)) }

    // T120: focus + IME control for the inline search field. The field appears
    // inside an AnimatedVisibility, so we drive focus from the parent and
    // request it when isSearchActive flips true. Showing the keyboard
    // explicitly via the SoftwareKeyboardController covers devices where
    // requestFocus() alone doesn't trigger the IME (e.g. some Pixel + Gboard
    // combinations under edge-to-edge layouts).
    val searchFocusRequester = remember { FocusRequester() }
    val keyboardController = LocalSoftwareKeyboardController.current
    LaunchedEffect(isSearchActive) {
        val keyboardOnReturn = takeSearchKeyboardOnReturn()
        if (isSearchActive && keyboardOnReturn != false) {
            // AnimatedVisibility runs a 200ms enter animation; the TextField
            // isn't attached to the composition tree until the first frame of
            // that animation lands. Yield once so requestFocus() targets a
            // composed node rather than throwing IllegalStateException.
            kotlinx.coroutines.delay(50)
            runCatching { searchFocusRequester.requestFocus() }
            keyboardController?.show()
        }
    }

    // Drag offset for the currently-dragged FAB
    var chatDragX by remember { mutableFloatStateOf(0f) }
    var searchDragX by remember { mutableFloatStateOf(0f) }

    // Threshold to trigger swap (half screen width roughly)
    val density = LocalDensity.current
    val swapThreshold = with(density) { 100.dp.toPx() }

    var showGroupMenu by remember { mutableStateOf(false) }
    val topGroups = remember(modelGroups) { modelGroups.take(10) }

    val chatFab: @Composable () -> Unit = {
        val newChatLabel = stringResource(R.string.new_chat)
        Box(
            modifier = Modifier
                .offset { IntOffset(chatDragX.roundToInt(), 0) }
                .pointerInput(Unit) {
                    detectHorizontalDragGestures(
                        onDragEnd = {
                            if (kotlin.math.abs(chatDragX) > swapThreshold) {
                                isSwapped = !isSwapped
                                prefs.edit().putBoolean(PREF_FAB_SWAPPED, isSwapped).apply()
                            }
                            chatDragX = 0f
                        },
                        onDragCancel = { chatDragX = 0f },
                        onHorizontalDrag = { _, dragAmount -> chatDragX += dragAmount },
                    )
                },
        ) {
            // [PAR-261104-02] A plain Box, not a FloatingActionButton. The FAB's
            // own Surface is a clickable INSIDE this modifier chain, so it took
            // every press first: a long press ended as its onClick (a new chat)
            // and the combinedClickable below never saw it, leaving the group
            // menu unreachable since the glass FAB (UI-261101-11). One
            // clickable now owns both the tap and the long press, as iOS's
            // Menu(primaryAction:) does.
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(56.dp)
                    // [UI-261101-11] Tinted glass, as iOS's new-chat button. It
                    // goes FIRST, outside the clip below, or the clip cuts the
                    // outer half of its rim. No shadow: the rim lifts it.
                    .chatGlass(
                        backdrop,
                        CircleShape,
                        // [UI-261119-01] With the light theme's hairline.
                        GLASS_OUTLINED_TINTED_BUTTON,
                        floor = MaterialTheme.colorScheme.background,
                        tintColor = minisFabColor(),
                        tintAlpha = GLASS_STRONG_TINT_ALPHA,
                    )
                    // [T-android-fab-square-ripple] Clip BEFORE combinedClickable.
                    // FloatingActionButton's own `shape = CircleShape` only bounds
                    // the ripple it draws internally; this extra clickable layer
                    // (added for the long-press group menu) is a separate
                    // interaction source and draws its own indication, which
                    // without a clip spreads to the square 56dp bounds and shows
                    // as a grey box behind the round button. Same ordering as the
                    // circular voice button in ChatComposerWidgets.
                    .clip(CircleShape)
                    .combinedClickable(
                        role = Role.Button,
                        onClickLabel = newChatLabel,
                        onClick = onNewChat,
                        onLongClick = if (topGroups.isNotEmpty()) {
                            { showGroupMenu = true }
                        } else {
                            null
                        },
                    ),
            ) {
                Icon(Icons.Outlined.Forum, contentDescription = newChatLabel, tint = Color.White, modifier = Modifier.size(24.dp))
            }
            com.openminis.app.ui.components.GlassOrMaterialMenu(
                expanded = showGroupMenu,
                onDismissRequest = { showGroupMenu = false },
            ) {
                // iOS: Section("New Chat with Group") over the same rows.
                Text(
                    stringResource(R.string.sessionlist_new_chat_with_group),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                )
                topGroups.forEach { group ->
                    DropdownMenuItem(
                        text = { Text(group.name) },
                        // iOS square.stack.3d.up: the model-group glyph.
                        leadingIcon = { MenuItemIcon(Icons.Outlined.Layers) },
                        onClick = {
                            showGroupMenu = false
                            onNewChatWithGroup(group.id)
                        },
                    )
                }
            }
        }
    }

    val searchFab: @Composable () -> Unit = {
        if (hasSessions) {
            AnimatedVisibility(
                visible = !isSearchActive,
                enter = fadeIn(tween(200)) + scaleIn(tween(200), initialScale = 0.85f),
                exit = fadeOut(tween(150)) + scaleOut(tween(150), targetScale = 0.85f),
            ) {
                // [PAR-261117-01] Long press: the two search modes. The button
                // itself still takes the tap, so the release that ends a long
                // press must not also open the search.
                var searchMenuShown by remember { mutableStateOf(false) }
                val searchLongPressed = remember { booleanArrayOf(false) }
                val searchHaptics = LocalHapticFeedback.current
                SessionSearchModeMenu(
                    expanded = searchMenuShown,
                    // The flag is cleared here too: when the menu's window takes
                    // the release, the button never sees the click that clears it.
                    onDismiss = { searchMenuShown = false; searchLongPressed[0] = false },
                    onPick = { searchMenuShown = false; searchLongPressed[0] = false; onSearchModePicked(it) },
                )
                FloatingActionButton(
                    onClick = { if (searchLongPressed[0]) searchLongPressed[0] = false else onSearchToggle() },
                    shape = CircleShape,
                    // iOS: UIColor.secondarySystemBackground = #F2F2F7 (light) / #1C1C1E (dark).
                    // ChatColors.secondaryBg already matches these values across themes.
                    // [UI-261101-11] Now the glass's fill only where glass is unavailable.
                    containerColor = Color.Transparent,
                    modifier = Modifier
                        .size(56.dp)
                        .offset { IntOffset(searchDragX.roundToInt(), 0) }
                        .onLongPressAlongside {
                            searchLongPressed[0] = true
                            searchHaptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            searchMenuShown = true
                        }
                        .pointerInput(Unit) {
                            detectHorizontalDragGestures(
                                onDragEnd = {
                                    if (kotlin.math.abs(searchDragX) > swapThreshold) {
                                        isSwapped = !isSwapped
                                        prefs.edit().putBoolean(PREF_FAB_SWAPPED, isSwapped).apply()
                                    }
                                    searchDragX = 0f
                                },
                                onDragCancel = { searchDragX = 0f },
                                onHorizontalDrag = { _, dragAmount -> searchDragX += dragAmount },
                            )
                        }
                        .chatGlass(
                            backdrop,
                            CircleShape,
                            // [UI-261119-01] With the light theme's hairline.
                            GLASS_OUTLINED_BUTTON,
                            floor = MaterialTheme.colorScheme.background,
                            tintColor = ChatColors.secondaryBg,
                        ),
                    elevation = FloatingActionButtonDefaults.elevation(0.dp, 0.dp, 0.dp, 0.dp),
                ) {
                    Icon(Icons.Outlined.Search, contentDescription = stringResource(R.string.sessionlist_search_action), tint = MaterialTheme.colorScheme.onSurface, modifier = Modifier.size(24.dp))
                }
            }
        }
    }

    Row(
        modifier = modifier
            .fillMaxWidth()
            // T24: lift the FAB+search row above the IME so the text field
            // remains visible while typing. Compose-managed inset — handles
            // the IME open/close animation in lockstep.
            .imePadding()
            .padding(horizontal = 16.dp, vertical = 20.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        // Render in swapped or normal order
        if (isSwapped) { searchFab(); } else { chatFab() }

        // Middle: Inline search bar (when active)
        AnimatedVisibility(
            visible = isSearchActive,
            enter = fadeIn(tween(200)) + scaleIn(tween(200), initialScale = 0.85f),
            exit = fadeOut(tween(150)) + scaleOut(tween(150), targetScale = 0.85f),
        ) {
            OutlinedTextField(
                value = searchQuery,
                onValueChange = onSearchQueryChange,
                singleLine = true,
                placeholder = {
                    Text(
                        stringResource(
                            if (searchMode == SessionSearchMode.QUICK) R.string.search_quick_filter_placeholder
                            else R.string.search_chats_placeholder,
                        ),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                leadingIcon = {
                    MenuItemIcon(MenuSymbols.Search)
                },
                trailingIcon = {
                    // T46: while debounce is in flight, swap the close icon
                    // for an indeterminate progress ring so the user sees the
                    // search is working — avoids the stale-results-then-snap
                    // transition on slow stores. Snaps back to the close
                    // button as soon as results land.
                    if (isSearching) {
                        androidx.compose.material3.CircularProgressIndicator(
                            modifier = Modifier
                                .padding(end = 12.dp)
                                .size(18.dp),
                            strokeWidth = 2.dp,
                        )
                    } else {
                        IconButton(onClick = onSearchDismiss) {
                            Icon(Icons.Default.Close, contentDescription = stringResource(R.string.sessionlist_dismiss), modifier = Modifier.size(18.dp))
                        }
                    }
                },
                // T46: full-capsule shape mirrors iOS searchable-field style
                // (see ContentView.fabRow — `.clipShape(Capsule())` over a
                // 56pt-tall HStack). RoundedCornerShape(50) is Compose's
                // canonical "pill" radius — guaranteed circular ends at any
                // height. Pair with a fixed 48dp height so the field aligns
                // with the flanking 56dp FABs without overpowering them.
                shape = androidx.compose.foundation.shape.RoundedCornerShape(percent = 50),
                // T10: Material3's default OutlinedTextField containerColor is
                // Color.Transparent, which lets the LazyColumn's session rows
                // bleed through and overlap the typed query text. Set both
                // focused and unfocused container colors to surfaceContainerHigh
                // (matches the grouped-section card background already used
                // throughout settings) so the field reads as a discrete
                // surface above the list. Also drop both border colors —
                // capsule shape with no outline reads more like iOS's filled
                // search bar than the M3 outlined field default.
                colors = androidx.compose.material3.OutlinedTextFieldDefaults.colors(
                    focusedContainerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
                    unfocusedContainerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
                    focusedBorderColor = MaterialTheme.colorScheme.outline.copy(alpha = 0.8f),
                    unfocusedBorderColor = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f),
                ),
                modifier = Modifier
                    .weight(1f)
                    .padding(horizontal = 10.dp)
                    // [T-android-search-height] Left at the component's own
                    // height. Forcing 42dp here clipped the placeholder: a
                    // plain OutlinedTextField keeps its 16dp vertical
                    // contentPadding no matter what the outer frame says, so
                    // shrinking the frame cuts the text. The model picker's
                    // field was rebuilt on BasicTextField + DecorationBox to
                    // get around that; this one is a simpler inline field and
                    // is not worth the same surgery for a few dp.
                    .heightIn(min = 48.dp)
                    .focusRequester(searchFocusRequester),
            )
        }

        if (isSwapped) { chatFab() } else { searchFab() }
    }
}

// ─── Selection Toolbar (matching iOS selectionToolbar) ──────────────────────

@Composable
private fun SelectionToolbar(
    selectedCount: Int,
    /** [T-android-session-multi-export] JSON or plain text, picked from a menu as on iOS. */
    onExport: (com.openminis.app.share.SessionExporter.Format) -> Unit,
    /** [T-android-session-grouping] Bulk-file the selection into a group. */
    onMove: () -> Unit,
    onDelete: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.95f))
            .padding(vertical = 10.dp),
        horizontalArrangement = Arrangement.SpaceEvenly,
    ) {
        // Export button (matching iOS: a menu of JSON / Plain Text)
        var showExportMenu by remember { mutableStateOf(false) }
        Box {
            MinisTextButton(
                onClick = { showExportMenu = true },
                enabled = selectedCount > 0,
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(
                        Icons.Default.Share,
                        contentDescription = stringResource(R.string.sessionlist_export),
                        modifier = Modifier.size(20.dp),
                    )
                    Spacer(Modifier.height(4.dp))
                    Text(stringResource(R.string.sessionlist_export), fontSize = 11.sp)
                }
            }
            com.openminis.app.ui.components.GlassOrMaterialMenu(expanded = showExportMenu, onDismissRequest = { showExportMenu = false }) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_export_json)) },
                    onClick = {
                        showExportMenu = false
                        onExport(com.openminis.app.share.SessionExporter.Format.JSON)
                    },
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_export_plain)) },
                    onClick = {
                        showExportMenu = false
                        onExport(com.openminis.app.share.SessionExporter.Format.PLAIN_TEXT)
                    },
                )
            }
        }

        // Move to Group button
        MinisTextButton(
            onClick = onMove,
            enabled = selectedCount > 0,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(
                    Icons.Default.Folder,
                    contentDescription = stringResource(R.string.group_move_action),
                    modifier = Modifier.size(20.dp),
                )
                Spacer(Modifier.height(4.dp))
                Text(stringResource(R.string.group_move_action), fontSize = 11.sp)
            }
        }

        // Delete button (matching iOS)
        MinisTextButton(
            onClick = onDelete,
            enabled = selectedCount > 0,
        ) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(
                    Icons.Default.Delete,
                    contentDescription = stringResource(R.string.delete),
                    tint = if (selectedCount > 0) MaterialTheme.colorScheme.error else Color.Gray,
                    modifier = Modifier.size(20.dp),
                )
                Spacer(Modifier.height(4.dp))
                Text(
                    stringResource(R.string.delete),
                    fontSize = 11.sp,
                    color = if (selectedCount > 0) MaterialTheme.colorScheme.error else Color.Gray,
                )
            }
        }
    }
}

// ─── Section Header (matching iOS .subheadline.weight(.semibold)) ───────────

@Composable
private fun SectionHeader(
    title: String,
    /**
     * [FEAT-261115-17] Non-null makes the header a fold toggle with the Recent
     * section's chevron (UnreadSectionHeader): the Pinned section passes its
     * state, every other header passes nothing and is drawn as before.
     */
    collapsed: Boolean? = null,
    onToggle: () -> Unit = {},
) {
    // T172: title may now be a localized string, so compare against the
    // localized "Pinned" rather than the hardcoded enum label.
    val isPinned = title == stringResource(R.string.sessionlist_section_pinned)
    val label: @Composable () -> Unit = {
        if (isPinned) {
            Icon(
                imageVector = Icons.Default.PushPin,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier
                    .size(14.dp)
                    .padding(end = 0.dp),
            )
            Spacer(modifier = Modifier.width(4.dp))
        }
        Text(
            text = title,
            fontSize = 14.sp,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
    if (collapsed == null) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 8.dp)
                .padding(top = 4.dp),
        ) { label() }
        return
    }
    // Same metrics as the plain header (16 dp start, 4 + 8 dp above, 8 dp
    // below), with the tap area and chevron of the Recent header.
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 16.dp, end = 8.dp, top = 4.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(8.dp))
                .clickable(onClick = onToggle)
                .padding(vertical = 8.dp)
                .semantics(mergeDescendants = true) { heading() },
        ) {
            label()
            Spacer(modifier = Modifier.width(6.dp))
            Icon(
                Icons.Filled.KeyboardArrowDown,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.outline,
                modifier = Modifier
                    .size(16.dp)
                    .rotate(if (collapsed) -90f else 0f),
            )
        }
    }
}

// ─── Session Item (context menu replaces swipe-to-delete, matching iOS) ─────

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SessionItemContent(
    session: ChatSessionEntity,
    isSelecting: Boolean,
    selectedIds: Set<String>,
    onSessionClick: (String) -> Unit,
    onToggleSelect: (String) -> Unit,
    // [T-android-sessionlist-longpress-select] Context-menu Select: enters
    // selection mode with this row selected (distinct from onToggleSelect,
    // which only flips set membership while ALREADY selecting).
    onEnterSelect: (String) -> Unit,
    onPinToggle: (String) -> Unit,
    onEditRequest: (ChatSessionEntity) -> Unit,
    onExportRequest: (ChatSessionEntity, String) -> Unit,
    /** [FEAT-261126-02] Schedule submenu pick; null hides the submenu. */
    onScheduleRequest: ((String, com.openminis.app.ui.scheduled.ScheduledTargetKind) -> Unit)? = null,
    onRegenerateTitle: (String) -> Unit,
    /** [FEAT-261113-06] Re-classify the icon alone; the title stays. */
    onRegenerateIcon: (String) -> Unit = {},
    onDuplicate: (String) -> Unit,
    onDeleteRequest: (String) -> Unit,
    /** [T-android-session-grouping] Opens the group picker for this session. */
    onMoveToGroup: (String) -> Unit,
    /** [FEAT-261104-02] Takes an auto-filed chat out of its group. */
    onRemoveAutoFiled: ((ChatSessionEntity) -> Unit)? = null,
    /**
     * [T-android-session-grouping] True only when this session belongs to a group
     * that ACTUALLY EXISTS locally — not merely `folderId != null`.
     *
     * A dangling folder_id renders as ungrouped (see partitionByFolder), so
     * deciding the wording from the raw id alone made the row and its menu
     * disagree: the session sat in the date buckets while its menu offered
     * "更换分组". The caller resolves membership the same way the list does.
     */
    isFiled: Boolean,
    isRegenerating: Boolean = false,
    searchQuery: String = "",
    searchSnippet: String? = null,
    /**
     * [T-android-folder-card-ios-parity] Overrides the row's own surface
     * background. Folder members pass Transparent so the group container's
     * welded fill shows through; null keeps the default surface.
     */
    rowBackground: Color? = null,
    /**
     * [T-android-split-selection-shape] True when this row sits inside a folder
     * container. Kept separate from [rowBackground] because that colour now
     * also carries the two-pane selection tint — see SessionRow.
     */
    isFolderMember: Boolean = false,
    /** [PAR-261028-08] Set on an Unread-section mirror row: where the chat lives (its label). */
    mirrorSource: UnreadPartition.Source? = null,
    /** [PAR-261028-08] A mirror row kept after its chat was read: drawn dimmed. */
    mirrorRead: Boolean = false,
    /** [PAR-261028-09] Non-null on a mirror row that just became unread: the batch id its dot pops in for. */
    unreadDotEntrance: Int? = null,
) {
    if (isSelecting) {
        val isSelected = session.id in selectedIds
        SessionRow(
            session = session,
            onClick = { onToggleSelect(session.id) },
            onLongClick = null,
            searchQuery = searchQuery,
            searchSnippet = searchSnippet,
            rowBackground = rowBackground,
            isFolderMember = isFolderMember,
            leadingIcon = {
                MenuItemIcon(icon = if (isSelected) MenuSymbols.CheckCircle else MenuSymbols.Circle, tint = if (isSelected) MaterialTheme.colorScheme.primary
                    else MaterialTheme.colorScheme.onSurfaceVariant)
            },
        )
    } else {
        var showContextMenu by remember { mutableStateOf(false) }
        var pressOffset by remember { mutableStateOf(DpOffset.Zero) }
        // [T-android-menu-press-side] Which HALF of the row the finger was on.
        // Pressing on the right used to left-anchor the menu at the finger,
        // overflow the window, and get clamped left — so the popup (and its
        // top-LEFT-origin scale animation) visually appeared to the left of
        // the finger. Right-half presses now anchor the menu's RIGHT edge at
        // the press point with a matching top-right animation origin, so the
        // menu hangs off the finger naturally on both sides.
        var menuAlignEnd by remember { mutableStateOf(false) }
        var rowWidthPx by remember { mutableFloatStateOf(0f) }
        val density = LocalDensity.current
        val isPinned = session.pinnedAt != null

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .onSizeChanged { rowWidthPx = it.width.toFloat() },
        ) {
            SessionRow(
                session = session,
                onClick = { onSessionClick(session.id) },
                searchQuery = searchQuery,
                searchSnippet = searchSnippet,
                rowBackground = rowBackground,
                isFolderMember = isFolderMember,
                mirrorSource = mirrorSource,
                mirrorRead = mirrorRead,
                unreadDotEntrance = unreadDotEntrance,
                onLongClick = { offsetPx ->
                    pressOffset = with(density) {
                        DpOffset(offsetPx.x.toDp(), offsetPx.y.toDp())
                    }
                    menuAlignEnd = rowWidthPx > 0f && offsetPx.x > rowWidthPx / 2f
                    showContextMenu = true
                },
            )
            // Loading overlay when regenerating title
            if (isRegenerating) {
                Box(
                    modifier = Modifier
                        .matchParentSize()
                        .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.7f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        androidx.compose.material3.CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp,
                        )
                        Text(
                            stringResource(R.string.sessionlist_regenerating_title),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                    }
                }
            }
            // Invisible zero-size anchor at the press position — DropdownMenu
            // will open from here so it follows the touch point.
            Box(
                modifier = Modifier
                    .offset(x = pressOffset.x, y = pressOffset.y)
                    .size(1.dp),
            ) {
                MinisMenu(
                    expanded = showContextMenu,
                    onDismissRequest = { showContextMenu = false },
                    alignEnd = menuAlignEnd,
                ) {
                // [PAR-261028-08] Mark as Read / Mark as Unread (iOS row menu).
                val isUnread = session.id in com.openminis.app.service.SessionUnreadStore.ids.collectAsState().value
                DropdownMenuItem(
                    text = { Text(stringResource(if (isUnread) R.string.unread_mark_read else R.string.unread_mark_unread)) },
                    onClick = {
                        showContextMenu = false
                        if (isUnread) com.openminis.app.service.SessionUnreadStore.markRead(session.id)
                        else com.openminis.app.service.SessionUnreadStore.markUnread(session.id)
                        // [FIX-261125-RECENTORDER] On the open chat: its Recent row follows.
                        RecentHold.requestRecapture(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(if (isUnread) MenuSymbols.MarkChatRead else MenuSymbols.MarkChatUnread)
                    },
                )
                // Pin / Unpin
                DropdownMenuItem(
                    text = { Text(stringResource(if (isPinned) R.string.sessionlist_unpin else R.string.sessionlist_pin)) },
                    onClick = {
                        showContextMenu = false
                        onPinToggle(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(if (isPinned) MenuSymbols.Close else MenuSymbols.PushPin)
                    },
                )
                // Export submenu (JSON / Plain Text)
                var showExportSub by remember { mutableStateOf(false) }
                DropdownMenuItem(
                    text = {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                            Text(stringResource(R.string.sessionlist_export))
                            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, modifier = Modifier.size(16.dp))
                        }
                    },
                    onClick = { showExportSub = !showExportSub },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.Share)
                    },
                )
                if (showExportSub) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.sessionlist_export_json), modifier = Modifier.padding(start = 24.dp)) },
                        onClick = {
                            showContextMenu = false
                            onExportRequest(session, "json")
                        },
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.sessionlist_export_plain), modifier = Modifier.padding(start = 24.dp)) },
                        onClick = {
                            showContextMenu = false
                            onExportRequest(session, "text")
                        },
                    )
                }
                // [FEAT-261126-02] Schedule submenu: a new scheduled task for
                // this chat, opened in the picked mode. Not offered on an agent
                // child chat - the task editor's chat picker hides those too.
                if (onScheduleRequest != null && !session.isChild) {
                    var showScheduleSub by remember { mutableStateOf(false) }
                    DropdownMenuItem(
                        text = {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Text(stringResource(R.string.sessionlist_schedule))
                                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, modifier = Modifier.size(16.dp))
                            }
                        },
                        onClick = { showScheduleSub = !showScheduleSub },
                        leadingIcon = {
                            MenuItemIcon(Icons.Outlined.Schedule)
                        },
                    )
                    if (showScheduleSub) {
                        com.openminis.app.ui.scheduled.ScheduledTaskPrefill.menuItems.forEach { (kind, labelRes) ->
                            DropdownMenuItem(
                                text = { Text(stringResource(labelRes), modifier = Modifier.padding(start = 24.dp)) },
                                onClick = {
                                    showContextMenu = false
                                    onScheduleRequest(session.id, kind)
                                },
                            )
                        }
                    }
                }
                // Edit Title & Category
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_edit_title_category)) },
                    onClick = {
                        showContextMenu = false
                        onEditRequest(session)
                    },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.Edit)
                    },
                )
                // Regenerate Title
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_regenerate_title)) },
                    onClick = {
                        showContextMenu = false
                        onRegenerateTitle(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.Refresh)
                    },
                )
                // [FEAT-261113-06] Regenerate Icon: the icon alone, from the
                // conversation. An icon the user picked is kept.
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_regenerate_icon)) },
                    onClick = {
                        showContextMenu = false
                        onRegenerateIcon(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(Icons.Outlined.AutoAwesome)
                    },
                )
                // Duplicate
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_duplicate)) },
                    onClick = {
                        showContextMenu = false
                        onDuplicate(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.ContentCopy)
                    },
                )
                // Move to / Change Group
                // [T-android-session-grouping] The wording follows membership:
                // a session already in a group is being MOVED BETWEEN groups,
                // not filed for the first time. Same idiom as Pin/Unpin.
                //
                // A single item opening a sheet, deliberately NOT an inline
                // submenu of group names — the menu body would then cost
                // O(groups) to compose on every open, and the group data would
                // have to be captured into the menu closure.
                DropdownMenuItem(
                    text = {
                        Text(
                            stringResource(
                                if (isFiled) R.string.group_change
                                else R.string.group_move_to,
                            ),
                        )
                    },
                    onClick = {
                        showContextMenu = false
                        onMoveToGroup(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(if (isFiled) MenuSymbols.DriveFileMove
                            else MenuSymbols.Folder)
                    },
                )
                // [FEAT-261104-02] Auto-grouping filed this chat: say so, and
                // take it back out in one tap.
                if (isFiled && session.isAutoFiled && onRemoveAutoFiled != null) {
                    DropdownMenuItem(
                        text = {
                            Column {
                                Text(stringResource(R.string.session_auto_filed_remove))
                                Text(
                                    stringResource(R.string.session_auto_filed),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        },
                        onClick = {
                            showContextMenu = false
                            onRemoveAutoFiled(session)
                        },
                        leadingIcon = { MenuItemIcon(MenuSymbols.FolderOff) },
                    )
                }
                // Select
                // [T-android-sessionlist-longpress-select] Must ENTER
                // selection mode, not just toggle the hidden set —
                // onToggleSelect alone never set isSelecting, so nothing
                // visibly happened and the id sat invisibly pre-selected.
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.sessionlist_select_action)) },
                    onClick = {
                        showContextMenu = false
                        onEnterSelect(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.ChecklistRtl)
                    },
                )
                MinisMenuDivider()
                // Delete
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) },
                    onClick = {
                        showContextMenu = false
                        onDeleteRequest(session.id)
                    },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.Delete, tint = MaterialTheme.colorScheme.error)
                    },
                )
                }
            }
        }
    }
}

/**
 * [T-android-session-grouping] The card that heads a group's block.
 *
 * Tapping it collapses/expands (accordion — opening one closes the others).
 * Long-pressing opens the management menu: pin, rename, dissolve. Dissolve is
 * deliberately NOT tinted destructive — it moves sessions back to the main list
 * and deletes nothing, and tinting it red would train the eye to read it as the
 * dangerous item.
 */
@OptIn(ExperimentalFoundationApi::class)
// ─── [T-android-folder-card-ios-parity] Folder container surface ────────────
//
// Port of iOS FolderSurface + FolderSegmentBorder (ContentView.swift): the
// folder group renders as ONE floating rounded container. Collapsed = a lone
// 16dp-radius card; expanded = the card becomes the TOP segment and each
// member row a MIDDLE/BOTTOM segment of the same surface, with the hairline
// border tiled around the outer perimeter only — no horizontal lines at row
// boundaries, so the pieces read as a single welded outline. Rows stay
// independent LazyColumn items (the iOS "never merge rows into one view"
// rule); only the background/border segmentation composes them.

private enum class FolderSegment { LONE, TOP, MIDDLE, BOTTOM }

/**
 * Edge highlight for the folder container: bright hairline in dark mode, a
 * subtle dark line in light mode (white would vanish on the light page) —
 * iOS `folderEdgeHighlight` verbatim.
 */
@Composable
private fun folderEdgeColor(): Color =
    if (ChatColors.isDark) Color.White.copy(alpha = 0.30f)
    else Color.Black.copy(alpha = 0.08f)

@Composable
private fun folderFillColor(): Color = MaterialTheme.colorScheme.surfaceContainerLow

private fun Modifier.folderSurface(
    segment: FolderSegment,
    fill: Color,
    edge: Color,
): Modifier = drawWithContent {
    val r = 16.dp.toPx()
    val w = size.width
    val h = size.height
    val cr = CornerRadius(r, r)

    val fillPath = Path().apply {
        when (segment) {
            FolderSegment.LONE -> addRoundRect(RoundRect(0f, 0f, w, h, cr))
            FolderSegment.TOP -> addRoundRect(
                RoundRect(
                    rect = Rect(0f, 0f, w, h),
                    topLeft = cr, topRight = cr,
                    bottomLeft = CornerRadius.Zero, bottomRight = CornerRadius.Zero,
                ),
            )
            FolderSegment.MIDDLE -> addRect(Rect(0f, 0f, w, h))
            FolderSegment.BOTTOM -> addRoundRect(
                RoundRect(
                    rect = Rect(0f, 0f, w, h),
                    topLeft = CornerRadius.Zero, topRight = CornerRadius.Zero,
                    bottomLeft = cr, bottomRight = cr,
                ),
            )
        }
    }
    drawPath(fillPath, fill)
    // [PAR-261022-02] The border goes on top of the content, so a selected
    // member's band or a press ripple, which run to the card's inner edge,
    // never paint over it.
    drawContent()

    // Border tiling (iOS FolderSegmentBorder): lone = full outline; top =
    // left edge up + top arcs + right edge down; middle = the two vertical
    // edges only; bottom = the mirror of top. Open paths — never a line
    // across a row boundary.
    val border = Path().apply {
        when (segment) {
            FolderSegment.LONE -> addRoundRect(RoundRect(0f, 0f, w, h, cr))
            FolderSegment.TOP -> {
                moveTo(0f, h)
                lineTo(0f, r)
                arcTo(Rect(0f, 0f, 2 * r, 2 * r), 180f, 90f, false)
                lineTo(w - r, 0f)
                arcTo(Rect(w - 2 * r, 0f, w, 2 * r), 270f, 90f, false)
                lineTo(w, h)
            }
            FolderSegment.MIDDLE -> {
                moveTo(0f, 0f); lineTo(0f, h)
                moveTo(w, 0f); lineTo(w, h)
            }
            FolderSegment.BOTTOM -> {
                moveTo(0f, 0f)
                lineTo(0f, h - r)
                arcTo(Rect(0f, h - 2 * r, 2 * r, h), 180f, -90f, false)
                lineTo(w - r, h)
                arcTo(Rect(w - 2 * r, h - 2 * r, w, h), 90f, -90f, false)
                lineTo(w, 0f)
            }
        }
    }
    drawPath(border, edge, style = Stroke(width = 0.75.dp.toPx()))
}

/**
 * [T-folder-pages] "Show N more (M left)" below an open folder's shown
 * members (iOS folderShowMoreRow): the container's BOTTOM segment, in the
 * accent colour, adding one page per tap.
 */
@Composable
private fun FolderShowMoreRow(hidden: Int, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .padding(start = LIST_GUTTER, end = LIST_GUTTER, bottom = 4.dp)
            .folderSurface(FolderSegment.BOTTOM, fill = folderFillColor(), edge = folderEdgeColor())
            .clip(RoundedCornerShape(bottomStart = 16.dp, bottomEnd = 16.dp))
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = AVATAR_INSET, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Icon(
            Icons.Filled.KeyboardArrowDown,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(18.dp),
        )
        Text(
            stringResource(R.string.sessionlist_folder_show_more, FolderPages.nextPageCount(hidden), hidden),
            fontSize = 14.sp,
            fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.primary,
        )
    }
}

/**
 * Port of iOS GroupGlyphShape: the "grouped list" glyph — two rounded-square
 * rings on the left, four list lines on the right — traced from the same
 * 1024-unit SVG. Rings are even-odd so the whole glyph is a single fill.
 */
private fun groupGlyphPath(side: Float): Path = Path().apply {
    fillType = PathFillType.EvenOdd
    val u = side / 1024f

    fun ring(x: Float, y: Float) {
        // Outer 325.8×325.8 with r 93; inner inset by the 46.5 stroke.
        val outer = Rect(x * u, y * u, (x + 325.8f) * u, (y + 325.8f) * u)
        addRoundRect(RoundRect(outer, CornerRadius(93f * u)))
        val inner = Rect(
            outer.left + 46.5f * u, outer.top + 46.5f * u,
            outer.right - 46.5f * u, outer.bottom - 46.5f * u,
        )
        addRoundRect(RoundRect(inner, CornerRadius(46.5f * u)))
    }

    fun line(cy: Float) {
        val rect = Rect(
            558.5f * u, (cy - 23.27f) * u,
            (558.5f + 325.8f) * u, (cy + 23.27f) * u,
        )
        addRoundRect(RoundRect(rect, CornerRadius(23.27f * u)))
    }

    ring(139.6f, 139.6f)
    ring(139.6f, 511.9f)
    line(209.5f)
    line(395.6f)
    line(581.8f)
    line(768.0f)
}

/**
 * [PAR-261022-02] A group's avatar, WeChat style (Windows UI-261022-02..04):
 * a rounded square of side [size], lightly tinted, holding the avatars of
 * its most recently updated members, newest first, laid out by
 * [memberTileCells]. It follows [FolderGroupBlock.tileMembers], so it
 * changes as the members do. Chats stay circles, so the square reads as a
 * different kind of thing. An empty group shows the group glyph.
 * [loadingColor]: non-null while a member is working, so a comet of that
 * colour runs round the tile's edge ([GroupLoadingBorder], UI-261023-03).
 * The member cells never spin.
 */
@Composable
private fun FolderMemberTile(members: List<FolderTileMember>, size: Dp = 44.dp, loadingColor: Color? = null) {
    val scale = size.value / 44f
    val muted = MaterialTheme.colorScheme.onSurfaceVariant
    Box(
        modifier = Modifier
            .size(size)
            .background(
                muted.copy(alpha = if (ChatColors.isDark) 0.22f else 0.16f),
                RoundedCornerShape((12f * scale).dp),
            ),
        contentAlignment = Alignment.Center,
    ) {
        if (loadingColor != null) {
            GroupLoadingBorder(
                cornerRadius = (12f * scale).dp,
                color = loadingColor,
                modifier = Modifier.matchParentSize(),
            )
        }
        if (members.isEmpty()) {
            Canvas(Modifier.size(size * 0.5f)) {
                drawPath(groupGlyphPath(this.size.width), muted)
            }
            return@Box
        }
        memberTileCells(members.size).zip(members).forEach { (cell, member) ->
            val style = categoryStyle(member.category)
            val side = (cell.side * scale).dp
            Box(
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .offset(x = (cell.x * scale).dp, y = (cell.y * scale).dp)
                    .size(side)
                    // 35 %: a row's highlighted tint - a cell is small, the
                    // 18 % resting tint would wash out on the tile's grey.
                    .background(style.color.copy(alpha = 0.35f), CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = style.icon,
                    contentDescription = null,
                    tint = style.color,
                    modifier = Modifier.size(side * 0.55f),
                )
            }
        }
    }
}

/** [PAR-261022-02] Where a group tile's member cell sits on the 44dp tile, in dp. */
internal data class MemberTileCell(val x: Float, val y: Float, val side: Float)

/**
 * [PAR-261022-02] The cells of a 44dp group tile, newest member first (Windows
 * `member_tile_cells`): 4dp inset, 2dp between cells. One member at a cell's
 * size in the middle (filling the tile, it read as a chat, not a group); two
 * side by side; three as one centred on top and two below; four in a 2 x 2.
 */
internal fun memberTileCells(n: Int): List<MemberTileCell> {
    val pad = 4f
    val gap = 2f
    val inner = 44f - 2 * pad
    val cell = (inner - gap) / 2
    val far = pad + cell + gap
    val mid = pad + (inner - cell) / 2
    return when {
        n <= 0 -> emptyList()
        n == 1 -> listOf(MemberTileCell(mid, mid, cell))
        n == 2 -> listOf(MemberTileCell(pad, mid, cell), MemberTileCell(far, mid, cell))
        n == 3 -> listOf(MemberTileCell(mid, pad, cell), MemberTileCell(pad, far, cell), MemberTileCell(far, far, cell))
        else -> listOf(
            MemberTileCell(pad, pad, cell), MemberTileCell(far, pad, cell),
            MemberTileCell(pad, far, cell), MemberTileCell(far, far, cell),
        )
    }
}

/**
 * [PAR-261022-02] How far a row's avatar stays from its fill's left, top and
 * bottom edges (and the time from its right), and the group tile from its
 * card's inner edges. [UI-261101-16] 10dp with the 6dp [LIST_GUTTER], as on iOS:
 * the card sits further in, and the two still add up to the 16dp content keyline.
 */
internal val AVATAR_INSET_DP = 10.dp
private val AVATAR_INSET = AVATAR_INSET_DP

/** [UI-261101-16] A row's top and bottom, apart from [AVATAR_INSET]: keeps its 68dp (44dp avatar). */
internal val ROW_VERTICAL_INSET_DP = 12.dp
private val ROW_VERTICAL_INSET = ROW_VERTICAL_INSET_DP

/** [PAR-261022-02] The space between the screen edge and a row's fill or a group card. */
private val LIST_GUTTER = 6.dp

/**
 * [UI-261103-02] A loose row's fill, apart from [ROW_VERTICAL_INSET], is held
 * this far off the row's top and bottom, and its inside is [AVATAR_INSET] on
 * every side. The fill used to run the row's full 68dp: in the sidebar the
 * selected row's tint and the hovered neighbour's touched, and the fill was
 * taller inside (12dp) than wide (10dp). The row stays 68dp; folder members
 * keep their square bands, which are one card.
 */
internal val LOOSE_ROW_FILL_GAP = 2.dp
internal val LOOSE_ROW_FILL_INSET = AVATAR_INSET_DP

/**
 * [UI-261103-02] A row's title and last message, sized to their text. Left to
 * the theme's 24sp they stacked to 49dp, above the 44dp avatar: rows came out
 * 73dp instead of 68dp, with the space above and below the avatar larger than
 * beside it.
 */
internal val ROW_TITLE_LINE_HEIGHT = 20.sp
internal val ROW_SUBTITLE_LINE_HEIGHT = 18.sp

@Composable
private fun FolderCard(
    block: FolderGroupBlock,
    /**
     * [T-search-folder-expand] The query while a result set is on screen, else
     * null: the name highlights its hit and the count line reads "N matching
     * chats".
     */
    searchQuery: String? = null,
    /**
     * [PAR-261117-01] Selected and total members while [SelectModeFolders]
     * is in force, else null. Then a tap on the card selects the whole
     * folder ([onSelectToggle]), the arrow is a button of its own
     * ([onSelectFoldToggle]) and there is no long-press menu.
     */
    selectCount: Pair<Int, Int>? = null,
    onSelectToggle: () -> Unit = {},
    onSelectFoldToggle: () -> Unit = {},
    onToggle: () -> Unit,
    onTogglePin: () -> Unit,
    onRename: () -> Unit,
    onDissolve: () -> Unit,
    /** iOS "New Chat in Group": start a chat that files into this folder. */
    onNewChatInGroup: () -> Unit,
    /** iOS "Delete Group & N Sessions": destructive, folder + all members. */
    onDeleteWithSessions: () -> Unit,
    /** [PAR-261101-19] Files dropped on the card. */
    onFilesDropped: (android.view.DragEvent) -> Boolean = { false },
) {
    var menuOpen by remember { mutableStateOf(false) }
    var dropHover by remember { mutableStateOf(false) }
    val currentFilesDropped by androidx.compose.runtime.rememberUpdatedState(onFilesDropped)
    val dropTarget = remember {
        object : androidx.compose.ui.draganddrop.DragAndDropTarget {
            override fun onEntered(event: androidx.compose.ui.draganddrop.DragAndDropEvent) { dropHover = true }
            override fun onExited(event: androidx.compose.ui.draganddrop.DragAndDropEvent) { dropHover = false }
            override fun onEnded(event: androidx.compose.ui.draganddrop.DragAndDropEvent) { dropHover = false }
            override fun onDrop(event: androidx.compose.ui.draganddrop.DragAndDropEvent): Boolean =
                currentFilesDropped(event.toAndroidDragEvent())
        }
    }
    // [T-android-menu-press-side] Anchor the long-press menu at the FINGER,
    // not the card. combinedClickable gave no press coordinates, so the menu
    // anchored to the whole card Box and always opened at the card's LEFT
    // edge — pressing the right side popped the menu on the left (captured
    // on-device: left-press and right-press produced pixel-identical menu
    // positions). Same press-point + half-side rule as SessionItemContent.
    var pressOffset by remember { mutableStateOf(DpOffset.Zero) }
    var menuAlignEnd by remember { mutableStateOf(false) }
    val headerPressInteractions = remember { MutableInteractionSource() }
    val density = LocalDensity.current
    val expandLabel = stringResource(
        if (block.isCollapsed) R.string.group_expand else R.string.group_collapse,
    )
    val selectCountSpoken = selectCount?.let { stringResource(R.string.group_select_count_spoken, it.first, it.second) }.orEmpty()
    // Expanded-with-members: the card is the container's TOP segment and
    // welds onto the first member row (no bottom gap). Collapsed or empty:
    // a lone floating card. Mirrors iOS FolderCardBackground.
    val isExpandedWithRows = !block.isCollapsed && block.ids.isNotEmpty()
    val chevronRotation by animateFloatAsState(
        targetValue = if (block.isCollapsed) -90f else 0f,
        animationSpec = tween(250),
        label = "folderChevron",
    )
    val ctx = androidx.compose.ui.platform.LocalContext.current
    val dateText = remember(block.latestUpdatedAt, ctx) {
        relativeDate(ctx, block.latestUpdatedAt)
    }
    val headerHaptics = androidx.compose.ui.platform.LocalHapticFeedback.current
    // The gesture block below is keyed on Unit: it reads the latest of these.
    val selecting by androidx.compose.runtime.rememberUpdatedState(selectCount != null)
    val currentSelectToggle by androidx.compose.runtime.rememberUpdatedState(onSelectToggle)
    val currentToggle by androidx.compose.runtime.rememberUpdatedState(onToggle)
    Box(
        modifier = Modifier
            // The outer inset floats the rounded card inside the list width
            // (iOS: the inset frame is what separates it from the full-bleed
            // session rows at a glance). [PAR-261022-02] LIST_GUTTER outside +
            // AVATAR_INSET inside = 16dp, the tile on the rows' avatar column.
            .padding(
                start = LIST_GUTTER, end = LIST_GUTTER, top = 4.dp,
                bottom = if (isExpandedWithRows) 0.dp else 4.dp,
            )
            .folderSurface(
                segment = if (isExpandedWithRows) FolderSegment.TOP else FolderSegment.LONE,
                fill = if (dropHover) MaterialTheme.colorScheme.primary.copy(alpha = 0.16f) else folderFillColor(),
                edge = folderEdgeColor(),
            )
            .dragAndDropTarget(shouldStartDragAndDrop = { true }, target = dropTarget),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                // Clip BEFORE the clickable so the press ripple takes the
                // card's own rounded shape — an unclipped ripple paints a
                // square highlight over the rounded surface. Expanded: only
                // the top corners are round (the card is the container's TOP
                // segment), so the ripple must stay square at the weld.
                .clip(
                    if (isExpandedWithRows) {
                        RoundedCornerShape(topStart = 16.dp, topEnd = 16.dp)
                    } else {
                        RoundedCornerShape(16.dp)
                    },
                )
                // detectTapGestures instead of combinedClickable so the
                // long-press OFFSET is available for menu anchoring; the
                // ripple is driven by hand through the InteractionSource
                // (same pattern as SessionRow's press indication).
                .indication(headerPressInteractions, LocalIndication.current)
                .pointerInput(Unit) {
                    detectTapGestures(
                        onPress = { offset ->
                            val press = PressInteraction.Press(offset)
                            headerPressInteractions.emit(press)
                            val released = tryAwaitRelease()
                            headerPressInteractions.emit(
                                if (released) PressInteraction.Release(press)
                                else PressInteraction.Cancel(press),
                            )
                        },
                        onTap = { if (selecting) currentSelectToggle() else currentToggle() },
                        onLongPress = { offset ->
                            if (selecting) return@detectTapGestures
                            // detectTapGestures gives no haptic of its own —
                            // see the SessionRow note; fired by hand so the
                            // group header matches every other long-press menu.
                            headerHaptics.performHapticFeedback(
                                androidx.compose.ui.hapticfeedback.HapticFeedbackType.LongPress
                            )
                            pressOffset = with(density) {
                                DpOffset(offset.x.toDp(), offset.y.toDp())
                            }
                            menuAlignEnd = offset.x > size.width / 2f
                            menuOpen = true
                        },
                    )
                }
                .semantics(mergeDescendants = selectCount == null) {
                    if (selectCount == null) {
                        onClick(label = expandLabel) { onToggle(); true }
                    } else {
                        stateDescription = selectCountSpoken
                        onClick { onSelectToggle(); true }
                    }
                }
                // [PAR-261022-02] The tile is as far from the card's inner
                // left, top and bottom edges as a row's avatar from its fill's.
                // [UI-261101-15] 10dp top and bottom, iOS's: a 64dp card, measured
                // at 74dp with the inherited line heights below.
                .padding(horizontal = AVATAR_INSET, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // [T-android-group-pause-badge-restamp] Collapsed-only paused
            // badge, in the same bottom-end corner and the same visual
            // language as the session rows' SessionBadgeOverlay — the symbol
            // the user already knows, in the position they know it. Expanded
            // groups show their members' own row badges instead, so a header
            // copy would leave the user guessing which row it refers to.
            // `anyPaused` already carries the 24h freshness filter; rows are
            // deliberately unfiltered.
            if (selectCount != null) {
                // [PAR-261117-01] The circle, where a member row has its own:
                // ticked when every member is selected.
                val ticked = selectCount.second > 0 && selectCount.first == selectCount.second
                // At the box's start, which puts it on the member rows' circles.
                Box(modifier = Modifier.size(44.dp), contentAlignment = Alignment.CenterStart) {
                    MenuItemIcon(
                        icon = if (ticked) MenuSymbols.CheckCircle else MenuSymbols.Circle,
                        tint = if (ticked) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            } else
            Box(modifier = Modifier.size(44.dp)) {
                // [UI-261023-03] A closed group with a working member: a comet
                // runs round the tile's edge, in the newest working member's
                // avatar colour. Open, the member rows show their own rings,
                // so the tile stays still (no track either).
                FolderMemberTile(
                    members = block.tileMembers,
                    loadingColor = if (block.isCollapsed && block.anyActive) groupLoadingColor(block.activeCategory) else null,
                )
                if (block.isCollapsed && block.anyUnread) {
                    UnreadDot(
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            // [UI-261023-07] iOS's group dot corner, 2dp
                            // further left and down (UI-261023-09).
                            .offset(x = 2.5.dp, y = (-2.5).dp),
                        ringColor = folderFillColor(),
                    )
                }
                // [PAR-261028-04] Waiting for an answer wins over paused:
                // answering is what resumes the run.
                if (block.isCollapsed && block.anyAwaitingAnswer) {
                    AwaitingAnswerBadge(
                        modifier = Modifier.align(Alignment.BottomEnd),
                        ringColor = folderFillColor(),
                    )
                } else if (block.isCollapsed && block.anyPaused) {
                    SessionBadgeOverlay(
                        state = com.openminis.app.service.SessionBadgeStore
                            .SessionBadgeState.PAUSED,
                        modifier = Modifier.align(Alignment.BottomEnd),
                        // Ringed in the card's fill: the tile under it is busy
                        // with member cells.
                        ringColor = folderFillColor(),
                    )
                } else if (block.isCollapsed && block.anyAwaitingSchedule) {
                    // [FIX-261124-08] A closed group with a member only waiting
                    // for its scheduled task: the rows' still clock, lowest in
                    // the corner. Shown together with the comet above when
                    // another member is working.
                    ScheduledWaitingBadge(
                        modifier = Modifier.align(Alignment.BottomEnd),
                        ringColor = folderFillColor(),
                    )
                }
            }
            // [PAR-261022-02] A row's avatar-to-title gap, so the group name
            // starts where its members' titles do.
            Spacer(Modifier.width(12.dp))
            Column(
                modifier = Modifier.weight(1f),
                // [T-android-group-header-spacing] Match the session row's
                // title→lastMessage gap (SessionRow uses spacedBy(1.dp)). The
                // group name→summary line is the same 16sp-SemiBold → 14sp-
                // onSurfaceVariant pattern, so a wider 4dp gap here made the
                // group header look inconsistently loose next to plain rows.
                verticalArrangement = Arrangement.spacedBy(1.dp),
            ) {
                // User data — rendered verbatim, never a string lookup.
                Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    // [T-search-folder-expand] A folder-name hit is highlighted like a title hit.
                    if (searchQuery != null) highlightedAnnotatedString(block.folder.name, searchQuery)
                    else androidx.compose.ui.text.AnnotatedString(block.folder.name),
                    fontSize = 16.sp,
                    // [UI-261101-15] The inherited 24sp on both lines stood the
                    // text taller than the tile, so it, not the tile, set the height.
                    lineHeight = 20.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                }
                Text(
                    // totalCount, not ids.size — a collapsed group renders no
                    // rows but must still report its real membership. iOS
                    // summary line: "N chats · <newest member title>".
                    when {
                        // [PAR-261117-01] Select mode: selected / total, folded or open.
                        selectCount != null -> "${selectCount.first}/${selectCount.second}"
                        // [T-search-folder-collapse] Folded for this search: how many
                        // matches the fold hides (the count line, as on iOS).
                        searchQuery != null && block.isCollapsed && block.totalCount > 0 ->
                            stringResource(R.string.sessionlist_folder_matches_hidden, block.totalCount)
                        // In a result set the members are the matches.
                        searchQuery != null ->
                            stringResource(R.string.sessionlist_folder_matching_chats, block.totalCount)
                        block.totalCount > 0 && block.summaryTitle != null ->
                            stringResource(R.string.group_n_chats, block.totalCount) +
                                " · " + block.summaryTitle
                        block.totalCount > 0 ->
                            stringResource(R.string.group_n_chats, block.totalCount)
                        else -> stringResource(R.string.group_empty)
                    },
                    fontSize = 14.sp,
                    lineHeight = 18.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Spacer(Modifier.width(8.dp))
            Column(
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                // [PAR-261117-01] No date in select mode: with the 40dp arrow
                // button under it the card would stand taller than its tile.
                if (selectCount == null) Text(
                    dateText,
                    fontSize = 13.sp,
                    // [UI-261101-15] This column set the card's height too: 24sp
                    // inherited + 6dp + the 18dp chevron is 48dp, over the 44dp tile.
                    lineHeight = 16.sp,
                    color = MaterialTheme.colorScheme.outline,
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    if (block.folder.isPinned) {
                        Icon(
                            Icons.Default.PushPin,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.outline,
                            modifier = Modifier.size(12.dp),
                        )
                    }
                    if (selectCount != null) {
                        // [PAR-261117-01] A button of its own: it only opens or
                        // closes the folder. 40dp to touch, the 18dp arrow inside.
                        Box(
                            modifier = Modifier
                                .size(40.dp)
                                .clip(CircleShape)
                                .clickable(onClickLabel = expandLabel, role = Role.Button, onClick = onSelectFoldToggle),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                Icons.Default.KeyboardArrowDown,
                                contentDescription = expandLabel,
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(22.dp).rotate(chevronRotation),
                            )
                        }
                    } else
                    Icon(
                        Icons.Default.KeyboardArrowDown,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.outline,
                        modifier = Modifier
                            .size(18.dp)
                            .rotate(chevronRotation),
                    )
                }
            }
        }
        // Invisible zero-size anchor at the press position — the menu opens
        // from the finger, right-edge-anchored when the press was on the
        // card's right half (see menuAlignEnd above).
        Box(
            modifier = Modifier
                .offset(x = pressOffset.x, y = pressOffset.y)
                .size(1.dp),
        ) {
            MinisMenu(
                expanded = menuOpen,
                onDismissRequest = { menuOpen = false },
                alignEnd = menuAlignEnd,
            ) {
                // [T-android-folder-menu-icons] One icon FAMILY and one frame
                // for every item: Outlined variants in a 20dp box. The old mix
                // (filled PushPin / filled Edit / filled FolderOff at default
                // 24dp) had three different visual weights and optical sizes
                // in a four-item menu.
                val menuIcon: @Composable (androidx.compose.ui.graphics.vector.ImageVector) -> Unit =
                    { image -> MenuItemIcon(image) }
                DropdownMenuItem(
                    text = {
                        Text(
                            stringResource(
                                if (block.folder.isPinned) R.string.sessionlist_unpin
                                else R.string.sessionlist_pin,
                            ),
                        )
                    },
                    onClick = { menuOpen = false; onTogglePin() },
                    leadingIcon = { menuIcon(MenuSymbols.PushPin) },
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.group_rename)) },
                    onClick = { menuOpen = false; onRename() },
                    leadingIcon = { menuIcon(MenuSymbols.Edit) },
                )
                // iOS folder menu parity: "New Chat in Group" (plus.bubble)
                // sits between Rename and the divider.
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.group_new_chat_in)) },
                    onClick = { menuOpen = false; onNewChatInGroup() },
                    leadingIcon = { menuIcon(MenuSymbols.AddComment) },
                )
                MinisMenuDivider()
                // Dissolve is deliberately NOT destructive-tinted (iOS note):
                // it touches no user data — sessions move back to the main
                // list. Tinting it red would train the eye to read it as the
                // deleting item.
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.group_dissolve)) },
                    onClick = { menuOpen = false; onDissolve() },
                    leadingIcon = { menuIcon(MenuSymbols.FolderOff) },
                )
                MinisMenuDivider()
                // The one destructive item, last, with the count in the title
                // so the consequence is visible in the menu itself, not only
                // in the confirmation dialog (iOS parity).
                DropdownMenuItem(
                    text = {
                        Text(
                            stringResource(
                                R.string.group_delete_with_sessions, block.totalCount,
                            ),
                            color = MaterialTheme.colorScheme.error,
                        )
                    },
                    onClick = { menuOpen = false; onDeleteWithSessions() },
                    leadingIcon = {
                        MenuItemIcon(MenuSymbols.Delete, tint = MaterialTheme.colorScheme.error)
                    },
                )
            }
        }
    }
}

// ─── Session Row (matching iOS SessionRow) ──────────────────────────────────

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SessionRow(
    session: ChatSessionEntity,
    onClick: () -> Unit,
    onLongClick: ((androidx.compose.ui.geometry.Offset) -> Unit)? = null,
    leadingIcon: (@Composable () -> Unit)? = null,
    searchQuery: String = "",
    searchSnippet: String? = null,
    /** See SessionItemContent — Transparent inside a folder container. */
    rowBackground: Color? = null,
    /**
     * [T-android-split-selection-shape] True when this row is a member of a
     * folder container. Passed explicitly rather than inferred from
     * `rowBackground != null`, which conflated "folder member" with "selected"
     * once the two-pane list started tinting the selected row.
     */
    isFolderMember: Boolean = false,
    /** [PAR-261028-08] See SessionItemContent. */
    mirrorSource: UnreadPartition.Source? = null,
    mirrorRead: Boolean = false,
    unreadDotEntrance: Int? = null,
) {
    val style = remember(session.category) { categoryStyle(session.category) }
    val ctx = androidx.compose.ui.platform.LocalContext.current
    val timeText = remember(session.updatedAt, ctx) { relativeDate(ctx, session.updatedAt) }
    val rowHaptics = androidx.compose.ui.platform.LocalHapticFeedback.current

    // [T-android-sessionrow-press-indication] The long-press path uses raw
    // detectTapGestures (it needs the press OFFSET to anchor the context
    // menu), which — unlike clickable — carries no indication, so rows gave
    // zero visual feedback on tap/long-press. Drive the standard ripple by
    // hand: emit Press/Release/Cancel into an InteractionSource from
    // onPress, and mount it with Modifier.indication.
    //
    // Highlight SHAPE mirrors the folder card (user request): ungrouped rows
    // clip the indication to the same LIST_GUTTER-inset, 16dp-radius rounded
    // rect the group card uses — 4dp outside the clip + 12dp inside keeps the
    // 16dp content lead. Folder members skip this: their
    // wrapper Box already clips to the welded container's segment shape
    // (square middles / bottom-rounded last), and a rounded ripple mid-weld
    // would break the one-container illusion.
    val pressInteractions = remember { MutableInteractionSource() }
    // [T-android-split-selection-shape] `inFolder` must be derived from the
    // FOLDER flag, not from "rowBackground is non-null".
    //
    // rowBackground carries two unrelated meanings: Transparent for a folder
    // member (so the welded container shows through) and, since the two-pane
    // list gained a selected row, a primary tint for the selection. The old
    // `rowBackground != null` test could not tell them apart, so a SELECTED
    // ungrouped row was treated as a folder member: it skipped the gutter inset
    // and the 16dp clip, and the tint was painted edge-to-edge as a square
    // band. That is the reported symptom — the highlight looked taller than it
    // was wide-inset, with hard corners.
    val inFolder = isFolderMember
    // [PAR-261022-02] A SELECTED folder member is a square band across the
    // card's inner width (Windows UI-261022-03), no longer an inset rounded
    // pill: it is plainly one row of the card, and the wrapper's clip rounds
    // the last row's band into the card's bottom corners. The card's fill is
    // white / #1C1C1E over the #F2F2F7 / black list, so the selection tint,
    // the same as a loose row's, stands out on it.
    Row(
        modifier = Modifier
            .fillMaxWidth()
            // [PAR-261028-08] A read mirror row at 0.8, as on iOS.
            .alpha(if (mirrorRead) 0.8f else 1f)
            .then(
                if (!inFolder) {
                    Modifier
                        .padding(horizontal = LIST_GUTTER, vertical = LOOSE_ROW_FILL_GAP)
                        .clip(RoundedCornerShape(16.dp))
                } else {
                    Modifier
                }
            )
            // Background AFTER the inset+clip, not before: drawing it first
            // filled the full row width and squared off the corners, so the
            // clip only ever shaped the ripple. Now the tint is the rounded
            // rect itself, matching the folder card's shape and leaving equal
            // gutters left and right.
            .background(rowBackground ?: MaterialTheme.colorScheme.surface)
            .then(
                if (onLongClick != null) {
                    Modifier
                        // Folder members: the wrapper's clip shapes the
                        // ripple to the card's segment, like the selection
                        // band (PAR-261022-02).
                        .indication(pressInteractions, LocalIndication.current)
                        .pointerInput(Unit) {
                            detectTapGestures(
                                onPress = { offset ->
                                    val press = PressInteraction.Press(offset)
                                    pressInteractions.emit(press)
                                    val released = tryAwaitRelease()
                                    pressInteractions.emit(
                                        if (released) PressInteraction.Release(press)
                                        else PressInteraction.Cancel(press),
                                    )
                                },
                                onTap = {
                                    com.openminis.app.diagnostics.PerfLongCtx.click(session.id)
                                    onClick()
                                },
                                onLongPress = { offset ->
                                    // Same reason the ripple is driven by hand
                                    // above: raw detectTapGestures carries no
                                    // built-in feedback, so the haptic that
                                    // `combinedClickable` gives for free has to
                                    // be fired explicitly here.
                                    rowHaptics.performHapticFeedback(
                                        androidx.compose.ui.hapticfeedback.HapticFeedbackType.LongPress
                                    )
                                    onLongClick(offset)
                                },
                            )
                        }
                } else {
                    Modifier.clickable {
                        com.openminis.app.diagnostics.PerfLongCtx.click(session.id)
                        onClick()
                    }
                }
            )
            // [PAR-261022-02] In both branches LIST_GUTTER (loose rows) or the
            // wrapper's gutter (folder members) + AVATAR_INSET puts every avatar
            // - the group tile's too - on one 16dp column. The 44dp avatar and
            // ROW_VERTICAL_INSET keep the row at 68dp.
            .padding(horizontal = AVATAR_INSET, vertical = if (inFolder) ROW_VERTICAL_INSET else LOOSE_ROW_FILL_INSET),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (leadingIcon != null) {
            leadingIcon()
        }

        // Category icon in colored circle (18% opacity matching iOS)
        // [T-android-sidebar-subagent-running] See the folder aggregate above:
        // running sub agents count as this session working.
        // [FIX-261124-06] Spins only while it works: streaming, sub agents, or
        // a scheduled fire being run for it. A chat waiting for its own
        // scheduled task shows the still clock badge (Windows sidebar, commit
        // 00664843a). [FIX-261125-04] The two are independent: working while a
        // task is still planned spins AND keeps the clock (iOS cb12eb381); the
        // badge's surface ring covers the comet under the corner.
        val spinningSessions by SessionActivityTracker.spinningSessions.collectAsState()
        val isActive = session.id in spinningSessions
        val awaitingScheduleSessions by SessionActivityTracker.awaitingScheduleSessions.collectAsState()
        val isAwaitingSchedule = session.id in awaitingScheduleSessions
        // [T-android-session-paused-badge] Head of this session's badge queue
        // — null for the common case. Renders as an overlay in the icon's
        // bottom-right corner, mirroring where iOS's iCloud badge sits so
        // future ICLOUD_SYNCING uses the same anchor.
        val badgeMap by com.openminis.app.service.SessionBadgeStore.byId.collectAsState()
        val badgeHead = badgeMap[session.id]?.firstOrNull()
        val unreadIds by com.openminis.app.service.SessionUnreadStore.ids.collectAsState()
        val awaitingIds by com.openminis.app.agent.userask.UserAskCenter.awaitingSessionIds.collectAsState()
        Box(
            modifier = Modifier.size(44.dp),
        ) {
            Box(
                modifier = Modifier
                    .size(44.dp)
                    .background(
                        color = style.color.copy(alpha = 0.18f),
                        shape = CircleShape,
                    ),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = style.icon,
                    contentDescription = null,
                    tint = style.color,
                    modifier = Modifier.size(20.dp),
                )
            }
            if (isActive) {
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .align(Alignment.Center),
                    contentAlignment = Alignment.Center,
                ) {
                    SpinningRing(
                        color = style.color,
                        modifier = Modifier.size(42.dp),
                    )
                }
            }
            // [PAR-261028-04] A card waiting for an answer wins over the
            // paused badge, and shows while the run is active too (the loop
            // is waiting on the card).
            if (session.id in awaitingIds) {
                AwaitingAnswerBadge(modifier = Modifier.align(Alignment.BottomEnd))
            } else if (badgeHead != null) {
                SessionBadgeOverlay(
                    state = badgeHead,
                    modifier = Modifier.align(Alignment.BottomEnd),
                )
            } else if (isAwaitingSchedule) {
                // [FIX-261124-06] Lowest priority in the corner: the answer
                // card and the paused badge win, as on Windows.
                ScheduledWaitingBadge(modifier = Modifier.align(Alignment.BottomEnd))
            }
            // [UI-261023-07] Unread reply: iOS SessionRow's top-trailing dot,
            // apart from the bottom corner badge so both can show.
            if (session.id in unreadIds) {
                // [PAR-261028-09] A row arriving in the Unread section pops its dot in.
                val dotScale = remember(unreadDotEntrance) {
                    androidx.compose.animation.core.Animatable(if (unreadDotEntrance != null) 0f else 1f)
                }
                LaunchedEffect(unreadDotEntrance) {
                    if (unreadDotEntrance != null) {
                        kotlinx.coroutines.delay(120)
                        dotScale.animateTo(1f, androidx.compose.animation.core.spring(dampingRatio = 0.5f, stiffness = 500f))
                    }
                }
                UnreadDot(
                    modifier = Modifier.align(Alignment.TopEnd).offset(x = (-1).dp, y = 1.dp)
                        .graphicsLayer { scaleX = dotScale.value; scaleY = dotScale.value },
                )
            }
        }

        // Title + last message (or highlighted snippet during search)
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(1.dp),
        ) {
            val titleText = session.title ?: "New Chat"
            if (searchQuery.isNotBlank()) {
                Text(
                    text = highlightedAnnotatedString(titleText, searchQuery),
                    fontSize = 16.sp,
                    lineHeight = ROW_TITLE_LINE_HEIGHT,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            } else {
                Text(
                    text = titleText,
                    fontSize = 16.sp,
                    lineHeight = ROW_TITLE_LINE_HEIGHT,
                    // [PAR-261028-08] A read mirror row is dimmed: secondary
                    // colour, regular weight (the chat's own row never is).
                    fontWeight = if (mirrorRead) FontWeight.Normal else FontWeight.SemiBold,
                    color = if (mirrorRead) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            // During an active search, prefer the matched message snippet
            // (content hit) over the generic lastMessage preview. Falls back
            // to lastMessage when match was title-only (snippet is null).
            if (searchQuery.isNotBlank() && searchSnippet != null) {
                Text(
                    text = highlightedAnnotatedString(searchSnippet, searchQuery),
                    fontSize = 14.sp,
                    lineHeight = ROW_SUBTITLE_LINE_HEIGHT,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            } else {
                val message: @Composable () -> Unit = {
                    Text(
                        // [FIX-261112-01] An attachment-only message reads "Photo", not "[Image]".
                        text = session.lastMessage?.let { sessionPreviewText(it) } ?: "No messages yet",
                        fontSize = 14.sp,
                        lineHeight = ROW_SUBTITLE_LINE_HEIGHT,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                // [PAR-261028-08] A mirror row's group / Pinned tag goes before
                // the last message (iOS FIX-261026-10), the two splitting the
                // line evenly; the title keeps the first line to itself.
                if (mirrorSource != null && mirrorSource != UnreadPartition.Source.None) {
                    EvenSplitRow(spacing = 6.dp, minWidths = listOf(56.dp, 42.dp)) {
                        UnreadSourceTag(mirrorSource)
                        message()
                    }
                } else {
                    message()
                }
            }
        }

        // [FEAT-261104-02] A light hint on a chat auto-grouping filed here;
        // the row's menu has the one-tap "Remove from Group".
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (isFolderMember && session.isAutoFiled) {
                Icon(
                    Icons.Outlined.Bolt,
                    contentDescription = stringResource(R.string.session_auto_filed),
                    tint = MaterialTheme.colorScheme.outline,
                    modifier = Modifier.padding(end = 2.dp).size(13.dp),
                )
            }
            // [FEAT-261111-08] An agent floated something in this chat while it
            // was not on screen: it waits there.
            com.openminis.app.ui.floating.FloatingPendingBadge(session.id)
            // Relative timestamp
            Text(
                text = timeText,
                fontSize = 13.sp,
                color = MaterialTheme.colorScheme.outline,
            )
        }
    }
}

/**
 * Card frame for a [SectionTextField] used inside a dialog.
 *
 * The settings screens get this for free from `SettingsCardBlock`: it supplies
 * the 16dp horizontal inset that SectionTextField deliberately omits (its
 * contentPadding is horizontal = 0 so glyphs align with sibling section rows —
 * T352) and the card surface that gives the input an edge. A dialog has no such
 * parent, so a bare SectionTextField renders as text jammed against its fill
 * with no visible boundary.
 *
 * Reuses the same tokens as the settings cards — [SectionDesign.CardShape] and
 * `cardColor()` — so a dialog input reads as the same control as the one on a
 * settings screen, plus a hairline outline: the dialog's surface sits close in
 * luminance to the card fill, and without the outline the field edge is
 * effectively invisible in dark mode.
 */
@Composable
private fun DialogTextFieldFrame(content: @Composable () -> Unit) {
    Surface(
        shape = SectionDesign.CardShape,
        color = SectionDesign.cardColor(),
        // Full-strength outlineVariant, not a faded one: the dialog's surface
        // and the card fill are close in luminance (both are surfaceContainer
        // shades), so anything dimmer than this reads as no border at all in
        // dark mode — verified on device.
        border = androidx.compose.foundation.BorderStroke(
            1.dp,
            MaterialTheme.colorScheme.outlineVariant,
        ),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Box(modifier = Modifier.padding(horizontal = 12.dp)) { content() }
    }
}

/**
 * [UI-261023-03] A group tile's "a member is working" border: a faint track
 * round the rounded square, and a comet (a sweep gradient fading in to its
 * head) running round it once every [GROUP_LOADING_PERIOD_MS].
 *
 * Cost: the comet turns by rotating the shader's local matrix inside the draw
 * lambda, reading the shared [rememberDecorativeTick] there (draw phase, no
 * recomposition); the path, shader and stroke are built once per size in
 * drawWithCache, and the layer stops each redraw at this node. The clock is
 * held only while a loading tile is composed, so a list scrolled past it, or
 * with no working member, runs nothing. With animations removed (animator
 * scale 0, Android's Reduce Motion) the border is a still, full highlight.
 */
@Composable
private fun GroupLoadingBorder(cornerRadius: Dp, color: Color, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val still = remember(context) { com.openminis.app.ui.chat.animationsDisabled(context) }
    val tick = if (still) null else rememberDecorativeTick()
    Spacer(
        modifier
            .graphicsLayer()
            .drawWithCache {
                val strokePx = GROUP_LOADING_STROKE.toPx()
                val half = strokePx / 2
                // The stroke is centred on the path: inset by half its width
                // so the border stays inside the tile.
                val outline = Path().apply {
                    addRoundRect(
                        RoundRect(
                            Rect(half, half, size.width - half, size.height - half),
                            CornerRadius((cornerRadius.toPx() - half).coerceAtLeast(0f)),
                        ),
                    )
                }
                val stroke = Stroke(width = strokePx)
                val track = color.copy(alpha = 0.22f)
                val cx = size.width / 2
                val cy = size.height / 2
                val shader = android.graphics.SweepGradient(
                    cx, cy,
                    intArrayOf(
                        android.graphics.Color.TRANSPARENT,
                        android.graphics.Color.TRANSPARENT,
                        color.toArgb(),
                    ),
                    floatArrayOf(0f, 0.35f, 1f),
                )
                val comet = ShaderBrush(shader)
                val matrix = android.graphics.Matrix()
                onDrawBehind {
                    if (tick == null) {
                        drawPath(outline, color, style = stroke)
                        return@onDrawBehind
                    }
                    drawPath(outline, track, style = stroke)
                    matrix.setRotate(decorativePhase(tick.value, GROUP_LOADING_PERIOD_MS) * 360f, cx, cy)
                    shader.setLocalMatrix(matrix)
                    drawPath(outline, comet, style = stroke)
                }
            },
    )
}

/**
 * [UI-261023-03] The comet's colour: the working member's category avatar
 * colour, or the theme accent when it has no (known) category.
 */
@Composable
private fun groupLoadingColor(category: String?): Color {
    val style = categoryStyle(category)
    return if (category.isNullOrBlank() || style == categoryStyle(null)) MaterialTheme.colorScheme.primary else style.color
}

private val GROUP_LOADING_STROKE = 2.5.dp
private const val GROUP_LOADING_PERIOD_MS = 1500

/**
 * Spinning arc overlaid on the session icon while the agent loop is active.
 * Mirrors iOS `SpinningRing` (ContentView.swift:2405): 1.5dp stroke at 30%
 * opacity, 30% arc length, full rotation every ~1 second. Uses
 * `withFrameNanos` instead of an `animate*` API so recomposition across
 * onAppear calls does not stack multiple rotation animations.
 */
@Composable
private fun SpinningRing(
    color: Color,
    modifier: Modifier = Modifier,
) {
    // [T-android-decorative-anim-perf] This is the home list's per-row
    // running indicator, so N active sessions used to mean N private
    // 90 fps frame loops, each writing `angle` into a state that
    // `Modifier.rotate(angle)` read in COMPOSITION — recomposing the ring
    // every frame, inside a LazyColumn row full of title/preview text.
    //
    // Now: one shared 30 fps tick, read inside the graphicsLayer lambda (a
    // layer-phase read: no recomposition, no re-layout, and the lambda form
    // is itself the layer boundary), and the arc is recorded once — only the
    // layer's rotationZ changes per tick. Colour hoisted so the draw
    // allocates nothing.
    val arcColor = remember(color) { color.copy(alpha = 0.8f) }
    // [PERF-261108-01] RenderThread variant under test (debug.anim).
    if (com.openminis.app.ui.components.DecorativeAnimMode.mode == com.openminis.app.ui.components.DecorativeAnimMode.Mode.RENDER_THREAD) {
        com.openminis.app.ui.components.RenderThreadArc(color = arcColor, strokeWidth = 1.5.dp, sweepFraction = 0.3f, modifier = modifier)
        return
    }
    val tick = rememberDecorativeTick()
    Canvas(
        modifier = modifier.graphicsLayer {
            rotationZ = decorativePhase(tick.value, 1000) * 360f
        },
    ) {
        drawArc(
            color = arcColor,
            startAngle = 0f,
            sweepAngle = 360f * 0.3f,
            useCenter = false,
            size = Size(size.width, size.height),
            style = Stroke(width = 1.5.dp.toPx(), cap = StrokeCap.Round),
        )
    }
}

/**
 * [UI-261023-07] The unread dot: iOS's 8pt system red, optionally lifted off
 * a busy tile by a 1.5dp ring in [ringColor] (the group card's fill).
 */
/**
 * [PAR-261028-09] A mirror row that just became unread (iOS arrival
 * highlight): it slides in from the leading edge, then its fill flashes once
 * (600 ms). Keyed by [batchId] so it plays once per batch, not on every
 * recomposition or when scrolled back into view.
 */
private fun Modifier.unreadArrival(arrival: Boolean, batchId: Int): Modifier = composed {
    if (!arrival) return@composed this
    val density = LocalDensity.current
    val slide = remember(batchId) { androidx.compose.animation.core.Animatable(1f) }
    val flash = remember(batchId) { androidx.compose.animation.core.Animatable(0f) }
    LaunchedEffect(batchId) {
        slide.animateTo(0f, androidx.compose.animation.core.spring(dampingRatio = 0.85f, stiffness = androidx.compose.animation.core.Spring.StiffnessMediumLow))
        flash.animateTo(1f, tween(200))
        flash.animateTo(0f, tween(400))
    }
    val tint = MaterialTheme.colorScheme.primary
    this
        .graphicsLayer { translationX = -with(density) { 32.dp.toPx() } * slide.value }
        .drawBehind {
            if (flash.value > 0f) {
                drawRoundRect(
                    color = tint.copy(alpha = 0.14f * flash.value),
                    topLeft = androidx.compose.ui.geometry.Offset(LIST_GUTTER.toPx(), 0f),
                    size = androidx.compose.ui.geometry.Size(size.width - 2 * LIST_GUTTER.toPx(), size.height),
                    cornerRadius = androidx.compose.ui.geometry.CornerRadius(16.dp.toPx()),
                )
            }
        }
}

@Composable
private fun UnreadDot(modifier: Modifier = Modifier, ringColor: Color? = null) {
    val red = if (ChatColors.isDark) Color(0xFFFF453A) else Color(0xFFFF3B30)
    Box(
        modifier = modifier
            .then(if (ringColor != null) Modifier.background(ringColor, CircleShape).padding(1.5.dp) else Modifier)
            .size(8.dp)
            .background(red, CircleShape),
    )
}

/**
 * [T-android-session-paused-badge] Corner overlay for [SessionBadgeStore]
 * states. Anchored bottom-end inside the 44dp icon Box. Mirrors where the
 * iOS iCloud-sync badge sits so future ICLOUD_SYNCING uses the same anchor.
 *
 * Sizing: 14dp circle, ~2/3 the size of the 20dp category icon — visible
 * but doesn't overwhelm the icon glyph. Translated 2dp down/right so the
 * badge sits *on* the icon edge instead of flush with the row padding
 * (matches the visual weight of iOS's badge offset).
 */
/** [PAR-261028-08] A live read of one Appearance preference: follows writes from Settings or the list itself. */
@Composable
private fun <T> rememberAppearancePref(read: (android.content.SharedPreferences) -> T): State<T> {
    val context = LocalContext.current
    val prefs = remember(context) { com.openminis.app.ui.settings.getAppearancePrefs(context) }
    val state = remember(prefs) { mutableStateOf(read(prefs)) }
    DisposableEffect(prefs) {
        // Held strongly by this effect: SharedPreferences keeps listeners weakly.
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { p, _ -> state.value = read(p) }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        state.value = read(prefs)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return state
}

/**
 * [PAR-261028-08] The Unread section's header row: "Unread", a red count, the
 * fold chevron (the whole left part toggles it), and Mark All as Read while
 * anything is unread. Port of iOS UnreadSectionHeaderRow.
 */
@Composable
private fun UnreadSectionHeader(
    unreadCount: Int,
    collapsed: Boolean,
    onToggle: () -> Unit,
    onMarkAllRead: () -> Unit,
) {
    val title = stringResource(if (HomeSection.RECENT) R.string.recent_section_title else R.string.unread_section_title)
    val countLabel = pluralStringResource(R.plurals.unread_section_count, unreadCount, unreadCount)
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 16.dp, end = 8.dp, top = 4.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            modifier = Modifier
                .weight(1f)
                .clip(RoundedCornerShape(8.dp))
                .clickable(onClick = onToggle)
                .padding(vertical = 8.dp)
                .semantics(mergeDescendants = true) {
                    heading()
                    contentDescription = "$title, $countLabel"
                },
        ) {
            // [UI-261116-01] "Recent" carries a clock-with-arrow in front, the
            // way "Pinned" carries its pin: same size, colour and 4 dp gap.
            // Decorative - the row's description already says "Recent".
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (HomeSection.RECENT) {
                    Icon(
                        imageVector = Icons.Default.History,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.size(14.dp),
                    )
                    Spacer(modifier = Modifier.width(4.dp))
                }
                Text(
                    text = title,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            if (unreadCount > 0) {
                com.openminis.app.ui.components.CountBadge(
                    unreadCount,
                    containerColor = Color(0xFFFF3B30),
                    contentColor = Color.White,
                )
            }
            Icon(
                Icons.Filled.KeyboardArrowDown,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.outline,
                modifier = Modifier
                    .size(16.dp)
                    .rotate(if (collapsed) -90f else 0f),
            )
        }
        if (unreadCount > 0) {
            MinisTextButton(onClick = onMarkAllRead) {
                Text(stringResource(R.string.unread_section_mark_all), fontSize = 14.sp, fontWeight = FontWeight.Medium)
            }
        }
    }
}

/** [PAR-261028-08] "Show N More" below the section's rows (every hidden row is unread). */
@Composable
private fun UnreadShowMoreRow(hidden: Int, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .padding(horizontal = LIST_GUTTER)
            .clip(RoundedCornerShape(16.dp))
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = AVATAR_INSET, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Icon(
            Icons.Filled.KeyboardArrowDown,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(18.dp),
        )
        Text(
            pluralStringResource(R.plurals.unread_section_show_more, hidden, hidden),
            fontSize = 14.sp,
            fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.primary,
        )
    }
}

/**
 * [PAR-261028-08] Where the chat behind a mirror row lives: its group (name
 * cut at 12 characters, user data shown as typed) or Pinned.
 */
@Composable
private fun UnreadSourceTag(source: UnreadPartition.Source) {
    val (icon, text) = when (source) {
        UnreadPartition.Source.None -> return
        UnreadPartition.Source.Pinned -> Icons.Default.PushPin to stringResource(R.string.sessionlist_section_pinned)
        is UnreadPartition.Source.InFolder ->
            Icons.Outlined.Folder to (if (source.name.length > 12) source.name.take(12) + "…" else source.name)
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
        modifier = Modifier
            // [UI-261101-13] iOS tertiarySystemFill's grey. Stronger than its 12%
            // in light, where this page is already grey and 12% barely shows; the
            // theme's surfaceContainerHighest was nearly the page colour.
            .background(
                Color(if (ChatColors.isDark) 0x3D767680 else 0x2E767680),
                RoundedCornerShape(50),
            )
            .padding(horizontal = 5.dp, vertical = 2.dp),
    ) {
        Icon(icon, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(10.dp))
        Text(
            text = text,
            fontSize = 11.sp,
            // [UI-261101-13] The inherited 24sp line height made the tag 25dp tall.
            lineHeight = 13.sp,
            style = TextStyle(platformStyle = androidx.compose.ui.text.PlatformTextStyle(includeFontPadding = false)),
            fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * [PAR-261028-08] Children side by side sharing a line (iOS TitleTagLayout):
 * each keeps its natural width while all fit; otherwise the width is split
 * evenly, narrowest first, so a short tag stays whole beside a long message,
 * and none gets less than its minimum (or its natural width, if smaller).
 */
@Composable
private fun EvenSplitRow(spacing: Dp, minWidths: List<Dp>, content: @Composable () -> Unit) {
    val density = LocalDensity.current
    androidx.compose.ui.layout.Layout(content = content) { measurables, constraints ->
        val gap = with(density) { spacing.roundToPx() }
        val ideals = measurables.map { it.maxIntrinsicWidth(constraints.maxHeight) }
        val floors = ideals.mapIndexed { i, w -> minOf(w, with(density) { (minWidths.getOrNull(i) ?: 0.dp).roundToPx() }) }
        val room = (constraints.maxWidth - gap * (measurables.size - 1)).coerceAtLeast(0)
        val widths = EvenSplit.widths(ideals, floors, room)
        val placeables = measurables.mapIndexed { i, m -> m.measure(constraints.copy(minWidth = 0, maxWidth = widths[i])) }
        val height = placeables.maxOfOrNull { it.height } ?: 0
        val width = (placeables.sumOf { it.width } + gap * (placeables.size - 1)).coerceAtMost(constraints.maxWidth)
        layout(width, height) {
            var x = 0
            for (p in placeables) {
                p.placeRelative(x, (height - p.height) / 2)
                x += p.width + gap
            }
        }
    }
}

/** [PAR-261028-08] The arithmetic behind [EvenSplitRow], kept pure for tests. */
internal object EvenSplit {
    fun widths(ideals: List<Int>, floors: List<Int>, room: Int): List<Int> {
        if (ideals.sum() <= room) return ideals
        val floorSum = floors.sum()
        // Too narrow even for the minimums: shrink them in proportion.
        if (floorSum >= room) return floors.map { if (floorSum > 0) room * it / floorSum else 0 }
        val widths = ideals.toMutableList()
        var left = room
        ideals.indices.sortedBy { ideals[it] }.forEachIndexed { n, i ->
            widths[i] = minOf(ideals[i], left / (ideals.size - n))
            left -= widths[i]
        }
        val deficit = widths.indices.sumOf { maxOf(0, floors[it] - widths[it]) }
        if (deficit == 0) return widths
        val spare = widths.indices.sumOf { maxOf(0, widths[it] - floors[it]) }
        return widths.indices.map { i ->
            if (widths[i] <= floors[i]) floors[i]
            else {
                val above = widths[i] - floors[i]
                floors[i] + maxOf(0, above - (if (spare > 0) deficit * above / spare else 0))
            }
        }
    }
}

@Composable
private fun AwaitingAnswerBadge(
    modifier: Modifier = Modifier,
    ringColor: Color = MaterialTheme.colorScheme.surface,
) {
    // [PAR-261028-04] The user_ask card header's glyph, in the paused badge's
    // size and corner, on the accent colour (iOS questionmark.bubble.fill).
    val label = stringResource(R.string.user_ask_waiting)
    Box(
        modifier = modifier
            .offset(x = 2.dp, y = 2.dp)
            .size(14.dp)
            .background(color = MaterialTheme.colorScheme.primary, shape = CircleShape)
            .border(width = 1.5.dp, color = ringColor, shape = CircleShape)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            imageVector = Icons.Filled.QuestionMark,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onPrimary,
            modifier = Modifier.size(9.dp),
        )
    }
}

/**
 * [FIX-261124-06] The chat's own scheduled task is waiting for its next fire:
 * Windows' still orange clock (sidebar ROW_BADGE, commit 00664843a), in the
 * shape and corner of [AwaitingAnswerBadge]. No animation.
 */
@Composable
private fun ScheduledWaitingBadge(
    modifier: Modifier = Modifier,
    ringColor: Color = MaterialTheme.colorScheme.surface,
) {
    val label = stringResource(R.string.notif_scheduled_waiting)
    val orange = if (ChatColors.isDark) Color(0xFFFF9F0A) else Color(0xFFFF9500)
    Box(
        modifier = modifier
            .offset(x = 2.dp, y = 2.dp)
            .size(14.dp)
            .background(color = orange, shape = CircleShape)
            .border(width = 1.5.dp, color = ringColor, shape = CircleShape)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            imageVector = Icons.Filled.Schedule,
            contentDescription = null,
            tint = Color.White,
            modifier = Modifier.size(9.dp),
        )
    }
}

@Composable
private fun SessionBadgeOverlay(
    state: com.openminis.app.service.SessionBadgeStore.SessionBadgeState,
    modifier: Modifier = Modifier,
    /** The ring that lifts the badge off the icon: the background behind it. */
    ringColor: Color = MaterialTheme.colorScheme.surface,
) {
    when (state) {
        com.openminis.app.service.SessionBadgeStore.SessionBadgeState.PAUSED -> {
            Box(
                modifier = modifier
                    .offset(x = 2.dp, y = 2.dp)
                    .size(14.dp)
                    .background(
                        // Solid system-orange. Picked over yellow so the
                        // alert reads as "attention" rather than "info".
                        color = Color(0xFFFF9500),
                        shape = CircleShape,
                    )
                    .border(
                        width = 1.5.dp,
                        color = ringColor,
                        shape = CircleShape,
                    ),
                contentAlignment = Alignment.Center,
            ) {
                // Pause glyph (⏸) — mirrors iOS's "pause.fill" badge so the
                // cross-platform "this task was paused" affordance matches.
                Icon(
                    imageVector = Icons.Filled.Pause,
                    contentDescription = null,
                    tint = Color.White,
                    modifier = Modifier.size(9.dp),
                )
            }
        }
        com.openminis.app.service.SessionBadgeStore.SessionBadgeState.ICLOUD_SYNCING -> {
            // Reserved for the upcoming iCloud-equivalent sync surface;
            // not produced yet. Render nothing rather than a placeholder
            // so a stray persisted entry from a future build doesn't
            // surface a debug-looking icon on the current build.
        }
    }
}

// ─── Onboarding Landing (iOS-style 3-step setup) ───────────────────────────

@Composable
private fun OnboardingLanding(
    hasProviders: Boolean,
    hasGroups: Boolean,
    onAddProvider: () -> Unit,
    onSelectModels: () -> Unit,
    onStartConversation: () -> Unit,
    onRestoreBackup: () -> Unit = {},
) {
    // [UI-261031-01, GH #509] Centered when it fits, scrollable when it does
    // not: a short pane (unfolded landscape sidebar) or a large system font
    // used to squeeze the third card out of view with no way to reach it.
    // heightIn(min = pane height) keeps the centering of the old fillMaxSize.
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val paneHeight = maxHeight
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .heightIn(min = paneHeight)
                // Bottom padding ≈ top-bar height so the content visually centers
                // relative to the whole screen, not just the Scaffold inner area.
                .padding(horizontal = 32.dp)
                .padding(bottom = 64.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Icon(
                imageVector = Icons.Default.AutoAwesome,
                contentDescription = null,
                modifier = Modifier.size(56.dp),
                tint = MaterialTheme.colorScheme.primary,
            )
            Spacer(Modifier.height(16.dp))

            Text(
                text = stringResource(R.string.sessionlist_welcome_title),
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.Bold,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                text = stringResource(R.string.sessionlist_welcome_subtitle),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )

            Spacer(Modifier.height(32.dp))

            Column(
                verticalArrangement = Arrangement.spacedBy(12.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                SetupStepCard(
                    number = 1,
                    title = stringResource(R.string.sessionlist_welcome_step1_title),
                    subtitle = if (hasProviders) {
                        stringResource(R.string.sessionlist_welcome_step_done)
                    } else {
                        stringResource(R.string.sessionlist_welcome_step1_subtitle)
                    },
                    isDone = hasProviders,
                    isLocked = false,
                    onClick = { if (!hasProviders) onAddProvider() },
                )

                SetupStepCard(
                    number = 2,
                    title = stringResource(R.string.sessionlist_welcome_step2_title),
                    subtitle = when {
                        hasGroups -> stringResource(R.string.sessionlist_welcome_step_done)
                        hasProviders -> stringResource(R.string.sessionlist_welcome_step2_subtitle)
                        else -> stringResource(R.string.sessionlist_welcome_step2_locked)
                    },
                    isDone = hasGroups,
                    isLocked = !hasProviders,
                    onClick = { if (hasProviders && !hasGroups) onSelectModels() },
                )

                SetupStepCard(
                    number = 3,
                    title = stringResource(R.string.sessionlist_welcome_step3_title),
                    subtitle = if (hasGroups) {
                        stringResource(R.string.sessionlist_welcome_step3_subtitle)
                    } else {
                        stringResource(R.string.sessionlist_welcome_step3_locked)
                    },
                    isDone = false,
                    isLocked = !hasGroups,
                    onClick = { if (hasGroups) onStartConversation() },
                )
            }

            // [T-onboarding-restore-link] A side route for someone moving from
            // another device (iOS parity: ContentView.emptyState). A footnote link,
            // not a fourth card, so it does not compete with the three steps.
            // Shown only until models are selected — after that this landing also
            // greets returning users with no chats, whose path is Settings →
            // Backup & Restore. Restore merges, so it is safe after step 1 too.
            if (!hasGroups) {
                Spacer(Modifier.height(12.dp))
                Row(
                    modifier = Modifier
                        .clip(RoundedCornerShape(8.dp))
                        .clickable(onClick = onRestoreBackup)
                        .padding(horizontal = 8.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.History,
                        contentDescription = null,
                        modifier = Modifier.size(16.dp),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        text = stringResource(R.string.sessionlist_welcome_restore_backup),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun SetupStepCard(
    number: Int,
    title: String,
    subtitle: String,
    isDone: Boolean,
    isLocked: Boolean,
    onClick: () -> Unit,
) {
    val isEnabled = !isDone && !isLocked

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(
                color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f),
                shape = RoundedCornerShape(12.dp),
            )
            .clickable(enabled = isEnabled, onClick = onClick)
            .padding(14.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Box(
            modifier = Modifier
                .size(32.dp)
                .background(
                    color = if (isDone) Color(0xFF34C759) else MaterialTheme.colorScheme.primary,
                    shape = CircleShape,
                ),
            contentAlignment = Alignment.Center,
        ) {
            if (isDone) {
                Icon(
                    imageVector = Icons.Default.Check,
                    contentDescription = null,
                    tint = Color.White,
                    modifier = Modifier.size(16.dp),
                )
            } else {
                Text(
                    text = "$number",
                    color = Color.White,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }

        Column(
            // [UI-261031-01, GH #509] A minimum, not a fixed height: at a
            // large system font the title + subtitle are taller than 56dp
            // and a fixed height clipped the subtitle.
            modifier = Modifier.weight(1f).heightIn(min = 56.dp),
            verticalArrangement = Arrangement.Center,
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.Medium,
                color = if (isDone) MaterialTheme.colorScheme.onSurfaceVariant
                else MaterialTheme.colorScheme.onSurface,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        if (!isDone && isEnabled) {
            Icon(
                imageVector = Icons.AutoMirrored.Filled.KeyboardArrowRight,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f),
            )
        }
    }
}

// ─── Edit Title & Category Sheet (matching iOS SessionEditSheet) ──────────

// [FEAT-261113-06] The tiles are SessionCategoryCatalog.entries (the iOS
// catalog): one list behind this sheet, the title prompt and the CLI.

/** [FEAT-261113-06] "Recent" / "All Icons" over a tier of the icon grid. */
@Composable
private fun CategoryTierHeader(text: String) {
    Text(
        text,
        fontSize = 12.sp,
        lineHeight = 16.sp,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(top = 2.dp),
    )
}

/** One icon tile. Tapping the selected one goes back to the default icon. */
@Composable
private fun CategoryTile(
    entry: SessionCategoryCatalog.Entry,
    selectedCategory: String?,
    onSelect: (String?) -> Unit,
) {
    val isSelected = selectedCategory?.equals(entry.key, ignoreCase = true) == true
    val style = categoryStyle(entry.key)
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(10.dp))
            .background(
                if (isSelected) style.color.copy(alpha = 0.2f)
                else MaterialTheme.colorScheme.surfaceContainerHigh
            )
            .clickable { onSelect(if (isSelected) null else entry.key) }
            .padding(vertical = 10.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Icon(
                imageVector = style.icon,
                contentDescription = null,
                tint = style.color,
                modifier = Modifier.size(20.dp),
            )
            Spacer(Modifier.height(4.dp))
            Text(
                entry.label,
                fontSize = 11.sp,
                color = if (isSelected) style.color
                else MaterialTheme.colorScheme.onSurfaceVariant,
                fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SessionEditSheet(
    session: ChatSessionEntity,
    onDismiss: () -> Unit,
    onSave: (title: String, category: String?) -> Unit,
    // [T-android-sessionedit-regenerate-button] Regenerate-Title support,
    // matching iOS SessionEditSheet. `liveSession` is the DB-backed row that
    // updates when regeneration writes a new title/category; `isRegenerating`
    // drives the button's loading/disabled state; `onRegenerate` reuses the
    // existing SessionListViewModel.regenerateTitle logic. Defaults make the
    // button a no-op when a caller doesn't wire them up.
    liveSession: ChatSessionEntity = session,
    isRegenerating: Boolean = false,
    onRegenerate: () -> Unit = {},
    // [FEAT-261113-06] Icons of the latest sessions (newest first), for the
    // "Recent" tier. Read once when the sheet opens.
    loadRecentCategories: suspend () -> List<String?> = { emptyList() },
) {
    val recentKeys by produceState(initialValue = emptyList<String>()) {
        value = runCatching { SessionCategoryCatalog.recentKeys(loadRecentCategories()) }
            .onFailure { com.openminis.app.logging.AppLogger.warning("SessionEdit", "recent icons unavailable: ${it.javaClass.simpleName}: ${it.message?.take(200)}") }
            .getOrDefault(emptyList())
    }
    var title by remember { mutableStateOf(session.title ?: "") }
    var selectedCategory by remember { mutableStateOf(session.category) }

    // [T-android-sessionedit-regenerate-button] When a regeneration run writes a
    // new title/category to the DB, `liveSession` updates — mirror those values
    // into the sheet's local edit state so the Title field and Category grid
    // refresh in place (iOS reads the fresh ChatStore session on completion).
    LaunchedEffect(liveSession.title, liveSession.category) {
        liveSession.title?.let { title = it }
        selectedCategory = liveSession.category
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(bottom = 32.dp)
                .navigationBarsPadding(),
        ) {
            // Title bar
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                MinisTextButton(onClick = onDismiss) { Text("Cancel") }
                Spacer(Modifier.weight(1f))
                Text(
                    "Edit Session",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                Spacer(Modifier.weight(1f))
                MinisTextButton(
                    onClick = { onSave(title.ifBlank { "New Chat" }, selectedCategory) },
                ) { Text("Save") }
            }

            Spacer(Modifier.height(16.dp))

            // Title field
            OutlinedTextField(
                value = title,
                onValueChange = { title = it },
                label = { Text("Title") },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
            )

            Spacer(Modifier.height(20.dp))

            Text(
                "Category",
                style = MaterialTheme.typography.titleSmall,
                modifier = Modifier.padding(bottom = 8.dp),
            )

            // Category grid (4 columns, matching iOS LazyVGrid).
            // [FEAT-261113-06] With more than 20 icons the grid has two
            // tiers, as on iOS: the ones this list used lately, then all.
            val twoTiers = SessionCategoryCatalog.usesRecentTier && recentKeys.isNotEmpty()
            val recentEntries = remember(recentKeys) {
                recentKeys.mapNotNull { key -> SessionCategoryCatalog.entries.firstOrNull { it.key == key } }
            }
            // No item keys on purpose: the recent icons arrive a moment after
            // the sheet opens, and a keyed grid keeps its place on the first
            // tile, which leaves the rows added above it out of sight.
            LazyVerticalGrid(
                columns = GridCells.Fixed(4),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.height(if (twoTiers) 300.dp else 240.dp),
            ) {
                if (twoTiers) {
                    item(span = { GridItemSpan(maxLineSpan) }) {
                        CategoryTierHeader(stringResource(R.string.sessionedit_icons_recent))
                    }
                    items(recentEntries) { entry ->
                        CategoryTile(entry, selectedCategory) { selectedCategory = it }
                    }
                    item(span = { GridItemSpan(maxLineSpan) }) {
                        CategoryTierHeader(stringResource(R.string.sessionedit_icons_all))
                    }
                }
                items(SessionCategoryCatalog.entries) { entry ->
                    CategoryTile(entry, selectedCategory) { selectedCategory = it }
                }
            }

            Spacer(Modifier.height(20.dp))

            // [T-android-sessionedit-regenerate-button] Regenerate Title —
            // matches iOS SessionEditSheet's dedicated section below Category.
            // Reuses SessionListViewModel.regenerateTitle; shows a spinner and
            // disables while running (regeneratingIds) to prevent double taps.
            MinisOutlinedButton(
                onClick = onRegenerate,
                enabled = !isRegenerating,
                modifier = Modifier.fillMaxWidth(),
            ) {
                if (isRegenerating) {
                    androidx.compose.material3.CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.sessionlist_regenerating_title))
                } else {
                    Icon(
                        Icons.Default.Refresh,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.sessionlist_regenerate_title))
                }
            }
        }
    }
}

// ─── Export Session ────────────────────────────────────────────────────────

/** [T-android-session-multi-export] Hand a finished export to the share sheet. */
private fun shareSessionExport(context: Context, result: com.openminis.app.share.SessionExporter.Result) {
    val mime = when {
        result.fileName.endsWith(".zip") -> "application/zip"
        result.format == com.openminis.app.share.SessionExporter.Format.JSON -> "application/json"
        else -> "text/plain"
    }
    val intent = Intent(Intent.ACTION_SEND).apply {
        type = mime
        putExtra(Intent.EXTRA_SUBJECT, result.fileName.substringBeforeLast('.'))
        putExtra(Intent.EXTRA_STREAM, result.uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    context.startActivity(
        Intent.createChooser(intent, context.getString(R.string.sessionlist_export))
            .apply { addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) },
    )
}

/**
 * [T-android-session-multi-export] What a multi-session export contains, before
 * it is shared — iOS shows the same summary (format, sessions, messages, time
 * range, attachments, size) for an export of several sessions.
 */
@Composable
private fun SessionExportSummaryDialog(
    result: com.openminis.app.share.SessionExporter.Result,
    onShare: () -> Unit,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val s = result.summary
    val dateFmt = remember { java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT) }
    val rows = buildList {
        add(
            stringResource(R.string.export_summary_format) to stringResource(
                if (result.format == com.openminis.app.share.SessionExporter.Format.JSON) R.string.export_summary_format_value_json
                else R.string.export_summary_format_value_txt,
            ),
        )
        add(stringResource(R.string.export_summary_sessions) to result.sessionCount.toString())
        add(stringResource(R.string.export_summary_messages) to stringResource(R.string.export_summary_messages_value, s.totalMessages))
        if (s.earliest != null && s.latest != null) {
            add(
                stringResource(R.string.export_summary_timerange) to stringResource(
                    R.string.export_summary_timerange_value,
                    dateFmt.format(java.util.Date(s.earliest)),
                    dateFmt.format(java.util.Date(s.latest)),
                ),
            )
        }
        if (s.attachmentCount > 0) {
            add(stringResource(R.string.export_summary_attachments) to stringResource(R.string.export_summary_attachments_value, s.images, s.videos))
        }
        add(
            stringResource(R.string.export_summary_size) to stringResource(
                R.string.export_summary_size_value,
                android.text.format.Formatter.formatShortFileSize(context, result.fileSizeBytes),
            ),
        )
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.export_progress_done)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                for ((label, value) in rows) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(label, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 14.sp)
                        Spacer(Modifier.width(12.dp))
                        Text(value, fontSize = 14.sp)
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onShare) { Text(stringResource(R.string.common_share)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_cancel)) } },
    )
}

/**
 * Long-chat export (T-export-optimize b443b54d, iOS sister c9d1087d).
 *
 * Pre-fix: this loaded every [MessageEntity] for the session at once,
 * built the whole JSON / TXT payload in memory, and shoved it into
 * [Intent.EXTRA_TEXT]. Hundreds of messages caused jank, "ghost" frames
 * and OOM crashes — see linked feedback.
 *
 * Now: hand off to [com.openminis.app.share.ChatExporter] which paginates
 * (50 rows / batch) on [kotlinx.coroutines.Dispatchers.IO], streams to a
 * staging file under `cacheDir/export-staging/`, then zips into
 * `cacheDir/shared/` and hands the resulting [android.net.Uri] to the
 * share sheet as a real file attachment. Peak memory stays bounded by
 * batch size regardless of session length.
 */
private fun exportSession(
    context: Context,
    session: ChatSessionEntity,
    chatRepository: ChatRepository,
    scope: kotlinx.coroutines.CoroutineScope,
    format: String,
) {
    scope.launch {
        try {
            val (uri, _) = com.openminis.app.share.ChatExporter.exportToZip(
                context = context,
                session = session,
                repository = chatRepository,
                format = format,
            )
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "application/zip"
                putExtra(Intent.EXTRA_SUBJECT, session.title ?: "Conversation")
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(
                intent,
                context.getString(R.string.sessionlist_export),
            ).apply { addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) }
            context.startActivity(chooser)
        } catch (t: Throwable) {
            android.widget.Toast.makeText(
                context,
                context.getString(R.string.export_progress_failed),
                android.widget.Toast.LENGTH_LONG,
            ).show()
        }
    }
}

/**
 * [FIX-261112-01] The last-message line of a session row: the stored
 * attachment tokens ("[Image]", "[File] a.pdf", ...) in the UI language.
 */
@Composable
internal fun sessionPreviewText(raw: String): String {
    if (!raw.startsWith("[")) return raw
    val fileNamed = stringResource(R.string.session_preview_file_named, "\u0000")
    val shown = com.openminis.app.data.repository.MediaPreviewLabel.Shown(
        photo = stringResource(R.string.session_preview_photo),
        video = stringResource(R.string.session_preview_video),
        audio = stringResource(R.string.session_preview_audio),
        file = stringResource(R.string.session_preview_file),
        fileNamed = { name -> fileNamed.replace("\u0000", name) },
    )
    return com.openminis.app.data.repository.MediaPreviewLabel.display(raw, shown)
}

/**
 * [PAR-261117-01] A long press seen beside a child that takes the tap itself
 * (the search button). detectTapGestures cannot be used: it waits for a down
 * nobody consumed, and the button consumes it. The pointer has to stay down,
 * and within the touch slop, for the long-press time.
 */
private fun Modifier.onLongPressAlongside(onLongPress: () -> Unit): Modifier = pointerInput(Unit) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false)
        val slop = viewConfiguration.touchSlop
        val held = withTimeoutOrNull(viewConfiguration.longPressTimeoutMillis) {
            while (true) {
                val event = awaitPointerEvent()
                val change = event.changes.firstOrNull { it.id == down.id } ?: return@withTimeoutOrNull false
                if (!change.pressed || (change.position - down.position).getDistance() > slop) return@withTimeoutOrNull false
            }
            @Suppress("UNREACHABLE_CODE")
            true
        }
        if (held == null) onLongPress()
    }
}

/** [PAR-261117-01] The search button's long-press menu: each item opens the search in its mode. */
@Composable
private fun SessionSearchModeMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    onPick: (SessionSearchMode) -> Unit,
) {
    // MinisMenu, as every menu on the main path (MinisGlassMenuTest).
    MinisMenu(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuItem(
            leadingIcon = { Icon(Icons.Outlined.FilterList, contentDescription = null) },
            text = {
                Column {
                    Text(stringResource(R.string.search_mode_quick))
                    Text(
                        stringResource(R.string.search_mode_quick_detail),
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            },
            onClick = { onPick(SessionSearchMode.QUICK) },
        )
        DropdownMenuItem(
            leadingIcon = { Icon(Icons.AutoMirrored.Outlined.ManageSearch, contentDescription = null) },
            text = {
                Column {
                    Text(stringResource(R.string.search_mode_full))
                    Text(
                        stringResource(R.string.search_mode_full_detail),
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            },
            onClick = { onPick(SessionSearchMode.FULL_TEXT) },
        )
    }
}
