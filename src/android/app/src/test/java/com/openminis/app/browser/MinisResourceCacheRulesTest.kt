package com.openminis.app.browser

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [INV-261121-BROWSER-CACHE-ANDROID] minis:// responses carry no-store headers
 * and navigate clears the resource cache for minis:// targets, the page already
 * on screen and `hard_reload`. Mirrors iOS BrowserMinisCacheTests.
 */
class MinisResourceCacheRulesTest {

    @Test fun `every minis response header is no-store`() {
        val h = MinisResourceResponse.headers
        assertEquals("no-store, no-cache, must-revalidate", h["Cache-Control"])
        assertEquals("no-cache", h["Pragma"])
        assertEquals("0", h["Expires"])
    }

    @Test fun `extra headers are kept and cache headers win`() {
        val h = MinisResourceResponse.headers(mapOf("Access-Control-Allow-Origin" to "*", "Cache-Control" to "max-age=600"))
        assertEquals("*", h["Access-Control-Allow-Origin"])
        assertEquals("no-store, no-cache, must-revalidate", h["Cache-Control"])
    }

    @Test fun `minis target clears the cache without a no-cache load`() {
        val p = BrowserNavigateCacheRule.plan("minis://workspace/a/index.html", "https://example.com/", hardReload = false)
        assertTrue(p.clearCache)
        assertFalse(p.bypassCache)
    }

    @Test fun `minis scheme is matched case-insensitively`() {
        assertTrue(BrowserNavigateCacheRule.plan("MINIS://workspace/x.html", null, false).clearCache)
    }

    @Test fun `same url clears and bypasses`() {
        val p = BrowserNavigateCacheRule.plan("https://example.com/p?q=1", "https://example.com/p?q=1", false)
        assertTrue(p.clearCache)
        assertTrue(p.bypassCache)
    }

    @Test fun `same minis url clears and bypasses`() {
        val u = "minis://shared/bct/index.html"
        assertEquals(BrowserNavigateCacheRule.Plan(clearCache = true, bypassCache = true), BrowserNavigateCacheRule.plan(u, u, false))
    }

    @Test fun `fragment only difference counts as the same page`() {
        assertTrue(BrowserNavigateCacheRule.sameDocument("https://a.com/p#x", "https://a.com/p#y"))
        assertTrue(BrowserNavigateCacheRule.plan("https://a.com/p#y", "https://a.com/p", false).bypassCache)
    }

    @Test fun `different query is a different page`() {
        assertFalse(BrowserNavigateCacheRule.sameDocument("https://a.com/p?a=1", "https://a.com/p?a=2"))
    }

    @Test fun `new http page keeps the cache`() {
        assertEquals(
            BrowserNavigateCacheRule.Plan(clearCache = false, bypassCache = false),
            BrowserNavigateCacheRule.plan("https://b.com/", "https://a.com/", false),
        )
    }

    @Test fun `no current page and http target keeps the cache`() {
        assertFalse(BrowserNavigateCacheRule.plan("https://b.com/", null, false).clearCache)
    }

    @Test fun `hard reload always clears and bypasses`() {
        assertEquals(
            BrowserNavigateCacheRule.Plan(clearCache = true, bypassCache = true),
            BrowserNavigateCacheRule.plan("https://b.com/", "https://a.com/", true),
        )
    }

    @Test fun `file modified line is ISO 8601 UTC`() {
        // 2026-11-21T15:46:41Z
        assertEquals("File modified: 2026-11-21T15:46:41Z", BrowserNavigateCacheRule.fileModifiedLine(1_795_276_001_000L))
        assertNull(BrowserNavigateCacheRule.fileModifiedLine(0L))
    }

    @Test fun `hard_reload and the no_cache alias parse`() {
        assertTrue(BrowserActionInput.parse("""{"action":"navigate","url":"minis://x/a.html","hard_reload":true}""")!!.hardReload)
        assertTrue(BrowserActionInput.parse("""{"action":"navigate","url":"minis://x/a.html","no_cache":true}""")!!.hardReload)
        assertFalse(BrowserActionInput.parse("""{"action":"navigate","url":"minis://x/a.html"}""")!!.hardReload)
    }

    @Test fun `schema declares hard_reload like iOS`() {
        val src = ProductionSources.read("tools/AgentTools.kt")
        assertTrue(src.contains("\"hard_reload\" to AgentToolParam(\"boolean\", \"For navigate: clear the browser's memory and disk cache first"))
        assertTrue(Regex("\"full_page\", \"hard_reload\"\\)").containsMatchIn(src))
    }

    @Test fun `intercept and navigate are wired to the rules`() {
        val src = ProductionSources.read("browser/BrowserUseManager.kt")
        val intercept = src.substringAfter("private fun interceptMinisURL").substringBefore("private fun resolveMinisFile")
        // Both the 404 and the 200 response carry the headers.
        assertEquals(2, Regex("MinisResourceResponse\\.headers").findAll(intercept).count())
        assertFalse(Regex("\"OK\",\\s*emptyMap\\(\\)").containsMatchIn(intercept))
        val nav = src.substringAfter("private suspend fun navigate(").substringBefore("private suspend fun navigationMetadata")
        // [FIX-261122-ANDROID-FETCH] The page on screen is compared in its minis:// form.
        assertTrue(nav.contains("BrowserNavigateCacheRule.plan(normalized, MinisWebOrigin.display(webView.url), hardReload)"))
        // Resource cache only: never cookies or web storage.
        assertTrue(nav.contains("webView.clearCache(true)"))
        assertFalse(nav.contains("CookieManager"))
        assertFalse(nav.contains("WebStorage"))
        assertTrue(nav.contains("fileModifiedLine"))
        assertTrue(src.contains("BrowserAction.NAVIGATE -> navigate(input.url, input.hardReload)"))
    }
}
