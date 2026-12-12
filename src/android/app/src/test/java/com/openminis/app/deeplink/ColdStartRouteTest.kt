package com.openminis.app.deeplink

import com.openminis.app.ui.navigation.Routes
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261119-21] OpenMinis#585: a cold start from a quick action opens one chat and fires its action once. */
class ColdStartRouteTest {

    @After
    fun tearDown() {
        DeepLinkCoordinator.consumePendingChatAction()
        DeepLinkCoordinator.consumePendingHtmlPreview()
    }

    private var ids = 0
    private fun nextId() = "__new__id-${++ids}"

    @Test
    fun `each quick action opens a new draft chat with its own action`() {
        assertEquals(
            ColdStartRoute.Plan(Routes.chat("__new__id-1"), DeepLinkCoordinator.ChatAction.START_VOICE),
            ColdStartRoute.plan(DeepLinkAction.NewVoiceChat, ::nextId),
        )
        assertEquals(
            ColdStartRoute.Plan(Routes.chat("__new__id-2"), DeepLinkCoordinator.ChatAction.OPEN_CAMERA),
            ColdStartRoute.plan(DeepLinkAction.NewCameraChat, ::nextId),
        )
        assertEquals(ColdStartRoute.Plan(Routes.chat("__new__id-3")), ColdStartRoute.plan(DeepLinkAction.NewChat, ::nextId))
    }

    @Test
    fun `a pinned page opens its own chat and no draft id is made`() {
        val link = DeepLinkAction.OpenHtmlPreview("s-1", "out/index.html", "Page")
        assertEquals(ColdStartRoute.Plan(Routes.chat("s-1"), htmlPreview = link), ColdStartRoute.plan(link, ::nextId))
        assertEquals(0, ids)
    }

    @Test
    fun `other links and no link leave the start destination alone`() {
        for (link in listOf(null, DeepLinkAction.Unknown, DeepLinkAction.OpenSession("s-1"), DeepLinkAction.OpenTerminal(null))) {
            assertNull("$link", ColdStartRoute.plan(link, ::nextId))
        }
        assertEquals("no id is drawn for them", 0, ids)
    }

    @Test
    fun `the draft id has the form the chat screen treats as a new chat`() {
        assertTrue(ColdStartRoute.newDraftId().startsWith("__new__"))
        assertFalse(ColdStartRoute.newDraftId() == ColdStartRoute.newDraftId())
    }

    @Test
    fun `planning alone writes nothing - only seed hands the action over`() {
        ColdStartRoute.plan(DeepLinkAction.NewCameraChat, ::nextId)
        assertNull(DeepLinkCoordinator.pendingChatAction.value)
    }

    /**
     * The report's loop, without the UI: the chat consumes the action, then
     * the navigation composable recomposes any number of times. Recomposition
     * reads the plan made at launch; it does not plan or seed again.
     */
    @Test
    fun `seeded once - after the chat consumed the action nothing writes it back`() {
        val plan = ColdStartRoute.plan(DeepLinkAction.NewCameraChat, ::nextId)!!
        ColdStartRoute.seed(plan)
        assertEquals(DeepLinkCoordinator.ChatAction.OPEN_CAMERA, DeepLinkCoordinator.consumePendingChatAction())
        var launches = 1
        repeat(50) {
            // What a recomposition does now: read the remembered route.
            assertEquals(Routes.chat("__new__id-1"), plan.route)
            if (DeepLinkCoordinator.consumePendingChatAction() != null) launches++
        }
        assertEquals("the camera is opened once", 1, launches)
        assertEquals("one draft id for the whole launch", 1, ids)
    }

    @Test
    fun `a pinned page's preview is handed over once`() {
        val link = DeepLinkAction.OpenHtmlPreview("s-1", "out/index.html", "Page")
        ColdStartRoute.seed(ColdStartRoute.plan(link, ::nextId)!!)
        assertTrue(DeepLinkCoordinator.consumePendingHtmlPreview() != null)
        assertNull(DeepLinkCoordinator.consumePendingHtmlPreview())
    }

    /** The navigation composable must keep the plan across recompositions; pinned at the source. */
    @Test
    fun `the navigation composable plans inside rememberSaveable and nowhere else`() {
        val nav = File("src/main/java/com/openminis/app/ui/navigation/AppNavigation.kt").readText()
        val block = nav.substringAfter("val startDestination: String = androidx.compose.runtime.saveable.rememberSaveable {").substringBefore("\n    }\n")
        assertTrue(block.contains("ColdStartRoute") && block.contains(".plan(initialDeepLink") && block.contains("::seed"))
        assertEquals("one place plans", 1, Regex("""ColdStartRoute\s*\.plan\(""").findAll(nav.replace("\n", " ").replace(Regex(" +"), " ")).count())
        // Nothing in a composable body may write the pending action or draw a start id.
        val body = nav.substringAfter("fun AppNavigation(").substringBefore("NavHost(")
        assertFalse(body.contains("setPendingChatAction"))
        assertFalse(body.contains("setPendingHtmlPreview"))
        // (Launch-setting navigation above it draws ids inside an effect, which runs once.)
        assertFalse(body.substringAfter("App-icon quick action cold start").contains("UUID.randomUUID()"))
    }
}
