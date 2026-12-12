package com.openminis.app.ui.scheduled

import com.openminis.app.ui.navigation.Routes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.net.URLDecoder

/**
 * [FEAT-261126-02] Home list long-press > Schedule > <mode> opens the new-task
 * editor with that chat and mode preselected.
 */
class ScheduledTaskPrefillTest {

    private fun parseQuery(route: String): Map<String, String> =
        route.substringAfter('?', "").split('&').filter { it.isNotEmpty() }.associate {
            val (k, v) = it.split('=', limit = 2)
            k to URLDecoder.decode(v, "UTF-8")
        }

    private fun msg(id: String, at: Long) = ScheduledTasksViewModel.MessageOption(id, "p-$id", at)

    @Test
    fun `submenu lists the four modes in order, each with its own label`() {
        val kinds = ScheduledTaskPrefill.menuItems.map { it.first }
        assertEquals(
            listOf(
                ScheduledTargetKind.FOLLOW_UP, ScheduledTargetKind.RERUN,
                ScheduledTargetKind.AGENT, ScheduledTargetKind.NEW,
            ),
            kinds,
        )
        assertEquals(4, ScheduledTaskPrefill.menuItems.map { it.second }.toSet().size)
    }

    @Test
    fun `route carries kind and chat and decodes back for every mode`() {
        val ids = listOf("3f1c2a9e-0000-4c1d-9e2b-abcdef012345", "odd id & more=1/x")
        for (kind in ScheduledTargetKind.entries) for (sid in ids) {
            val route = ScheduledTaskPrefill.newTaskRoute(kind, sid)
            assertTrue(route, route.startsWith("scheduled_tasks/edit?"))
            val q = parseQuery(route)
            assertEquals(route, kind, ScheduledTargetKind.fromRoute(q["targetKind"]))
            assertEquals(route, sid, q["sessionId"])
            assertNull(route, q["taskId"])
        }
    }

    @Test
    fun `route without a chat omits sessionId`() {
        val q = parseQuery(ScheduledTaskPrefill.newTaskRoute(ScheduledTargetKind.FOLLOW_UP, null))
        assertEquals(setOf("targetKind"), q.keys)
        val q2 = parseQuery(ScheduledTaskPrefill.newTaskRoute(ScheduledTargetKind.AGENT, "  "))
        assertEquals(setOf("targetKind"), q2.keys)
    }

    @Test
    fun `editor route pattern declares the prefill arguments next to taskId`() {
        val p = Routes.SCHEDULED_TASK_EDIT
        assertTrue(p, p.startsWith("scheduled_tasks/edit?"))
        for (arg in listOf("taskId", "targetKind", "sessionId")) assertTrue(p, "$arg={$arg}" in p)
        // Existing callers are unchanged.
        assertEquals("scheduled_tasks/edit", Routes.scheduledTaskEdit(null))
        assertEquals("scheduled_tasks/edit?taskId=t1", Routes.scheduledTaskEdit("t1"))
    }

    @Test
    fun `fromRoute falls back to NEW for missing or unknown values`() {
        for (v in listOf(null, "", "   ", "bogus", "follow-up", "4")) {
            assertEquals("[$v]", ScheduledTargetKind.NEW, ScheduledTargetKind.fromRoute(v))
        }
        assertEquals(ScheduledTargetKind.RERUN, ScheduledTargetKind.fromRoute("RERUN"))
        assertEquals(ScheduledTargetKind.FOLLOW_UP, ScheduledTargetKind.fromRoute("Follow_Up"))
        assertEquals(ScheduledTargetKind.AGENT, ScheduledTargetKind.fromRoute(" agent "))
    }

    @Test
    fun `prefill is ignored when editing an existing task`() {
        for (kind in ScheduledTargetKind.entries) {
            assertNull(ScheduledTaskPrefill.resolve("task-1", kind, "s1"))
        }
    }

    @Test
    fun `new task takes the mode, and the chat unless it is a new-chat task`() {
        assertEquals(
            ScheduledTaskPrefill.Prefill(ScheduledTargetKind.NEW, null),
            ScheduledTaskPrefill.resolve(null, ScheduledTargetKind.NEW, "s1"),
        )
        for (kind in listOf(ScheduledTargetKind.FOLLOW_UP, ScheduledTargetKind.RERUN, ScheduledTargetKind.AGENT)) {
            assertEquals(ScheduledTaskPrefill.Prefill(kind, "s1"), ScheduledTaskPrefill.resolve(null, kind, "s1"))
            assertEquals(ScheduledTaskPrefill.Prefill(kind, null), ScheduledTaskPrefill.resolve(null, kind, " "))
            assertEquals(ScheduledTaskPrefill.Prefill(kind, null), ScheduledTaskPrefill.resolve(null, kind, null))
        }
        // No arguments at all: the "+" button's plain new task.
        assertEquals(
            ScheduledTaskPrefill.Prefill(ScheduledTargetKind.NEW, null),
            ScheduledTaskPrefill.resolve(null, ScheduledTargetKind.fromRoute(null), null),
        )
    }

    @Test
    fun `re-run starts on the chat's latest user message`() {
        assertEquals("c", ScheduledTaskPrefill.defaultRerunMessage(listOf(msg("a", 1), msg("b", 2), msg("c", 3)))?.id)
        // Out of order: latest by time, not by position.
        assertEquals("b", ScheduledTaskPrefill.defaultRerunMessage(listOf(msg("a", 1), msg("b", 9), msg("c", 3)))?.id)
        // Same timestamp: the later one in the list.
        assertEquals("c", ScheduledTaskPrefill.defaultRerunMessage(listOf(msg("a", 1), msg("b", 5), msg("c", 5)))?.id)
    }

    @Test
    fun `re-run of a chat with no user message preselects nothing`() {
        assertNull(ScheduledTaskPrefill.defaultRerunMessage(emptyList()))
    }

    private fun src(rel: String): String {
        val roots = listOf("src/main/java/com/openminis/app", "app/src/main/java/com/openminis/app")
        return roots.map { File("$it/$rel") }.first { it.exists() }.readText()
    }

    @Test
    fun `editor applies the prefill only on the new-task path`() {
        val s = src("ui/scheduled/ScheduledTaskEditScreen.kt")
        val newBranch = s.indexOf("if (taskId == null) {")
        val prefill = s.indexOf("ScheduledTaskPrefill.resolve(taskId, initialTargetKind, initialSessionId)")
        val existing = s.indexOf("val existing = vm.get(taskId)")
        assertTrue(newBranch in 0 until prefill)
        assertTrue("prefill must run before the existing-task load returns", prefill < existing)
        assertTrue(s.substring(prefill, existing).contains("return@LaunchedEffect"))
        // Re-run preselects the default message and flags an empty chat.
        assertTrue(s.contains("ScheduledTaskPrefill.defaultRerunMessage(vm.listUserMessages(sid))"))
        assertTrue(s.contains("rerunNoMessages = pick == null"))
    }

    @Test
    fun `home menu offers Schedule on ordinary chats only and forwards the pick`() {
        val s = src("ui/sessions/SessionListScreen.kt")
        assertTrue(s.contains("if (onScheduleRequest != null && !session.isChild) {"))
        assertTrue(s.contains("ScheduledTaskPrefill.menuItems.forEach { (kind, labelRes) ->"))
        assertTrue(s.contains("onScheduleRequest(session.id, kind)"))
        assertEquals(2, Regex("onScheduleRequest = onScheduleSession,").findAll(s).count())
        val nav = src("ui/navigation/ChatSplitScaffold.kt")
        assertTrue(nav.contains("navController.safeNavigate(Routes.scheduledTaskNew(kind, sessionId))"))
    }
}
