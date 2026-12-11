package com.openminis.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-no-implicit-model-fallback] Guard rails for the "no default model
 * → an expensive one got picked" incident.
 *
 * A chat may only run on a model the user chose: either a group binding (which
 * may switch WITHIN the group) or a single entry (which may not switch at all).
 * When no default is configured, the session must open unset and fail its first
 * send — no last-used / newest-provider / first-visible substitution anywhere,
 * including scheduled tasks and headless sessions.
 *
 * These are source assertions because the paths live in a ViewModel / runner
 * that need a live Android app to instantiate. They are intentionally narrow:
 * each one names the exact construct whose REMOVAL is the fix, so a future
 * refactor cannot quietly reintroduce it.
 */
class NoImplicitModelFallbackTest {

    private val viewModel by lazy {
        ProductionSources.read("ui/chat/ChatViewModel.kt")
    }

    private val scheduledRunner by lazy {
        ProductionSources.read("scheduled/ScheduledAgentRunner.kt")
    }

    private val headlessRunner by lazy {
        ProductionSources.read("debug/HeadlessChatRunner.kt")
    }

    private val taskEditor by lazy {
        ProductionSources.read("ui/scheduled/ScheduledTaskEditScreen.kt")
    }

    @Test
    fun `new-chat last-used and newest-provider fallbacks are gone`() {
        assertFalse(
            "applyNewChatDefaultModel must not exist: it silently picked a model",
            viewModel.contains("private fun applyNewChatDefaultModel("),
        )
        assertFalse(
            "new chats must not consult lastUsedVisibleEntry",
            viewModel.contains("lastUsedVisibleEntry()"),
        )
        assertFalse(
            "new chats must not consult newestProviderNewestTextEntry",
            viewModel.contains("newestProviderNewestTextEntry()"),
        )
    }

    @Test
    fun `single-entry sessions have no fallback chain at all`() {
        assertFalse(
            "directEntryFallbackCandidates routed a pinned model into the default group",
            viewModel.contains("directEntryFallbackCandidates("),
        )
        assertTrue(
            "buildFallbackProviders must return an empty chain when no group is bound",
            viewModel.contains("val groupId = _selectedGroupId.value ?: return emptyList()"),
        )
    }

    @Test
    fun `sending with no model is rejected instead of borrowing one`() {
        assertTrue(
            viewModel.contains("return SubmitOutcome.Rejected(\"model_unavailable\")"),
        )
        assertTrue(
            viewModel.contains("chat_error_model_unset"),
        )
        assertFalse(
            "the old generic early-return must be gone",
            viewModel.contains("_error.value = \"No provider configured\""),
        )
    }

    @Test
    fun `scheduled tasks create an unset session rather than a first-visible one`() {
        assertFalse(
            "the first-visible seed must be gone",
            scheduledRunner.contains("allVisibleEntries().firstOrNull()?.baseModel"),
        )
        assertFalse(
            "a task with no model must not abort before the session error is surfaced",
            scheduledRunner.contains("no provider — abort"),
        )
        assertTrue(
            "the seed falls back to the empty sentinel",
            scheduledRunner.contains("?: \"\""),
        )
        assertTrue(
            "the app default is the only implicit source, and only as a group binding",
            scheduledRunner.contains("app.providerRepository.defaultPrimaryGroupId"),
        )
    }

    @Test
    fun `headless sessions do not guess a model`() {
        assertFalse(
            headlessRunner.contains("allVisibleEntries().firstOrNull()?.baseModel"),
        )
        assertTrue(
            "ensureSession uses the empty sentinel",
            headlessRunner.contains("val resolvedModel = modelId ?: \"\""),
        )
        assertTrue(
            "the readiness wait also observes the unavailable state",
            headlessRunner.contains("vm.modelUnavailable"),
        )
    }

    @Test
    fun `picking a member inside a group keeps the group binding`() {
        assertTrue(
            "task editor group-member picks must write type=group + lastEntryId",
            taskEditor.contains(
                """{"type":"group","groupId":"${'$'}groupId","lastEntryId":"${'$'}entryId"}""",
            ),
        )
    }
}
