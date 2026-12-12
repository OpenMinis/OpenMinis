package com.openminis.app.browser

/**
 * [FIX-261122-ANDROID-FETCH] A standard https origin for `minis://` pages in
 * the agent browser, so that fetch(), XMLHttpRequest, module workers and
 * WebGL textures work on them the way they do on iOS.
 *
 * Chromium only lets a page fetch() a scheme that is registered as standard
 * and CORS-enabled, and Android WebView has no API to register one. A page
 * loaded from `minis://workspace/index.html` could load `<script src>`,
 * `<link>` and `<img>` (shouldInterceptRequest serves those), but every
 * `fetch('d.json')` failed with "TypeError: Failed to fetch", so three.js
 * GLTFLoader / FileLoader could not read a model at all.
 *
 * The fix loads the same files from a synthetic https origin instead:
 *
 *     minis://<host>/<path>   <->   https://<host>.minis.localhost/<path>
 *
 * - One origin per minis host: `../` inside a workspace page stays inside the
 *   workspace (as it does for minis://, where the host is fixed), and site
 *   storage of a workspace page is not shared with shared/ pages or with the
 *   PWA host (appassets.androidplatform.net).
 * - `.localhost` is reserved (RFC 6761) and Chromium resolves it to loopback
 *   without DNS, so even a request the interceptor somehow missed can never
 *   leave the device. The interceptor answers every request for this domain
 *   itself (404/403/500 included) and never returns null for it.
 * - Everything the agent or the user sees is mapped back to minis:// (the
 *   address bar, navigate results, tab lists, page text that quotes
 *   location.href). Only JavaScript running inside the page sees the https
 *   URL in `location`.
 */
internal object MinisWebOrigin {
    const val DOMAIN = "minis.localhost"
    private const val SUFFIX = ".$DOMAIN"

    /** A DNS label: what a minis host must look like to get its own origin. */
    private val HOST_LABEL = Regex("^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")

    // The host must end where the domain ends: `….minis.localhost.evil.com`
    // is somebody else's site, not ours.
    private val WEB_URL = Regex(
        "^https?://([a-z0-9-]+)\\.minis\\.localhost(?::\\d+)?([/?#].*)?$",
        RegexOption.IGNORE_CASE,
    )

    /** Any synthetic origin inside free text (tool results, page text). */
    private val WEB_IN_TEXT = Regex(
        "https?://([a-z0-9-]+)\\.minis\\.localhost(?::\\d+)?(?![a-z0-9.-])",
        RegexOption.IGNORE_CASE,
    )

    /**
     * `minis://host/path?q#f` -> `https://host.minis.localhost/path?q#f`, or
     * null when [url] is not a minis URL with a host that can be a DNS label
     * (such URLs keep loading as minis:// exactly as before).
     */
    fun toWeb(url: String): String? {
        if (!url.startsWith("minis://", ignoreCase = true)) return null
        val rest = url.substring("minis://".length)
        val end = rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it }
        val host = rest.substring(0, end).lowercase()
        if (!HOST_LABEL.matches(host)) return null
        var tail = rest.substring(end)
        if (!tail.startsWith("/")) tail = "/$tail"
        return "https://$host$SUFFIX$tail"
    }

    /** The reverse of [toWeb]; null when [url] is not on a synthetic origin. */
    fun toMinis(url: String): String? {
        val m = WEB_URL.matchEntire(url) ?: return null
        val host = m.groupValues[1].lowercase()
        if (!HOST_LABEL.matches(host)) return null
        val tail = m.groupValues[2].let { if (it.startsWith("/")) it else "/$it" }
        return "minis://$host$tail"
    }

    /** True for any host on the synthetic domain, valid label or not. */
    fun isWebHost(host: String?): Boolean =
        host != null && host.lowercase().let { it.endsWith(SUFFIX) || it == DOMAIN }

    /** What to show for a WebView URL: the minis:// form when there is one. */
    fun display(url: String?): String? = url?.let { toMinis(it) ?: it }

    /** Every synthetic origin in [text] written back as `minis://<host>`. */
    fun displayText(text: String): String =
        if (!text.contains(DOMAIN, ignoreCase = true)) text
        else WEB_IN_TEXT.replace(text) { "minis://" + it.groupValues[1].lowercase() }

    /**
     * The value for `Access-Control-Allow-Origin` on a synthetic response:
     * only another synthetic origin (a workspace page reading shared/) is
     * allowed to read across origins. A real website gets no CORS header, so
     * a fetch it makes stays opaque.
     */
    fun corsOrigin(originHeader: String?): String? {
        val o = originHeader?.trim() ?: return null
        val m = WEB_URL.matchEntire(o) ?: return null
        return if (m.groupValues[2].isEmpty()) o else null
    }

    /**
     * A decoded minis path is safe when no segment walks upward. Chromium
     * normalises `..` in https paths, but `%2F..%2F` survives normalisation and
     * android.net.Uri decodes it back into real separators, which would let a
     * URL climb out of the session directory.
     */
    fun isSafePath(decodedPath: String): Boolean {
        if (decodedPath.contains('\u0000') || decodedPath.contains('\\')) return false
        return decodedPath.split('/').none { it == ".." }
    }

    /**
     * Document-start script for synthetic pages: an absolute `minis://` URL
     * passed to fetch(), XMLHttpRequest, Request or Worker is rewritten to its
     * synthetic origin, so pages written with absolute minis:// links keep
     * working. Relative URLs need nothing - they already resolve against the
     * page's https origin.
     */
    val FETCH_SHIM: String = """
        (function () {
          if (window.__minisWebShim) return; window.__minisWebShim = true;
          var re = /^minis:\/\/([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)(?=[\/?#]|$)/i;
          function map(u) {
            if (typeof u !== 'string') { if (u && typeof u.href === 'string' && !(u instanceof Request)) u = u.href; else return u; }
            var m = re.exec(u); if (!m) return u;
            var t = u.substring(m[0].length); if (t.charAt(0) !== '/') t = '/' + t;
            return 'https://' + m[1].toLowerCase() + '.$DOMAIN' + t;
          }
          var f = window.fetch;
          if (f) window.fetch = function (input, init) { return f.call(this, typeof input === 'string' || input instanceof URL ? map(input) : input, init); };
          var R = window.Request;
          if (R) { window.Request = function (input, init) { return new R(typeof input === 'string' || input instanceof URL ? map(input) : input, init); }; window.Request.prototype = R.prototype; }
          var o = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (m, u) { var a = Array.prototype.slice.call(arguments); a[1] = map(u); return o.apply(this, a); };
          var W = window.Worker;
          if (W) { window.Worker = function (u, opt) { return new W(map(u), opt); }; window.Worker.prototype = W.prototype; }
        })();
    """.trimIndent()

    /** Origin rule for the shim, in addDocumentStartJavaScript's syntax. */
    val SHIM_ORIGIN_RULES: Set<String> = setOf("https://*.$DOMAIN")
}
