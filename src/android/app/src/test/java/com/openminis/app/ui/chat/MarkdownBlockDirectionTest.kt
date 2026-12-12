package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [FEAT-261105-14] Each Markdown element's direction: prose follows its first
 * strong character, code / tables / display math are always LTR.
 */
class MarkdownBlockDirectionTest {

    private fun dirs(md: String, appRtl: Boolean = false) = debugBlockDirections(md, appRtl)

    @Test fun `arabic paragraph and heading are rtl, english and chinese ltr`() {
        assertEquals(listOf("Heading:Rtl", "Paragraph:Rtl"), dirs("# عنوان\n\nهذه فقرة عربية."))
        assertEquals(listOf("Heading:Ltr", "Paragraph:Ltr"), dirs("# Title\n\nAn English paragraph."))
        assertEquals(listOf("Paragraph:Ltr"), dirs("这是中文段落，含 English。"))
    }

    @Test fun `lists take their items' direction`() {
        assertEquals(listOf("UnorderedList:Rtl"), dirs("- البند الأول\n- البند الثاني"))
        assertEquals(listOf("OrderedList:Rtl"), dirs("1. الأول\n2. الثاني"))
        assertEquals(listOf("UnorderedList:Ltr"), dirs("- first\n- second"))
        assertEquals(listOf("OrderedList:Ltr"), dirs("1. 第一\n2. 第二"))
    }

    @Test fun `task list ignores the latin x of a checked marker`() {
        assertEquals(listOf("TaskList:Rtl"), dirs("- [x] مهمة منجزة\n- [ ] مهمة أخرى"))
        assertEquals(listOf("TaskList:Ltr"), dirs("- [x] done\n- [ ] todo"))
    }

    @Test fun `blockquote follows its text`() {
        assertEquals(listOf("BlockQuote:Rtl"), dirs("> اقتباس عربي"))
        assertEquals(listOf("BlockQuote:Ltr"), dirs("> an English quote"))
    }

    @Test fun `code tables and display math are always ltr`() {
        val md = "مقدمة\n\n```kotlin\nval x = 1 // تعليق\n```\n\n| عمود | آخر |\n|---|---|\n| ١ | ٢ |\n\n$$\nx^2\n$$"
        assertEquals(listOf("Paragraph:Rtl", "CodeBlock:Fixed", "Table:Fixed", "MathDisplay:Fixed"), dirs(md))
    }

    @Test fun `inline code at the start does not decide`() {
        assertEquals(listOf("Paragraph:Rtl"), dirs("`npm install` يثبت الحزم"))
    }

    @Test fun `a paragraph without letters follows the app language`() {
        assertEquals(listOf("Paragraph:Ltr"), dirs("... 42% ...", appRtl = false))
        assertEquals(listOf("Paragraph:Rtl"), dirs("... 42% ...", appRtl = true))
    }

    @Test fun `english first paragraph stays ltr under an arabic ui`() {
        assertEquals(listOf("Paragraph:Ltr"), dirs("Minis هو مساعد", appRtl = true))
    }
}
