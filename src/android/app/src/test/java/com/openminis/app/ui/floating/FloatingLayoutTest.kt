package com.openminis.app.ui.floating

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FEAT-261111-08] Icon placement rules (port of iOS FloatingWindowLayoutTests' final cases). */
class FloatingLayoutTest {
    private val w = 400f
    private val h = 700f
    private val size = FloatingLayout.ICON_SIZE
    private val gap = FloatingLayout.GAP

    private fun frame(edge: FloatingEdge = FloatingEdge.LEADING, f: Float = 1f, avoid: FloatingAvoidance = FloatingAvoidance()) =
        FloatingLayout.iconFrame(edge, f, w, h, avoid)

    @Test fun docksLeftByDefault() {
        assertEquals(FloatingEdge.LEADING, FloatingLayout.minimizedEdge(null, w, h, FloatingAvoidance()))
        assertEquals(FloatingLayout.MARGIN, frame().left, 0.01f)
    }

    @Test fun trailingIconSitsAtRightMargin() {
        assertEquals(w - FloatingLayout.MARGIN, frame(FloatingEdge.TRAILING).right, 0.01f)
    }

    @Test fun lowestSpotIsSixAboveComposer() {
        val composer = 120f
        val f = frame(avoid = FloatingAvoidance(bottomObstruction = composer))
        assertEquals(h - composer - gap, f.bottom, 0.01f)
    }

    @Test fun lowestSpotWithoutComposerIsSixAboveTheBottom() {
        assertEquals(h - gap, frame().bottom, 0.01f)
    }

    @Test fun toolStatusBarAcrossTheColumnLiftsTheIcon() {
        // The tool status bar sits on the composer and spans the column (12dp insets).
        val composer = 100f
        val bar = FRect(12f, h - composer - 60f, w - 12f, h - composer)
        val f = frame(avoid = FloatingAvoidance(bottomObstruction = composer, obstacles = listOf(bar)))
        assertEquals(bar.top - gap, f.bottom, 0.01f)
    }

    @Test fun rightButtonDoesNotPushLeftIcon() {
        val composer = 100f
        val scrollButton = FRect(w - 52f, h - composer - 60f, w - 16f, h - composer - 24f)
        val avoid = FloatingAvoidance(bottomObstruction = composer, obstacles = listOf(scrollButton))
        val left = frame(FloatingEdge.LEADING, avoid = avoid)
        assertEquals(h - composer - gap, left.bottom, 0.01f)
        val right = frame(FloatingEdge.TRAILING, avoid = avoid)
        assertEquals(scrollButton.top - gap, right.bottom, 0.01f)
    }

    @Test fun fullWidthObstacleIsAvoidedOnBothSides() {
        val band = FRect(0f, 600f, w, 640f)
        val avoid = FloatingAvoidance(obstacles = listOf(band))
        for (edge in FloatingEdge.values()) {
            val f = frame(edge, avoid = avoid)
            assertFalse(f.intersects(band.inflate(gap)))
        }
    }

    @Test fun iconMovesToTheNearerFreeSide() {
        val block = FRect(0f, 300f, 100f, 360f)
        // Asked to sit right on the block, slightly above its middle: goes up.
        val usable = FloatingLayout.usableRect(w, h, FloatingAvoidance())
        val travel = usable.height - size
        val f = (300f - usable.top) / travel
        val placed = frame(f = f, avoid = FloatingAvoidance(obstacles = listOf(block)))
        assertEquals(block.top - gap, placed.bottom, 0.01f)
    }

    @Test fun verticalHingeDoesNotMoveEdgeIcons() {
        val hinge = FRect(w / 2 - 10f, 0f, w / 2 + 10f, h)
        val folds = FloatingLayout.foldsToAvoid(listOf(hinge to true))
        assertTrue(folds.isEmpty())
        assertEquals(frame(), frame(avoid = FloatingAvoidance(folds = folds)))
    }

    @Test fun horizontalHingeIsAvoided() {
        val hinge = FRect(0f, 640f, w, 660f)
        val folds = FloatingLayout.foldsToAvoid(listOf(hinge to false))
        val f = frame(avoid = FloatingAvoidance(folds = folds))
        assertFalse(f.intersects(hinge.inflate(gap)))
        assertEquals(hinge.top - gap, f.bottom, 0.01f)
    }

    @Test fun iconsStackUpwardWithoutOverlap() {
        val icons = List(3) { FloatingIconPlacement(FloatingEdge.LEADING, 1f) }
        val frames = FloatingLayout.iconFrames(icons, w, h, FloatingAvoidance(bottomObstruction = 100f))
        assertEquals(h - 100f - gap, frames[0].bottom, 0.01f)
        assertEquals(frames[0].top - gap, frames[1].bottom, 0.01f)
        assertEquals(frames[1].top - gap, frames[2].bottom, 0.01f)
        for (i in frames.indices) for (j in frames.indices) if (i != j) assertFalse(frames[i].intersects(frames[j]))
    }

    @Test fun userPlacedHeightIsKept() {
        // A fraction the user dropped at, placed first, keeps its spot; a default one stacks around it.
        val dropped = FloatingIconPlacement(FloatingEdge.LEADING, 0.3f)
        val frames = FloatingLayout.iconFrames(listOf(dropped, FloatingIconPlacement(FloatingEdge.LEADING, 1f)), w, h, FloatingAvoidance())
        assertEquals(frame(f = 0.3f), frames[0])
        assertEquals(h - gap, frames[1].bottom, 0.01f)
    }

    @Test fun columnResizeKeepsRelativeHeight() {
        val f = FloatingLayout.yFraction(350f, w, h, FloatingAvoidance())
        val small = FloatingLayout.iconFrame(FloatingEdge.LEADING, f, 300f, 400f, FloatingAvoidance())
        val usable = FloatingLayout.usableRect(300f, 400f, FloatingAvoidance())
        assertEquals(usable.top + (usable.height - size) * f, small.top, 0.01f)
        assertTrue(small.bottom <= 400f)
    }

    @Test fun dropSnapsToNearerSide() {
        assertEquals(FloatingEdge.LEADING, FloatingLayout.dragEdge(150f, w, h, FloatingAvoidance()))
        assertEquals(FloatingEdge.TRAILING, FloatingLayout.dragEdge(260f, w, h, FloatingAvoidance()))
    }

    @Test fun blockedSideGivesWay() {
        val leftWall = FRect(0f, 0f, 80f, h)
        assertEquals(FloatingEdge.TRAILING, FloatingLayout.minimizedEdge(null, w, h, FloatingAvoidance(obstacles = listOf(leftWall))))
        assertNull(FloatingLayout.freeY(FloatingEdge.LEADING, w, h, FloatingAvoidance(obstacles = listOf(leftWall)), null))
        assertNotNull(FloatingLayout.freeY(FloatingEdge.TRAILING, w, h, FloatingAvoidance(obstacles = listOf(leftWall)), null))
    }

    @Test fun shortLayerIgnoresComposer() {
        // Keyboard up on a small window: no room above the composer, the icon still has a place.
        val usable = FloatingLayout.usableRect(w, 200f, FloatingAvoidance(bottomObstruction = 150f))
        assertTrue(usable.height >= FloatingLayout.MIN_USABLE_HEIGHT)
    }

    @Test fun keyboardShrinksTheLayerAndLiftsTheIcon() {
        val composer = 100f
        val withoutKeyboard = FloatingLayout.iconFrame(FloatingEdge.LEADING, 1f, w, h, FloatingAvoidance(composer))
        val withKeyboard = FloatingLayout.iconFrame(FloatingEdge.LEADING, 1f, w, h - 300f, FloatingAvoidance(composer))
        assertEquals(withoutKeyboard.top - 300f, withKeyboard.top, 0.01f)
    }

    @Test fun pullRules() {
        assertEquals(FloatingPullRules.Outcome.STAY, FloatingPullRules.outcome(50f, 120f, 800f, true))
        assertEquals(FloatingPullRules.Outcome.DISMISS, FloatingPullRules.outcome(150f, 120f, 800f, true))
        assertEquals(FloatingPullRules.Outcome.FLOAT, FloatingPullRules.outcome(260f, 120f, 800f, true))
        assertEquals(FloatingPullRules.Outcome.DISMISS, FloatingPullRules.outcome(260f, 120f, 800f, false))
    }
}
