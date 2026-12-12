package com.openminis.app.ui.markdown

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * [PAR-261111-03] What the chat's KaTeX page makes of GH OpenMinis/OpenMinis#558's
 * formulas (iOS cc1f5f950, b08ccb5a7, e718ed68c). Runs the bundled
 * katex.min.js + mhchem.min.js under node with the page's own options and
 * failure test (assets/katex/katex-options.js, the file katex-render.html
 * loads), after the Kotlin preprocessing (LatexTextUnderscores).
 *
 * "draws" = the page reports success and shows a bitmap; "falls back" = it
 * reports a failure and the chat shows the formula's text version.
 */
class KatexOptionsTest {

    companion object {
        private var node: String? = null

        @BeforeClass @JvmStatic
        fun findNode() {
            val home = System.getProperty("user.home")
            val nvm = File(home, ".nvm/versions/node").listFiles()?.map { File(it, "bin/node").path } ?: emptyList()
            node = (listOfNotNull(System.getenv("NODE"), "node", "/opt/homebrew/bin/node", "/usr/local/bin/node") + nvm)
                .firstOrNull { runCatching { ProcessBuilder(it, "-e", "0").start().waitFor(10, TimeUnit.SECONDS) }.getOrDefault(false) }
        }

        private val assets: File by lazy {
            listOf(File("src/main/assets/katex"), File("app/src/main/assets/katex")).first { it.isDirectory }
        }
    }

    /** latex, display -> "ok" (drawn), "fail" (falls back), plus " link" / " img" / " red". */
    private fun render(cases: List<Pair<String, Boolean>>): List<String> {
        val bin = node
        assumeTrue("node is not installed", bin != null)
        val input = File.createTempFile("katex-cases", ".json")
        val driver = File.createTempFile("katex-driver", ".js")
        try {
            input.writeText(cases.joinToString(",", "[", "]") { (l, d) ->
                "[" + jsonString(LatexTextUnderscores.escape(l)) + "," + d + "]"
            })
            driver.writeText(
                """
                const path = require('path'), Module = require('module'), fs = require('fs');
                const dir = process.argv[2];
                const KATEX = path.join(dir, 'katex.min.js');
                const resolve = Module._resolveFilename;
                Module._resolveFilename = function (r, ...rest) { return r === 'katex' ? KATEX : resolve.call(this, r, ...rest); };
                const katex = require(KATEX); globalThis.katex = katex;
                require(path.join(dir, 'mhchem.min.js'));
                const page = require(path.join(dir, 'katex-options.js'));
                for (const [latex, display] of JSON.parse(fs.readFileSync(process.argv[3], 'utf8'))) {
                  let out;
                  try {
                    const html = katex.renderToString(latex, page.options(display));
                    out = page.failed(html) ? 'fail' : 'ok';
                    if (/<a /.test(html)) out += ' link';
                    if (/<img/.test(html)) out += ' img';
                    if (/color:#cc000[01]/.test(html)) out += ' red';
                  } catch (e) { out = 'throws ' + e.message; }
                  console.log(out);
                }
                """.trimIndent(),
            )
            val p = ProcessBuilder(bin, driver.path, assets.absolutePath, input.path).redirectErrorStream(true).start()
            val text = p.inputStream.bufferedReader().readText()
            assertTrue("node timed out", p.waitFor(60, TimeUnit.SECONDS))
            assertEquals(text, 0, p.exitValue())
            return text.trim().lines()
        } finally {
            input.delete(); driver.delete()
        }
    }

    private fun jsonString(s: String) = buildString {
        append('"')
        for (c in s) when (c) {
            '"' -> append("\\\"")
            '\\' -> append("\\\\")
            '\n' -> append("\\n")
            else -> if (c < ' ') append("\\u%04x".format(c.code)) else append(c)
        }
        append('"')
    }

    @Test
    fun `the page loads the shared options, the same file as iOS`() {
        val ios = listOf(File("../../ios/Resources/KaTeX/katex-options.js"), File("../ios/Resources/KaTeX/katex-options.js"))
            .firstOrNull { it.isFile }
        assumeTrue("iOS sources not in this checkout", ios != null)
        assertEquals(ios!!.readText(), File(assets, "katex-options.js").readText())
        val html = File(assets, "katex-render.html").readText()
        assertTrue(html.contains("<script src=\"katex-options.js\"></script>"))
        assertTrue(html.contains("katex.renderToString(latex, minisKatex.options(displayMode))"))
        assertTrue(html.contains("if (minisKatex.failed(html)) {"))
        assertTrue(html.contains("#math a { color: inherit; text-decoration: none; }"))
    }

    @Test
    fun `GH 558 formulas`() {
        val cases = listOf(
            "\\text{my_var}" to false,                              // 1: underscore in text (was: parse error)
            "\\text{my\\_var}" to false,
            "\\href{https://example.com}{x^2+y^2}" to false,       // 2: link text drawn, not blue
            "\\boxed{\\frac{n(n+1)}{2}}\\tag{1}" to false,         // 2: inline \tag (was: parse error)
            "E=mc^2\\tag{1}" to true,                               // display keeps KaTeX's own tag
            "\\framebox{x^2}" to false,                             // 3 (was: undefined control sequence)
            "\\bbox[red,5px]{x+1}" to false,
            "\\unicode{x263A}" to false,                            // unknown: falls back, no red name
            "\\href{javascript:alert(1)}{x}" to false,              // untrusted: falls back (was: drawn as a link)
            "\\includegraphics{https://example.com/x.png}" to false, // no remote image (was: <img>)
            "\\textcolor{#cc0000}{x}" to false,                     // the default red is not an error
            "\\frac{a}{b" to false,                                 // parse error still falls back
            "\\ce{H2O}" to false,                                   // mhchem still loads
        )
        val out = render(cases)
        assertEquals(cases.size, out.size)
        val expected = listOf(
            "ok", "ok", "ok link", "ok", "ok", "ok", "ok", "fail red", "fail red", "fail red", "ok red", "fail red", "ok",
        )
        for (i in cases.indices) assertEquals(cases[i].first, expected[i], out[i])
    }
}
