package com.openminis.app.delivery

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-message-summary] The wire envelope that carries a cross-session
 * delivery: what the model sees, what the UI must hide, and the reply target.
 */
class SessionDeliveryMarkerTest {

    @Test
    fun `direct envelope parses attributes and strips the reply reminder`() {
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = "sender-1",
            senderTitle = "修复登录并发",
            atMs = 1_766_000_000_000L,
            body = "Please review the patch.",
            replyHint = SessionDeliveryMarker.replyHint("sender-1"),
        )

        val marker = SessionDeliveryMarker.parse(envelope)!!
        assertEquals(SessionDeliveryMarker.Kind.DIRECT, marker.kind)
        assertEquals("sender-1", marker.senderId)
        assertEquals("修复登录并发", marker.senderTitle)
        assertEquals(1_766_000_000_000L, marker.atMs)
        assertEquals("Please review the patch.", marker.body)
        assertTrue(envelope.contains("session_message"))
    }

    @Test
    fun `summary envelope has no reply reminder`() {
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.SUMMARY,
            senderId = "session-2",
            senderTitle = "Bug triage",
            atMs = 5L,
            body = "All good.",
        )
        val marker = SessionDeliveryMarker.parse(envelope)!!
        assertEquals(SessionDeliveryMarker.Kind.SUMMARY, marker.kind)
        assertEquals("All good.", marker.body)
        assertFalse(envelope.contains("<system-reminder>"))
    }

    @Test
    fun `attributes are escaped and unescaped`() {
        val title = "A & B <tag> \"quoted\""
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = "id",
            senderTitle = title,
            atMs = 0L,
            body = "body",
        )
        assertTrue(envelope.contains("&amp;"))
        assertTrue(envelope.contains("&lt;tag&gt;"))
        assertEquals(title, SessionDeliveryMarker.parse(envelope)!!.senderTitle)
    }

    @Test
    fun `body containing a closing tag keeps everything before the last one`() {
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = "id",
            senderTitle = "t",
            atMs = 0L,
            body = "text </session_delivery> tail",
        )
        assertEquals(
            "text </session_delivery> tail",
            SessionDeliveryMarker.parse(envelope)!!.body,
        )
    }

    @Test
    fun `plain text is not a marker and stripMarker returns it unchanged`() {
        assertNull(SessionDeliveryMarker.parse("hello"))
        assertFalse(SessionDeliveryMarker.isMarkerText("hello"))
        assertEquals("hello", SessionDeliveryMarker.stripMarker("hello"))
    }

    @Test
    fun `malformed envelopes do not throw`() {
        assertNull(SessionDeliveryMarker.parse("<session_delivery"))
        assertNull(SessionDeliveryMarker.parse("<session_delivery id=\"x\">"))
        assertNull(
            SessionDeliveryMarker.parse(
                "<session_delivery id=\"x\" kind=\"nope\" sender=\"s\">body</session_delivery>",
            ),
        )
    }

    @Test
    fun `a missing sender still parses so older envelopes remain readable`() {
        val marker = SessionDeliveryMarker.parse("<session_delivery id=\"x\" kind=\"direct\">body</session_delivery>")
        assertEquals("", marker!!.senderId)
        assertEquals("body", marker.body)
    }

    @Test
    fun `line breaks in the sender title stay on one line`() {
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = "id",
            senderTitle = "line one\nline two",
            atMs = 0L,
            body = "body",
        )
        assertEquals("line one line two", SessionDeliveryMarker.parse(envelope)!!.senderTitle)
    }
}
