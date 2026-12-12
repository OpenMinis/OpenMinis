package com.openminis.app.ui.floating

import com.openminis.app.offload.MediaPlayerManager
import com.openminis.app.sandbox.PRootKernel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * [FEAT-261111-08] `android-player play <id> <path> --float`: the session
 * plays in a floating window over the chat that ran it ([chatSessionId], the
 * offload request's MINIS_CHAT_SESSION_ID; the chat on screen when there is
 * none, e.g. the interactive terminal).
 *
 * The chat on screen gets the icon now and the player starts. A chat that is
 * not on screen gets it registered unseen (badge on the chat list), prepared
 * and paused: it starts when the user opens that chat. Playing the same
 * session id again replaces the player but keeps the one icon.
 */
object FloatingPlayerEntry {
    fun playFloating(mediaId: String, path: String, chatSessionId: String?): String {
        val hostFile = PRootKernel.resolveHostPath(path) ?: return "Error: cannot resolve path '$path'"
        if (!hostFile.exists()) return "Error: file not found at '$path' (resolved: ${hostFile.absolutePath})"
        val video = MediaPlayerManager.mediaTypeOf(hostFile) == "video"
        if (!FloatingStore.enabled) {
            if (video) return "Error: floating windows are turned off (Settings > Chat > Floating Windows); video needs one to play."
            return MediaPlayerManager.play(mediaId, path, chatSessionId = chatSessionId) + " (floating windows are off: playing without a window)"
        }
        val owner = chatSessionId?.takeIf { it.isNotBlank() }?.let(FloatingStore::key) ?: FloatingStore.activeKey
            ?: return "Error: --float needs a chat: none is on screen and the command did not come from one."
        val onScreen = owner == FloatingStore.activeKey
        MediaPlayerManager.openHostFile(mediaId, hostFile, owner, autoStart = onScreen, displayPath = path)?.let {
            return "Error: failed to play '$path': $it"
        }
        val done = CountDownLatch(1)
        var registered = false
        FloatingStore.post {
            val content = if (video) FloatingVideoContent(mediaId) else FloatingAudioContent(mediaId)
            if (!onScreen) {
                if (content is FloatingVideoContent) content.startsOnFirstShow = true
                if (content is FloatingAudioContent) content.startsOnFirstShow = true
            }
            // Same session id again: back to the one icon that holds it.
            val existing = FloatingStore.itemSameAs(content)
            registered = if (existing != null) {
                FloatingStore.touch(existing.id)
                true
            } else {
                FloatingStore.open(content, owner) != null
            }
            done.countDown()
        }
        done.await(3, TimeUnit.SECONDS)
        if (!registered) {
            MediaPlayerManager.stop(mediaId)
            return "Error: could not open a floating window."
        }
        val snap = MediaPlayerManager.snapshot(mediaId)
        val where = if (onScreen) "floating window" else "floating window, waiting for its chat to be opened"
        return "Playing '$path' (session=$mediaId, type=${if (video) "video" else "audio"}, " +
            "duration=${MediaPlayerManager.formatDuration(snap?.durationMs ?: 0)}, chat_session=$owner, $where)"
    }
}
