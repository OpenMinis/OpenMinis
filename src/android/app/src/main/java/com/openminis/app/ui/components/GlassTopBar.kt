package com.openminis.app.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.TopAppBarColors
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.Dp
import com.openminis.app.ui.chat.CHAT_BAR_HAIRLINE_STRENGTH
import com.openminis.app.ui.chat.ChatBackdrop
import com.openminis.app.ui.chat.ChatTopBarScrim
import com.openminis.app.ui.chat.chatBackdropSource
import com.openminis.app.ui.chat.chatTopBarContentBehind
import com.openminis.app.ui.chat.extendBeyondParent
import com.openminis.app.ui.chat.rememberChatBackdrop
import com.openminis.app.ui.theme.ChatColors

/**
 * [UI-261113-16] The chat's and the home list's see-through top bar, for every
 * other page: the page's scrolling content runs behind a transparent
 * [androidx.compose.material3.TopAppBar] and is blurred and tinted there
 * ([ChatTopBarScrim]), instead of being cut off at the bar's bottom edge.
 *
 * How a page takes part, inside its Scaffold:
 * - the bar uses [glassTopBarColors];
 * - the body is [GlassBarBody], given the Scaffold's padding;
 * - the scrolling node takes [GlassBarScope.behindTopBar] before its scroll
 *   modifier, and [GlassBarScope.top] as top content padding, so its first row
 *   still starts under the bar.
 *
 * The body keeps the Scaffold's padding, so whatever else a page places in it
 * (floating buttons, empty states, bottom bars) stays where it was. With the
 * glass setting off, and below API 31, the scrim is opaque: the bar looks solid
 * and gains only the hairline that appears once content is behind it.
 */
@Stable
internal class GlassBarScope(val top: Dp, private val backdrop: ChatBackdrop?) {
    /** Grows the node up behind the bar and records it for the bar's blur. */
    fun Modifier.behindTopBar(): Modifier = extendBeyondParent(top).chatBackdropSource(backdrop)
}

/** A transparent bar: [GlassBarBody]'s scrim, drawn under it, is its surface. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun glassTopBarColors(): TopAppBarColors = TopAppBarDefaults.topAppBarColors(
    containerColor = Color.Transparent,
    scrolledContainerColor = Color.Transparent,
)

/** The centre-aligned bar's version of [glassTopBarColors]. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun glassCenterTopBarColors(): TopAppBarColors = TopAppBarDefaults.centerAlignedTopAppBarColors(
    containerColor = Color.Transparent,
    scrolledContainerColor = Color.Transparent,
)

/**
 * A Scaffold body whose content may run behind the top bar.
 *
 * [contentBehind]: whether something is scrolled behind the bar right now, or
 * null while that is not known yet (an empty list still loading). At the top of
 * a page nothing is behind it and the bar is clear.
 */
@Composable
internal fun GlassBarBody(
    padding: PaddingValues,
    modifier: Modifier = Modifier,
    // The page's own background, which the bar is tinted with.
    color: Color = MaterialTheme.colorScheme.background,
    contentBehind: () -> Boolean?,
    content: @Composable BoxScope.(GlassBarScope) -> Unit,
) {
    val top = padding.calculateTopPadding()
    val backdrop = rememberChatBackdrop()
    val scope = remember(top, backdrop) { GlassBarScope(top, backdrop) }
    val background = color
    Box(modifier.fillMaxSize().padding(padding)) {
        content(scope)
        ChatTopBarScrim(
            top,
            background,
            ChatColors.separator.copy(alpha = ChatColors.separator.alpha * CHAT_BAR_HAIRLINE_STRENGTH),
            backdrop,
            contentBehind,
        )
    }
}

/**
 * The common page: one scrolling Column filling the body. [modifier] goes on
 * the Column's content, inside the scroll (side padding, say).
 */
@Composable
internal fun GlassBarScrollColumn(
    padding: PaddingValues,
    modifier: Modifier = Modifier,
    color: Color = MaterialTheme.colorScheme.background,
    content: @Composable ColumnScope.() -> Unit,
) {
    val scroll = rememberScrollState()
    GlassBarBody(padding, color = color, contentBehind = { scroll.value > 0 }) { bar ->
        Column(
            modifier = with(bar) { Modifier.fillMaxSize().behindTopBar() }
                .verticalScroll(scroll)
                .padding(top = bar.top)
                .then(modifier),
            content = content,
        )
    }
}

/**
 * The other common page: one LazyColumn filling the body. [modifier] goes on
 * the list itself (its background, say); [contentPadding] is added below the bar.
 */
@Composable
internal fun GlassBarLazyColumn(
    padding: PaddingValues,
    modifier: Modifier = Modifier,
    state: LazyListState = rememberLazyListState(),
    color: Color = MaterialTheme.colorScheme.background,
    contentPadding: PaddingValues = PaddingValues(),
    content: LazyListScope.() -> Unit,
) {
    GlassBarBody(
        padding,
        color = color,
        contentBehind = { chatTopBarContentBehind(state.layoutInfo.totalItemsCount, state.canScrollBackward) },
    ) { bar ->
        LazyColumn(
            state = state,
            modifier = with(bar) { Modifier.fillMaxSize().behindTopBar() }.then(modifier),
            contentPadding = glassBarListPadding(bar.top, contentPadding),
            content = content,
        )
    }
}

/** [contentPadding] with the bar's height on top of its own top padding. */
@Composable
internal fun glassBarListPadding(top: Dp, contentPadding: PaddingValues = PaddingValues()): PaddingValues {
    val direction = LocalLayoutDirection.current
    return PaddingValues(
        start = contentPadding.calculateStartPadding(direction),
        top = top + contentPadding.calculateTopPadding(),
        end = contentPadding.calculateEndPadding(direction),
        bottom = contentPadding.calculateBottomPadding(),
    )
}
