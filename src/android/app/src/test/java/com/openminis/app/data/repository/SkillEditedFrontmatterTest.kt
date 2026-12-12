package com.openminis.app.data.repository

import com.openminis.app.data.repository.SkillRepository.Companion.editedFrontmatter
import com.openminis.app.data.repository.SkillRepository.Companion.parseSkillMd
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [FIX-261031-06, GH #267] A name or description edited in SKILL.md outside
 * the app (shell, editor, the agent) reaches the skills list on the next load.
 * Before, only a BLANK stored name was refreshed, so changing `name:` to a
 * Chinese title kept showing the old English one.
 */
class SkillEditedFrontmatterTest {

    private fun md(name: String, description: String = "Does things") =
        parseSkillMd("---\nname: $name\ndescription: $description\n---\nBody\n")

    @Test
    fun `a name changed in SKILL_md replaces the stored one`() {
        assertEquals(
            "网页摘要" to "Does things",
            editedFrontmatter("web-summary", "Does things", md("网页摘要")),
        )
    }

    @Test
    fun `a description changed in SKILL_md replaces the stored one`() {
        assertEquals(
            "web-summary" to "Summarises a page",
            editedFrontmatter("web-summary", "Does things", md("web-summary", "Summarises a page")),
        )
    }

    @Test
    fun `a matching row writes nothing`() {
        assertNull(editedFrontmatter("web-summary", "Does things", md("web-summary")))
    }

    @Test
    fun `an unreadable or mid-edit file changes nothing`() {
        assertNull(editedFrontmatter("web-summary", "Does things", null))
        // No closing fence yet: parseSkillMd gives null.
        assertNull(editedFrontmatter("web-summary", "Does things", parseSkillMd("---\nname: half")))
    }

    @Test
    fun `a blank parsed description keeps the stored one`() {
        val parsed = parseSkillMd("---\nname: 网页摘要\n---\nBody\n")
        assertEquals("网页摘要" to "Does things", editedFrontmatter("web-summary", "Does things", parsed))
    }
}
