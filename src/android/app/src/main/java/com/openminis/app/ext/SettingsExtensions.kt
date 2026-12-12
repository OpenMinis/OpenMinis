package com.openminis.app.ext

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Extension
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.vector.ImageVector
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * [FEAT-261115-03] A section another module adds to Settings.
 *
 * [id] is stable: it names the section in `minis://settings/ext/<id>`.
 * [title] and [footer] are composables so the module can use its own string
 * resources; [content] draws the rows inside the section card (the public
 * components in ui/settings/SettingsComponents.kt fit there).
 *
 * [UI-261115-24] The Settings home shows one row per section ([icon] and
 * [title]) in its About section; [content] is drawn only on the section's
 * own page, one level down.
 */
class SettingsExtension(
    val id: String,
    val title: @Composable () -> String,
    val icon: ImageVector = Icons.Outlined.Extension,
    val footer: (@Composable () -> String?)? = null,
    val content: @Composable () -> Unit,
)

/**
 * [FEAT-261115-03] The sections added to Settings. Empty in this repository,
 * and while it is empty the Settings page is exactly what it was without it.
 * Registering a section with an id already present replaces that section.
 */
object SettingsExtensions {
    private val _sections = MutableStateFlow<List<SettingsExtension>>(emptyList())
    val sections: StateFlow<List<SettingsExtension>> = _sections.asStateFlow()

    fun register(section: SettingsExtension) {
        _sections.update { list -> list.filterNot { it.id == section.id } + section }
    }

    fun unregister(id: String) {
        _sections.update { list -> list.filterNot { it.id == id } }
    }

    fun find(id: String): SettingsExtension? = _sections.value.firstOrNull { it.id == id }

    internal fun clearForTest() {
        _sections.value = emptyList()
    }
}
