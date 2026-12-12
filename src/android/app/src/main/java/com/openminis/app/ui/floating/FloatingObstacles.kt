package com.openminis.app.ui.floating

import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned

/**
 * [FEAT-261111-08] Controls of one chat page that its floating icons keep
 * clear of, by their real frames in window pixels: the composer (the bottom
 * edge of the icons' area) and, by their actual X and Y, the tool status bar,
 * the scroll buttons, the download and pending-question buttons and the
 * read-aloud capsule.
 *
 * Each control reports itself with [floatingObstacle]; leaving the
 * composition removes it. One registry per chat page ([LocalFloatingObstacles]).
 */
class FloatingObstacleRegistry {
    enum class Kind {
        /** Spans the page: the icons' area ends above its top (the composer). */
        BOTTOM,
        /** A control judged by its own frame. */
        CONTROL,
    }

    data class Entry(val kind: Kind, val rect: Rect)

    val entries = mutableStateMapOf<String, Entry>()

    fun put(key: String, kind: Kind, rect: Rect) {
        val e = Entry(kind, rect)
        if (entries[key] != e) entries[key] = e
    }

    fun remove(key: String) {
        entries.remove(key)
    }
}

val LocalFloatingObstacles = staticCompositionLocalOf<FloatingObstacleRegistry?> { null }

/**
 * Reports this element's window frame to the chat page's floating icons as
 * something to keep clear of. No-op outside a chat page.
 */
fun Modifier.floatingObstacle(
    key: String,
    kind: FloatingObstacleRegistry.Kind = FloatingObstacleRegistry.Kind.CONTROL,
): Modifier = composed {
    val registry = LocalFloatingObstacles.current ?: return@composed Modifier
    DisposableEffect(registry, key) { onDispose { registry.remove(key) } }
    Modifier.onGloballyPositioned { c ->
        if (c.isAttached) registry.put(key, kind, c.boundsInWindow()) else registry.remove(key)
    }
}
