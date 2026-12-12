package com.openminis.app.ui.browser

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.PanTool
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.R
import com.openminis.app.ui.components.DecorativeSpinner
import com.openminis.app.ui.components.decorativePhase
import com.openminis.app.ui.components.decorativePingPong
import com.openminis.app.ui.components.rememberDecorativeTick
import kotlinx.coroutines.delay

/**
 * [UI-261102-01 Android] Who drives the browser, as seen from the user.
 * Derived from the pool: the agent's tab holds, Takeover, and the agent
 * calls still running.
 */
internal enum class BrowserDriver {
    /** Nobody: the user may use the browser, there is no takeover. */
    USER_IDLE,
    /** The agent is driving; the user may take over. */
    AGENT,
    /** Takeover asked; the agent finishes the action it is running. */
    PAUSING,
    /** Takeover done: the user drives until Hand Back. */
    USER_IN_CONTROL;

    /** The page and the browser's own controls refuse the user. */
    val lockedForUser: Boolean get() = this == AGENT || this == PAUSING

    companion object {
        fun of(agentHoldsTab: Boolean, takeoverActive: Boolean, actionsInFlight: Int): BrowserDriver = when {
            takeoverActive && actionsInFlight > 0 -> PAUSING
            takeoverActive -> USER_IN_CONTROL
            agentHoldsTab || actionsInFlight > 0 -> AGENT
            else -> USER_IDLE
        }
    }
}

/**
 * [UI-261102-01 Android] The takeover control beside the address field
 * (iOS BrowserTakeoverControl, e1dcae501): nothing covers the page any more.
 *
 *  - AGENT: a breathing dot and "Takeover".
 *  - PAUSING: a spinner and "Pausing after this step…".
 *  - USER_IN_CONTROL: "You're in control" opens on arrival and folds after
 *    3 s to a hand icon; the hand toggles the hint, and "Hand Back" (its own
 *    target, so a tap meant for the hint never resumes the agent) gives the
 *    browser back.
 *
 * [onDark] is the full-screen look (white on a dark pill); there the hint
 * starts folded to leave the page uncovered.
 */
@Composable
internal fun BrowserTakeoverControl(
    driver: BrowserDriver,
    onTakeover: () -> Unit,
    onHandBack: () -> Unit,
    onDark: Boolean = false,
) {
    if (driver == BrowserDriver.USER_IDLE) return
    val accent = MaterialTheme.colorScheme.primary
    val fg = if (onDark) Color.White else MaterialTheme.colorScheme.onSurface
    val bg = if (onDark) Color.Black.copy(alpha = 0.55f) else MaterialTheme.colorScheme.surfaceContainerHighest
    val pill = Modifier
        .height(36.dp)
        .background(bg, CircleShape)
        .border(0.5.dp, accent.copy(alpha = 0.35f), CircleShape)

    when (driver) {
        BrowserDriver.AGENT -> {
            val tick = rememberDecorativeTick()
            val browsing = stringResource(R.string.browser_minis_browsing)
            Row(
                modifier = pill
                    .clickable(onClick = onTakeover)
                    .semantics { stateDescription = browsing }
                    .padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .graphicsLayer { alpha = 0.3f + 0.7f * decorativePingPong(decorativePhase(tick.value, 3000)) }
                        .background(accent, CircleShape),
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    stringResource(R.string.browser_takeover),
                    color = accent,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                )
            }
        }
        BrowserDriver.PAUSING -> {
            Row(
                modifier = pill
                    .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }
                    .padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                DecorativeSpinner(color = accent, modifier = Modifier.size(14.dp), strokeWidth = 1.5.dp, periodMs = 1000)
                Spacer(Modifier.width(8.dp))
                Text(
                    stringResource(R.string.browser_takeover_pending),
                    color = fg,
                    fontSize = 12.sp,
                    maxLines = 1,
                )
            }
        }
        BrowserDriver.USER_IN_CONTROL -> {
            var hintOpen by remember { mutableStateOf(!onDark) }
            LaunchedEffect(hintOpen) {
                if (hintOpen) {
                    delay(3_000)
                    hintOpen = false
                }
            }
            val inControl = stringResource(R.string.browser_in_control)
            val paused = stringResource(R.string.browser_minis_paused)
            val handBack = stringResource(R.string.browser_hand_back)
            Row(modifier = pill, verticalAlignment = Alignment.CenterVertically) {
                Row(
                    modifier = Modifier
                        .clickable { hintOpen = !hintOpen }
                        .semantics(mergeDescendants = true) {
                            contentDescription = inControl
                            stateDescription = paused
                            liveRegion = LiveRegionMode.Polite
                        }
                        .padding(start = 10.dp, end = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.Default.PanTool, contentDescription = null, tint = accent, modifier = Modifier.size(16.dp))
                    AnimatedVisibility(
                        visible = hintOpen,
                        enter = fadeIn() + expandHorizontally(),
                        exit = fadeOut() + shrinkHorizontally(),
                    ) {
                        Text(
                            inControl,
                            color = fg,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            maxLines = 1,
                            modifier = Modifier.padding(start = 6.dp),
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .width(0.5.dp)
                        .height(18.dp)
                        .background(fg.copy(alpha = 0.25f)),
                )
                Row(
                    modifier = Modifier
                        .clickable(onClick = onHandBack)
                        .semantics(mergeDescendants = true) { contentDescription = handBack }
                        .padding(start = 8.dp, end = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.AutoMirrored.Filled.Reply, contentDescription = null, tint = accent, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(4.dp))
                    Text(handBack, color = accent, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                }
            }
        }
        BrowserDriver.USER_IDLE -> Unit
    }
}

/**
 * [UI-261102-01 Android] While the agent drives, the page takes no touches
 * from the user, so the two never act at once. Unlike the old overlay it
 * neither dims nor covers the page: only a thin accent frame says who is
 * driving.
 */
@Composable
internal fun AgentDrivingFrame() {
    val accent = MaterialTheme.colorScheme.primary
    Box(
        modifier = Modifier
            .fillMaxSize()
            .border(2.dp, accent.copy(alpha = 0.55f))
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) {
                        awaitPointerEvent().changes.forEach { it.consume() }
                    }
                }
            },
    )
}
