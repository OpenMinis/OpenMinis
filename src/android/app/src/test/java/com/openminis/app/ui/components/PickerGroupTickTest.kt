package com.openminis.app.ui.components

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261116-02] iOS FIX-261115-01: in the Voice Input / Voice Output picker,
 * tapping a model inside the expanded bound group must keep the group ticked.
 */
class PickerGroupTickTest {
    private val members = listOf("inst-a/whisper", "system/asr-online", "inst-b/tts")

    @Test
    fun `the bound group is ticked while followed and while one of its members is picked`() {
        assertTrue("nothing overrides it", PickerGroupTick.selected(null, members))
        assertTrue("a member picked inside it", PickerGroupTick.selected("inst-a/whisper", members))
        assertTrue("a System member too", PickerGroupTick.selected("system/asr-online", members))
        assertFalse("a model from a provider section", PickerGroupTick.selected("inst-c/other", members))
        assertFalse("an empty group follows only", PickerGroupTick.selected("inst-a/whisper", emptyList()))
        assertTrue(PickerGroupTick.selected(null, emptyList()))
    }

    @Test
    fun `the picker's group row uses the rule and a member row is ticked by its own id`() {
        val root = generateSequence(File("").absoluteFile) { it.parentFile }
            .first { File(it, "app/src/main/java/com/openminis/app").isDirectory }
        val sheet = File(root, "app/src/main/java/com/openminis/app/ui/components/UnifiedModelPickerSheet.kt").readText()
        assertTrue(sheet.contains("val groupSelected = PickerGroupTick.selected(selectedId, boundGroup.memberEntryIds)"))
        // One member lights, not every member of the group.
        assertTrue(sheet.contains("selectedId == entry.id"))
    }
}
