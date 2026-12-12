package com.openminis.app.ui.floating

import android.graphics.SurfaceTexture
import android.view.Surface
import android.view.TextureView
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material.icons.outlined.PictureInPictureAlt
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.openminis.app.R
import com.openminis.app.offload.MediaPlayerManager
import kotlinx.coroutines.delay
import kotlin.math.roundToInt

/**
 * [FEAT-261111-08] A video floating as its icon. The player is
 * [MediaPlayerManager]'s session [mediaId], owned by no screen: the icon plays
 * on with sound only; the fullscreen player and the long-press peek attach
 * their Surface to the same player (a live picture, no reload, no seek) and
 * detach it when they go. Close stops and releases the session.
 */
class FloatingVideoContent(val mediaId: String) : FloatingContent() {
    override val kind = FloatingKind.VIDEO

    /**
     * Opened by `minis-open --float` (prepared, not playing): starts the first
     * time it is on screen, so a background chat's video stays silent until
     * the user opens that chat.
     */
    var startsOnFirstShow = false

    override fun resume() {
        if (!startsOnFirstShow) return
        startsOnFirstShow = false
        MediaPlayerManager.resume(mediaId)
    }
    override val title: String get() = MediaPlayerManager.snapshot(mediaId)?.fileName ?: mediaId
    override val aspectRatio: Float
        get() = MediaPlayerManager.snapshot(mediaId)?.let { s ->
            if (s.videoWidth > 0 && s.videoHeight > 0) s.videoWidth.toFloat() / s.videoHeight else null
        } ?: (16f / 9f)

    override fun isSameItem(other: FloatingContent) = other is FloatingVideoContent && other.mediaId == mediaId

    @Composable
    override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {
        ManagedVideoPlayer(mediaId, onDismiss = onClose, onFloat = onCollapse)
    }

    /** The live picture: the peek takes the player's Surface while it is up. */
    @Composable
    override fun PreviewBody(modifier: Modifier) {
        Box(modifier.background(Color.Black), contentAlignment = Alignment.Center) {
            MediaSurface(mediaId, Modifier.fillMaxSize())
        }
    }

    override fun close() {
        MediaPlayerManager.stop(mediaId)
    }
}

/**
 * [FEAT-261111-08] Audio floating as its icon: the audio sheet on the same
 * player; it keeps playing while collapsed or while the chat is not on screen.
 */
class FloatingAudioContent(val mediaId: String) : FloatingContent() {
    override val kind = FloatingKind.AUDIO

    /** See [FloatingVideoContent.startsOnFirstShow]. */
    var startsOnFirstShow = false

    override fun resume() {
        if (!startsOnFirstShow) return
        startsOnFirstShow = false
        MediaPlayerManager.resume(mediaId)
    }
    override val title: String get() = MediaPlayerManager.snapshot(mediaId)?.fileName ?: mediaId
    override val aspectRatio: Float get() = 2.4f

    override fun isSameItem(other: FloatingContent) = other is FloatingAudioContent && other.mediaId == mediaId

    @Composable
    override fun OriginalPreview(onCollapse: () -> Unit, onClose: () -> Unit) {
        ManagedAudioSheet(mediaId, onDismiss = onClose, onFloat = onCollapse)
    }

    /** The audio bar itself. */
    @Composable
    override fun PreviewBody(modifier: Modifier) {
        Box(modifier.background(MaterialTheme.colorScheme.surfaceContainer).padding(16.dp), contentAlignment = Alignment.Center) {
            AudioBar(mediaId)
        }
    }

    override fun close() {
        MediaPlayerManager.stop(mediaId)
    }
}

/** A TextureView showing [mediaId]'s picture while composed. */
@Composable
internal fun MediaSurface(mediaId: String, modifier: Modifier) {
    val rev by MediaPlayerManager.revision.collectAsState()
    val snap = remember(rev) { MediaPlayerManager.snapshot(mediaId) }
    val ratio = snap?.takeIf { it.videoWidth > 0 && it.videoHeight > 0 }?.let { it.videoWidth.toFloat() / it.videoHeight }
    Box(modifier, contentAlignment = Alignment.Center) {
        var surface by remember { mutableStateOf<Surface?>(null) }
        DisposableEffect(mediaId) {
            onDispose {
                surface?.let { s ->
                    MediaPlayerManager.attachSurface(mediaId, null, ifCurrent = s)
                    s.release()
                }
                surface = null
            }
        }
        AndroidView(
            factory = { ctx ->
                TextureView(ctx).apply {
                    surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                        override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) {
                            val s = Surface(st)
                            surface = s
                            MediaPlayerManager.attachSurface(mediaId, s)
                        }
                        override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) {}
                        override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                            // Going to the background or away: the picture goes, the player plays on.
                            surface?.let { s ->
                                MediaPlayerManager.attachSurface(mediaId, null, ifCurrent = s)
                                s.release()
                            }
                            surface = null
                            return true
                        }
                        override fun onSurfaceTextureUpdated(st: SurfaceTexture) {}
                    }
                }
            },
            modifier = if (ratio != null) Modifier.aspectRatio(ratio) else Modifier.fillMaxSize(),
        )
    }
}

/** Position, play state and duration of [mediaId], polled while composed. */
@Composable
private fun rememberPlayback(mediaId: String): MediaPlayerManager.Snapshot? {
    val rev by MediaPlayerManager.revision.collectAsState()
    var snap by remember { mutableStateOf(MediaPlayerManager.snapshot(mediaId)) }
    LaunchedEffect(mediaId, rev) {
        while (true) {
            snap = MediaPlayerManager.snapshot(mediaId)
            delay(250)
        }
    }
    return snap
}

/**
 * [FEAT-261111-08] Fullscreen video player on a managed session: the same
 * look as the chat's MinisFullscreenVideoPlayer (black, immersive, close /
 * title / Float on top, play / time / slider at the bottom, tap toggles
 * controls), but it only borrows the player. Closing it leaves the session
 * to its owner: the chat preview stops it, a floating item collapses to its
 * icon and plays on.
 */
@Composable
fun ManagedVideoPlayer(mediaId: String, onDismiss: () -> Unit, onFloat: (() -> Unit)?) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        val view = LocalView.current
        DisposableEffect(view) {
            (view.parent as? DialogWindowProvider)?.window?.let { w ->
                WindowCompat.setDecorFitsSystemWindows(w, false)
                w.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(android.graphics.Color.BLACK))
                val c = WindowInsetsControllerCompat(w, w.decorView)
                c.isAppearanceLightStatusBars = false
                c.isAppearanceLightNavigationBars = false
                c.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                c.hide(WindowInsetsCompat.Type.systemBars())
            }
            onDispose { }
        }
        BackHandler(onBack = onDismiss)
        val snap = rememberPlayback(mediaId)
        var showControls by remember { mutableStateOf(true) }
        var scrubbing by remember { mutableStateOf(false) }
        var scrubTarget by remember { mutableFloatStateOf(0f) }
        val playing = snap?.state == MediaPlayerManager.PlayerState.PLAYING
        LaunchedEffect(showControls, playing, scrubbing) {
            if (showControls && playing && !scrubbing) {
                delay(3000)
                showControls = false
            }
        }
        Box(
            Modifier
                .fillMaxSize()
                .background(Color.Black)
                .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null) {
                    showControls = !showControls
                },
            contentAlignment = Alignment.Center,
        ) {
            MediaSurface(mediaId, Modifier.fillMaxSize())
            AnimatedVisibility(showControls, enter = fadeIn(), exit = fadeOut(), modifier = Modifier.align(Alignment.TopStart)) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .windowInsetsPadding(WindowInsets.statusBars.union(WindowInsets.displayCutout))
                        .padding(horizontal = 12.dp)
                        .padding(top = 12.dp, bottom = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    RoundButton(Icons.Filled.Close, stringResource(R.string.floating_close), onDismiss)
                    Text(
                        snap?.fileName.orEmpty(),
                        color = Color.White.copy(alpha = 0.9f),
                        fontSize = 13.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                    )
                    // [FEAT-261112-07] The video goes back into its chat's composer.
                    com.openminis.app.ui.chat.AddToChatInput.action(
                        androidx.compose.ui.platform.LocalContext.current, MediaPlayerManager.hostFile(mediaId), snap?.chatSessionId, close = onDismiss,
                    )?.let { addToChat ->
                        RoundButton(com.openminis.app.ui.components.MenuSymbols.AttachFileAdd, stringResource(R.string.add_to_chat_input), addToChat)
                        androidx.compose.foundation.layout.Spacer(Modifier.size(8.dp))
                    }
                    if (onFloat != null) {
                        RoundButton(Icons.Outlined.PictureInPictureAlt, stringResource(R.string.floating_window), onFloat)
                    }
                }
            }
            AnimatedVisibility(showControls, enter = fadeIn(), exit = fadeOut(), modifier = Modifier.align(Alignment.BottomStart)) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .background(Color.Black.copy(alpha = 0.45f))
                        .navigationBarsPadding()
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    IconButton(onClick = { MediaPlayerManager.toggle(mediaId) }, modifier = Modifier.size(40.dp)) {
                        Icon(
                            if (playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                            contentDescription = null,
                            tint = Color.White,
                        )
                    }
                    val pos = if (scrubbing) scrubTarget.roundToInt() else snap?.positionMs ?: 0
                    val dur = snap?.durationMs ?: 0
                    Text(MediaPlayerManager.formatDuration(pos), color = Color.White.copy(alpha = 0.85f), fontSize = 11.sp)
                    Slider(
                        value = pos.toFloat().coerceIn(0f, dur.coerceAtLeast(1).toFloat()),
                        onValueChange = { scrubbing = true; scrubTarget = it },
                        onValueChangeFinished = {
                            MediaPlayerManager.seek(mediaId, scrubTarget.roundToInt())
                            scrubbing = false
                        },
                        valueRange = 0f..dur.coerceAtLeast(1).toFloat(),
                        colors = SliderDefaults.colors(
                            thumbColor = Color.White,
                            activeTrackColor = Color.White,
                            inactiveTrackColor = Color.White.copy(alpha = 0.3f),
                        ),
                        modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                    )
                    Text(MediaPlayerManager.formatDuration(dur), color = Color.White.copy(alpha = 0.85f), fontSize = 11.sp)
                }
            }
        }
    }
}

@Composable
private fun RoundButton(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, onClick: () -> Unit) {
    Box(
        Modifier
            .size(44.dp)
            .background(Color.Black.copy(alpha = 0.45f), CircleShape)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = label, tint = Color.White, modifier = Modifier.size(22.dp))
    }
}

/** [FEAT-261111-08] The audio preview sheet on a managed session. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ManagedAudioSheet(mediaId: String, onDismiss: () -> Unit, onFloat: (() -> Unit)?) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(start = 20.dp, end = 12.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.GraphicEq, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                Text(
                    MediaPlayerManager.snapshot(mediaId)?.fileName.orEmpty(),
                    style = MaterialTheme.typography.titleMedium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(horizontal = 12.dp),
                )
                // [FEAT-261112-07] The audio file goes back into its chat's composer.
                com.openminis.app.ui.chat.AddToChatInput.action(
                    androidx.compose.ui.platform.LocalContext.current,
                    MediaPlayerManager.hostFile(mediaId),
                    MediaPlayerManager.snapshot(mediaId)?.chatSessionId,
                    close = onDismiss,
                )?.let { addToChat ->
                    IconButton(onClick = addToChat) {
                        Icon(
                            com.openminis.app.ui.components.MenuSymbols.AttachFileAdd,
                            contentDescription = stringResource(R.string.add_to_chat_input),
                        )
                    }
                }
                if (onFloat != null) {
                    IconButton(onClick = onFloat) {
                        Icon(Icons.Outlined.PictureInPictureAlt, contentDescription = stringResource(R.string.floating_window))
                    }
                }
                IconButton(onClick = onDismiss) {
                    Icon(Icons.Filled.Close, contentDescription = stringResource(R.string.floating_close))
                }
            }
            AudioBar(mediaId)
        }
    }
}

/** Play / pause, elapsed, slider, duration. */
@Composable
internal fun AudioBar(mediaId: String) {
    val snap = rememberPlayback(mediaId)
    val playing = snap?.state == MediaPlayerManager.PlayerState.PLAYING
    var scrubbing by remember { mutableStateOf(false) }
    var scrubTarget by remember { mutableFloatStateOf(0f) }
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        IconButton(onClick = { MediaPlayerManager.toggle(mediaId) }) {
            Icon(if (playing) Icons.Filled.Pause else Icons.Filled.PlayArrow, contentDescription = null)
        }
        val pos = if (scrubbing) scrubTarget.roundToInt() else snap?.positionMs ?: 0
        val dur = snap?.durationMs ?: 0
        Text(MediaPlayerManager.formatDuration(pos), fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Slider(
            value = pos.toFloat().coerceIn(0f, dur.coerceAtLeast(1).toFloat()),
            onValueChange = { scrubbing = true; scrubTarget = it },
            onValueChangeFinished = {
                MediaPlayerManager.seek(mediaId, scrubTarget.roundToInt())
                scrubbing = false
            },
            valueRange = 0f..dur.coerceAtLeast(1).toFloat(),
            modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
        )
        Text(MediaPlayerManager.formatDuration(dur), fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

/**
 * [FEAT-261111-08] The chat's own video preview (a tapped video link). With
 * floating possible it plays on a managed session from the start, so Float
 * hands over that very player (no reload, no seek); closing stops it. With
 * floating off it is the old player, unchanged.
 */
@Composable
fun ChatVideoPreview(file: java.io.File, sessionId: String, onDismiss: () -> Unit) {
    if (!FloatingEntry.canFloat) {
        com.openminis.app.ui.media.MinisFullscreenVideoPlayer(file = file, onDismiss = onDismiss)
        return
    }
    val mediaId = remember(file) { "chat-" + java.util.UUID.randomUUID().toString().take(8) }
    var opened by remember(file) { mutableStateOf<Boolean?>(null) }
    var floated by remember(file) { mutableStateOf(false) }
    LaunchedEffect(mediaId) {
        opened = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            MediaPlayerManager.openHostFile(mediaId, file, sessionId) == null
        }
    }
    DisposableEffect(mediaId) {
        onDispose { if (!floated) MediaPlayerManager.stop(mediaId) }
    }
    when (opened) {
        null -> Unit
        false -> com.openminis.app.ui.media.MinisFullscreenVideoPlayer(file = file, onDismiss = onDismiss)
        true -> ManagedVideoPlayer(
            mediaId = mediaId,
            onDismiss = onDismiss,
            onFloat = {
                if (FloatingStore.openInActiveChat(FloatingVideoContent(mediaId))) {
                    floated = true
                    onDismiss()
                }
            },
        )
    }
}
