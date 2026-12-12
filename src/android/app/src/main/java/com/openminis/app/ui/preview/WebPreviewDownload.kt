package com.openminis.app.ui.preview

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.InsertDriveFile
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.openminis.app.R
import com.openminis.app.ui.chat.share.ChatSharePdfPages
import com.openminis.app.ui.chat.share.ChatShareViewerPage
import com.openminis.app.ui.chat.share.ChatShareZoomViewer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import java.io.File

/**
 * [FIX-261103-05] A file the preview's WebView handed to its DownloadListener
 * instead of drawing it. Android WebView cannot show a PDF inline (iOS
 * WKWebView can), so a PDF link used to leave the preview blank with the
 * spinner on. A PDF is now fetched and shown with the native renderer; any
 * other type gets a short note and "Open in browser".
 */
data class WebPreviewDownload(
    val url: String,
    val fileName: String,
    val isPdf: Boolean,
    val phase: Phase,
    val bytesRead: Long = 0,
    /** Content-Length, or -1 when unknown. */
    val totalBytes: Long = -1,
    val file: File? = null,
    val error: String? = null,
) {
    enum class Phase { DOWNLOADING, READY, FAILED, UNSUPPORTED }
}

internal object WebPreviewDownloadRules {
    /** Larger PDFs are left to the browser rather than filling the cache. */
    const val MAX_PDF_BYTES = 200L * 1024 * 1024

    /**
     * Whether a download is a PDF: by MIME type first, then by the file name
     * the server suggests, then by the URL path. Servers often send PDFs as
     * application/octet-stream with a .pdf attachment name.
     */
    fun isPdf(url: String, contentDisposition: String?, mimeType: String?): Boolean {
        val mime = mimeType?.substringBefore(';')?.trim()?.lowercase().orEmpty()
        if (mime == "application/pdf" || mime == "application/x-pdf") return true
        val disposition = contentDisposition.orEmpty().lowercase()
        if (Regex("""filename\*?=[^;]*\.pdf["']?\s*(;|$)""").containsMatchIn(disposition)) return true
        val path = url.substringBefore('#').substringBefore('?').lowercase()
        return path.endsWith(".pdf")
    }
}

/**
 * Covers the WebView while [download] is set: progress, the PDF, or a note
 * with "Open in browser". "Back to page" appears when a page was showing
 * before the download, since closing the pane would otherwise leave nothing.
 */
@Composable
internal fun WebPreviewDownloadPane(
    holder: WebViewHolder,
    download: WebPreviewDownload,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    Box(modifier = modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
        val file = download.file
        if (download.phase == WebPreviewDownload.Phase.READY && file != null) {
            PdfPages(file)
            return@Box
        }
        Column(
            modifier = Modifier.align(Alignment.Center).padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            if (download.phase == WebPreviewDownload.Phase.DOWNLOADING) {
                CircularProgressIndicator(modifier = Modifier.size(36.dp))
                Spacer(Modifier.height(16.dp))
                val done = android.text.format.Formatter.formatShortFileSize(context, download.bytesRead)
                val label = if (download.totalBytes > 0) {
                    "$done / " + android.text.format.Formatter.formatShortFileSize(context, download.totalBytes)
                } else done
                Text(
                    stringResource(R.string.webpreview_downloading_file, download.fileName, label),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )
                return@Column
            }
            Icon(
                Icons.AutoMirrored.Filled.InsertDriveFile,
                contentDescription = null,
                modifier = Modifier.size(56.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.height(16.dp))
            val message = if (download.phase == WebPreviewDownload.Phase.FAILED) {
                stringResource(R.string.webpreview_download_failed, download.fileName, download.error.orEmpty())
            } else {
                stringResource(R.string.webpreview_cannot_preview_file, download.fileName)
            }
            Text(
                message,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )
            Spacer(Modifier.height(16.dp))
            if (!download.url.startsWith("blob:") && !download.url.startsWith("data:")) {
                TextButton(onClick = { openExternalFromSheet(context, download.url) }) {
                    Text(stringResource(R.string.webpreview_open_in_browser))
                }
            }
            if (download.phase == WebPreviewDownload.Phase.FAILED && download.isPdf) {
                TextButton(onClick = { holder.reload() }) {
                    Text(stringResource(R.string.webpreview_reload))
                }
            }
            if (holder.hadPage) {
                TextButton(onClick = { holder.dismissDownload() }) {
                    Text(stringResource(R.string.webpreview_back_to_page))
                }
            }
        }
    }
}

@Composable
private fun PdfPages(file: File) {
    val pdf = remember(file) { runCatching { ChatSharePdfPages(file) }.getOrNull() }
    if (pdf == null) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(
                stringResource(R.string.filepreview_pdf_render_failed, file.name),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(32.dp),
            )
        }
        return
    }
    DisposableEffect(pdf) {
        // Closing waits for a page render in flight; off the main thread.
        onDispose { CoroutineScope(Dispatchers.IO).launch { pdf.close() } }
    }
    if (pdf.pages.isEmpty()) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(stringResource(R.string.filepreview_pdf_empty), color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        return
    }
    // The export viewer shows one page point per dp at 1:1, which suits a chat
    // export drawn at screen width but makes an A4 page wider than a phone.
    // Scale the pages so the widest one fits the pane at 1:1; pinch still zooms.
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val fitWidth = (maxWidth.value - 16f).coerceAtLeast(1f)
        val widest = pdf.pages.maxOf { it.widthDp }.coerceAtLeast(1f)
        val scale = fitWidth / widest
        val pages = remember(pdf, scale) {
            pdf.pages.map { ChatShareViewerPage(it.widthDp * scale, it.heightDp * scale) }
        }
        ChatShareZoomViewer(
            pages = pages,
            gapDp = 8f,
            topClearanceDp = 8f,
            centerShortContent = false,
            render = pdf::render,
        )
    }
}
