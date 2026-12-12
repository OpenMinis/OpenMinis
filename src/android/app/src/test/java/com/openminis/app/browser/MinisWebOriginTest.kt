package com.openminis.app.browser

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261122-ANDROID-FETCH] minis:// pages load from a synthetic https origin
 * (https://<host>.minis.localhost) so fetch()/XHR work; everything the agent
 * sees is mapped back to minis://.
 */
class MinisWebOriginTest {

    @Test fun `minis url maps to its host origin and back`() {
        val m = "minis://workspace/game/index.html?v=3#top"
        val w = MinisWebOrigin.toWeb(m)
        assertEquals("https://workspace.minis.localhost/game/index.html?v=3#top", w)
        assertEquals(m, MinisWebOrigin.toMinis(w!!))
    }

    @Test fun `each minis host gets its own origin`() {
        assertEquals("https://shared.minis.localhost/bct/a.json", MinisWebOrigin.toWeb("minis://shared/bct/a.json"))
        assertEquals("https://attachments.minis.localhost/x.png", MinisWebOrigin.toWeb("minis://attachments/x.png"))
    }

    @Test fun `host is lowercased and an empty path becomes slash`() {
        assertEquals("https://workspace.minis.localhost/", MinisWebOrigin.toWeb("MINIS://Workspace"))
        assertEquals("https://workspace.minis.localhost/?a=1", MinisWebOrigin.toWeb("minis://workspace?a=1"))
        assertEquals("minis://workspace/", MinisWebOrigin.toMinis("https://workspace.minis.localhost"))
    }

    @Test fun `percent encoding in the path is kept as is`() {
        val m = "minis://workspace/%E4%B8%AD%20a.html"
        assertEquals("https://workspace.minis.localhost/%E4%B8%AD%20a.html", MinisWebOrigin.toWeb(m))
        assertEquals(m, MinisWebOrigin.toMinis(MinisWebOrigin.toWeb(m)!!))
    }

    @Test fun `hosts that cannot be a dns label keep minis scheme`() {
        assertNull(MinisWebOrigin.toWeb("minis:///var/minis/workspace/a.html"))
        assertNull(MinisWebOrigin.toWeb("minis://bad_host/a.html"))
        assertNull(MinisWebOrigin.toWeb("minis://-x/a.html"))
        assertNull(MinisWebOrigin.toWeb("https://example.com/"))
    }

    @Test fun `only the synthetic domain maps back`() {
        assertNull(MinisWebOrigin.toMinis("https://example.com/a"))
        assertNull(MinisWebOrigin.toMinis("https://workspace.minis.localhost.evil.com/a"))
        assertNull(MinisWebOrigin.toMinis("https://a.b.minis.localhost/a"))
        assertNull(MinisWebOrigin.toMinis("https://evilminis.localhost/a"))
    }

    @Test fun `any host on the domain is intercepted even if it does not map`() {
        assertTrue(MinisWebOrigin.isWebHost("workspace.minis.localhost"))
        assertTrue(MinisWebOrigin.isWebHost("a.b.minis.localhost"))
        assertTrue(MinisWebOrigin.isWebHost("MINIS.LOCALHOST"))
        assertFalse(MinisWebOrigin.isWebHost("evilminis.localhost"))
        assertFalse(MinisWebOrigin.isWebHost("example.com"))
        assertFalse(MinisWebOrigin.isWebHost(null))
    }

    @Test fun `display maps synthetic urls and leaves others`() {
        assertEquals("minis://workspace/a.html", MinisWebOrigin.display("https://workspace.minis.localhost/a.html"))
        assertEquals("https://example.com/", MinisWebOrigin.display("https://example.com/"))
        assertNull(MinisWebOrigin.display(null))
    }

    @Test fun `display text rewrites every synthetic origin in free text`() {
        val t = "Navigated to https://workspace.minis.localhost/i.html\n[URL Changed] about:blank -> https://Shared.minis.localhost/x"
        assertEquals("Navigated to minis://workspace/i.html\n[URL Changed] about:blank -> minis://shared/x", MinisWebOrigin.displayText(t))
        assertEquals("plain https://example.com text", MinisWebOrigin.displayText("plain https://example.com text"))
        val evil = "see https://workspace.minis.localhost.evil.com/x"
        assertEquals(evil, MinisWebOrigin.displayText(evil))
        assertEquals("minis://workspace/?q=1", MinisWebOrigin.toMinis("https://workspace.minis.localhost?q=1"))
    }

    @Test fun `cors is granted only to another synthetic origin`() {
        assertEquals("https://workspace.minis.localhost", MinisWebOrigin.corsOrigin("https://workspace.minis.localhost"))
        assertNull(MinisWebOrigin.corsOrigin("https://evil.com"))
        assertNull(MinisWebOrigin.corsOrigin("null"))
        assertNull(MinisWebOrigin.corsOrigin(null))
        assertNull(MinisWebOrigin.corsOrigin("https://workspace.minis.localhost/path"))
    }

    @Test fun `decoded paths that climb out are refused`() {
        assertTrue(MinisWebOrigin.isSafePath("/game/models/cube.glb"))
        assertTrue(MinisWebOrigin.isSafePath("/a..b/c..txt"))
        assertFalse(MinisWebOrigin.isSafePath("/a/../../../data/x"))
        assertFalse(MinisWebOrigin.isSafePath("/.."))
        assertFalse(MinisWebOrigin.isSafePath("/a\\..\\b"))
        assertFalse(MinisWebOrigin.isSafePath("/a\u0000b"))
    }

    @Test fun `shim rewrites absolute minis urls to the same origin form`() {
        val s = MinisWebOrigin.FETCH_SHIM
        assertTrue(s.contains("'.minis.localhost'"))
        assertTrue(s.contains("window.fetch = function"))
        assertTrue(s.contains("XMLHttpRequest.prototype.open = function"))
        assertEquals(setOf("https://*.minis.localhost"), MinisWebOrigin.SHIM_ORIGIN_RULES)
    }

    @Test fun `manager is wired to the synthetic origin`() {
        val src = ProductionSources.read("browser/BrowserUseManager.kt")
        val intercept = src.substringAfter("override fun shouldInterceptRequest(").substringBefore("private var mainFrameIsMinisWeb")
        assertTrue(intercept.contains("MinisWebOrigin.isWebHost(url.host)"))
        assertTrue(intercept.contains("return interceptMinisWebRequest(request, url)"))
        val web = src.substringAfter("private fun interceptMinisWebRequest(").substringBefore("private fun interceptMinisURL(")
        // A website's page or iframe is refused; only GET/HEAD; never null.
        assertTrue(web.contains("plain(403, \"Forbidden\")"))
        assertTrue(web.contains("plain(405, \"Method Not Allowed\")"))
        assertTrue(web.contains("?: plain(500, \"Internal Error\")"))
        val resolve = src.substringAfter("private fun resolveMinisFile(").substringBefore("private fun ensureMetaViewport")
        assertTrue(resolve.contains("MinisWebOrigin.isSafePath(path)"))
        val nav = src.substringAfter("private suspend fun navigate(").substringBefore("private suspend fun navigationMetadata")
        assertTrue(nav.contains("MinisWebOrigin.toWeb(normalized) ?: normalized"))
        assertTrue(src.contains("webView.loadUrl(MinisWebOrigin.toWeb(normalized) ?: normalized)"))
        // Page-initiated minis:// navigations load instead of being dropped.
        val override = src.substringAfter("override fun shouldOverrideUrlLoading(").substringBefore("BrowserExternalSchemeHandler")
        assertTrue(override.contains("MinisWebOrigin.toWeb(urlStr ?: \"\")"))
        // Results and the address bar show minis://.
        assertTrue(src.contains("MinisWebOrigin.displayText(result.text)"))
        assertTrue(src.contains("val shownUrl = MinisWebOrigin.display(url)"))
    }
}
