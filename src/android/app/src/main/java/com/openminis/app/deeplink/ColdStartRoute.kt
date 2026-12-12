package com.openminis.app.deeplink

/**
 * [FIX-261119-21] Where a cold start from a link mounts the nav host, and
 * what the chat opened there should do on its first frame (OpenMinis#585).
 *
 * This is decided ONCE per launch. It used to be worked out in the body of
 * the navigation composable, so every recomposition made a new draft id and
 * wrote the pending action again: the nav host got a new start destination,
 * rebuilt its graph and mounted another new chat, and that chat consumed the
 * re-written action - a camera activity every 0.7 s on a Pixel 6, one on top
 * of the other, and a chat screen that never stopped sliding in.
 *
 * Pure, so the "once" is a unit test: [plan] is a function of the link and
 * the id it is handed, and [seed] is the only side effect.
 */
internal object ColdStartRoute {

    /** [route] is the nav host's start destination; the rest is what to hand the chat. */
    data class Plan(
        val route: String,
        val chatAction: DeepLinkCoordinator.ChatAction? = null,
        val htmlPreview: DeepLinkAction.OpenHtmlPreview? = null,
    )

    /** Null when [link] does not choose the start destination (the session list, or a link navigated to later). */
    fun plan(link: DeepLinkAction?, newDraftId: () -> String): Plan? = when (link) {
        is DeepLinkAction.OpenHtmlPreview -> Plan(chatRoute(link.sessionId), htmlPreview = link)
        is DeepLinkAction.NewVoiceChat -> Plan(chatRoute(newDraftId()), DeepLinkCoordinator.ChatAction.START_VOICE)
        is DeepLinkAction.NewCameraChat -> Plan(chatRoute(newDraftId()), DeepLinkCoordinator.ChatAction.OPEN_CAMERA)
        is DeepLinkAction.NewChat -> Plan(chatRoute(newDraftId()))
        else -> null
    }

    /** Hand the chat what [plan] asks for. Call it once, where the plan is made. */
    fun seed(plan: Plan) {
        plan.chatAction?.let(DeepLinkCoordinator::setPendingChatAction)
        plan.htmlPreview?.let { DeepLinkCoordinator.setPendingHtmlPreview(it.sessionId, it.resourcePath, it.title) }
    }

    fun newDraftId(): String = "__new__${java.util.UUID.randomUUID()}"

    // Same string as ui.navigation.Routes.chat; kept here so this file needs no UI type.
    private fun chatRoute(sessionId: String): String = "chat/$sessionId"
}
