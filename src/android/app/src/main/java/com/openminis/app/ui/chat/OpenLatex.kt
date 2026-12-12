package com.openminis.app.ui.chat

/**
 * [FIX-261114-19] LaTeX of a display formula that is still being streamed.
 *
 * What has arrived so far is usually not valid LaTeX: `\begin{aligned}` with
 * no `\end`, a row cut in the middle of `\frac{1}{`, a command half typed.
 * KaTeX rejects it, and the renderer then falls back to showing the source -
 * so an "open" formula read as monospace source until its last character.
 *
 * [completed] cuts the text back to something complete and closes what is
 * still open. It is a best effort, used only for display while the formula
 * grows: the stored text is never changed, and once the formula closes the
 * real text is typeset. A result KaTeX still rejects costs nothing new - the
 * renderer keeps the previous good picture.
 */
internal object OpenLatex {

    private val envToken = Regex("""\\(begin|end)\{([a-zA-Z*]+)\}""")
    private val trailingCommand = Regex("""\\[a-zA-Z]*$""")
    private val partialEnvToken = Regex("""\\(begin|end)\{[a-zA-Z*]*$""")
    private val left = Regex("""\\left(?![a-zA-Z])""")
    private val right = Regex("""\\right(?![a-zA-Z])""")
    private val fracOneArg = Regex("""\\[dt]?frac\s*\{(?:[^{}]|\{[^{}]*\})*\}$""")

    /** The environments opened and not yet closed, outermost first, with where each begins. */
    private fun openEnvironments(s: String): List<Pair<String, Int>> {
        val stack = ArrayList<Pair<String, Int>>()
        for (m in envToken.findAll(s)) {
            val name = m.groupValues[2]
            if (m.groupValues[1] == "begin") stack.add(name to m.range.first)
            else stack.indexOfLast { it.first == name }.takeIf { it >= 0 }?.let { stack.subList(it, stack.size).clear() }
        }
        return stack
    }

    fun completed(partial: String): String {
        var s = partial.trimEnd()
        if (s.isEmpty()) return ""

        val open = openEnvironments(s)
        if (open.isNotEmpty()) {
            // Inside an environment only whole rows are shown: everything up
            // to the last row break. Before the first one there is nothing.
            val firstBegin = open.first().second
            val lastBreak = s.lastIndexOf("\\\\")
            if (lastBreak < firstBegin) return ""
            s = s.substring(0, lastBreak + 2)
        } else {
            // One row: drop what is half typed at the end.
            while (true) {
                val before = s
                s = s.trimEnd()
                s = partialEnvToken.replace(s, "")
                s = trailingCommand.replace(s, "")
                s = s.trimEnd()
                if (s.endsWith("^") || s.endsWith("_")) s = s.dropLast(1)
                if (s == before) break
            }
            if (s.isEmpty()) return ""
        }

        // Close groups. An escaped brace (`\{`) is a character, not a group.
        var depth = 0
        var i = 0
        while (i < s.length) {
            when (s[i]) {
                '\\' -> i++
                '{' -> depth++
                '}' -> if (depth > 0) depth--
            }
            i++
        }
        val out = StringBuilder(s)
        repeat(depth) { out.append('}') }
        // `\frac{a}` still waits for its second group.
        if (fracOneArg.containsMatchIn(out)) out.append("{}")
        repeat((left.findAll(out).count() - right.findAll(out).count()).coerceAtLeast(0)) { out.append(" \\right.") }
        for ((name, _) in openEnvironments(out.toString()).asReversed()) out.append("\n\\end{").append(name).append('}')
        return out.toString()
    }
}
