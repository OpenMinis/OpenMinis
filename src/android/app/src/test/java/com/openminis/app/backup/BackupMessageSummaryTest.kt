package com.openminis.app.backup

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-message-summary] The inbox is its own backup category: normal chat
 * backups never carry it, and its wire key must remain stable.
 */
class BackupMessageSummaryTest {

    @Test
    fun `category key is stable and carries files`() {
        assertEquals("message_summary", BackupCategory.MESSAGE_SUMMARY.key)
        assertTrue(BackupCategory.MESSAGE_SUMMARY.carriesFileTree)
        assertEquals(
            BackupCategory.MESSAGE_SUMMARY,
            BackupCategory.fromKey("message_summary"),
        )
    }

    @Test
    fun `category is offered in a new backup`() {
        assertTrue(BackupCategory.MESSAGE_SUMMARY in BackupCategory.backupable)
    }

    @Test
    fun `unknown keys decode as null`() {
        assertNull(BackupCategory.fromKey("not_a_category"))
    }
}
