package com.openminis.app.terminal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FEAT-261111-08] minis-open session ownership and the --float marker. */
class MinisOpenRoutingTest {
    private fun req(url: String, float: Boolean, at: Long = 0L) = MinisOpenRouting.Request(url, "A", float, at)

    @Test fun ownerlessOrOnScreenPresents() {
        assertEquals(MinisOpenRouting.Route.PRESENT, MinisOpenRouting.route(null, "B"))
        assertEquals(MinisOpenRouting.Route.PRESENT, MinisOpenRouting.route("A", "A"))
        assertEquals(MinisOpenRouting.Route.DEFER_TO_OWNER, MinisOpenRouting.route("A", "B"))
        assertEquals(MinisOpenRouting.Route.DEFER_TO_OWNER, MinisOpenRouting.route("A", null))
    }

    @Test fun plainReplacesPlainFloatsCappedAtThree() {
        var q = emptyList<MinisOpenRouting.Request>()
        q = MinisOpenRouting.enqueue(req("p1", false), q)
        q = MinisOpenRouting.enqueue(req("p2", false), q)
        assertEquals(listOf("p2"), q.map { it.url })
        for (i in 1..4) q = MinisOpenRouting.enqueue(req("f$i", true), q)
        assertEquals(listOf("p2", "f2", "f3", "f4"), q.map { it.url })
    }

    @Test fun oldPlainExpiresFloatsDoNot() {
        val q = listOf(req("p", false, 0L), req("f", true, 0L))
        val later = MinisOpenRouting.DEFERRED_LIFETIME_MS + 1
        assertEquals(listOf("f"), MinisOpenRouting.live(q, later).map { it.url })
        assertEquals(2, MinisOpenRouting.live(q, 1000L).size)
    }

    @Test fun markerKeepsFloatFlagAndStripsBoth() {
        val esc = "\u001B"
        val bel = "\u0007"
        val text = "a${esc}]1337;MinisOpenURL=https://x.test/1${bel}b${esc}]1337;MinisOpenFloat=minis://attachments/v.mp4${bel}c"
        val (cleaned, captures) = MinisUrlMarker.extractCaptures(text)
        assertEquals("abc", cleaned)
        assertEquals(
            listOf(MinisUrlMarker.Capture("https://x.test/1", false), MinisUrlMarker.Capture("minis://attachments/v.mp4", true)),
            captures,
        )
        assertEquals(listOf("https://x.test/1", "minis://attachments/v.mp4"), MinisUrlMarker.extract(text).second)
        assertEquals("abc", MinisUrlMarker.stripMarkers(text))
        assertEquals("minis://attachments/v.mp4", MinisUrlMarker.extractUrl("${esc}]1337;MinisOpenFloat=minis://attachments/v.mp4$bel"))
    }

    @Test fun plainMarkerBytesUnchanged() {
        val (cleaned, captures) = MinisUrlMarker.extractCaptures("no marker here")
        assertEquals("no marker here", cleaned)
        assertTrue(captures.isEmpty())
    }
}
