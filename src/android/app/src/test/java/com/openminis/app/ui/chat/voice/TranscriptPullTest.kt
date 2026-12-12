package com.openminis.app.ui.chat.voice

import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Test

/** [PAR-261101-14] The transcript scrolls first; a pull past an end acts on release. */
class TranscriptPullTest {

    private val pull = TranscriptPull(collapsePx = 60f)

    @Test fun aDragTheTextAbsorbsDoesNothing() {
        assertEquals(0f, pull.onScroll(consumedY = -30f, availableY = 0f), 0f)
        assertEquals(TranscriptPull.Release.None, pull.release())
    }

    @Test fun pastTheTopCollapsesOnlyAtTheThreshold() {
        pull.onScroll(0f, 59f)
        assertEquals(TranscriptPull.Release.None, pull.release())
        pull.onScroll(0f, 40f)
        pull.onScroll(0f, 20f)
        assertEquals(TranscriptPull.Release.Collapse, pull.release())
    }

    @Test fun pastTheEndReportsDistanceAndReleasesAsSend() {
        assertEquals(50f, pull.onScroll(0f, -50f), 0f)
        assertEquals(80f, pull.onScroll(0f, -30f), 0f)
        assertEquals(TranscriptPull.Release.Send, pull.release())
    }

    @Test fun textMovingAgainStartsTheCountAgain() {
        pull.onScroll(0f, 70f)
        pull.onScroll(-10f, 0f)
        assertEquals(TranscriptPull.Release.None, pull.release())
    }

    @Test fun reversingABackOverTheStartEndsTheSendPull() {
        pull.onScroll(0f, -40f)
        assertEquals(0f, pull.onScroll(0f, 40f), 0f)
        assertEquals(TranscriptPull.Release.None, pull.release())
    }

    @Test fun releaseStartsFromZero() {
        pull.onScroll(0f, -40f)
        pull.release()
        assertEquals(TranscriptPull.Release.None, pull.release())
    }

    @Test fun theToolPreviewYieldsOnlyWhileEditingWithoutRoom() {
        // A cover screen with the keyboard up leaves about 300 dp.
        assertEquals(true, VoiceTranscriptSizing.toolPreviewYields(true, 130.dp, 300.dp))
        assertEquals(false, VoiceTranscriptSizing.toolPreviewYields(false, 130.dp, 300.dp))
        assertEquals(false, VoiceTranscriptSizing.toolPreviewYields(true, 130.dp, 500.dp))
    }
}
