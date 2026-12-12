package com.openminis.app.browser

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * [INV-261121-BROWSER-CACHE-ANDROID] Cache rules for `minis://` pages, ported
 * from iOS `MinisResourceCacheRules` (FIX-261121-BROWSER-CACHE).
 *
 * The files behind minis:// change under the page all the time: the agent
 * rewrites index.html, its CSS and its JS, then navigates to the same URL to
 * look at the result. The intercepted responses used to carry no cache headers
 * at all, and Chromium kept the old `<link>` CSS and `<script src>` JS in its
 * renderer memory cache, which every WebView of the app shares. Measured on a
 * Pixel 4a: over six rounds of "rewrite every file, navigate to the same URL",
 * the main HTML was new each time while the CSS and JS stayed at the very
 * first version - on the reused tab AND on a freshly opened one - and ES
 * modules froze at the third version. Plain http (python http.server) did not
 * reproduce.
 */
internal object MinisResourceResponse {
    /** Headers on every minis:// response, success or error. */
    val headers: Map<String, String> = linkedMapOf(
        "Cache-Control" to "no-store, no-cache, must-revalidate",
        "Pragma" to "no-cache",
        "Expires" to "0",
    )

    /** [extra] plus the no-store headers; the cache headers win on a clash. */
    fun headers(extra: Map<String, String>): Map<String, String> = LinkedHashMap(extra).apply { putAll(headers) }
}

internal object BrowserNavigateCacheRule {
    /**
     * @param clearCache clear the WebView resource cache (memory + disk) before
     *   loading. Cookies, localStorage and other site data are not touched.
     * @param bypassCache load the main document with no-cache request headers.
     */
    data class Plan(val clearCache: Boolean, val bypassCache: Boolean)

    /**
     * Same decision as iOS: clear for a minis:// target (files the agent
     * edits), for the page already on screen (a reload must show the current
     * files) and for an explicit `hard_reload`. A navigate to a different
     * http(s) page keeps the cache, so ordinary browsing is not slowed down.
     */
    fun plan(target: String, current: String?, hardReload: Boolean): Plan {
        val same = current != null && sameDocument(current, target)
        val isMinis = target.substringBefore(':', "").equals("minis", ignoreCase = true)
        return Plan(clearCache = hardReload || isMinis || same, bypassCache = hardReload || same)
    }

    /** Same page, ignoring the fragment: `#section` does not load anything. */
    fun sameDocument(a: String, b: String): Boolean = a.substringBefore('#') == b.substringBefore('#')

    /** Request headers for a [Plan.bypassCache] load. */
    val noCacheRequestHeaders: Map<String, String> = mapOf(
        "Cache-Control" to "no-cache",
        "Pragma" to "no-cache",
    )

    /**
     * The `File modified:` line iOS appends to a minis:// navigate result, so
     * the caller can tell the load picked up the version it just saved.
     * ISO 8601 in UTC with second precision, like iOS `.withInternetDateTime`.
     */
    fun fileModifiedLine(lastModifiedMs: Long): String? {
        if (lastModifiedMs <= 0L) return null
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return "File modified: " + fmt.format(Date(lastModifiedMs))
    }
}
