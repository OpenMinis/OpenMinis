package com.openminis.app.ui.ext

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import com.openminis.app.ext.SettingsExtension
import com.openminis.app.ext.SettingsExtensions
import com.openminis.app.ext.StartupNotice
import com.openminis.app.ext.StartupNotices
import com.openminis.app.ui.settings.SettingsScaffold
import com.openminis.app.ui.settings.SettingsSection

/**
 * [FEAT-261115-03] Shows the registered [StartupNotice]s one after another,
 * once the activity has first reached RESUMED (the app is on screen and
 * interactive). With nothing registered it draws nothing and starts no work
 * beyond collecting an empty flow.
 */
@Composable
fun StartupNoticeHost() {
    val pending by StartupNotices.pending.collectAsState()
    val notice = pending.firstOrNull() ?: return
    // Read straight from the lifecycle's state in this composition: an activity
    // that is already resumed shows the notice in its first frame. Once shown,
    // a later pause (another window on top) does not take it away.
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    val state by lifecycle.currentStateFlow.collectAsState()
    var everResumed by remember { mutableStateOf(false) }
    val resumed = state.isAtLeast(Lifecycle.State.RESUMED)
    if (resumed && !everResumed) SideEffect { everResumed = true }
    if (!resumed && !everResumed) return
    StartupNoticeSlot(notice)
}

/** One notice; split out so a test can draw it without an activity. */
@Composable
internal fun StartupNoticeSlot(notice: StartupNotice) {
    key(notice.id) {
        notice.Content(onDone = { StartupNotices.complete(notice.id) })
    }
}

/**
 * [FEAT-261115-03] The registered Settings sections, in registration order,
 * each drawn by [section] (the Settings home passes its own section style).
 * Calls [section] for nothing while none is registered.
 */
@Composable
fun SettingsExtensionList(section: @Composable (SettingsExtension) -> Unit) {
    val sections by SettingsExtensions.sections.collectAsState()
    for (s in sections) {
        key(s.id) { section(s) }
    }
}

/** A section on its own page (the home list draws them with its own section style). */
@Composable
private fun SettingsExtensionSection(section: SettingsExtension) {
    SettingsSection(header = section.title(), footer = section.footer?.invoke()) {
        section.content()
    }
}

/**
 * [FEAT-261115-03] `minis://settings/ext/<id>`: one registered section on a
 * page of its own. An id nobody registered (always the case in this
 * repository) calls [onMissing], which returns to the Settings home.
 */
@Composable
fun SettingsExtensionScreen(id: String, onBack: () -> Unit, onMissing: () -> Unit) {
    val sections by SettingsExtensions.sections.collectAsState()
    val section = sections.firstOrNull { it.id == id }
    if (section == null) {
        LaunchedEffect(id) { onMissing() }
        return
    }
    SettingsScaffold(title = section.title(), onBack = onBack) {
        SettingsExtensionSection(section)
    }
}

/**
 * [FEAT-261115-11] The first registered [com.openminis.app.ext.TopBanner],
 * drawn where it is placed (the chat screen's top bar, under the title).
 * With nothing registered it emits no layout node, so the screen measures
 * exactly as it did without it.
 */
@Composable
fun TopBannerHost() {
    val pending by com.openminis.app.ext.TopBanners.pending.collectAsState()
    val banner = pending.firstOrNull() ?: return
    key(banner.id) {
        banner.Content(onDone = { com.openminis.app.ext.TopBanners.remove(banner.id) })
    }
}
