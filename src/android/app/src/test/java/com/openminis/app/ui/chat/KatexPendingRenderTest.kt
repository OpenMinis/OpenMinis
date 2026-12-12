package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261115-10] An offscreen KaTeX render is answered by its own request
 * only. The page reports a formula's size two animation frames after it was
 * asked; a render whose caller had been cancelled by then used to hand that
 * size to the next formula.
 */
class KatexPendingRenderTest {

    @Test
    fun `an answer to an earlier request does not complete the one being waited for`() {
        val second = KatexWebViewPool.PendingRender(2)
        assertFalse(second.accept(1, 300, 40, ""))
        assertFalse("still waiting", second.answer.isCompleted)
        assertTrue(second.accept(2, 120, 20, ""))
        assertEquals(Triple(120, 20, ""), second.answer.getCompleted())
    }

    @Test
    fun `the pool asks with an id, clears its slot on cancellation, and the page answers with that id`() {
        val pool = ProductionSources.read("ui/chat/KatexWebViewPool.kt")
        assertTrue(pool.contains("\"\${request.id}\" +"))
        assertTrue(pool.contains("pending?.accept(id, w, h, err)"))
        assertTrue(pool.contains("if (pending === request) pending = null"))
        assertTrue(pool.contains("fun onRenderedFor(requestId: Int, width: Int, height: Int, error: String)"))

        val html = listOf(File("src/main/assets/katex/katex-render.html"), File("app/src/main/assets/katex/katex-render.html"))
            .first { it.isFile }.readText()
        assertTrue(html.contains("function renderMath(latex, displayMode, fontSize, isDark, requestId) {"))
        assertTrue(html.contains("AndroidBridge.onRenderedFor(requestId, width, height, error);"))
        assertTrue("a replaced formula's size is not reported", html.contains("if (tracked && seq !== renderSeq) return;"))
        // KaTeXView still calls with four arguments and is answered as before.
        assertTrue(html.contains("AndroidBridge.onRendered(width, height, error);"))
        val view = ProductionSources.read("ui/markdown/KaTeXView.kt")
        assertTrue(view.contains("fun onRendered(width: Int, height: Int, error: String)"))
    }
}
