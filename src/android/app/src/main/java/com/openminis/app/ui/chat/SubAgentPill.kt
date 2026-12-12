package com.openminis.app.ui.chat

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.openminis.app.R
import com.openminis.app.ui.components.animationLayer
import com.openminis.app.ui.components.rememberDecorativeTick
import com.openminis.app.agent.jobs.AgentJobRegistry
import com.openminis.app.agent.jobs.AgentJobState
import com.openminis.app.agent.jobs.AgentJobTarget
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.delay

/**
 * [PAR-261117-01] The pills at the top of a chat, side by side and centred
 * together: the scheduled task's countdown and the running sub agents'.
 * Either alone is centred. Takes no layout space (see the call site).
 */
@Composable
internal fun TopPillRow(
    currentSessionId: () -> String,
    /** Scroll the chat to the row with this key (a sub agent's card). */
    onJumpToRow: (rowKey: String) -> Unit,
    /** The chat's rows as last published, to find a sub agent's card in. */
    rows: () -> List<FlatChatItem>,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier.padding(horizontal = 8.dp),
        horizontalArrangement = Arrangement.Center,
        verticalAlignment = Alignment.Top,
    ) {
        ScheduledTaskPill(currentSessionId = currentSessionId, inRow = true)
        SubAgentPill(currentSessionId = currentSessionId, onJumpToRow = onJumpToRow, rows = rows)
    }
}

/** What the pill knows of the running sub agents of one chat, refreshed once a second. */
@Composable
private fun runningSubAgents(sessionId: String, now: Long): List<SubAgentPillModel.Agent> {
    val jobs by AgentJobRegistry.jobs.collectAsState()
    // When each one's turn or tool last changed, as seen here.
    val activity = remember(sessionId) { HashMap<String, Pair<String, Long>>() }
    val running = jobs.values.filter {
        it.state == AgentJobState.RUNNING && (it.target as? AgentJobTarget.ChildOfCurrent)?.parentSessionId == sessionId
    }
    activity.keys.retainAll(running.mapTo(HashSet()) { it.id })
    return SubAgentPillModel.ordered(
        running.map { job ->
            val (turn, tool) = job.runSessionId?.let { ChatViewModelStore.existing(it) }?.liveTurnAndTool() ?: (0 to null)
            val signature = "$turn|$tool"
            val started = job.startedAtMs ?: job.createdAtMs
            val seen = activity[job.id]
            val changedAt = if (seen == null || seen.first != signature) now.also { activity[job.id] = signature to now } else seen.second
            SubAgentPillModel.Agent(
                jobId = job.id,
                title = job.title,
                startedAtMs = started,
                lastActivityMs = if (seen == null) started else changedAt,
                turn = turn,
                tool = tool,
            )
        },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SubAgentPill(
    currentSessionId: () -> String,
    onJumpToRow: (rowKey: String) -> Unit,
    rows: () -> List<FlatChatItem>,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val sessionId = currentSessionId()
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    val agents = runningSubAgents(sessionId, now)
    val shown = agents.isNotEmpty()
    val lifecycleOwner = LocalLifecycleOwner.current
    LaunchedEffect(shown, lifecycleOwner) {
        if (!shown) return@LaunchedEffect
        lifecycleOwner.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) {
                now = System.currentTimeMillis()
                delay(1_000L - now % 1_000L)
            }
        }
    }
    var listOpen by remember { mutableStateOf(false) }

    fun jump(jobId: String) {
        val toolUseId = (AgentJobRegistry.job(jobId)?.target as? AgentJobTarget.ChildOfCurrent)?.parentToolUseId
        val key = SubAgentJump.targetKey(rows(), jobId, toolUseId)
        AppLogger.info("SubAgentPill", "jump job=${jobId.take(8)} row=${key?.take(40) ?: "none"}")
        if (key != null) onJumpToRow(key)
    }

    val reduceMotion = animationsDisabled(context)
    AnimatedVisibility(
        visible = shown,
        modifier = modifier,
        enter = if (reduceMotion) fadeIn(tween(0)) else slideInVertically { -it } + fadeIn(),
        exit = if (reduceMotion) fadeOut(tween(0)) else slideOutVertically { -it } + fadeOut(),
    ) {
        val first = agents.firstOrNull() ?: return@AnimatedVisibility
        val turnLabel = stringResource(R.string.agent_callback_turn, first.turn)
        // [UI-261119-05] Summary numbers only: the turn, never the tool.
        val turn = SubAgentPillModel.summaryTurn(agents.size, first.turn) { turnLabel }
        val clock = SubAgentPillModel.clock(now - first.startedAtMs)
        val spoken = listOfNotNull(
            stringResource(R.string.sub_agent_pill_a11y_title),
            first.title,
            stringResource(R.string.sub_agent_pill_running_for, clock),
            turn,
            // "Active Sub Agents (3)": the count, in words every covered language has.
            SubAgentPillModel.countBadge(agents.size)?.let { stringResource(R.string.sub_agent_pill_list_title, agents.size) },
        ).joinToString(", ")
        val hint = if (agents.size > 1) stringResource(R.string.sub_agent_pill_list_hint) else null
        PillFace(
            clock = clock,
            turn = turn,
            badge = SubAgentPillModel.countBadge(agents.size),
            spoken = spoken,
            hint = hint,
            reduceMotion = reduceMotion,
            onClick = {
                when (val tap = SubAgentPillModel.tapAction(agents)) {
                    is SubAgentPillModel.Tap.Jump -> jump(tap.jobId)
                    SubAgentPillModel.Tap.List -> listOpen = true
                    SubAgentPillModel.Tap.Nothing -> Unit
                }
            },
        )
    }

    if (listOpen) {
        ModalBottomSheet(onDismissRequest = { listOpen = false }) {
            SubAgentList(agents = agents, now = now) { jobId ->
                listOpen = false
                jump(jobId)
            }
        }
    }
}

private val PillDigits = TextStyle(fontFeatureSettings = "tnum")

/** The countdown pill's geometry in the sub agents' violet. */
@Composable
private fun PillFace(
    clock: String,
    turn: String?,
    badge: String?,
    spoken: String,
    hint: String?,
    reduceMotion: Boolean,
    onClick: () -> Unit,
) {
    val accent = helperAccent()
    Box(modifier = Modifier.padding(start = 4.dp, end = 4.dp, top = 6.dp, bottom = 4.dp)) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .shadow(6.dp, CircleShape, clip = false, ambientColor = Color.Black.copy(alpha = 0.08f), spotColor = Color.Black.copy(alpha = 0.08f))
                .background(MaterialTheme.colorScheme.surface, CircleShape)
                .background(accent.copy(alpha = 0.06f), CircleShape)
                .border(0.75.dp, accent.copy(alpha = 0.28f), CircleShape)
                .clip(CircleShape)
                .clickable(onClick = onClick)
                .clearAndSetSemantics {
                    contentDescription = spoken
                    role = Role.Button
                    onClick(label = hint) { onClick(); true }
                }
                .padding(start = 4.dp, top = 4.dp, bottom = 4.dp, end = 13.dp),
        ) {
            BreathingRing(accent, reduceMotion)
            Spacer(Modifier.width(8.dp))
            Text(
                clock, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, style = PillDigits,
                color = accent, maxLines = 1, softWrap = false,
            )
            if (turn != null) {
                // [UI-261119-05] Beside the clock, not in turns with it; smaller
                // and lighter so the time leads. The unseen template holds the
                // room of two digits, so the pill's edge stays where it is.
                Spacer(Modifier.width(8.dp))
                Box(contentAlignment = Alignment.CenterStart) {
                    Text(
                        SubAgentPillModel.turnWidthTemplate(turn), fontSize = 14.sp, fontWeight = FontWeight.Medium,
                        style = PillDigits, color = Color.Transparent, maxLines = 1, softWrap = false,
                    )
                    Text(
                        turn, fontSize = 14.sp, fontWeight = FontWeight.Medium, style = PillDigits,
                        color = accent.copy(alpha = 0.75f), maxLines = 1, softWrap = false,
                    )
                }
            }
            if (badge != null) {
                Spacer(Modifier.width(5.dp))
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier.heightIn(min = 18.dp).widthIn(min = 18.dp).background(accent, CircleShape).padding(horizontal = 5.dp),
                ) {
                    Text(badge, fontSize = 11.sp, lineHeight = 14.sp, fontWeight = FontWeight.Bold, style = PillDigits, color = Color.White, maxLines = 1)
                }
            }
        }
    }
}

/**
 * The two-people glyph in a ring that breathes (still with animations off).
 *
 * [PERF-261119-04] The breath comes from the shared ~30 fps decorative clock
 * and is read in the draw lambda of a canvas with its own layer. It used to be
 * a private InfiniteTransition read in composition: that asked for every
 * vsync and recomposed the pill each time, so a chat with a sub agent running
 * drew 97 fps on a 90 Hz screen at 73% of a core, against 27 fps / 46% for the
 * same chat with a plain tool (Pixel 6, perf build).
 */
@Composable
private fun BreathingRing(accent: Color, reduceMotion: Boolean) {
    val tick = if (reduceMotion) null else rememberDecorativeTick()
    Box(contentAlignment = Alignment.Center, modifier = Modifier.size(26.dp)) {
        Canvas(modifier = Modifier.size(26.dp).animationLayer()) {
            val alpha = SubAgentPillModel.ringAlpha(tick?.value)
            val stroke = 2.5.dp.toPx()
            drawCircle(accent.copy(alpha = 0.15f))
            drawCircle(accent.copy(alpha = alpha), radius = size.minDimension / 2 - stroke / 2, center = Offset(size.width / 2, size.height / 2), style = Stroke(stroke))
        }
        Icon(Icons.Default.Groups, contentDescription = null, tint = accent, modifier = Modifier.size(14.dp))
    }
}

/** "Active Sub Agents (N)": one card per running sub agent; a tap goes to its card in the chat. */
@Composable
private fun SubAgentList(agents: List<SubAgentPillModel.Agent>, now: Long, onPick: (String) -> Unit) {
    val accent = helperAccent()
    Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 24.dp)) {
        Text(
            stringResource(R.string.sub_agent_pill_list_title, agents.size),
            fontSize = 18.sp, fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(bottom = 12.dp),
        )
        if (agents.isEmpty()) {
            Text(stringResource(R.string.sub_agent_pill_list_empty), color = MaterialTheme.colorScheme.onSurfaceVariant)
            return@Column
        }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(agents, key = { it.jobId }) { agent ->
                val turnLabel = stringResource(R.string.agent_callback_turn, agent.turn)
                val step = SubAgentPillModel.stepText(agent.turn, agent.tool) { turnLabel }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(accent.copy(alpha = 0.08f))
                        .clickable(role = Role.Button) { onPick(agent.jobId) }
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                ) {
                    Box(contentAlignment = Alignment.Center, modifier = Modifier.size(34.dp).background(accent.copy(alpha = 0.16f), CircleShape)) {
                        Icon(Icons.Default.Groups, contentDescription = null, tint = accent, modifier = Modifier.size(18.dp))
                    }
                    Spacer(Modifier.width(12.dp))
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(agent.title, fontSize = 16.sp, lineHeight = 20.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(
                            listOfNotNull(stringResource(R.string.sub_agent_pill_running), step).joinToString(" · "),
                            fontSize = 13.sp, lineHeight = 17.sp, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                    }
                    Spacer(Modifier.width(8.dp))
                    Text(
                        SubAgentPillModel.clock(now - agent.startedAtMs),
                        fontSize = 15.sp, fontWeight = FontWeight.SemiBold, style = PillDigits, color = accent, maxLines = 1,
                    )
                }
            }
        }
    }
}
