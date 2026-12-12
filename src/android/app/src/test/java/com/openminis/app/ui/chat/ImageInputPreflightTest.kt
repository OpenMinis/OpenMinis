package com.openminis.app.ui.chat

import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMModel
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-image-path-metadata] Only the REACTIVE half survives: the
 * blocking `check()`/`Verdict` was removed along with the send-time gate, so
 * the tests that pinned it went with it. What is left never blocks a send —
 * it recognises a 400 that an image likely caused, so the user gets an
 * actionable hint instead of the bare upstream string.
 */
class ImageInputPreflightTest {

    private fun model(provider: String, inputs: List<String>?) =
        LLMModel(id = "m", displayName = "M", provider = provider, inputModalities = inputs)

    @Test
    fun `a provider 400 on a request that carried images reads as an image rejection`() {
        assertTrue(ImageInputPreflight.isLikelyImageRejection(LLMError.ProviderError("bad request", httpStatus = 400), sentImageCount = 1))
    }

    @Test
    fun `other statuses, no images, or non-provider errors are not flagged`() {
        assertFalse(ImageInputPreflight.isLikelyImageRejection(LLMError.ProviderError("boom", httpStatus = 500), 1))
        assertFalse(ImageInputPreflight.isLikelyImageRejection(LLMError.ProviderError("bad request", httpStatus = 400), 0))
        assertFalse(ImageInputPreflight.isLikelyImageRejection(LLMError.ProviderError("no status"), 1))
        assertFalse(ImageInputPreflight.isLikelyImageRejection(IllegalStateException("x"), 1))
    }

    /** [FIX-261029-04] Too big is not "cannot take images": the too-large ladder explains it. */
    @Test
    fun `a size refusal is not read as an image rejection`() {
        val err = LLMError.ProviderError("image exceeds 5 MB maximum: 6291456 bytes > 5242880 bytes", httpStatus = 400)
        assertFalse(ImageInputPreflight.isLikelyImageRejection(err, 3))
        assertFalse(ImageInputPreflight.isLikelyImageRejection(LLMError.ProviderError("请求体过大", httpStatus = 400), 3))
    }
}
