package com.openminis.app.data.repository

import android.app.Application
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/**
 * [FB-261112-02] Skills the agent removed from the shell must leave the
 * Skills page and the system prompt.
 *
 * User report: the agent imported several skills, was then asked to delete
 * them and ran `rm -rf` on their directories. Settings > Skills kept showing
 * every one of them, across a process restart, and each had to be deleted by
 * hand. Removing three or more skills that make up 40% of the library looked
 * like "storage not mounted" to the orphan circuit breaker, which then kept
 * every row - and kept publishing it.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class)
class SkillDeletedOnDiskTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private val skillsDir get() = File(context.filesDir, "minis-global/skills")

    @Before fun cleanSlate() {
        File(context.filesDir, "minis-global").deleteRecursively()
        context.deleteDatabase("skills.db")
    }

    private fun writeSkill(id: String) {
        File(skillsDir, id).mkdirs()
        File(skillsDir, "$id/SKILL.md").writeText("---\nname: $id\ndescription: test skill $id\n---\nbody of $id\n")
        File(skillsDir, "$id/helper.sh").writeText("#!/bin/sh\n")
    }

    private fun SkillRepository.customIds(): Set<String> =
        skills.value.filter { it.importSource != SkillRepository.ImportSource.BUNDLED }.map { it.id }.toSet()

    /** A repository that has registered [ids] the way a shell import does. */
    private fun repositoryWith(vararg ids: String): SkillRepository {
        ids.forEach(::writeSkill)
        return SkillRepository(context).also { assertEquals(ids.toSet(), it.customIds()) }
    }

    @Test fun `every imported skill removed with rm -rf leaves the list`() {
        val repo = repositoryWith("alpha", "beta", "gamma", "delta")

        listOf("alpha", "beta", "gamma", "delta").forEach { File(skillsDir, it).deleteRecursively() }
        repo.reloadBlocking()

        assertEquals(emptySet<String>(), repo.customIds())
    }

    @Test fun `removed skills are not advertised to the model`() {
        val repo = repositoryWith("alpha", "beta", "gamma", "delta")

        listOf("alpha", "beta", "gamma", "delta").forEach { File(skillsDir, it).deleteRecursively() }
        repo.reloadBlocking()

        val prompt = repo.skillPromptFragment("s1").orEmpty()
        assertFalse(prompt, prompt.contains("/var/minis/skills/alpha/"))
    }

    @Test fun `removed skills stay gone after a process restart`() {
        repositoryWith("alpha", "beta", "gamma", "delta")
        listOf("alpha", "beta", "gamma", "delta").forEach { File(skillsDir, it).deleteRecursively() }

        val restarted = SkillRepository(context)

        assertEquals(emptySet<String>(), restarted.customIds())
    }

    @Test fun `most of a library removed at once leaves only what is on disk`() {
        val repo = repositoryWith("a", "b", "c", "d", "e", "keep")

        listOf("a", "b", "c", "d", "e").forEach { File(skillsDir, it).deleteRecursively() }
        repo.reloadBlocking()

        assertEquals(setOf("keep"), repo.customIds())
    }

    @Test fun `a skill whose SKILL md alone was removed leaves the list`() {
        val repo = repositoryWith("alpha", "beta", "gamma")

        listOf("alpha", "beta", "gamma").forEach { File(skillsDir, "$it/SKILL.md").delete() }
        repo.reloadBlocking()

        assertEquals(emptySet<String>(), repo.customIds())
    }

    @Test fun `a skill that lost only other files stays`() {
        val repo = repositoryWith("alpha", "beta", "gamma")

        listOf("alpha", "beta", "gamma").forEach { File(skillsDir, "$it/helper.sh").delete() }
        repo.reloadBlocking()

        assertEquals(setOf("alpha", "beta", "gamma"), repo.customIds())
    }

    @Test fun `a skills directory that cannot be listed keeps every skill`() {
        val repo = repositoryWith("alpha", "beta", "gamma", "delta")

        // The directory is gone altogether: storage not ready, not a deletion.
        File(context.filesDir, "minis-global").deleteRecursively()
        repo.reloadBlocking()

        assertEquals(setOf("alpha", "beta", "gamma", "delta"), repo.customIds())
    }

    @Test fun `a mass removal keeps the rows so skills that come back keep their settings`() {
        val repo = repositoryWith("alpha", "beta", "gamma", "delta")
        repo.setEnabled("alpha", false)

        val parked = File(context.filesDir, "parked")
        listOf("alpha", "beta", "gamma", "delta").forEach { File(skillsDir, it).renameTo(File(parked.apply { mkdirs() }, it)) }
        repo.reloadBlocking()
        assertEquals(emptySet<String>(), repo.customIds())

        listOf("alpha", "beta", "gamma", "delta").forEach { File(parked, it).renameTo(File(skillsDir, it)) }
        repo.reloadBlocking()

        assertEquals(setOf("alpha", "beta", "gamma", "delta"), repo.customIds())
        assertFalse(repo.skills.value.first { it.id == "alpha" }.isEnabled)
        assertTrue(repo.skills.value.first { it.id == "beta" }.isEnabled)
    }
}
