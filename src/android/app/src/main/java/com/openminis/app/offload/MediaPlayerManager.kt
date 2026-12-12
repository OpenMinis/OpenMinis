package com.openminis.app.offload

import android.media.MediaPlayer
import android.util.Log
import android.view.Surface
import com.openminis.app.sandbox.PRootKernel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File

/**
 * Manages multiple concurrent MediaPlayer sessions keyed by session ID.
 * Supports audio playback with play/pause/resume/seek/stop/status operations.
 * Paths are resolved through PRootKernel.resolveHostPath().
 *
 * [FEAT-261111-08] This is also the store that OWNS the players of the chat
 * floating windows (iOS FloatingMediaSessionStore): a player belongs to no
 * screen. A video screen only attaches its Surface ([attachSurface]) and
 * detaches it when it goes away; the player keeps playing (sound only)
 * meanwhile, so reopening shows the picture at once - no reload, no seek.
 * Each session may name the chat that started it ([Session.chatSessionId]);
 * deleting that chat stops it ([stopForChat]). Only one video plays with
 * sound at a time: starting or resuming one pauses the others.
 *
 * Thread-safe: android-player calls in on offload threads, the UI on main.
 */
object MediaPlayerManager {

    private const val TAG = "MediaPlayerManager"

    private class Session(
        val player: MediaPlayer,
        val filePath: String,
        val hostFile: File,
        val mediaType: String, // "audio" or "video"
        var state: PlayerState = PlayerState.IDLE,
        var chatSessionId: String? = null,
        var videoWidth: Int = 0,
        var videoHeight: Int = 0,
        var surface: Surface? = null,
    )

    enum class PlayerState { IDLE, PLAYING, PAUSED, STOPPED }

    /** [FEAT-261111-08] What a screen needs to draw a session's controls. */
    data class Snapshot(
        val id: String,
        val filePath: String,
        val fileName: String,
        val mediaType: String,
        val state: PlayerState,
        val positionMs: Int,
        val durationMs: Int,
        val videoWidth: Int,
        val videoHeight: Int,
        val chatSessionId: String?,
    )

    private val sessions = mutableMapOf<String, Session>()

    private val _revision = MutableStateFlow(0L)
    /** Bumped on every state change (play, pause, stop, completion, size). Screens poll position themselves. */
    val revision: StateFlow<Long> = _revision.asStateFlow()

    private fun bump() { _revision.value = _revision.value + 1 }

    private val audioExtensions = setOf(
        "mp3", "wav", "ogg", "flac", "aac", "m4a", "wma", "opus", "amr", "mid", "midi",
    )
    private val videoExtensions = setOf(
        "mp4", "mkv", "avi", "mov", "webm", "3gp", "flv", "wmv", "ts", "m4v",
    )

    fun mediaTypeOf(file: File): String {
        val ext = file.extension.lowercase()
        return when {
            audioExtensions.contains(ext) -> "audio"
            videoExtensions.contains(ext) -> "video"
            else -> "audio" // default to audio for unknown extensions
        }
    }

    /**
     * Start playback of a file in a new or existing session.
     * If the session already exists, the previous player is released first.
     *
     * [FEAT-261111-08] [chatSessionId]: the chat whose agent started it.
     * [allowVideo]: a video may play with no Surface yet (sound only) because
     * a floating window will attach one (`android-player play --float`).
     */
    fun play(sessionId: String, filePath: String, chatSessionId: String? = null, allowVideo: Boolean = false): String {
        val hostFile = PRootKernel.resolveHostPath(filePath)
            ?: return "Error: cannot resolve path '$filePath'"

        if (!hostFile.exists()) {
            return "Error: file not found at '$filePath' (resolved: ${hostFile.absolutePath})"
        }

        val mediaType = mediaTypeOf(hostFile)
        if (mediaType == "video" && !allowVideo) {
            return "Error: video playback needs a screen. Use `android-player play <session> <path> --float` " +
                "to play it in a floating window over the chat."
        }

        return when (val r = start(sessionId, filePath, hostFile, mediaType, chatSessionId)) {
            null -> {
                val durationStr = formatDuration(durationOf(sessionId))
                val owner = chatSessionId?.let { ", chat_session=$it" }.orEmpty()
                "Playing '$filePath' (session=$sessionId, type=$mediaType, duration=$durationStr$owner)"
            }
            else -> "Error: failed to play '$filePath': $r"
        }
    }

    /**
     * [FEAT-261111-08] A session for a file a chat screen opens itself (the
     * chat's video / audio preview), so the preview can float without
     * reloading. Null on success, else the error.
     */
    fun openHostFile(
        sessionId: String,
        hostFile: File,
        chatSessionId: String?,
        autoStart: Boolean = true,
        /** The path status / list show: the sandbox path the agent gave, when there is one. */
        displayPath: String = hostFile.absolutePath,
    ): String? = start(sessionId, displayPath, hostFile, mediaTypeOf(hostFile), chatSessionId, autoStart)

    private fun start(
        sessionId: String,
        filePath: String,
        hostFile: File,
        mediaType: String,
        chatSessionId: String?,
        autoStart: Boolean = true,
    ): String? {
        synchronized(sessions) { sessions.remove(sessionId) }?.let { releaseSession(it) }
        return try {
            val player = MediaPlayer()
            val session = Session(
                player = player,
                filePath = filePath,
                hostFile = hostFile,
                mediaType = mediaType,
                chatSessionId = chatSessionId,
            )
            player.setDataSource(hostFile.absolutePath)
            player.setOnCompletionListener {
                Log.d(TAG, "Playback completed: session=$sessionId")
                session.state = PlayerState.PAUSED
                bump()
            }
            player.setOnErrorListener { _, what, extra ->
                Log.e(TAG, "MediaPlayer error: session=$sessionId what=$what extra=$extra")
                session.state = PlayerState.STOPPED
                bump()
                true
            }
            player.setOnVideoSizeChangedListener { _, w, h ->
                session.videoWidth = w
                session.videoHeight = h
                bump()
            }
            player.prepare()
            session.videoWidth = player.videoWidth
            session.videoHeight = player.videoHeight
            if (autoStart) {
                if (mediaType == "video") pauseOtherVideos(sessionId)
                player.start()
                session.state = PlayerState.PLAYING
            } else {
                // Prepared, waiting for its window to come on screen.
                session.state = PlayerState.PAUSED
            }
            synchronized(sessions) { sessions[sessionId] = session }
            bump()
            null
        } catch (e: Exception) {
            Log.e(TAG, "Failed to play $filePath", e)
            e.message ?: e.javaClass.simpleName
        }
    }

    private fun durationOf(sessionId: String): Int =
        session(sessionId)?.let { runCatching { it.player.duration }.getOrDefault(0) } ?: 0

    private fun session(id: String): Session? = synchronized(sessions) { sessions[id] }

    /** [FEAT-261112-07] The file on this device a session plays, for "Add to Chat Input". */
    fun hostFile(sessionId: String): File? = session(sessionId)?.hostFile

    fun pause(sessionId: String): String {
        val session = session(sessionId)
            ?: return "Error: no session '$sessionId'"

        if (session.state != PlayerState.PLAYING) {
            return "Error: session '$sessionId' is not playing (state=${session.state})"
        }

        return try {
            session.player.pause()
            session.state = PlayerState.PAUSED
            bump()
            val pos = formatDuration(session.player.currentPosition)
            "Paused session '$sessionId' at $pos"
        } catch (e: Exception) {
            "Error: ${e.message}"
        }
    }

    fun resume(sessionId: String): String {
        val session = session(sessionId)
            ?: return "Error: no session '$sessionId'"

        if (session.state != PlayerState.PAUSED) {
            return "Error: session '$sessionId' is not paused (state=${session.state})"
        }

        return try {
            if (session.mediaType == "video") pauseOtherVideos(sessionId)
            // Finished: play again from the start.
            val p = session.player
            if (p.duration > 0 && p.currentPosition >= p.duration - 300) p.seekTo(0)
            p.start()
            session.state = PlayerState.PLAYING
            bump()
            val pos = formatDuration(session.player.currentPosition)
            "Resumed session '$sessionId' from $pos"
        } catch (e: Exception) {
            "Error: ${e.message}"
        }
    }

    fun seek(sessionId: String, positionMs: Int): String {
        val session = session(sessionId)
            ?: return "Error: no session '$sessionId'"

        if (session.state == PlayerState.STOPPED || session.state == PlayerState.IDLE) {
            return "Error: session '$sessionId' is ${session.state} – cannot seek"
        }

        return try {
            session.player.seekTo(positionMs)
            bump()
            val pos = formatDuration(positionMs)
            "Seeked session '$sessionId' to $pos"
        } catch (e: Exception) {
            "Error: ${e.message}"
        }
    }

    fun stop(sessionId: String): String {
        val session = synchronized(sessions) { sessions.remove(sessionId) }
            ?: return "Error: no session '$sessionId'"

        releaseSession(session)
        bump()
        onStopped?.invoke(sessionId)
        return "Stopped and released session '$sessionId'"
    }

    /**
     * [FEAT-261111-08] Told when a session ends (android-player stop, a chat
     * deleted, a replaced player): its floating window, if any, closes too.
     */
    @Volatile
    var onStopped: ((String) -> Unit)? = null

    fun status(sessionId: String): String {
        val session = session(sessionId)
            ?: return "Error: no session '$sessionId'"

        return try {
            val pos = if (session.state == PlayerState.STOPPED || session.state == PlayerState.IDLE) {
                "N/A"
            } else {
                formatDuration(session.player.currentPosition)
            }
            val dur = if (session.state == PlayerState.STOPPED || session.state == PlayerState.IDLE) {
                "N/A"
            } else {
                formatDuration(session.player.duration)
            }
            "Session '$sessionId': state=${session.state}, file=${session.filePath}, " +
                "type=${session.mediaType}, position=$pos, duration=$dur" + ownerSuffix(session)
        } catch (e: Exception) {
            "Session '$sessionId': state=${session.state}, file=${session.filePath} (player error: ${e.message})"
        }
    }

    fun listSessions(): String {
        val all = synchronized(sessions) { sessions.toMap() }
        if (all.isEmpty()) return "No active media sessions."

        val sb = StringBuilder("Active media sessions (${all.size}):\n")
        for ((id, session) in all) {
            sb.append("  - $id: state=${session.state}, file=${session.filePath}, type=${session.mediaType}${ownerSuffix(session)}\n")
        }
        return sb.toString().trimEnd()
    }

    private fun ownerSuffix(session: Session): String =
        session.chatSessionId?.let { ", chat_session=$it" }.orEmpty()

    // ── [FEAT-261111-08] Floating windows ──────────────────────────────

    fun exists(sessionId: String): Boolean = session(sessionId) != null

    fun snapshot(sessionId: String): Snapshot? {
        val s = session(sessionId) ?: return null
        val pos = runCatching { if (s.state == PlayerState.STOPPED) 0 else s.player.currentPosition }.getOrDefault(0)
        val dur = runCatching { if (s.state == PlayerState.STOPPED) 0 else s.player.duration }.getOrDefault(0)
        return Snapshot(
            id = sessionId, filePath = s.filePath, fileName = s.hostFile.name, mediaType = s.mediaType,
            state = s.state, positionMs = pos, durationMs = dur.coerceAtLeast(0),
            videoWidth = s.videoWidth, videoHeight = s.videoHeight, chatSessionId = s.chatSessionId,
        )
    }

    /** Play or pause from a screen's button. */
    fun toggle(sessionId: String) {
        val s = session(sessionId) ?: return
        if (s.state == PlayerState.PLAYING) pause(sessionId) else resume(sessionId)
    }

    /**
     * Gives [sessionId]'s video its picture ([surface]) or takes it away
     * (null). Playback goes on either way. Only the most recent attach wins:
     * a screen detaching a surface it no longer owns ([ifCurrent]) is ignored.
     */
    fun attachSurface(sessionId: String, surface: Surface?, ifCurrent: Surface? = null) {
        val s = session(sessionId) ?: return
        if (surface == null && ifCurrent != null && s.surface !== ifCurrent) return
        runCatching { s.player.setSurface(surface) }
            .onFailure { Log.w(TAG, "setSurface failed: ${it.message}") }
        s.surface = surface
    }

    /** The chat was deleted: its players stop. */
    fun stopForChat(chatSessionId: String, resolve: (String) -> String = { it }) {
        val key = resolve(chatSessionId)
        val ids = synchronized(sessions) {
            sessions.filterValues { it.chatSessionId != null && resolve(it.chatSessionId!!) == key }.keys.toList()
        }
        ids.forEach { stop(it) }
    }

    /** A draft chat got its real id: its players follow it. */
    fun chatKeyChanged(from: String, to: String) {
        synchronized(sessions) { sessions.values.filter { it.chatSessionId == from }.forEach { it.chatSessionId = to } }
    }

    /** Only one video plays with sound: a video starting pauses the others. */
    private fun pauseOtherVideos(except: String) {
        val others = synchronized(sessions) {
            sessions.filter { (id, s) -> id != except && s.mediaType == "video" && s.state == PlayerState.PLAYING }.keys.toList()
        }
        others.forEach { pause(it) }
    }

    // ── Internal ────────────────────────────────────────────────────────

    private fun releaseSession(session: Session) {
        try {
            if (session.state == PlayerState.PLAYING || session.state == PlayerState.PAUSED) {
                session.player.stop()
            }
            session.player.setSurface(null)
            session.player.release()
            session.state = PlayerState.STOPPED
        } catch (e: Exception) {
            Log.w(TAG, "Error releasing player: ${e.message}")
        }
    }

    fun formatDuration(ms: Int): String {
        val totalSec = ms / 1000
        val min = totalSec / 60
        val sec = totalSec % 60
        return "%d:%02d".format(min, sec)
    }
}
