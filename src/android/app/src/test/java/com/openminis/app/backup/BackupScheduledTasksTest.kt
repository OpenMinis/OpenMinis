package com.openminis.app.backup

import com.openminis.app.scheduled.ScheduledRepeatMode
import com.openminis.app.scheduled.ScheduledTargetMode
import com.openminis.app.scheduled.ScheduledTask
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BackupScheduledTasksTest {
    @Test
    fun `scheduled tasks is a backupable non-file-tree Android category`() {
        assertEquals("scheduled_tasks", BackupCategory.SCHEDULED_TASKS.key)
        assertTrue(BackupCategory.SCHEDULED_TASKS in BackupCategory.backupable)
        assertFalse(BackupCategory.SCHEDULED_TASKS.carriesFileTree)
        assertEquals(BackupCategory.SCHEDULED_TASKS, BackupCategory.fromKey("scheduled_tasks"))
    }

    @Test
    fun `task store json survives backup round trip with portable references`() {
        val task = ScheduledTask(
            id = "task-id",
            label = "Follow up",
            timeOfDayHour = 8,
            timeOfDayMinute = 30,
            repeatMode = ScheduledRepeatMode.WEEKDAYS,
            prompt = "Check the plan",
            targetMode = ScheduledTargetMode.AppendToSession("portable-session-id"),
            modelBinding = "{\"type\":\"group\",\"groupId\":\"portable-group-id\"}",
            enabled = true,
        )
        val restored = ScheduledTask.fromJson(task.toJson())
        assertEquals(task.id, restored.id)
        assertEquals(task.label, restored.label)
        assertEquals(task.repeatMode, restored.repeatMode)
        assertEquals(task.targetMode, restored.targetMode)
        assertEquals(task.modelBinding, restored.modelBinding)
        assertTrue(restored.enabled)
    }

    @Test
    fun `legacy scheduled task json reads unchanged`() {
        val task = ScheduledTask.fromJson(org.json.JSONObject(
            """{"id":"old","label":"Old","hour":9,"minute":0,"repeatMode":"ONCE","prompt":"legacy"}""",
        ))
        assertEquals("old", task.id)
        assertEquals(ScheduledTargetMode.NewSession, task.targetMode)
        assertNull(task.modelBinding)
        assertTrue(task.enabled)
    }
}
