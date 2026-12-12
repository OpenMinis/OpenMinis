package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-04] Found while checking the skill pages on the Pixel 4a in
 * Chinese: the detail page said "上次修改 just now", its section headers read
 * "DESCRIPTION" / "FILES", and both delete dialogs said "Delete <name>?" /
 * "Delete" - English literals in the screen, although translated strings
 * for all of them already exist (time_*, skill_detail_section_*,
 * skill_delete_confirm_title, common_delete).
 */
class SkillDetailLocalizedTextTest {

    private val screen = ProductionSources.read("ui/settings/SkillsManagementScreen.kt")

    @Test fun `no English literals for the modified time, the section headers or the delete dialogs`() {
        for (literal in listOf(
            "\"just now\"", "min ago\"", "hr ago\"", "days ago\"",
            "header = \"Description\"", "header = \"Files\"",
            "Text(\"Delete \${", "Text(\"Delete\",",
        )) {
            assertFalse("SkillsManagementScreen still has $literal", screen.contains(literal))
        }
    }

    @Test fun `they read the existing translated strings`() {
        assertTrue(screen.contains("context.getString(R.string.time_just_now)"))
        assertTrue(screen.contains("context.getString(R.string.time_minutes_ago, minutes.toInt())"))
        assertTrue(screen.contains("context.getString(R.string.time_hours_ago, hours.toInt())"))
        assertTrue(screen.contains("header = stringResource(R.string.skill_detail_section_description)"))
        assertTrue(screen.contains("header = stringResource(R.string.skill_detail_section_files)"))
        assertEquals("both delete dialogs", 2, screen.split("stringResource(R.string.skill_delete_confirm_title,").size - 1)
        assertEquals("both confirm buttons", 2, screen.split("Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)").size - 1)
    }
}
