package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * [FEAT-261114-03] An image in the tool detail sheet (Read Image result,
 * browser screenshot, a sub agent's latest screenshot) opens in the app's
 * image viewer when tapped. The rules for WHAT opens are pure and tested
 * here; the wiring is pinned by source guards.
 */
class ToolDetailImageZoomTest {

    @get:Rule val tmp = TemporaryFolder()

    private fun block(id: String, tool: String, image: String? = null, args: String = "") =
        AssistantBlock(id = id, kind = "tool_use", content = "", toolName = tool, toolArgs = args, imageFilePath = image)

    @Test fun `a saved file opens as the file itself, so the viewer exports the original`() {
        val f = tmp.newFile("shot.jpg")
        val item = ToolDetailImageZoom.fileItem(f.absolutePath, caption = "chart.png")!!
        assertEquals(f, item.model)
        assertEquals("chart.png", item.caption)
    }

    @Test fun `a missing, empty or null path opens nothing`() {
        assertNull(ToolDetailImageZoom.fileItem(null))
        assertNull(ToolDetailImageZoom.fileItem(""))
        assertNull(ToolDetailImageZoom.fileItem(File(tmp.root, "gone.jpg").absolutePath))
        assertNull(ToolDetailImageZoom.fileItem(tmp.root.absolutePath))
    }

    @Test fun `the caption of a read_image call is the file name the model asked for`() {
        assertEquals("chart.png", ToolDetailImageZoom.readImageCaption("""{"tool_title":"x","path":"/var/minis/attachments/chart.png"}"""))
        assertEquals("a b.jpg", ToolDetailImageZoom.readImageCaption("""{"path":"minis://attachments/a b.jpg"}"""))
        assertNull(ToolDetailImageZoom.readImageCaption("""{"tool_title":"x"}"""))
        assertNull(ToolDetailImageZoom.readImageCaption(""))
        assertNull(ToolDetailImageZoom.readImageCaption("not json"))
    }

    @Test fun `a browser block shows its own screenshot, else the nearest earlier one`() {
        val a = tmp.newFile("a.jpg").absolutePath
        val b = tmp.newFile("b.jpg").absolutePath
        val blocks = listOf(
            block("1", "browser_use", a),
            block("2", "read_image", b),
            block("3", "browser_use"),
            block("4", "browser_use", File(tmp.root, "gone.jpg").absolutePath),
        )
        assertEquals(a, ToolDetailImageZoom.browserScreenshotPath(blocks[0], blocks))
        assertEquals("another tool's image is skipped", a, ToolDetailImageZoom.browserScreenshotPath(blocks[2], blocks))
        assertEquals("its own file is gone", a, ToolDetailImageZoom.browserScreenshotPath(blocks[3], blocks))
        assertNull(ToolDetailImageZoom.browserScreenshotPath(block("9", "browser_use"), listOf(block("9", "browser_use"))))
    }

    @Test fun `all three images in the sheet are wired to the shared viewer`() {
        val detail = ProductionSources.read("ui/chat/ChatToolDetailUI.kt")
        assertTrue("the existing viewer, not a new one", detail.contains("com.openminis.app.ui.components.ImageGalleryViewer("))
        assertEquals("browser screenshot + read_image", 2, Regex("""\.clickable\(onClickLabel = zoomLabel\) \{ zoom\.open\(""").findAll(detail).count())
        val helper = ProductionSources.read("ui/chat/HelperUi.kt")
        assertTrue("sub agent's latest screenshot", helper.contains(".clickable(onClickLabel = zoomLabel) { zoom.open("))
    }
}
