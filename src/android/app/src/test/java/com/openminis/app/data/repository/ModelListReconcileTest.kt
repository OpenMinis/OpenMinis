package com.openminis.app.data.repository

import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ModelGroup
import com.openminis.app.data.model.ModelOverrides
import com.openminis.app.data.model.ProviderConfig
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.SubAgentDefinition
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FIX-261103-01] A refresh follows the provider's list when, and only when,
 * that list is a real and whole answer. Runs [ModelListReconcile] itself, the
 * code [ProviderRepository.replaceEntries] calls. Mirrors the iOS rules in
 * `ModelListReconcile` (FIX-261103-02).
 */
@RunWith(RobolectricTestRunner::class)
class ModelListReconcileTest {

    private val inst = "inst"

    private fun model(id: String, context: Int? = null, input: List<String>? = null) =
        LLMModel(id = id, displayName = "Name $id", provider = "Custom", contextWindow = context, inputModalities = input)

    private fun entry(
        id: String,
        custom: Boolean = false,
        hidden: Boolean = false,
        overrides: ModelOverrides = ModelOverrides(),
        modifiedAt: Long? = null,
        base: LLMModel = model(id),
        instance: String = inst,
    ) = ModelEntry(
        providerInstanceId = instance,
        baseModel = base,
        overrides = overrides,
        isCustom = custom,
        isHidden = hidden,
        uuid = "$instance/$id",
        userModifiedAt = modifiedAt,
    )

    private fun merge(
        existing: List<ModelEntry>,
        listed: List<LLMModel>,
        authority: ModelListAuthority = ModelListAuthority.COMPLETE,
        seeds: Map<String, LLMModel> = emptyMap(),
    ) = ModelListReconcile.merge(inst, existing, listed, seeds, authority)

    private fun ids(m: ModelListReconcile.Merge) = m.entries.map { it.baseModel.id }.toSet()

    // ── the list ──

    @Test
    fun `a model the provider stopped listing goes at once, overrides with it`() {
        val merged = merge(
            listOf(entry("a"), entry("b", overrides = ModelOverrides(displayName = "Mine")), entry("c")),
            listOf(model("a"), model("c")),
        )
        assertEquals(setOf("a", "c"), ids(merged))
        assertEquals(setOf("b"), merged.deletedIds)
    }

    @Test
    fun `an identical list changes nothing`() {
        val before = listOf(entry("a", hidden = true, modifiedAt = 7), entry("b"))
        val merged = merge(before, listOf(model("a"), model("b")))
        assertTrue(merged.deletedIds.isEmpty())
        assertEquals(before.map { it.id to it.isHidden }, merged.entries.map { it.id to it.isHidden })
        assertEquals(before.map { it.baseModel }, merged.entries.map { it.baseModel })
    }

    @Test
    fun `a new model is added and visible`() {
        val merged = merge(listOf(entry("a")), listOf(model("a"), model("new")))
        val added = merged.entries.single { it.baseModel.id == "new" }
        assertFalse(added.isHidden)
        assertFalse(added.isCustom)
    }

    @Test
    fun `capabilities follow the provider, the user's state stays`() {
        val overrides = ModelOverrides(displayName = "Mine", contextWindow = 1)
        val merged = merge(
            listOf(entry("a", hidden = true, overrides = overrides, modifiedAt = 42, base = model("a", 1000, listOf("text")))),
            listOf(model("a", 9000, listOf("text", "image"))),
        )
        val e = merged.entries.single()
        assertEquals(9000, e.baseModel.contextWindow)
        assertEquals(listOf("text", "image"), e.baseModel.inputModalities)
        assertEquals("inst/a", e.id)
        assertEquals(overrides, e.overrides)
        assertTrue(e.isHidden)
        assertEquals(42L, e.userModifiedAt)
    }

    @Test
    fun `a user-added model survives being unlisted`() {
        val merged = merge(listOf(entry("mine", custom = true), entry("a")), listOf(model("a")))
        assertTrue(merged.entries.single { it.baseModel.id == "mine" }.isCustom)
        assertTrue(merged.deletedIds.isEmpty())
    }

    @Test
    fun `a listed user-added model stays custom, so a later miss cannot delete it`() {
        val listed = merge(listOf(entry("mine", custom = true, base = model("mine", 1))), listOf(model("mine", 2)))
        val e = listed.entries.single()
        assertTrue(e.isCustom)
        assertEquals(2, e.baseModel.contextWindow)
        val missed = merge(listed.entries + entry("a"), listOf(model("a")))
        assertTrue("mine" in ids(missed))
    }

    @Test
    fun `a voice template seed is kept`() {
        val seed = LLMModel(id = "tts", displayName = "TTS", provider = "Custom", outputModalities = listOf("audio"))
        val merged = merge(listOf(entry("tts", base = seed), entry("a")), listOf(model("a")), seeds = mapOf("tts" to seed))
        assertEquals(setOf("a", "tts"), ids(merged))
    }

    @Test
    fun `a seed the provider does list keeps the template modality`() {
        val seed = LLMModel(id = "tts", displayName = "TTS", provider = "Custom", outputModalities = listOf("audio"))
        val merged = merge(emptyList(), listOf(model("tts", input = listOf("text"))), seeds = mapOf("tts" to seed))
        assertEquals(listOf("audio"), merged.entries.single().baseModel.outputModalities)
    }

    @Test
    fun `a partial list adds and updates but deletes nothing`() {
        val merged = merge(
            listOf(entry("a", base = model("a", 1)), entry("b")),
            listOf(model("a", 2), model("c")),
            ModelListAuthority.PARTIAL,
        )
        assertEquals(setOf("a", "b", "c"), ids(merged))
        assertEquals(2, merged.entries.single { it.baseModel.id == "a" }.baseModel.contextWindow)
        assertEquals(listOf("b"), merged.keptUnnamed)
    }

    @Test
    fun `an empty list deletes nothing whatever it claims to be`() {
        assertTrue(
            ModelListReconcile.modelIdsToDelete(
                listOf(ModelListReconcile.Stored("a", false)),
                emptySet(),
                emptySet(),
                ModelListAuthority.COMPLETE,
            ).isEmpty(),
        )
    }

    @Test
    fun `an id named twice is one entry`() {
        assertEquals(1, merge(emptyList(), listOf(model("a"), model("a"))).entries.size)
    }

    @Test
    fun `a bare id does not replace a good name`() {
        val bare = LLMModel(id = "a", displayName = "a", provider = "Custom")
        assertEquals("Name a", merge(listOf(entry("a")), listOf(bare)).entries.single().baseModel.displayName)
    }

    // ── what counts as a real, whole answer ──

    @Test
    fun `a failed fetch has no authority even when it carries a list`() {
        val report = ModelListReport().apply { failed("HTTP 401: nope") }
        assertEquals(ModelListAuthority.PARTIAL, report.authority)
        assertEquals("HTTP 401: nope", report.failureReason)
    }

    @Test
    fun `a clean fetch is complete, a paged one is not`() {
        assertEquals(ModelListAuthority.COMPLETE, ModelListReport().authority)
        assertEquals(ModelListAuthority.PARTIAL, ModelListReport().apply { incomplete("page") }.authority)
    }

    @Test
    fun `failure never touches a list that exists`() {
        val none = ModelListReconcile.Substitute.NONE
        assertEquals(none, ModelListReconcile.substituteFor(true, false, 3, 10, 10))
        assertEquals(none, ModelListReconcile.substituteFor(false, false, 3, 10, 10))
        assertEquals(none, ModelListReconcile.substituteFor(true, true, 3, 10, 10))
    }

    @Test
    fun `an empty instance may be filled, but a dead relay is not`() {
        assertEquals(ModelListReconcile.Substitute.MODELS_DEV, ModelListReconcile.substituteFor(true, false, 0, 10, 10))
        assertEquals(ModelListReconcile.Substitute.BUILT_IN, ModelListReconcile.substituteFor(true, false, 0, 0, 10))
        assertEquals(ModelListReconcile.Substitute.MODELS_DEV, ModelListReconcile.substituteFor(false, true, 0, 10, 10))
        assertEquals(ModelListReconcile.Substitute.NONE, ModelListReconcile.substituteFor(true, true, 0, 10, 10))
        assertEquals(ModelListReconcile.Substitute.NONE, ModelListReconcile.substituteFor(false, true, 0, 0, 10))
    }

    @Test
    fun `paging markers are recognised`() {
        fun more(s: String) = ModelListReconcile.hasMorePages(JSONObject(s))
        assertTrue(more("""{"data":[],"has_more":true}"""))
        assertTrue(more("""{"models":[],"nextPageToken":"x"}"""))
        assertTrue(more("""{"data":[{"id":"a"}],"total":2}"""))
        assertTrue(more("""{"data":{"models":[],"next":"/p2"}}"""))
        assertFalse(more("""{"data":[],"has_more":false,"last_id":"z"}"""))
        assertFalse(more("""{"data":[{"id":"a"}],"total":1}"""))
        assertFalse(more("""{"data":[],"next":null}"""))
        assertFalse(more("""{"data":[],"next_cursor":""}"""))
    }

    // ── references ──

    private fun config(vararg groups: ModelGroup) = ProviderConfig(
        instances = mutableListOf(
            ProviderInstance(id = inst, label = "p", providerType = ProviderType.openAI, credentialType = ProviderCredential.apiKey),
        ),
        modelGroups = groups.toMutableList(),
    )

    private fun group(id: String, vararg members: String) =
        ModelGroup(id = id, name = id, memberEntryIds = members.toMutableList())

    private fun prune(c: ProviderConfig, vararg ids: String) =
        ModelListReconcile.removeEntryReferences(c, ids.toSet(), inst) { it }

    @Test
    fun `deleted members leave groups and the agent loop`() {
        val c = config(group("g", "inst/a", "inst/b"))
        c.modelEntries += entry("b")
        c.agentLoopModelEntryIds += listOf("inst/a", "inst/b")
        c.defaultPrimaryGroupId = "g"
        prune(c, "inst/a")
        assertEquals(listOf("inst/b"), c.modelGroups[0].memberEntryIds)
        assertEquals(listOf("inst/b"), c.agentLoopModelEntryIds)
        assertEquals("g", c.defaultPrimaryGroupId)
    }

    @Test
    fun `the shrink guard needs four models and a list under half`() {
        assertTrue(ModelListReconcile.isSuspiciousShrink(4, 1))
        assertTrue(ModelListReconcile.isSuspiciousShrink(10, 4))
        assertFalse("exactly half is not under half", ModelListReconcile.isSuspiciousShrink(4, 2))
        assertFalse("too few to judge", ModelListReconcile.isSuspiciousShrink(3, 1))
    }

    @Test
    fun `Main takes the best model left on the provider`() {
        val c = config(group("main", "inst/gone"))
        c.modelEntries += listOf(
            entry("hidden", hidden = true),
            entry("image", base = LLMModel(id = "image", displayName = "i", provider = "c", outputModalities = listOf("image"))),
            entry("good"),
        )
        c.defaultPrimaryGroupId = "main"
        prune(c, "inst/gone")
        assertEquals("main", c.defaultPrimaryGroupId)
        assertEquals(listOf("inst/good"), c.modelGroups[0].memberEntryIds)
    }

    @Test
    fun `Main moves to another group when the provider has nothing left`() {
        val c = config(group("main", "inst/gone"), group("other", "x/m"))
        c.defaultPrimaryGroupId = "main"
        prune(c, "inst/gone")
        assertEquals("other", c.defaultPrimaryGroupId)
    }

    @Test
    fun `Main clears when no group has members`() {
        val c = config(group("main", "inst/gone"))
        c.defaultPrimaryGroupId = "main"
        prune(c, "inst/gone")
        assertNull(c.defaultPrimaryGroupId)
    }

    @Test
    fun `Vision takes an image-capable model or turns off`() {
        val c = config(group("v", "inst/gone"))
        c.modelEntries += listOf(entry("text"), entry("seeing", base = model("seeing", input = listOf("text", "image"))))
        c.visionGroupId = "v"
        prune(c, "inst/gone")
        assertEquals(listOf("inst/seeing"), c.modelGroups[0].memberEntryIds)

        val blind = config(group("v", "inst/gone"))
        blind.modelEntries += entry("text")
        blind.visionGroupId = "v"
        prune(blind, "inst/gone")
        assertNull(blind.visionGroupId)
    }

    @Test
    fun `Light and voice clear, and a pinned sub agent goes back to Auto`() {
        val c = config(group("g", "inst/gone"))
        c.modelEntries += entry("left")
        c.defaultSubGroupId = "g"
        c.voiceInputGroupId = "g"
        c.voiceOutputGroupId = "g"
        c.agentLoopGroupIds += "g"
        c.subAgents += SubAgentDefinition(id = "s", name = "s", description = "d", modelGroupId = "g")
        prune(c, "inst/gone")
        assertNull(c.defaultSubGroupId)
        assertNull(c.voiceInputGroupId)
        assertNull(c.voiceOutputGroupId)
        assertTrue(c.agentLoopGroupIds.isEmpty())
        assertNull(c.subAgents.single().modelGroupId)
    }

    @Test
    fun `a pointer whose group kept members is left alone`() {
        val c = config(group("g", "inst/gone", "x/m"))
        c.defaultSubGroupId = "g"
        c.visionGroupId = "g"
        prune(c, "inst/gone")
        assertEquals("g", c.defaultSubGroupId)
        assertEquals("g", c.visionGroupId)
    }
}
