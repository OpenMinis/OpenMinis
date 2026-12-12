package com.openminis.app.sandbox.offload

import com.openminis.app.MinisApp
import com.openminis.app.debug.HeadlessChatRunner
import com.openminis.app.scheduled.ScheduledModelSource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * [FEAT-261125-42] What `minis-sessions-cli send` needs from the app: the
 * models `--model` may name, a new chat bound to one of them, and the
 * programmatic prompt channel. The handler's tests pass their own.
 */
internal class SessionsSendPort(
    /** The model entries and groups, or null while the model settings are not loaded. */
    val models: () -> Pair<List<ScheduledModelSource.EntryRef>, List<ScheduledModelSource.GroupRef>>?,
    /**
     * A new chat bound to [ScheduledModelSource.Resolved] (null: the default
     * model group, as a chat the user starts). Null when no model is configured.
     */
    val createSession: suspend (ScheduledModelSource.Resolved?) -> NewSession?,
    /** Hand the prompt to the chat without waiting for the answer. */
    val prompt: suspend (sessionId: String, text: String) -> HeadlessChatRunner.PromptResult,
    /**
     * [FIX-261130-02] `retry`: re-run the chat from this user message (its
     * database id) without waiting - the same path a scheduled rerun fires
     * through. Null: `retry` answers `unavailable`.
     */
    val retry: (suspend (sessionId: String, messageId: String) -> HeadlessChatRunner.PromptResult)? = null,
) {
    /** [modelName]: the group's name for a group binding, the model's for an entry. */
    data class NewSession(val id: String, val modelName: String)

    companion object {
        /** A session row's `source` for a chat this command started (iOS: "cli"). */
        const val SOURCE = "cli"

        fun forApp(app: MinisApp) = SessionsSendPort(
            models = {
                val repo = app.providerRepository
                repo.config.value.let { cfg ->
                    ScheduledModelSource.entryRefs(cfg.modelEntries, repo.allVisibleEntries()) to
                        ScheduledModelSource.groupRefs(cfg.modelGroups)
                }
            },
            createSession = { model -> createSession(app, model) },
            prompt = { sid, text ->
                HeadlessChatRunner.prompt(
                    context = app, sessionId = sid, text = text, wait = false, timeoutMs = 0L,
                )
            },
            retry = { sid, mid ->
                HeadlessChatRunner.retry(
                    context = app, sessionId = sid, messageId = mid, wait = false, timeoutMs = 0L,
                )
            },
        )

        /**
         * The same session a scheduled task with `--target new` starts
         * (ScheduledAgentRunner.resolveSessionId): a group binding leaves the
         * model to the group - its routing and fallback apply to every turn -
         * and the row's model id is only the seed shown until the chat loads.
         */
        private suspend fun createSession(app: MinisApp, model: ScheduledModelSource.Resolved?): NewSession? =
            withContext(Dispatchers.IO) {
                val repo = app.providerRepository
                val cfg = repo.config.value
                val entry = model?.entryId?.let { id -> cfg.modelEntries.firstOrNull { it.id == id } }
                val groupId = model?.groupId
                    ?: if (model == null) repo.defaultPrimaryGroupId?.takeIf { gid -> cfg.modelGroups.any { it.id == gid } } else null
                val group = groupId?.let { repo.group(it) }
                val seed = entry?.baseModel?.id
                    ?: group?.let { repo.availableMemberEntries(it).firstOrNull()?.baseModel?.id }
                    // [OpenMinis#647] Nothing named and no usable default
                    // group: refuse. The first visible entry used to be
                    // seeded here, billing a model nobody chose.
                    ?: return@withContext null
                val binding = model?.bindingJson ?: group?.let { """{"type":"group","groupId":"${it.id}"}""" }
                val session = app.chatRepository.createSession(
                    modelId = seed,
                    title = null,
                    memoryEnabled = com.openminis.app.data.MemoryGlobalPrefs.isGlobalEnabled(app),
                )
                app.chatRepository.dao.updateSource(session.id, SOURCE)
                if (binding != null) app.chatRepository.updateSessionBinding(session.id, binding, seed)
                NewSession(session.id, group?.name ?: entry?.model?.displayName ?: seed)
            }
    }
}
