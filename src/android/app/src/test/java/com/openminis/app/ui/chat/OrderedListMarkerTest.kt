package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-11] A line that merely STARTS with a number is not an ordered
 * list item. The item pattern took whitespace as a marker, so "3 篇文章" was
 * drawn as item "3." with the text "篇文章" (user report, 2026-11-12), and the
 * same for "2024 年", "100 km", "3.14 is pi". An item needs `.` or `)` after
 * the number, and that mark must not be a decimal point.
 */
class OrderedListMarkerTest {

    private fun shapes(md: String) = debugParseBlockShapes(md)

    @Test fun `a number then a space is prose`() {
        for (line in listOf("3 篇文章讲了同一件事", "2024 年总结", "100 km away", "12 three", "7\tdays", "3　篇")) {
            assertFalse("'$line'", isNumberedListItemLine(line))
            assertEquals("'$line'", listOf("Paragraph"), shapes(line))
        }
    }

    @Test fun `a decimal number is prose`() {
        for (line in listOf("3.14 is pi", "1.5 倍速", "2.0", "10.1.1.32 is the VM")) {
            assertFalse("'$line'", isNumberedListItemLine(line))
            assertEquals("'$line'", listOf("Paragraph"), shapes(line))
        }
    }

    @Test fun `a number line inside a paragraph stays in the paragraph`() {
        assertEquals(listOf("Paragraph"), shapes("共找到这些：\n3 篇论文\n2 篇综述"))
    }

    @Test fun `real markers still make a list`() {
        // "1.第一点" (no space) is common in Chinese replies and keeps working.
        for (line in listOf("1. one", "1) one", "12. twelve", "1.第一点", "1.**bold**", "1.", "3)", "1.  wide gap")) {
            assertTrue("'$line'", isNumberedListItemLine(line))
        }
        assertEquals(listOf("OrderedList[]"), shapes("1. one\n2. two\n3) three").map { it.substringBefore("[") + "[]" })
        assertEquals(1, shapes("1.第一点\n2.第二点").size)
    }

    @Test fun `the list keeps its start number and its text`() {
        val raws = debugParseBlockRaws("3. third\n4. fourth")
        assertEquals(listOf("3. third\n4. fourth"), raws)
        assertEquals(listOf("Paragraph", "OrderedList"), shapes("3 篇如下\n\n1. a\n2. b").map { it.substringBefore("[") })
    }
}
