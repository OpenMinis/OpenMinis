package com.openminis.app.ui.chat

import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261102-02] The numbers behind the glass; how it looks is checked on a device. */
class ChatGlassTest {
    private val density = Density(2f)
    private val button = Size(72f, 72f)

    @Test fun `a circle's radius is half its side`() {
        assertEquals(36f, glassCornerRadius(CircleShape, button, density)!!, 0.01f)
    }

    @Test fun `a rounded rectangle's radius is read in pixels and capped at half its height`() {
        assertEquals(40f, glassCornerRadius(RoundedCornerShape(20.dp), Size(600f, 200f), density)!!, 0.01f)
        assertEquals(50f, glassCornerRadius(RoundedCornerShape(80.dp), Size(600f, 100f), density)!!, 0.01f)
    }

    @Test fun `only one radius can be traced`() {
        assertNull(glassCornerRadius(RoundedCornerShape(topStart = 20.dp), button, density))
        assertNull(glassCornerRadius(RectangleShape, button, density))
    }

    @Test fun `a lens keeps its size where it fits`() {
        val lens = glassLens(GLASS_COMPOSER, 40f, Size(600f, 200f), density)!!
        assertEquals(24f, lens.height, 0.01f)
        assertEquals(32f, lens.amount, 0.01f)
    }

    @Test fun `a lens stays short of a small circle's centre, and bends less with it`() {
        val lens = glassLens(GLASS_BUTTON, 20f, Size(40f, 40f), density)!!
        assertTrue(lens.height < 20f)
        assertEquals(GLASS_BUTTON.refractionAmount.value / GLASS_BUTTON.refractionHeight.value, lens.amount / lens.height, 0.01f)
    }

    @Test fun `no lens without a radius or a size`() {
        assertNull(glassLens(GLASS_BUTTON, null, button, density))
        assertNull(glassLens(GLASS_BUTTON, 20f, Size.Zero, density))
        assertNull(glassLens(GLASS_BUTTON.copy(refractionAmount = 0.dp), 20f, button, density))
    }

    @Test fun `the blur has room to read past the edge`() {
        assertEquals(9, glassPadding(8.2f))
        assertEquals(0, glassPadding(0f))
    }

    @Test fun `dark glass keeps its rim faint, light glass cannot rely on white alone`() {
        assertTrue(GLASS_DARK.rimLight < GLASS_LIGHT.rimLight)
        assertTrue(GLASS_LIGHT.shadowAlpha > 0f)
    }

    /**
     * [UI-261106-01] Like AndroidLiquidGlass's defaults: a thin highlight and a
     * drop shadow outside the edge, no dark band inside it and no grey outline
     * (the composer's light-theme hairline apart, UI-261114-10).
     * On a white page those two read as a heavy inner shadow.
     */
    @Test fun `the glass has no inner shade and no outline, and a drop shadow under it`() {
        assertFalse(GLASS_RIM_SHADER.contains("innerShade"))
        assertFalse(GLASS_RIM_SHADER.contains("shadeWidth"))
        assertTrue(GLASS_RIM_SHADER.contains("abs(dot(grad, lightDirection))"))
        val src = ProductionSources.read("ui/chat/ChatGlass.kt")
        // [UI-261114-10] The owner asked for a faint edge on the composer in the
        // light theme: that one surface has a hairline, and it is a flag, off by default.
        assertTrue(src.contains("val lightOutline: Boolean = false"))
        assertFalse(GLASS_BUTTON.lightOutline || GLASS_BAR.lightOutline)
        assertTrue(src.contains("dropShadow(shape, shadow)"))
        assertTrue(GLASS_LIGHT.shadowAlpha <= 0.12f)
    }

    @Test fun `the blur stays heavy enough that message text does not fight composer text`() {
        assertTrue(GLASS_COMPOSER.blur >= 8.dp)
        assertTrue(GLASS_COMPOSER.blur > GLASS_BUTTON.blur)
    }

    @Test fun `the ported shaders keep their attribution and sample inward`() {
        val src = ProductionSources.read("ui/chat/ChatGlassShaders.kt")
        assertTrue(src.contains("Copyright 2025 Kyant"))
        assertTrue(src.contains("Apache License, Version 2.0"))
        assertTrue(src.contains("65ab177"))
        assertTrue(src.contains("\"refractionAmount\", -lens.amount"))
        assertFalse(GLASS_REFRACTION_SHADER.contains("radiusAt"))
        assertNotNull(GLASS_RIM_SHADER)
    }

    @Test fun `the composer has a faint hairline in the light theme only`() {
        val border = Color(0x14000000)
        assertEquals(border, glassOutlineColor(GLASS_COMPOSER, dark = false, border = border))
        assertNull(glassOutlineColor(GLASS_COMPOSER, dark = true, border = border))
    }

    @Test fun `every level keeps the composer's hairline and the other surfaces have none`() {
        for (level in GlassLevel.values()) {
            val params = glassParams(level, dark = false)
            assertTrue(level.name, params.composer.lightOutline)
            assertTrue(level.name, !params.control.lightOutline && !params.bar.lightOutline)
        }
        assertNull(glassOutlineColor(GLASS_BUTTON, dark = false, border = Color.Black))
        assertNull(glassOutlineColor(GLASS_BAR, dark = false, border = Color.Black))
        assertNull(glassOutlineColor(GLASS_FLOATING_ICON, dark = false, border = Color.Black))
        // [UI-261119-01] The home page's two round buttons take the hairline in
        // the light theme only, and are otherwise the plain button glass.
        for (outlined in listOf(GLASS_OUTLINED_BUTTON, GLASS_OUTLINED_TINTED_BUTTON)) {
            assertEquals(Color.Black, glassOutlineColor(outlined, dark = false, border = Color.Black))
            assertNull(glassOutlineColor(outlined, dark = true, border = Color.Black))
        }
        assertEquals(GLASS_BUTTON, GLASS_OUTLINED_BUTTON.copy(lightOutline = false))
        assertEquals(GLASS_TINTED_BUTTON, GLASS_OUTLINED_TINTED_BUTTON.copy(lightOutline = false))
        val home = ProductionSources.read("ui/sessions/SessionListScreen.kt").substringAfter("private fun DualFabRow(")
        assertTrue(home.contains("GLASS_OUTLINED_TINTED_BUTTON,") && home.contains("GLASS_OUTLINED_BUTTON,"))
        // ...and so do the chat's scroll buttons.
        assertTrue(ProductionSources.read("ui/chat/ChatGlass.kt").contains(".chatGlass(backdrop, CircleShape, GLASS_OUTLINED_BUTTON)"))
    }
}
