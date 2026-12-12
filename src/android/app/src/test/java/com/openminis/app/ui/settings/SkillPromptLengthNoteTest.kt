package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import com.openminis.app.data.repository.SkillPromptText
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-04] SkillPromptText.lengthNote (still used to decide what is
 * over a limit) and [FEAT-261123-03] how Settings > Skills talks about the
 * limits: no orange "Description n/300" on any row or detail page, one
 * neutral note above the skills instead - shown only when a skill is
 * installed, foldable, numbers from SkillPromptText - like iOS e38f1eaa3
 * (OpenMinis/OpenMinis#606, limits from #531).
 */
class SkillPromptLengthNoteTest {

    @Test fun `triggers length counts the joined text, like iOS`() {
        assertEquals(0, SkillPromptText.triggersLength(emptyList()))
        assertEquals("invoice, 发票".length, SkillPromptText.triggersLength(listOf("invoice", "发票")))
        assertEquals(2 + 2, SkillPromptText.triggersLength(listOf("😀", "a")))
    }

    @Test fun `a note only when a limit is passed`() {
        assertNull(SkillPromptText.lengthNote("a".repeat(300), listOf("x".repeat(50))))
        val d = SkillPromptText.lengthNote("a".repeat(301), emptyList())!!
        assertEquals(301, d.descriptionLength)
        assertTrue(d.descriptionOver)
        assertFalse(d.triggersOver)
        val t = SkillPromptText.lengthNote("short", listOf("x".repeat(30), "y".repeat(30)))!!
        assertFalse(t.descriptionOver)
        assertTrue(t.triggersOver)
        assertEquals(62, t.triggersLength)
        assertEquals("CJK counts as one", 301, SkillPromptText.lengthNote("汉".repeat(301), emptyList())!!.descriptionLength)
    }

    @Test fun `no per-skill warning, one note above the skills with the numbers from the constants`() {
        val screen = ProductionSources.read("ui/settings/SkillsManagementScreen.kt")
        assertFalse("no per-skill note", screen.contains("SkillPromptLengthNote"))
        assertFalse("no orange", screen.contains("0xFFFF9500"))
        assertFalse("no warning icon", screen.contains("Icons.Default.Warning"))
        assertFalse(screen.contains("skill_prompt_limit_footer"))
        // Used once, inside the "a skill is installed" branch, before the Installed section.
        assertEquals(1, Regex("\\bSkillPromptLimitsNote\\(\\s*expanded =").findAll(screen).count())
        val use = screen.indexOf("SkillPromptLimitsNote(\n                expanded")
        val guard = screen.lastIndexOf("if (skills.isNotEmpty()) {", use)
        assertTrue("shown only with skills", guard in 0 until use && !screen.substring(guard, use).contains("}\n        }"))
        assertTrue("above the skills", use < screen.indexOf("header = stringResource(R.string.skill_section_installed)"))
        assertTrue("footer back to the original", screen.contains("footer = stringResource(R.string.skill_section_footer),\n"))
        // Starts open, the folded state persists.
        assertTrue(screen.contains("sortPrefs.getBoolean(PROMPT_LIMITS_NOTE_EXPANDED_KEY, true)"))
        assertTrue(screen.contains("putBoolean(PROMPT_LIMITS_NOTE_EXPANDED_KEY, limitsNoteExpanded)"))
        val body = Regex("R\\.string\\.skill_prompt_limits_note_body,\\s*SkillPromptText\\.DESCRIPTION_LIMIT,\\s*SkillPromptText\\.TRIGGERS_LIMIT")
        assertTrue("text formats the constants", body.containsMatchIn(screen))
        assertTrue("info icon", screen.contains("Icons.Outlined.Info, contentDescription = null, tint = secondary"))
        // The detail page still lists the triggers.
        assertTrue(screen.contains("stringResource(R.string.skill_detail_label_triggers)"))
        assertTrue(screen.contains("skill.triggers.joinToString(\", \")"))
    }

    @Test fun `every locale has the note title and text with both placeholders and none of the old strings`() {
        val dirs = File("src/main/res").listFiles { f -> f.name.startsWith("values") && !f.name.contains("night") && File(f, "strings.xml").isFile }!!
        assertEquals(26, dirs.size)
        for (d in dirs) {
            val xml = File(d, "strings.xml").readText()
            fun v(k: String) = Regex("<string name=\"$k\">([^<]+)</string>").find(xml)?.groupValues?.get(1)
            assertTrue("${d.name} triggers label", !v("skill_detail_label_triggers").isNullOrBlank())
            assertTrue("${d.name}: title", !v("skill_prompt_limits_note_title").isNullOrBlank())
            val s = v("skill_prompt_limits_note_body")
            assertTrue("${d.name}: body", s != null && s.contains("%1\$d") && s.contains("%2\$d"))
            assertTrue("${d.name}: no digits written in", s!!.replace("%1\$d", "").replace("%2\$d", "").none { it.isDigit() })
            for (k in listOf("skill_prompt_description_count", "skill_prompt_triggers_count", "skill_prompt_limit_explain", "skill_prompt_limit_footer")) {
                assertNull("${d.name}: $k removed", v(k))
            }
        }
    }
}
