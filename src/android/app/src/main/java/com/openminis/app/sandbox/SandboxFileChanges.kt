package com.openminis.app.sandbox

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import java.io.File

/**
 * [FIX-261116-B-Android] "The agent may have changed files": a counter bumped
 * when a tool that can write to the sandbox finishes (file_write, file_edit,
 * shell_execute).
 *
 * The Files page and the file preview read the disk once, when opened, and
 * had no way to learn that the agent wrote something meanwhile - a page left
 * open went on showing the old listing or the old text, which reads as "the
 * AI's files do not match". They now re-read on this signal and when the
 * page comes back to the front.
 *
 * A counter and not a list of paths: a shell command can touch anything, so
 * the reader re-checks what it shows (a folder listing, one file's date and
 * size), which is cheap.
 */
object SandboxFileChanges {
    private val _version = MutableStateFlow(0L)
    val version: StateFlow<Long> = _version.asStateFlow()

    /** Tools whose completion may have changed sandbox files. */
    val WRITING_TOOLS = setOf("file_write", "file_edit", "shell_execute")

    fun toolFinished(toolName: String) {
        if (toolName in WRITING_TOOLS) _version.update { it + 1 }
    }

    /** [FEAT-261121-08] Files were put back from the Trash: not a tool, but
     *  the listing and an open preview are just as stale. */
    fun filesRestored() {
        _version.update { it + 1 }
    }

    /** Several tools finishing together cause one re-read. */
    const val SETTLE_MS = 300L
}

/** A file's date and size: what tells a preview that its content is no longer what is on disk. */
data class FileStamp(val lastModified: Long, val length: Long) {
    companion object {
        fun of(file: File): FileStamp = FileStamp(file.lastModified(), file.length())
    }
}

/**
 * Calls [onChange] when the page returns to the front (not for its first
 * appearance) and, settled, when a writing tool finishes.
 */
@Composable
fun OnSandboxFilesMayHaveChanged(onChange: () -> Unit) {
    val current by rememberUpdatedState(onChange)
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        var resumedOnce = false
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                if (resumedOnce) current() else resumedOnce = true
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    LaunchedEffect(Unit) {
        SandboxFileChanges.version.drop(1).collectLatest {
            delay(SandboxFileChanges.SETTLE_MS)
            current()
        }
    }
}

/**
 * [file]'s stamp, re-read when its content may have changed. A preview keys
 * its content on it, so a rewritten file is loaded again.
 */
@Composable
fun rememberFileStamp(file: File): FileStamp {
    var stamp by remember(file.absolutePath) { mutableStateOf(FileStamp.of(file)) }
    var check by remember(file.absolutePath) { mutableStateOf(0) }
    OnSandboxFilesMayHaveChanged { check++ }
    LaunchedEffect(file.absolutePath, check) {
        if (check == 0) return@LaunchedEffect
        val now = withContext(Dispatchers.IO) { FileStamp.of(file) }
        if (now != stamp) stamp = now
    }
    return stamp
}
