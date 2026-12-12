package com.openminis.app.ui.markdown

/**
 * [PAR-261111-03] An underscore inside `\text{}` is an underscore (iOS
 * cc1f5f950, FIX-261111-14, OpenMinis/OpenMinis#558 item 1).
 *
 * KaTeX rejects `$\text{my_var}$` ("Expected 'EOF', got '_'"): `_` is a
 * math-mode script even inside a text group. The formula then fell back to its
 * raw source, while `$\text{my\_var}$` drew fine. Variable names with
 * underscores in text are common in model output.
 *
 * [escape] turns each bare `_` inside a text-mode group (`\text`, `\textrm`,
 * `\textbf`, `\textit`, `\textsf`, `\texttt`, `\mbox`; found by brace matching,
 * nested and escaped braces handled) into `\_`. Left alone: an already escaped
 * `\_`, a subscript after the group (`\text{x}_1`), `\mathrm{}` and
 * `\operatorname{}` (a subscript there is real LaTeX), a group holding `$`
 * (math inside text, where the subscript is meant), an unclosed group, and
 * `^`. A formula without `_` is returned as is. Same rules and vectors as the
 * iOS SwiftMath preprocessor.
 */
object LatexTextUnderscores {
    private val textModeCommands = setOf("text", "textrm", "textbf", "textit", "textsf", "texttt", "mbox")

    fun escape(latex: String): String {
        if (!latex.contains('_')) return latex
        val out = StringBuilder(latex.length + 8)
        var i = 0
        val n = latex.length
        while (i < n) {
            if (latex[i] != '\\') {
                out.append(latex[i])
                i++
                continue
            }
            var j = i + 1
            while (j < n && (latex[j] in 'a'..'z' || latex[j] in 'A'..'Z')) j++
            if (j == i + 1) {
                // `\\`, `\_`, `\{`...: the escaped character is not a command.
                out.append(latex, i, minOf(i + 2, n))
                i += 2
                continue
            }
            val name = latex.substring(i + 1, j)
            out.append(latex, i, j)
            i = j
            if (name !in textModeCommands) continue
            var open = j
            while (open < n && latex[open] == ' ') open++
            if (open >= n || latex[open] != '{') continue
            val close = matchingBrace(latex, open) ?: continue
            out.append(latex, j, open + 1)
            val body = latex.substring(open + 1, close)
            if (body.contains('$')) {
                out.append(body)
            } else {
                var k = 0
                while (k < body.length) {
                    if (body[k] == '\\') {
                        out.append(body, k, minOf(k + 2, body.length))
                        k += 2
                        continue
                    }
                    if (body[k] == '_') out.append('\\')
                    out.append(body[k])
                    k++
                }
            }
            out.append('}')
            i = close + 1
        }
        return out.toString()
    }

    /** Index of the `}` closing the `{` at [open], skipping escaped braces; null when it never closes. */
    private fun matchingBrace(s: String, open: Int): Int? {
        var depth = 0
        var p = open
        while (p < s.length) {
            when (s[p]) {
                '\\' -> p++
                '{' -> depth++
                '}' -> {
                    depth--
                    if (depth == 0) return p
                }
            }
            p++
        }
        return null
    }
}
