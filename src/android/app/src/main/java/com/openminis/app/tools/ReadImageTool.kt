package com.openminis.app.tools

import android.content.Context
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.provider.ImageBudget
import com.openminis.app.sandbox.PRootKernel
import com.openminis.app.ui.chat.AttachmentLimits
import com.openminis.app.ui.chat.ToolTitleReminder
import org.json.JSONObject
import java.io.ByteArrayOutputStream

object ReadImageTool {
    const val NAME = "read_image"

    fun definition(): AgentToolDefinition = AgentToolDefinition(
        name = NAME,
        description = "Read an image file from the Linux filesystem and return it for visual analysis. Supports PNG, JPEG, GIF, WEBP, and other common image formats. Use this to inspect generated charts, downloaded images, screenshots, or any visual output. If you natively support vision the image is returned directly for your analysis; if you do not, it is routed through a configured Vision Group that returns a text description — in that case pass a `prompt` to focus the description on what you actually need (you cannot see the pixels yourself, so this is how you 'ask' about the image). Metadata (dimensions, file size) is always included.",
        parameters = mapOf(
            "tool_title" to AgentToolParam("string", "A concise 5-10 word summary of what this tool call does, shown to the user (e.g. 'View generated bar chart', 'Inspect downloaded screenshot'). Use the same language as the user."),
            "path" to AgentToolParam("string", "Linux path (e.g. /var/minis/attachments/chart.png) or minis:// URL (e.g. minis://attachments/chart.png)"),
            "prompt" to AgentToolParam("string", "Optional. A custom instruction describing what you want to understand from the image (e.g. 'transcribe the table text', 'describe the people and their expressions', 'what error message is in this screenshot'). Most useful when you lack native vision and the image is described by a Vision Group — it steers that description toward your question. If omitted, a generic 'describe this image in detail' instruction is used."),
        ),
        required = listOf("tool_title", "path"),
        propertyOrdering = listOf("tool_title", "path", "prompt"),
    )

    /**
     * T178: when the caller knows the owning session, prefer
     * [PRootKernel.resolveSessionHostPath] so per-session subdirs
     * (`/var/minis/{attachments,workspace,offloads,browser}/...`) resolve
     * directly against this session's host dir instead of consulting the
     * global, last-writer-wins `bindMounts` map. Without this, an agent
     * loop in session A that calls `read_image` after session B booted
     * its PRoot reads from session B's host dir — confirmed leak per
     * docs/parity/cross-session-isolation-audit.md.
     *
     * The legacy single-arg overload is preserved for callers that don't
     * know the session id (and falls back to the global map). Mirror iOS
     * `ReadImageTool` which carries `sessionId` through its tool-call
     * pipeline.
     */
    fun execute(argsJson: String, sessionId: String? = null, context: Context? = null): ToolExecutionResult {
        return try {
            val args = JSONObject(argsJson)
            val rawPath = args.optString("path", "")
            val toolTitle = ToolTitleReminder.titleOf(args) ?: NAME

            if (rawPath.isBlank()) {
                return ToolExecutionResult("Error: 'path' is required", false, toolTitle = toolTitle)
            }

            val path = if (rawPath.startsWith("minis://")) {
                "/var/minis/" + java.net.URLDecoder.decode(rawPath.removePrefix("minis://"), "UTF-8")
            } else rawPath

            val file = (
                if (sessionId != null && context != null) {
                    PRootKernel.resolveSessionHostPath(sessionId, path, context)
                } else null
            ) ?: PRootKernel.resolveHostPath(path)
                ?: return ToolExecutionResult(failureText(path, resolved = false, file = null), false, toolTitle = toolTitle)

            if (!file.exists() || file.isDirectory) {
                return ToolExecutionResult(failureText(path, resolved = true, file = file), false, toolTitle = toolTitle)
            }

            imageResult(file, path, toolTitle)
        } catch (e: Exception) {
            ToolExecutionResult("Error reading image: ${e.message}", false)
        }
    }

    /**
     * [T-readimage-fail-visible] The tool result (and card text) for a
     * read_image that could not load its file, saying WHICH failure it was
     * (iOS readImageFailureText, 1eb3e2bef). The old "File not found" /
     * "Cannot decode image" gave no size and no hint, and sent models off
     * guessing at caches and delays when the file simply did not exist yet.
     * [file] is the resolved host file (null when [resolved] is false).
     *
     * Differences from iOS, as on Windows: the format list is what
     * BitmapFactory decodes here (HEIF only from Android 9, no TIFF), and a
     * folder gets its own line instead of "not a decodable image".
     */
    internal fun failureText(
        path: String,
        resolved: Boolean,
        file: java.io.File?,
        heif: Boolean = android.os.Build.VERSION.SDK_INT >= 28,
    ): String {
        if (!resolved || file == null) {
            return "Error: '$path' is not a readable Minis path. Use a path under /var/minis/ (e.g. /var/minis/workspace/chart.png) or a minis:// URL."
        }
        if (!file.exists()) {
            return "Error: No file at '$path'. If a command in this same turn creates it, read it in the next turn after that command has finished."
        }
        if (file.isDirectory) return "Error: '$path' is a folder, not an image file."
        val size = file.length()
        if (size == 0L) return "Error: '$path' exists but is empty (0 bytes) - it may still be being written."
        val formats = if (heif) "PNG, JPEG, GIF, WebP, BMP, HEIF" else "PNG, JPEG, GIF, WebP, BMP"
        return "Error: '$path' exists ($size bytes) but is not a decodable image. Supported: $formats."
    }

    /**
     * [FIX-261121-02] The tool result for a file over the image size limit.
     * It is refused before a byte of it is read.
     */
    internal fun tooLargeText(path: String, bytes: Long): String {
        val mb = AttachmentLimits.MB
        return "Error: '$path' is ${bytes / mb} MB, over the ${AttachmentLimits.MAX_IMAGE_BYTES / mb} MB limit for read_image. " +
            "Make a smaller copy first (e.g. resize or re-encode it with a shell command), then read that copy."
    }

    /** [FIX-261121-02] The tool result when decoding ran out of memory. */
    internal fun outOfMemoryText(path: String, width: Int, height: Int): String =
        "Error: '$path' (${width}x$height) could not be decoded: not enough memory. " +
            "Make a smaller copy first (e.g. resize it with a shell command), then read that copy."

    /**
     * [FIX-261121-02] The power-of-two sample size for a [width]x[height]
     * image that ends up [targetWidth]x[targetHeight]: the largest one that
     * still decodes at least that many pixels each way, so the final scale
     * only ever shrinks. 1 when nothing is to be saved.
     */
    internal fun sampleSizeFor(width: Int, height: Int, targetWidth: Int, targetHeight: Int): Int {
        if (width <= 0 || height <= 0 || targetWidth <= 0 || targetHeight <= 0) return 1
        var sample = 1
        while (width / (sample * 2) >= targetWidth && height / (sample * 2) >= targetHeight) sample *= 2
        return sample
    }

    /**
     * [T-image-real-tests] The "file → model image" half of [execute], split
     * from path resolution so it can be called on a plain file. Floor-fit
     * within 2000 px, JPEG q85, metadata with the original pixel size.
     * Graphics calls go through [ImageBudget.codec]. Exceptions propagate to
     * [execute]'s catch.
     *
     * [FIX-261121-02] (OpenMinis/OpenMinis#593) The file used to be decoded
     * at its full size before it was scaled: a 12000x9000 photo is 432 MB as a
     * bitmap, and the OutOfMemoryError that followed is an Error, so the
     * `catch (e: Exception)` above let it end the app. Now:
     *  - a file over [AttachmentLimits.MAX_IMAGE_BYTES] is refused unread;
     *  - the size comes from a bounds-only decode, and the pixels are decoded
     *    sampled, at most twice the output size each way (64 MB worst case);
     *  - an OutOfMemoryError all the same becomes a tool error.
     * The output size is still computed from the original size, so it is the
     * same as before; only the pixels it is scaled from are fewer.
     */
    internal fun imageResult(file: java.io.File, path: String, toolTitle: String): ToolExecutionResult {
        val bytes = file.length()
        if (bytes > AttachmentLimits.MAX_IMAGE_BYTES) {
            return ToolExecutionResult(tooLargeText(path, bytes), false, toolTitle = toolTitle)
        }
        val codec = ImageBudget.codec
        val (srcW, srcH) = codec.boundsOfFile(file.absolutePath)
        if (srcW <= 0 || srcH <= 0) {
            return ToolExecutionResult(failureText(path, resolved = true, file = file), false, toolTitle = toolTitle)
        }

        val maxEdge = 2000
        val (w, h) = if (srcW > maxEdge || srcH > maxEdge) {
            val scale = maxEdge.toFloat() / maxOf(srcW, srcH)
            val w = (srcW * scale).toInt()
            val h = (srcH * scale).toInt()
            // At least one pixel: a 1x40000 strip used to ask for a 0-wide bitmap.
            Pair(w.coerceAtLeast(1), h.coerceAtLeast(1))
        } else {
            Pair(srcW, srcH)
        }

        val imageBytes = try {
            val decoded = codec.decodeFile(file.absolutePath, sampleSizeFor(srcW, srcH, w, h))
                ?: return ToolExecutionResult(failureText(path, resolved = true, file = file), false, toolTitle = toolTitle)
            try {
                val scaled = if (codec.width(decoded) != w || codec.height(decoded) != h) codec.scale(decoded, w, h) else decoded
                try {
                    val out = ByteArrayOutputStream()
                    codec.compress(scaled, png = false, quality = 85, out = out)
                    out.toByteArray()
                } finally {
                    if (scaled !== decoded) codec.recycle(scaled)
                }
            } finally {
                codec.recycle(decoded)
            }
        } catch (e: OutOfMemoryError) {
            return ToolExecutionResult(outOfMemoryText(path, srcW, srcH), false, toolTitle = toolTitle)
        }

        val metadata = "[$path | ${srcW}x$srcH | $bytes bytes]"
        return ToolExecutionResult(
            output = metadata,
            success = true,
            imageData = imageBytes,
            imageMimeType = "image/jpeg",
            toolTitle = toolTitle,
            // Surface the source file for inline preview in the tool result UI
            // (mirrors iOS ToolLiveSheet.readImageTool case).
            imageFilePath = file.absolutePath,
        )
    }
}
