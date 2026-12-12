package com.openminis.app.sandbox.offload

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/** [FEAT-261119-02] OpenMinis#582: a gesture that holds still and then moves. */
class A11yGestureTest {

    private fun invalid(block: () -> Unit): String {
        try { block() } catch (e: A11yGesture.Invalid) { return e.message.orEmpty() }
        fail("expected A11yGesture.Invalid")
        return ""
    }

    @Test fun `drag is a motionless hold, then the move, as two parts of one touch`() {
        val s = A11yGesture.drag(630f, 1010f, 300f, 400f)
        assertEquals(2, s.size)
        assertEquals(listOf(630f to 1010f), s[0].points)
        assertTrue(s[0].isHold)
        assertEquals(1500L, s[0].durationMs)
        assertEquals(listOf(630f to 1010f, 300f to 400f), s[1].points)
        assertFalse(s[1].isHold)
        assertEquals(600L, s[1].durationMs)
        // The move starts exactly where the hold was, or the platform would not continue the stroke.
        assertEquals(s[0].points.last(), s[1].points.first())
    }

    @Test fun `drag takes its own hold, move and end-hold times`() {
        val s = A11yGesture.drag(1f, 2f, 3f, 4f, holdMs = 2000, moveMs = 900, endHoldMs = 300)
        assertEquals(listOf(2000L, 900L, 300L), s.map { it.durationMs })
        assertEquals(listOf(3f to 4f), s[2].points)
        assertEquals(3200L, A11yGesture.totalMs(s))
    }

    @Test fun `drag without a hold is a plain move`() {
        val s = A11yGesture.drag(1f, 2f, 3f, 4f, holdMs = 0)
        assertEquals(1, s.size)
        assertFalse(s[0].isHold)
    }

    @Test fun `a plain path stays one stroke with the old default duration`() {
        val s = A11yGesture.path("10,20:30,40:50,60", durationMs = null)
        assertEquals(1, s.size)
        assertEquals(listOf(10f to 20f, 30f to 40f, 50f to 60f), s[0].points)
        assertEquals(300L, s[0].durationMs)
        assertEquals(800L, A11yGesture.path("10,20:30,40", durationMs = 800)[0].durationMs)
    }

    @Test fun `hold-ms puts a hold on the first point before a plain path`() {
        val s = A11yGesture.path("10,20:30,40", durationMs = 500, holdMs = 1500)
        assertEquals(2, s.size)
        assertEquals(Segment(listOf(10f to 20f), 1500), s[0])
        assertEquals(Segment(listOf(10f to 20f, 30f to 40f), 500), s[1])
    }

    @Test fun `a timed path gives every leg its own time, and a repeated point is a hold`() {
        val s = A11yGesture.path("600,1000:600,1000@1500:300,400@600:300,400@200", durationMs = null)
        assertEquals(listOf(1500L, 600L, 200L), s.map { it.durationMs })
        assertEquals(listOf(true, false, true), s.map { it.isHold })
        for (i in 1 until s.size) assertEquals(s[i - 1].points.last(), s[i].points.first())
    }

    @Test fun `a timed path refuses a missing time, a time on the first point and --duration`() {
        assertTrue(invalid { A11yGesture.path("1,1:2,2@100:3,3", null) }.contains("point 3 has no @ms"))
        assertTrue(invalid { A11yGesture.path("1,1@100:2,2@100", null) }.contains("first point"))
        assertTrue(invalid { A11yGesture.path("1,1:2,2@100", 500) }.contains("--duration does not apply"))
    }

    @Test fun `bad input is refused with a reason`() {
        assertTrue(invalid { A11yGesture.path("1,1", null) }.contains(">= 2 points"))
        assertTrue(invalid { A11yGesture.path("1,1:x,2", null) }.contains("bad point: x,2"))
        assertTrue(invalid { A11yGesture.path("1,1:2,2@abc", null) }.contains("bad time"))
        assertTrue(invalid { A11yGesture.path("1,1:2,2@0", null) }.contains("> 0 ms"))
        assertTrue(invalid { A11yGesture.path("1,1:-5,2", null) }.contains(">= 0"))
        assertTrue(invalid { A11yGesture.path("1,1:2,2", null, holdMs = -1) }.contains("--hold-ms"))
        assertTrue(invalid { A11yGesture.drag(1f, 1f, 2f, 2f, holdMs = 60_001) }.contains("at most 60000 ms"))
        assertTrue(invalid { A11yGesture.drag(1f, 1f, 2f, 2f, moveMs = 0) }.contains("> 0 ms"))
        assertTrue(
            invalid { A11yGesture.path("1,1:1,1@60000:1,1@60000:2,2@1", null) }.contains("at most 120000 ms"),
        )
    }

    @Test fun `the new options are accepted and --continue is still refused`() {
        assertNull(
            OffloadKnownOptions.rejection(
                "android-a11y-cli",
                listOf("gesture", "drag", "1", "2", "3", "4", "--hold-ms", "1500", "--end-hold-ms", "200", "--duration", "600"),
            ),
        )
        val refused = OffloadKnownOptions.rejection("android-a11y-cli", listOf("gesture", "path", "1,1:2,2", "--continue"))
        assertTrue(refused!!.output.contains("unknown option: --continue"))
    }

    @Test fun `the help names drag, the hold options and how --duration is spread`() {
        val source = File("src/main/java/com/openminis/app/sandbox/offload/AccessibilityOffloadHandler.kt").readText()
        val top = source.substringAfter("TOP_HELP = \"\"\"").substringBefore("\"\"\"")
        for (needle in listOf("gesture drag", "--hold-ms", "--end-hold-ms", "@ms", "LENGTH", "swipe | pinch | path | drag")) {
            assertTrue("TOP_HELP lacks $needle", top.contains(needle))
        }
        // The manual page is cut from TOP_HELP; keep its lines within the 80 columns the other blocks use.
        assertTrue(top.lines().all { it.length <= 80 })
    }
}

private typealias Segment = A11yGesture.Segment
