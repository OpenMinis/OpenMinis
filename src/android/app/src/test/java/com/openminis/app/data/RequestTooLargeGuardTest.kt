package com.openminis.app.data

import com.openminis.app.ProductionSources
import com.openminis.app.data.RequestTooLargeGuard.Kind
import com.openminis.app.provider.ImageBudget
import com.openminis.app.provider.ImageBudget.RequestLimits
import com.openminis.app.provider.ImageBudget.SentImages
import com.openminis.app.provider.ImageBudgetLadder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261029-04] OpenMinis#485: "[413] 请求体过大" was not recognised, so the
 * turn fell back to the same relay and Retry resent the same request forever.
 */
class RequestTooLargeGuardTest {

    private fun kind(status: Int?, detail: String) = RequestTooLargeGuard.classify(status, detail)

    @Test
    fun `the field report is a whole-request refusal`() {
        assertEquals(Kind.PAYLOAD, kind(413, "[413] 请求体过大"))
    }

    @Test
    fun `every payload marker is recognised on a 400`() {
        for (m in RequestTooLargeGuard.PAYLOAD_MARKERS) {
            assertEquals(m, Kind.PAYLOAD, kind(400, "upstream said: $m (limit 10485760 bytes)"))
        }
    }

    @Test
    fun `every image marker is recognised`() {
        for (m in RequestTooLargeGuard.IMAGE_MARKERS) {
            assertEquals(m, Kind.IMAGE, kind(400, "error: $m"))
        }
    }

    @Test
    fun `real provider wordings`() {
        // Anthropic
        assertEquals(Kind.PAYLOAD, kind(413, "[request_too_large] Request exceeds the maximum allowed number of bytes."))
        assertEquals(Kind.IMAGE, kind(400, "messages.0.content.1.image.source.base64: image exceeds 5 MB maximum: 6291456 bytes > 5242880 bytes"))
        assertEquals(Kind.IMAGE, kind(400, "messages.3.content.0.image.source: image dimensions exceed max allowed size: 8000 pixels"))
        assertEquals(Kind.IMAGE, kind(400, "Too many images in request. Max is 100."))
        // Gemini
        assertEquals(Kind.PAYLOAD, kind(400, "Request payload size exceeds the limit: 20971520 bytes."))
        // nginx / Cloudflare in front of a relay, OpenAI-compatible gateways
        assertEquals(Kind.PAYLOAD, kind(413, "<html><head><title>413 Request Entity Too Large</title></head></html>"))
        assertEquals(Kind.PAYLOAD, kind(413, ""))
        assertEquals(Kind.PAYLOAD, kind(null, "HTTP 413 Payload Too Large"))
        assertEquals(Kind.PAYLOAD, kind(500, "upstream error: status 413"))
        assertEquals(Kind.PAYLOAD, kind(400, "The request body is too large"))
        // OpenAI-style and DashScope image limits
        assertEquals(Kind.IMAGE, kind(400, "Image size exceeds the 20 MB limit"))
        assertEquals(Kind.IMAGE, kind(400, "Exceeded limit on max bytes per data-uri item : 10485760"))
        // Chinese relays
        assertEquals(Kind.PAYLOAD, kind(400, "请求过大，请减少内容后重试"))
        assertEquals(Kind.IMAGE, kind(400, "图片大小超过限制（最大 10MB）"))
        // A 413 about one image is the image kind, not the whole request.
        assertEquals(Kind.IMAGE, kind(413, "image too large"))
    }

    @Test
    fun `a context-length overflow stays with ContextOverflowGuard`() {
        for ((status, detail) in listOf(
            400 to "This model's maximum context length is 128000 tokens. However, you requested 130000 tokens",
            400 to "prompt is too long: 210000 tokens > 200000 maximum",
            413 to "request too large: 300000 tokens",
            400 to "上下文长度超过限制",
            413 to "[413] 内容过长",
        )) {
            assertTrue(detail, ContextOverflowGuard.isContextOverflow(status, detail))
            assertNull(detail, kind(status, detail))
        }
    }

    @Test
    fun `ordinary errors are not size refusals`() {
        for ((status, detail) in listOf(
            400 to "Invalid image format",
            400 to "You uploaded an unsupported image. Please make sure your image is valid.",
            400 to "Could not process image",
            400 to "unknown variant `image_url`, expected `text`",
            400 to "max_tokens is too large: 100000. This model supports at most 8192 completion tokens",
            400 to "Invalid 'size': image size must be one of 1024x1024, 1792x1024",
            400 to "Your request was rejected as a result of our safety system.",
            400 to "Invalid parameter: messages[0].content",
            400 to "requested 413 tokens of output",
            400 to "error code 4130",
            500 to "Internal server error",
            // Rate limit, auth and not-found never mean "too big".
            429 to "Request too large for gpt-4o in organization org-x on tokens per min (TPM): Limit 30000, Requested 50000.",
            429 to "请求过大",
            401 to "payload too large",
            403 to "image too large",
            404 to "413",
        )) {
            assertNull("$status $detail", kind(status, detail))
        }
    }

    // -- ladder --

    private val mb = 1024L * 1024

    @Test
    fun `the whole-request ladder steps 25, 8, 2, 0 MB`() {
        val sent = SentImages(count = 30, bytes = 24 * mb, largestBytes = 3 * mb)
        var l = RequestLimits.DEFAULT
        val seen = mutableListOf<Long>()
        while (true) {
            l = ImageBudgetLadder.next(l, Kind.PAYLOAD, sent) ?: break
            seen += l.totalBytes
        }
        assertEquals(listOf(8 * mb, 2 * mb, 0L), seen)
    }

    @Test
    fun `a step that would not change the request is skipped`() {
        val small = SentImages(count = 2, bytes = 3 * mb, largestBytes = 2 * mb)
        assertEquals(2 * mb, ImageBudgetLadder.next(RequestLimits.DEFAULT, Kind.PAYLOAD, small)!!.totalBytes)
        val tiny = SentImages(count = 1, bytes = 100_000, largestBytes = 100_000)
        assertEquals(0L, ImageBudgetLadder.next(RequestLimits.DEFAULT, Kind.PAYLOAD, tiny)!!.totalBytes)
    }

    @Test
    fun `nothing to drop means no retry`() {
        assertNull(ImageBudgetLadder.next(RequestLimits.DEFAULT, Kind.PAYLOAD, SentImages.NONE))
        assertNull(ImageBudgetLadder.next(RequestLimits.DEFAULT, Kind.IMAGE, SentImages.NONE))
        val zero = RequestLimits.DEFAULT.copy(totalBytes = 0L)
        assertNull(ImageBudgetLadder.next(zero, Kind.PAYLOAD, SentImages(1, 10, 10)))
    }

    @Test
    fun `one image too large lowers the per-image cap first`() {
        val sent = SentImages(count = 5, bytes = 12 * mb, largestBytes = 4 * mb)
        val first = ImageBudgetLadder.next(RequestLimits.DEFAULT, Kind.IMAGE, sent)!!
        assertEquals(RequestLimits.DEFAULT.copy(perImageBytes = 2 * mb), first)
        val second = ImageBudgetLadder.next(first, Kind.IMAGE, sent.copy(largestBytes = 2 * mb))!!
        assertEquals(512 * 1024L, second.perImageBytes)
        assertEquals("total untouched while the per-image cap still helps", RequestLimits.DEFAULT.totalBytes, second.totalBytes)
        // Every remaining image is under 512 KB: the total steps next.
        val third = ImageBudgetLadder.next(second, Kind.IMAGE, sent.copy(bytes = 3 * mb, largestBytes = 400_000))!!
        assertEquals(2 * mb, third.totalBytes)
    }

    // -- the planner --

    private fun img(bytes: Long) = ImageBudget.BudgetImage(ByteArray(1), null, "image/jpeg", wireBytes = bytes)

    @Test
    fun `keep-20 sends only the newest 20 images`() {
        val images = List(25) { img(1000) }
        val plan = ImageBudget.planRequestBudget(images, maxCount = ImageBudget.MAX_REQUEST_IMAGES)
        assertEquals(20, plan.keptCount)
        assertEquals((0 until 5).toSet(), plan.droppedIndices)
        assertEquals("dropped for the count, not the bytes", plan.droppedIndices, plan.droppedForCount)
        assertTrue(ImageBudget.olderImagePlaceholder("/p", 20).contains("only the newest 20 images"))
    }

    @Test
    fun `a per-image cap drops only the oversized image`() {
        val images = listOf(img(100_000), img(3 * mb), img(200_000))
        val plan = ImageBudget.planRequestBudget(images, perImageBytes = 2 * mb)
        assertEquals(setOf(1), plan.droppedIndices)
        assertEquals(200_000L, plan.largestKeptBytes)
        assertTrue(plan.droppedForCount.isEmpty())
    }

    @Test
    fun `a zero budget sends no image, and a placeholder image does not count`() {
        val images = listOf(img(0), img(1000), img(2000))
        val plan = ImageBudget.planRequestBudget(images, maxBytes = 0L)
        assertEquals(0, plan.keptCount)
        assertEquals(setOf(1, 2), plan.droppedIndices)
        val keep1 = ImageBudget.planRequestBudget(images, maxCount = 1)
        assertEquals(setOf(1), keep1.droppedIndices)
    }

    @Test
    fun `the placeholder names a lowered budget and keeps the default wording`() {
        assertTrue(ImageBudget.elidedImagePlaceholder("/p").startsWith("[image elided to fit 25MB request budget."))
        val lowered = ImageBudget.elidedImagePlaceholder("/p", RequestLimits.DEFAULT.copy(totalBytes = 8 * mb))
        assertTrue(lowered, lowered.contains("the 8MB request budget, lowered after the provider refused"))
        assertEquals("25MB, 512KB per image", ImageBudget.budgetLabel(RequestLimits.DEFAULT.copy(perImageBytes = 512 * 1024L)))
        assertEquals("0MB", ImageBudget.budgetLabel(RequestLimits(totalBytes = 0L)))
    }

    /** Drift guard: the agent loop recovers on the same model and never falls back for a size refusal. */
    @Test
    fun `the agent loop steps the ladder before the fallback decision`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val branch = vm.substringAfter("val sizeKind = com.openminis.app.data.RequestTooLargeGuard.classify(")
            .substringBefore("val isFallbackableError =")
        assertTrue(branch.contains("ImageBudgetLadder.next(limitsNow, sizeKind, lastSentImages)"))
        assertTrue(branch.contains("imageLimitsBySession[activeSessionId] = lowered"))
        assertTrue(branch.contains("continue"))
        assertTrue(branch.contains("R.string.request_too_large_final_error"))
        assertTrue(vm.contains("lastSentImages = requestContext.diagnostics.sentImages"))
        assertTrue(vm.contains("imageLimits = ::currentImageLimits,"))
        // .../src/main/java/com/openminis/app -> .../src/main
        val mainDir = ProductionSources.mainRoot()!!.parentFile.parentFile.parentFile.parentFile
        for (locale in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = java.io.File(mainDir, "res/$locale/strings.xml").readText()
            for (k in listOf("request_too_large_images_reduced", "request_too_large_image_dropped", "request_too_large_final_error")) {
                assertTrue("$k in $locale", xml.contains("name=\"$k\""))
            }
        }
    }
}
