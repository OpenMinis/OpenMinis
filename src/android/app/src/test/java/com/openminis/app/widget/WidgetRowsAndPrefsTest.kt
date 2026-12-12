package com.openminis.app.widget

import com.openminis.app.widget.WidgetPrefs.QuickAction
import org.junit.Assert.assertEquals
import org.junit.Test

/** [FEAT-WIDGET-V1-ANDROID] Row layout rules and the stored button choice. */
class WidgetRowsAndPrefsTest {

    @Test
    fun `the privacy switch removes the preview`() {
        assertEquals(0, ChatsWidgetRows.previewLines("hello", hideContent = true, fontScale = 1f, heightDp = 400))
    }

    @Test
    fun `no preview text takes no line`() {
        assertEquals(0, ChatsWidgetRows.previewLines(null, hideContent = false, fontScale = 1f, heightDp = 400))
        assertEquals(0, ChatsWidgetRows.previewLines("  ", hideContent = false, fontScale = 1f, heightDp = 400))
    }

    @Test
    fun `a tall widget at normal font shows two preview lines`() {
        assertEquals(2, ChatsWidgetRows.previewLines("hello", hideContent = false, fontScale = 1f, heightDp = 400))
    }

    @Test
    fun `a short widget keeps one line so about three rows fit`() {
        assertEquals(1, ChatsWidgetRows.previewLines("hello", hideContent = false, fontScale = 1f, heightDp = 180))
    }

    @Test
    fun `large system fonts drop to one preview line`() {
        assertEquals(1, ChatsWidgetRows.previewLines("hello", hideContent = false, fontScale = 1.3f, heightDp = 400))
        assertEquals(1, ChatsWidgetRows.previewLines("hello", hideContent = false, fontScale = 1.45f, heightDp = 400))
        assertEquals(2, ChatsWidgetRows.previewLines("hello", hideContent = false, fontScale = 1.15f, heightDp = 400))
    }

    @Test
    fun `a bar label has a third of the bar less the button's own parts`() {
        // 273dp: a 3-cell widget on a Pixel 4a. (273 - 24 + 6) / 3 = 85, minus 38.
        assertEquals(47f, ChatsWidgetRows.barLabelRoomDp(273), 0.01f)
        assertEquals(84f, ChatsWidgetRows.barLabelRoomDp(384), 0.01f)
    }

    @Test
    fun `nothing stored is all three buttons`() {
        assertEquals(QuickAction.entries.toList(), WidgetPrefs.decodeActions(null))
        assertEquals(QuickAction.entries.toList(), WidgetPrefs.decodeActions(""))
    }

    @Test
    fun `a stored choice round trips in the fixed order`() {
        val stored = WidgetPrefs.encodeActions(setOf(QuickAction.CAMERA, QuickAction.NEW_CHAT))
        assertEquals("new_chat,camera", stored)
        assertEquals(listOf(QuickAction.NEW_CHAT, QuickAction.CAMERA), WidgetPrefs.decodeActions(stored))
    }

    @Test
    fun `an unreadable choice never leaves the widget without a button`() {
        assertEquals(QuickAction.entries.toList(), WidgetPrefs.decodeActions("nonsense,,"))
        assertEquals(listOf(QuickAction.VOICE), WidgetPrefs.decodeActions("voice,gone_in_a_later_build"))
    }

    @Test
    fun `the deep links are the ones the app already handles`() {
        assertEquals("minis://action/new_chat", QuickAction.NEW_CHAT.deepLink)
        assertEquals("minis://action/voice_chat", QuickAction.VOICE.deepLink)
        assertEquals("minis://action/camera_chat", QuickAction.CAMERA.deepLink)
    }
}
