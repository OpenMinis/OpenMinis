package com.openminis.app.ui.components

import androidx.compose.ui.geometry.Offset
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261102-02] Glass menus are limited to chats and the home list, and play their exit. */
class MinisGlassMenuTest {
    private val menu = ProductionSources.read("ui/components/MinisMenu.kt")

    @Test fun `only the chat and home routes turn it on`() {
        val root = ProductionSources.mainRoot()!!
        val providers = root.walkTopDown()
            .filter { it.isFile && it.extension == "kt" && "LocalMinisMenuGlass provides" in it.readText() }
            .map { it.name }.toList()
        assertEquals(listOf("MinisGlassSurface.kt"), providers)
        assertEquals(1, root.walkTopDown().count { it.isFile && it.extension == "kt" && "GlassMenuScope {" in it.readText() })
    }

    @Test fun `the plain menu keeps leaving at once`() {
        assertTrue(menu.contains("if (!expanded && (!glass || (shown.isIdle && !shown.currentState))) return"))
    }

    @Test fun `the plain menu's look is untouched`() {
        assertTrue(menu.contains("thickness = if (glass) 0.5.dp else 1.dp"))
        assertTrue(menu.contains("if (glass) MinisMenuPosition.GLASS_ENTER_SCALE else 0.85f"))
    }

    @Test fun `the rim draws over the items, not under them`() {
        val surface = ProductionSources.read("ui/components/MinisGlassSurface.kt")
        assertTrue(surface.indexOf("drawContent()") < surface.indexOf("rim?.draw(this)"))
        assertFalse(surface.contains(".shadow("))
    }

    @Test fun `the main path's menus all go through MinisMenu`() {
        for (file in listOf(
            "ui/chat/ChatAssistantMessageUI.kt",
            "ui/chat/ChatComposerWidgets.kt",
            "ui/chat/ChatMiscViews.kt",
            "ui/chat/ScheduledTaskPill.kt",
            "ui/chat/voice/InlineVoiceInputPanel.kt",
            "ui/sessions/SessionListScreen.kt",
        )) {
            assertFalse(file, Regex("""(?<![\w.])DropdownMenu\(|material3\.DropdownMenu\(""").containsMatchIn(ProductionSources.read(file)))
        }
    }

    @Test fun `the panels and toolbars have the glass light, which is off outside the glass screens`() {
        val surface = ProductionSources.read("ui/components/MinisGlassSurface.kt")
        assertTrue(surface.contains("if (!LocalMinisMenuGlass.current) return this"))
        assertTrue(surface.contains("if (LocalMinisMenuGlass.current) GLASS_PANEL_SHAPE else RoundedCornerShape(10.dp)"))
        assertEquals(2, ProductionSources.read("ui/chat/ChatScreen.kt").split(".chatPanelSurface(").size - 1)
        // [UI-261108-05] The selection menu (touch and right-click) is one vertical panel.
        assertTrue(ProductionSources.read("ui/chat/MinisTextKitGesture.kt").contains(".glassPanelBackdrop(snapshot, backdrop, container).glassPanelLight(shape)"))
        assertTrue(ProductionSources.read("ui/chat/MinisMarkdownTextToolbar.kt").contains(".glassPanelLight(barShape)"))
        assertTrue(ProductionSources.read("ui/chat/SendReturnModeMenu.kt").contains(".glassPanelLight(shape)"))
    }

    @Test fun `with the glass off nothing is recorded and no glass is left to draw`() {
        val surface = ProductionSources.read("ui/components/MinisGlassSurface.kt")
        val scrim = ProductionSources.read("ui/chat/ChatTopBarScrim.kt")
        assertTrue(ProductionSources.read("ui/chat/ChatGlass.kt").contains("if (backdrop == null || !policy.glassy)"))
        assertTrue(scrim.contains("if (!LocalGlassPolicy.current.glassy) return null"))
        assertTrue(scrim.contains("if (backdrop != null) bands.size else 0"))
        assertTrue(surface.contains("LocalMinisMenuGlass provides glassy, LocalWindowBackdrop provides backdrop"))
    }

    @Test fun `every glass surface takes its numbers from the level in effect`() {
        val glass = ProductionSources.read("ui/chat/ChatGlass.kt")
        val scrim = ProductionSources.read("ui/chat/ChatTopBarScrim.kt")
        val surface = ProductionSources.read("ui/components/MinisGlassSurface.kt")
        assertTrue(glass.contains("glassParams(policy.level, dark)"))
        assertTrue(glass.contains("glassLens(surface, radius, size, this)"))
        assertTrue(scrim.contains("glassParams(level, dark)"))
        assertFalse(scrim.substringAfter("internal fun BoxScope.ChatTopBarScrim").contains("CHAT_BACKDROP_BANDS"))
        assertTrue(surface.contains("val tintAlpha = params.menuTintAlpha"))
        assertFalse(surface.contains("GLASS_LIGHT"))
    }

    @Test fun `the look from before the glass comes back with it off`() {
        val surface = ProductionSources.read("ui/components/MinisGlassSurface.kt")
        assertTrue(surface.contains("(if (LocalMinisMenuGlass.current) raised.clip(shape) else raised)"))
        assertTrue(surface.contains("DropdownMenu(expanded = expanded, onDismissRequest = onDismissRequest, content = content)"))
        val sites = listOf(
            "ui/chat/ChatAssistantMessageUI.kt" to 1,
            "ui/chat/ChatMiscViews.kt" to 1,
            "ui/chat/ChatComposerWidgets.kt" to 2,
            "ui/chat/ScheduledTaskPill.kt" to 1,
            "ui/chat/voice/InlineVoiceInputPanel.kt" to 2,
            "ui/sessions/SessionListScreen.kt" to 2,
        )
        sites.forEach { (file, count) ->
            assertEquals(file, count, ProductionSources.read(file).split("GlassOrMaterialMenu(").size - 1)
        }
        assertFalse(ProductionSources.read("ui/chat/ChatScreen.kt").contains("GLASS_PANEL_SHAPE"))
    }

    @Test fun `a menu finds its own part of the picture, past the blur's padding`() {
        assertEquals(Offset(-292f, -392f), glassPanelShift(Offset(0f, 0f), Offset(300f, 400f), 8f))
        assertEquals(Offset(-140f, -400f), glassPanelShift(Offset(160f, 0f), Offset(300f, 400f), 0f))
    }

    @Test fun `a menu's text outweighs what is behind it`() {
        assertTrue(glassMenuTintAlpha(dark = false) >= 0.66f)
        assertTrue(glassMenuTintAlpha(dark = true) >= 0.66f)
    }

    @Test fun `a menu over another window does not take this window's picture`() {
        assertTrue(menu.contains("LocalWindowBackdrop.current?.takeIf { glass && it.view === view }"))
    }

    @Test fun `a press is a veil, stronger on dark glass`() {
        assertEquals(0.08f, glassPressAlpha(dark = false), 0f)
        assertEquals(0.12f, glassPressAlpha(dark = true), 0f)
    }
}
