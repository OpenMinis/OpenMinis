package com.openminis.app.ui.chat

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

/** [PAR-261118-01] The first New Chat's tip about the folders (iOS EmptyChatDirectoryTimeline). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class, qualifiers = "w411dp-h891dp-420dpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class EmptyChatWorkspaceHintTest {

    @Test fun `only the first, unsaved, empty chat of a device with no chats shows the tip`() {
        assertTrue(EmptyChatHintRule.shown(isUnsavedDraft = true, messagesEmpty = true, totalSessions = 0))
        assertFalse("someone who has chats", EmptyChatHintRule.shown(true, true, 3))
        assertFalse("not counted yet: no flash", EmptyChatHintRule.shown(true, true, null))
        assertFalse("a message was sent", EmptyChatHintRule.shown(true, false, 0))
        assertFalse("an existing chat still loading", EmptyChatHintRule.shown(false, true, 0))
    }

    @Test fun `the marked folder names are semibold and the markers are gone`() {
        val text = EmptyChatHintRule.emphasized("own **workspace**, **browser** folders")
        assertEquals("own workspace, browser folders", text.text)
        assertEquals(listOf("workspace", "browser"), text.spanStyles.map { text.text.substring(it.start, it.end) })
        assertTrue(text.spanStyles.all { it.item.fontWeight == FontWeight.SemiBold })
        assertEquals("a ** b", EmptyChatHintRule.emphasized("a ** b").text)
    }

    @Test fun `every language has the three strings, markers in pairs`() {
        val dirs = File("src/main/res").listFiles()!!.filter { File(it, "strings.xml").exists() && it.name != "values-night" }
        assertTrue(dirs.size >= 25)
        for (dir in dirs) {
            val xml = File(dir, "strings.xml").readText()
            for (name in listOf("empty_chat_hint_title", "empty_chat_hint_per_chat", "empty_chat_hint_shared")) {
                val value = Regex("""<string name="$name">(.*?)</string>""").find(xml)?.groupValues?.get(1)
                assertTrue("${dir.name}/$name", value != null)
                assertEquals("${dir.name}/$name markers", 0, Regex("""\*\*""").findAll(value!!).count() % 2)
            }
        }
    }

    @Test fun `the chat page mounts it in the middle and its button opens the chat's files`() {
        val screen = File("src/main/java/com/openminis/app/ui/chat/ChatScreen.kt").readText()
        assertTrue(screen.contains("EmptyChatWorkspaceHint(\n                    sessionId = sessionId,\n                    messagesEmpty = messages.isEmpty(),"))
        assertTrue(screen.contains("onBrowse = onBrowseChatFiles,\n                    modifier = Modifier.align(Alignment.Center),"))
    }

    @Test fun `the card draws at a sensible height and a picture of it is kept`() {
        var heightPx = 0
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            MaterialTheme {
                Box(Modifier.fillMaxWidth().background(Color.White).padding(vertical = 12.dp)) {
                    WorkspaceHintCard(
                        title = "Workspace layout",
                        perChat = "Each chat gets its own **workspace**, **attachments**, **offloads**, and **browser** folders — wiped when the session ends.",
                        shared = "All chats share **shared**, **skills**, **memory**, and **mounts** — persistent across sessions.",
                        browse = "Browse Chat Files",
                        onBrowse = {},
                        modifier = Modifier.onSizeChanged { heightPx = it.height },
                    )
                }
            }
        }
        ShadowLooper.idleMainLooper()
        val root: View = activity.findViewById(android.R.id.content)
        val density = activity.resources.displayMetrics.density
        val bitmap = Bitmap.createBitmap(root.width, (heightPx + 24 * density).toInt(), Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply { drawColor(android.graphics.Color.WHITE); root.draw(this) }
        val out = File("build/par-261118-01").apply { mkdirs() }
        File(out, "workspace_hint_card.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        val heightDp = heightPx / density
        println("[PAR-261118-01] card ${heightDp} dp")
        assertTrue("a title, two short paragraphs and a button: $heightDp dp", heightDp in 110f..190f)
    }
}
