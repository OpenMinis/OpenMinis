package com.openminis.app.provider

import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMResponse
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LLMProviderConcurrencyGateTest {

    @Test
    fun `stream is cold and cancellation releases its request permit`() = runBlocking {
        val scheduler = ModelRequestConcurrency.scheduler
        val instanceId = "provider-instance-test"
        val originalLimit = scheduler.currentLimit(instanceId)
        scheduler.updateLimit(instanceId, 2)

        val streamStarted = CompletableDeferred<Unit>()
        val firstSendStarted = CompletableDeferred<Unit>()
        val releaseFirstSend = CompletableDeferred<Unit>()
        val secondSendStarted = CompletableDeferred<Unit>()
        val provider = BlockingProvider(streamStarted, firstSendStarted, releaseFirstSend, secondSendStarted)

        try {
            val coldStream = provider.streamMessage(
                emptyList(), null, maxTokens = 16, origin = RequestOrigin.HELPER,
            )
            assertFalse(streamStarted.isCompleted)

            val streamCollector = launch(start = CoroutineStart.UNDISPATCHED) {
                coldStream.collect { }
            }
            withTimeout(TEST_TIMEOUT_MS) { streamStarted.await() }

            val firstSend = launch(start = CoroutineStart.UNDISPATCHED) {
                provider.sendMessage(emptyList(), null, maxTokens = 16, origin = RequestOrigin.HELPER)
            }
            withTimeout(TEST_TIMEOUT_MS) { firstSendStarted.await() }

            val queuedSend = launch(start = CoroutineStart.UNDISPATCHED) {
                provider.sendMessage(emptyList(), null, maxTokens = 16, origin = RequestOrigin.HELPER)
            }
            assertFalse(secondSendStarted.isCompleted)

            streamCollector.cancelAndJoin()
            withTimeout(TEST_TIMEOUT_MS) { secondSendStarted.await() }
            queuedSend.join()

            releaseFirstSend.complete(Unit)
            firstSend.join()
            assertTrue(secondSendStarted.isCompleted)
        } finally {
            releaseFirstSend.complete(Unit)
            scheduler.updateLimit(instanceId, originalLimit)
        }
    }

    private class BlockingProvider(
        private val streamStarted: CompletableDeferred<Unit>,
        private val firstSendStarted: CompletableDeferred<Unit>,
        private val releaseFirstSend: CompletableDeferred<Unit>,
        private val secondSendStarted: CompletableDeferred<Unit>,
    ) : LLMProvider {
        override val name: String = "test"
        override var model: LLMModel = LLMModel("test-model", "Test", "Test")
        override var concurrencyInstanceId: String = "provider-instance-test"
        private var sendCount = 0

        override suspend fun sendMessageClamped(
            messages: List<LLMMessage>,
            systemPrompt: String?,
            maxTokens: Int,
            temperature: Double?,
            imageParts: List<LLMMessage.ImagePart>,
            tools: List<AgentToolDefinition>,
            thinkingLevel: ThinkingLevel,
        ): LLMResponse {
            sendCount += 1
            if (sendCount == 1) {
                firstSendStarted.complete(Unit)
                releaseFirstSend.await()
            } else {
                secondSendStarted.complete(Unit)
            }
            return LLMResponse("ok", "stop", null)
        }

        override fun streamMessageClamped(
            messages: List<LLMMessage>,
            systemPrompt: String?,
            maxTokens: Int,
            temperature: Double?,
            imageParts: List<LLMMessage.ImagePart>,
            tools: List<AgentToolDefinition>,
            thinkingLevel: ThinkingLevel,
        ): Flow<LLMStreamChunk> = flow {
            streamStarted.complete(Unit)
            awaitCancellation()
        }
    }

    companion object {
        private const val TEST_TIMEOUT_MS = 2_000L
    }
}
