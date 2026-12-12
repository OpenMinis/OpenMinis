package com.openminis.app.ui.markdown

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-03] `_` inside \text{} is an underscore (iOS cc1f5f950,
 * LatexTextUnderscoreTests: the same 19 vectors).
 */
class LatexTextUnderscoresTest {

    /** Source, then what KaTeX is given. */
    private val vectors = listOf(
        "\\text{my_var}" to "\\text{my\\_var}",
        // Already escaped: not escaped twice.
        "\\text{my\\_var}" to "\\text{my\\_var}",
        // Nested braces inside the group are still the group.
        "\\text{a{b_c}}" to "\\text{a{b\\_c}}",
        // A subscript after the group is a real subscript.
        "\\text{x}_1" to "\\text{x}_1",
        "\\text{max}_{i} x_i" to "\\text{max}_{i} x_i",
        // Math-mode styling: a subscript inside is real LaTeX.
        "\\mathrm{x_1}" to "\\mathrm{x_1}",
        "\\operatorname{arg_max}" to "\\operatorname{arg_max}",
        // Math inside text: the subscript is meant.
        "\\text{if \$x_1\$}" to "\\text{if \$x_1\$}",
        // Several groups, each handled.
        "\\text{a_b} + \\textbf{c_d} = \\texttt{e_f}" to "\\text{a\\_b} + \\textbf{c\\_d} = \\texttt{e\\_f}",
        "\\textbf{a_b}" to "\\textbf{a\\_b}",
        "\\textrm{a_b}\\textit{c_d}\\textsf{e_f}\\mbox{g_h}" to "\\textrm{a\\_b}\\textit{c\\_d}\\textsf{e\\_f}\\mbox{g\\_h}",
        // Unclosed group: left as written.
        "\\text{a_b" to "\\text{a_b",
        // A space before the brace still opens the group.
        "\\text {a_b}" to "\\text {a\\_b}",
        // `^` is left alone, as on iOS (SwiftMath has no literal caret).
        "\\text{a^b}" to "\\text{a^b}",
        // A longer command that merely starts with "text" is not a text group.
        "\\textcolor{red}{x_1}" to "\\textcolor{red}{x_1}",
        // Escaped braces do not end the group; a line break is not a command.
        "\\text{a\\}b_c} \\\\ x_2" to "\\text{a\\}b\\_c} \\\\ x_2",
        "\\text{速度_v}" to "\\text{速度\\_v}",
        "x^2 + y_1" to "x^2 + y_1",
        "" to "",
    )

    @Test
    fun `the iOS vectors`() {
        for ((source, expected) in vectors) assertEquals(source, expected, LatexTextUnderscores.escape(source))
    }

    @Test
    fun `a formula without an underscore is the same string`() {
        val s = "\\frac{a}{b} + \\text{plain}"
        assertTrue(LatexTextUnderscores.escape(s) === s)
    }

    @Test
    fun `both KaTeX paths escape before rendering`() {
        assertTrue(ProductionSources.read("ui/chat/KatexWebViewPool.kt")
            .contains("LatexTextUnderscores.escape(latex).escapeForJs()"))
        assertTrue(ProductionSources.read("ui/markdown/KaTeXView.kt")
            .contains("val escapedLatex = LatexTextUnderscores.escape(latex)"))
    }
}
