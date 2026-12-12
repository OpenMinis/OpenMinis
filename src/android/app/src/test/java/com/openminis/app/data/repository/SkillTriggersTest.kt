package com.openminis.app.data.repository

import com.openminis.app.data.repository.SkillRepository.Companion.parseSkillMd
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-04] Skill descriptions reach the model up to 300 characters, cut
 * on a separator, and an optional `triggers:` frontmatter field is shown next
 * to them. The vectors are iOS SkillTriggersTests (90f821d13, FEAT-261107-01,
 * OpenMinis/OpenMinis#531); Windows 320f8e43a has the same description rule.
 */
class SkillTriggersTest {

    private val t = SkillPromptText

    @Test fun `limits are 300 and 50`() {
        assertEquals(300, SkillPromptText.DESCRIPTION_LIMIT)
        assertEquals(50, SkillPromptText.TRIGGERS_LIMIT)
    }

    @Test fun `descriptions - 300 unchanged, 301 hard cut, the old 200 cut is gone`() {
        val exact = "a".repeat(300)
        assertEquals(exact, t.truncate(exact, 300))
        assertEquals("a".repeat(300) + "…", t.truncate("a".repeat(301), 300))
        val old200 = "b".repeat(250)
        assertEquals(old200, t.truncate(old200, 300))
    }

    @Test fun `descriptions - cut at a separator in the second half`() {
        val en = "x".repeat(200) + ", use when the user asks for an invoice. " + "y".repeat(100)
        val enCut = t.truncate(en, 300)
        assertTrue(enCut, enCut.endsWith("for an invoice…") && t.length(enCut) <= 301)
        val zh = "甲".repeat(200) + "，当用户提到发票、报销时使用。" + "乙".repeat(120)
        assertTrue(t.truncate(zh, 300).endsWith("报销时使用…"))
        // Characters, not UTF-16 units or bytes.
        assertEquals(300, t.length(t.truncate("汉".repeat(300), 300)))
        assertEquals(301, t.length(t.truncate("😀".repeat(400), 300)))
    }

    @Test fun `descriptions - a version dot or an early separator gives a hard cut`() {
        val version = "z".repeat(290) + " v2.5 then more text here"
        val vCut = t.truncate(version, 300)
        assertEquals(301, t.length(vCut))
        assertTrue(vCut.endsWith("…"))
        assertEquals(301, t.length(t.truncate("a, " + "q".repeat(400), 300)))
    }

    @Test fun `triggers - every written form`() {
        assertEquals(listOf("invoice", "receipt", "报销"), t.parseTriggers("invoice, receipt,报销"))
        assertEquals(listOf("发票", "报销", "账单", "税"), t.parseTriggers("发票、报销，账单；税"))
        assertEquals(listOf("invoice", "receipt", "发票"), t.parseTriggers("[\"invoice\", 'receipt', 发票]"))
        assertEquals(listOf("a", "b"), t.parseTriggers("a, , a, b"))
        assertEquals(listOf("invoice", "发票", "receipt", "报销"), t.parseTriggerItems(listOf(" invoice", " \"发票\"", " receipt, 报销")))
        assertTrue(t.parseTriggers("   ").isEmpty())
    }

    @Test fun `triggers - whole items within 50, then an ellipsis`() {
        assertEquals("", t.triggersText(emptyList()))
        assertEquals("invoice, 发票", t.triggersText(listOf("invoice", "发票")))
        val many = listOf("invoice", "receipt", "reimbursement", "expense report", "tax", "VAT", "账单")
        assertEquals("invoice, receipt, reimbursement, expense report…", t.triggersText(many))
        assertEquals("长".repeat(50) + "…", t.triggersText(listOf("长".repeat(80))))
    }

    @Test fun `SKILL_md - triggers as a string, a block list or a flow list`() {
        val s = parseSkillMd("---\nname: inv\ndescription: Invoices.\ntriggers: invoice, 发票\n---\nBody")!!
        assertEquals(listOf("invoice", "发票"), s.triggers)
        assertEquals("Invoices.", s.description)
        assertEquals("Body", s.body)
        val l = parseSkillMd("---\nname: inv\ntriggers:\n  - invoice\n  - \"发票\"\ndescription: Invoices.\nversion: 1.2.0\n---\nBody")!!
        assertEquals(listOf("invoice", "发票"), l.triggers)
        assertEquals("Invoices.", l.description)
        assertEquals("1.2.0", l.version)
        assertEquals(listOf("a", "b"), parseSkillMd("---\nname: inv\ndescription: d\ntriggers: [a, b]\n---\n")!!.triggers)
    }

    @Test fun `SKILL_md - old skills, block scalars and an empty triggers line are unchanged`() {
        val old = parseSkillMd("---\nname: legacy\ndescription: An old skill.\nversion: 1.0.0\n---\n# Body\n")!!
        assertTrue(old.triggers.isEmpty())
        assertEquals("legacy", old.name)
        assertEquals("An old skill.", old.description)
        val folded = parseSkillMd("---\nname: f\ndescription: >-\n  line one\n  line two\ntriggers: x\n---\n")!!
        assertEquals("line one line two", folded.description)
        assertEquals(listOf("x"), folded.triggers)
        val empty = parseSkillMd("---\nname: e\ntriggers:\ndescription: d\n---\n")!!
        assertTrue(empty.triggers.isEmpty())
        assertEquals("d", empty.description)
    }

    @Test fun `source - the prompt uses the 300 rule and shows triggers, the file keeps them`() {
        val repo = ProductionSources.read("data/repository/SkillRepository.kt")
        assertFalse("the hard 200 cut is gone", repo.contains("MAX_SKILL_DESC_LENGTH = 200"))
        assertTrue(repo.contains("SkillPromptText.truncate(skill.description, SkillPromptText.DESCRIPTION_LIMIT)"))
        assertTrue(repo.contains("append(\"    <triggers>\").append(escapeXml(triggers)).append(\"</triggers>\\n\")"))
        // Read from SKILL.md on every load, never from skills.db.
        assertTrue(repo.contains("triggers = onDiskSkill?.triggers.orEmpty()"))
        // writeSkillMd rebuilds the frontmatter, so it must write them back.
        assertTrue(repo.contains("if (skill.triggers.isNotEmpty()) appendLine(\"triggers: \${skill.triggers.joinToString(\", \")}\")"))
        // skill-creator documents the field and both limits; the bump re-installs it.
        assertTrue(repo.contains("val bundledVersion = \"2.1.0\""))
        assertTrue(repo.contains("\nversion: 2.1.0\n"))
        assertTrue(repo.contains("- `triggers` (optional)") && repo.contains("**300 characters**") && repo.contains("**50 characters**"))
    }
}
