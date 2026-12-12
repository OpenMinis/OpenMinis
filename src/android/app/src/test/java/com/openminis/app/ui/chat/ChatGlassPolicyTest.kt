package com.openminis.app.ui.chat

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.openminis.app.ui.components.glassMenuTintAlpha
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** [UI-261102-08] The setting's rules: levels, what a device can draw, what wins. */
class ChatGlassPolicyTest {
    private val levels = listOf(GlassLevel.SUBTLE, GlassLevel.STANDARD, GlassLevel.STRONG)
    private val quiet = GlassReduceSignals()
    private val loud = GlassReduceSignals(contrast = 0.5f)

    @Test fun `standard is exactly the glass the app had before the setting`() {
        for (dark in listOf(false, true)) {
            val p = glassParams(GlassLevel.STANDARD, dark)
            assertEquals(GLASS_BUTTON, p.control)
            assertEquals(GLASS_COMPOSER, p.composer)
            assertEquals(GLASS_BAR, p.bar)
            assertEquals(if (dark) GLASS_DARK else GLASS_LIGHT, p.look)
            assertEquals(0f, p.textTintFloor, 0f)
            assertEquals(CHAT_BACKDROP_BANDS, p.bands)
            assertEquals(0.82f, p.scrimMaxAlpha, 0f)
            assertEquals(SCRIM_END_ALPHA, p.scrimEndAlpha, 0f)
            assertEquals(glassMenuTintAlpha(dark), p.menuTintAlpha, 0f)
        }
    }

    @Test fun `the constants behind standard keep their values`() {
        // [FIX-261114-29] Blurs sized against the text's line pitch, tints one step denser.
        assertEquals(GlassStyle(12.dp, 12.dp, 24.dp), GLASS_BUTTON)
        assertEquals(GlassStyle(20.dp, 12.dp, 16.dp, surface = GlassSurface.COMPOSER, lightOutline = true), GLASS_COMPOSER)
        assertEquals(GlassStyle(18.dp, 6.dp, 8.dp, surface = GlassSurface.BAR), GLASS_BAR)
        assertEquals(GlassLook(1.4f, 0.64f, 0.5f, 0.1f), GLASS_LIGHT)
        assertEquals(GlassLook(1.25f, 0.62f, 0.28f, 0.2f), GLASS_DARK)
    }

    @Test fun `each level bends more and is tinted less than the one below it`() {
        for (dark in listOf(false, true)) {
            levels.map { glassParams(it, dark) }.zipWithNext().forEach { (lo, hi) ->
                assertTrue(lo.control.refractionAmount < hi.control.refractionAmount)
                assertTrue(lo.composer.refractionAmount < hi.composer.refractionAmount)
                assertTrue(lo.bar.refractionAmount < hi.bar.refractionAmount)
                assertTrue(lo.look.tintAlpha > hi.look.tintAlpha)
                assertTrue(lo.look.saturation < hi.look.saturation)
                assertTrue(lo.look.rimLight < hi.look.rimLight)
                assertTrue(lo.look.shadowAlpha < hi.look.shadowAlpha)
            }
        }
    }

    @Test fun `strong keeps the composer as readable as the tested glass`() {
        for (dark in listOf(false, true)) {
            val strong = glassParams(GlassLevel.STRONG, dark)
            assertEquals(GLASS_COMPOSER.blur, strong.composer.blur)
            assertTrue(strong.tintAlpha(GlassSurface.COMPOSER) >= 0.44f)
            assertTrue(strong.tintAlpha(GlassSurface.BAR) >= 0.44f)
            assertTrue(strong.tintAlpha(GlassSurface.CONTROL) < strong.tintAlpha(GlassSurface.COMPOSER))
            assertEquals(glassMenuTintAlpha(dark), strong.menuTintAlpha, 0f)
        }
    }

    /**
     * [UI-261106-03] The composer is denser frost than the controls and the bar,
     * like iOS's `.glassEffect(.regular)`: reply text under it stays in the
     * background and the solid + and / buttons sit on a surface, not on the text.
     * Thicker levels are denser; the glass-off level stays opaque.
     */
    @Test fun `the composer is denser than the other glass, more so at thicker levels`() {
        for (dark in listOf(false, true)) {
            val tints = levels.map { glassParams(it, dark).tintAlpha(GlassSurface.COMPOSER) }
            assertTrue(tints.all { it >= 0.6f && it < 1f })
            assertTrue(tints.zipWithNext().all { (lo, hi) -> lo > hi })
            for (l in levels) {
                val p = glassParams(l, dark)
                assertTrue(p.tintAlpha(GlassSurface.COMPOSER) > p.tintAlpha(GlassSurface.BAR))
            }
            assertEquals(1f, glassParams(GlassLevel.OFF, dark).tintAlpha(GlassSurface.COMPOSER), 0f)
        }
        assertEquals(0.80f, glassParams(GlassLevel.STANDARD, false).tintAlpha(GlassSurface.COMPOSER), 0f)
    }

    /**
     * [UI-261113-09] A floating window's icon rests on the message text: at the
     * controls' tint (0.48) the avatar and text under it bled through. It is the
     * densest glass on the page, behind the composer's blur, at every level.
     */
    @Test fun `a floating icon is denser frost than the composer`() {
        for (dark in listOf(false, true)) {
            for (l in levels) {
                val p = glassParams(l, dark)
                assertTrue(p.tintAlpha(GlassSurface.FLOATING) > p.tintAlpha(GlassSurface.COMPOSER))
                assertTrue(p.tintAlpha(GlassSurface.FLOATING) < 1f)
                val style = p.style(GLASS_FLOATING_ICON)
                assertEquals(p.composer.blur, style.blur)
                assertEquals(p.control.refractionAmount, style.refractionAmount)
            }
            assertEquals(1f, glassParams(GlassLevel.OFF, dark).tintAlpha(GlassSurface.FLOATING), 0f)
        }
        assertEquals(0.90f, glassParams(GlassLevel.STANDARD, false).tintAlpha(GlassSurface.FLOATING), 1e-6f)
        assertTrue(
            com.openminis.app.ProductionSources.read("ui/floating/FloatingIconLayer.kt")
                .contains(".chatGlass(backdrop, CircleShape, GLASS_FLOATING_ICON)"),
        )
    }

    @Test fun `a small button's bend stays on its own side`() {
        assertTrue(glassParams(GlassLevel.STRONG, false).control.refractionAmount <= 30.dp)
    }

    @Test fun `off has nothing left to draw`() {
        val off = glassParams(GlassLevel.OFF, true)
        assertEquals(0.dp, off.control.refractionAmount)
        assertEquals(0.dp, off.composer.blur)
        assertTrue(off.bands.isEmpty())
    }

    // [UI-261103-01] It was the 0.97 to 0.2 gradient: the messages under the
    // bar's lower half showed through it, with no blur.
    @Test fun `off's top bar is opaque down to its edge`() {
        for (dark in listOf(false, true)) {
            val off = glassParams(GlassLevel.OFF, dark)
            assertEquals(1f, off.scrimMaxAlpha, 0f)
            assertEquals(1f, off.scrimEndAlpha, 0f)
            val stops = chatTopBarScrimStops(100f, 0f, Color.White, off.scrimMaxAlpha, off.scrimEndAlpha)
            stops.forEach { (_, c) -> assertEquals(1f, c.alpha, 0f) }
        }
    }

    @Test fun `a surface keeps its hue tint at every level`() {
        levels.forEach { assertTrue(glassParams(it, false).style(GLASS_TINTED_BUTTON).hueTint) }
    }

    @Test fun `subtle's bands still run heavy to light`() {
        val (light, heavy) = GLASS_SUBTLE_BANDS
        assertTrue(heavy.radius > light.radius)
        assertTrue(heavy.clearAt < light.clearAt)
        assertTrue(GLASS_SUBTLE_BANDS.size < CHAT_BACKDROP_BANDS.size)
    }

    @Test fun `a token that is not known reads as the default`() {
        assertEquals(GlassLevel.STANDARD, GlassLevel.of(null))
        assertEquals(GlassLevel.STANDARD, GlassLevel.of("ultra"))
        GlassLevel.entries.forEach { assertEquals(it, GlassLevel.of(it.token)) }
    }

    @Test fun `what a device can draw follows its API level and its shaders`() {
        val yes = { true }
        val no = { false }
        assertEquals(GlassTier.SOLID, glassCapability(26, yes, yes))
        assertEquals(GlassTier.SOLID, glassCapability(30, yes, yes))
        assertEquals(GlassTier.BLUR, glassCapability(31, yes, yes))
        assertEquals(GlassTier.BLUR, glassCapability(32, yes, yes))
        assertEquals(GlassTier.REFRACTION, glassCapability(33, yes, yes))
        assertEquals(GlassTier.REFRACTION, glassCapability(36, yes, yes))
        assertEquals(GlassTier.BLUR, glassCapability(33, no, yes))
        assertEquals(GlassTier.BLUR, glassCapability(33, yes, no))
    }

    @Test fun `below API 33 no shader is compiled`() {
        val compile = { fail("compiled a shader"); true }
        glassCapability(32, compile, compile)
        glassCapability(26, compile, compile)
    }

    @Test fun `any one system signal is enough, and not knowing is not asking`() {
        assertFalse(quiet.reduces)
        assertFalse(GlassReduceSignals(contrast = 0f, highContrastText = false, windowBlursDisabled = false).reduces)
        assertFalse(GlassReduceSignals(contrast = -0.5f).reduces)
        assertTrue(GlassReduceSignals(contrast = 0.5f).reduces)
        assertTrue(GlassReduceSignals(highContrastText = true).reduces)
        assertTrue(GlassReduceSignals(windowBlursDisabled = true).reduces)
    }

    @Test fun `the user's off comes first and the system's next`() {
        val compile = { fail("compiled a shader"); GlassTier.REFRACTION }
        assertEquals(GlassPolicy(GlassLevel.OFF, GlassLimit.USER_OFF), resolveGlass(GlassLevel.OFF, loud, compile))
        assertEquals(GlassPolicy(GlassLevel.OFF, GlassLimit.USER_OFF), resolveGlass(GlassLevel.OFF, quiet, compile))
        assertEquals(GlassPolicy(GlassLevel.OFF, GlassLimit.SYSTEM), resolveGlass(GlassLevel.STRONG, loud, compile))
    }

    @Test fun `a device without blur is solid and one without a lens cannot be strong`() {
        assertEquals(GlassPolicy(GlassLevel.OFF, GlassLimit.NO_BLUR), resolveGlass(GlassLevel.STRONG, quiet) { GlassTier.SOLID })
        assertEquals(GlassPolicy(GlassLevel.STANDARD, GlassLimit.NO_LENS), resolveGlass(GlassLevel.STRONG, quiet) { GlassTier.BLUR })
        assertEquals(GlassPolicy(GlassLevel.SUBTLE, GlassLimit.NONE), resolveGlass(GlassLevel.SUBTLE, quiet) { GlassTier.BLUR })
        assertEquals(GlassPolicy(GlassLevel.STRONG, GlassLimit.NONE), resolveGlass(GlassLevel.STRONG, quiet) { GlassTier.REFRACTION })
    }

    @Test fun `the screens start solid until the setting is read`() {
        assertFalse(GlassPolicy.SOLID.glassy)
        assertTrue(GlassPolicy(GlassLevel.SUBTLE, GlassLimit.NONE).glassy)
    }

    @Test fun `each row says what stops it`() {
        assertSame(GlassOption.Available, glassOption(GlassLevel.STRONG, 33, GlassTier.REFRACTION, false))
        assertSame(GlassOption.Available, glassOption(GlassLevel.STANDARD, 31, GlassTier.BLUR, false))
        assertSame(GlassOption.RequiresAndroid13, glassOption(GlassLevel.STRONG, 31, GlassTier.BLUR, false))
        assertSame(GlassOption.RequiresAndroid13, glassOption(GlassLevel.STRONG, 32, GlassTier.BLUR, false))
        assertSame(GlassOption.Available, glassOption(GlassLevel.OFF, 31, GlassTier.BLUR, false))
        assertSame(GlassOption.Unsupported, glassOption(GlassLevel.STRONG, 33, GlassTier.BLUR, false))
        GlassLevel.entries.forEach { assertSame(GlassOption.FollowingSystem, glassOption(it, 34, GlassTier.REFRACTION, true)) }
    }

    @Test fun `the setting exists only where there is glass to choose`() {
        assertFalse(glassSettingShown(26))
        assertFalse(glassSettingShown(30))
        assertTrue(glassSettingShown(31))
        assertTrue(glassSettingShown(33))
    }

    @Test fun `no stored choice means glass on every device that has it`() {
        val stored: String? = null
        assertEquals(GlassPolicy(GlassLevel.STANDARD, GlassLimit.NONE), resolveGlass(GlassLevel.of(stored), quiet) { GlassTier.BLUR })
        assertEquals(GlassPolicy(GlassLevel.STANDARD, GlassLimit.NONE), resolveGlass(GlassLevel.of(stored), quiet) { GlassTier.REFRACTION })
        assertFalse(resolveGlass(GlassLevel.of(stored), quiet) { GlassTier.SOLID }.glassy)
    }

    @Test fun `a setting this build refuses to give counts as not asking`() {
        val refused: Boolean? = glassSignal<Boolean> { throw SecurityException("not readable") }
        assertEquals(null, refused)
        assertFalse(GlassReduceSignals(highContrastText = refused, windowBlursDisabled = refused).reduces)
    }

    @Test fun `the ticked row is what is in effect, unless the system took over`() {
        assertEquals(GlassLevel.STANDARD, glassShownLevel(GlassLevel.STRONG, GlassTier.BLUR, false))
        assertEquals(GlassLevel.OFF, glassShownLevel(GlassLevel.STANDARD, GlassTier.SOLID, false))
        assertEquals(GlassLevel.STRONG, glassShownLevel(GlassLevel.STRONG, GlassTier.REFRACTION, true))
    }

    /**
     * [FIX-261114-29] Body text is about 24dp from line to line. A blur much
     * finer than that keeps the lines as dark bars under the glass (black text
     * on a white page, scrolling). Every wide surface's blur leaves under a
     * tenth of that rhythm: exp(-2 pi^2 sigma^2 / pitch^2), sigma = 0.58 radius.
     */
    @Test fun `no wide surface's blur leaves the text's line rhythm`() {
        fun kept(radiusDp: Float): Double {
            val sigma = radiusDp * 0.57735
            return kotlin.math.exp(-2 * Math.PI * Math.PI * sigma * sigma / (24.0 * 24.0))
        }
        for (level in levels) {
            val p = glassParams(level, false)
            assertTrue("$level composer", kept(p.composer.blur.value) < 0.1)
            assertTrue("$level bar", kept(p.bar.blur.value) < 0.1)
            // The top bar's lightest band, the one that reaches the hairline.
            assertTrue("$level band", kept(p.bands.minOf { it.radius.value }) < 0.2)
        }
        // What it was: the composer's 10dp kept 30%, the bar's 3dp band 94%.
        assertTrue(kept(10f) > 0.25 && kept(3f) > 0.9)
    }

    @Test fun `each level is one step denser than it was`() {
        // Strong takes Standard's old tints, Standard takes Subtle's, Subtle is denser still.
        assertEquals(0.48f, glassParams(GlassLevel.STRONG, false).look.tintAlpha, 0f)
        assertEquals(0.64f, glassParams(GlassLevel.STANDARD, false).look.tintAlpha, 0f)
        assertEquals(0.76f, glassParams(GlassLevel.SUBTLE, false).look.tintAlpha, 0f)
        assertEquals(0.72f, glassParams(GlassLevel.STRONG, false).composerTint, 0f)
        assertEquals(0.80f, glassParams(GlassLevel.STANDARD, false).composerTint, 0f)
        assertEquals(0.88f, glassParams(GlassLevel.SUBTLE, false).composerTint, 0f)
        val max = levels.map { glassParams(it, false).scrimMaxAlpha }
        val keep = levels.map { glassParams(it, false).barBackdropKeep }
        assertTrue(max.zipWithNext().all { (lo, hi) -> lo > hi })
        assertTrue(keep.zipWithNext().all { (lo, hi) -> lo < hi })
    }
}
