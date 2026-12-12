package com.openminis.app.ui.preview

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261103-05] Which hand-offs from the preview WebView are shown as a PDF. */
class WebPreviewDownloadRulesTest {

    private fun pdf(url: String, cd: String? = null, mime: String? = null) =
        WebPreviewDownloadRules.isPdf(url, cd, mime)

    @Test fun pdfMimeType() {
        assertTrue(pdf("https://example.com/download?id=1", mime = "application/pdf"))
        assertTrue(pdf("https://example.com/x", mime = "Application/PDF; charset=binary"))
        assertTrue(pdf("https://example.com/x", mime = "application/x-pdf"))
    }

    @Test fun octetStreamWithPdfAttachmentName() {
        assertTrue(pdf("https://example.com/get", "attachment; filename=\"Q4 Results.pdf\"", "application/octet-stream"))
        assertTrue(pdf("https://example.com/get", "attachment; filename*=UTF-8''report.PDF", "application/octet-stream"))
    }

    @Test fun pdfPathIgnoringQueryAndFragment() {
        assertTrue(pdf("https://www.apple.com/newsroom/pdfs/fy2026-q4/FY26_Q4_Consolidated_Financial_Statements.pdf"))
        assertTrue(pdf("https://example.com/a.pdf?token=abc#page=2", mime = "application/octet-stream"))
    }

    @Test fun otherFilesAreNotPdf() {
        assertFalse(pdf("https://example.com/archive.zip", "attachment; filename=archive.zip", "application/zip"))
        assertFalse(pdf("https://example.com/pdf-viewer?file=a", mime = "text/html"))
        assertFalse(pdf("https://example.com/report.pdfx", mime = null))
        assertFalse(pdf("https://example.com/x", "attachment; filename=notes.pdf.txt", "text/plain"))
    }

    @Test fun sheetWidthIs85PercentOnWideWindowsOnly() {
        org.junit.Assert.assertEquals(1020f, webPreviewSheetMaxWidth(1200).value, 0.01f)
        org.junit.Assert.assertEquals(510f, webPreviewSheetMaxWidth(600).value, 0.01f)
        assertTrue(webPreviewSheetMaxWidth(411) == androidx.compose.ui.unit.Dp.Unspecified)
    }
}
