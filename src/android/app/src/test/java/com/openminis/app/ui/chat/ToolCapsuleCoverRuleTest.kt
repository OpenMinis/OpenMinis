package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261115-01] Which tool capsule gives way to the trailing preview
 * thumbnail - iOS FIX-261115-16 (6ad2288d0, ToolCapsuleCoverRuleTests).
 * The thumbnail spans y 700..780 (root px) in every case.
 */
class ToolCapsuleCoverRuleTest {

    private fun covered(
        top: Float,
        bottom: Float,
        latest: Boolean = true,
        endsList: Boolean = false,
        drop: Float = 0f,
    ) = PreviewTuckRule.capsuleCovered(top, bottom, 700f, 780f, latest, endsList, drop)

    @Test fun aCapsuleBesideTheThumbnailInTheLatestToolRowGivesWay() {
        assertTrue(covered(720f, 750f))
    }

    @Test fun aboveOrBelowTheThumbnailItKeepsItsWidth() {
        assertFalse(covered(600f, 630f))
        assertFalse(covered(800f, 830f))
    }

    @Test fun touchingEdgesAreNotAnOverlapTwoPixelsInIs() {
        assertFalse(covered(670f, 700f))
        assertFalse(covered(780f, 810f))
        assertTrue(covered(672f, 702f))
    }

    @Test fun anOlderToolRowKeepsItsWidthEvenBesideTheThumbnailOrAsTheLastRow() {
        assertFalse(covered(720f, 750f, latest = false))
        assertFalse(covered(640f, 670f, latest = false, endsList = true, drop = 60f))
    }

    @Test fun theRowEndingTheListGivesWayBeforeTheListComesDownAndStaysAfter() {
        // Untucked: 60px above the thumbnail, the tuck's drop not applied yet.
        assertTrue(covered(640f, 670f, endsList = true, drop = 60f))
        // Tucked: the list came down, the capsule now beside it, no drop left.
        assertTrue(covered(700f + 2f, 730f, endsList = true, drop = 0f))
    }

    @Test fun theDropCountsOnlyForTheRowThatEndsTheList() {
        assertFalse(covered(640f, 670f, endsList = false, drop = 60f))
        assertFalse(covered(640f, 670f, endsList = true, drop = 0.4f))
    }

    @Test fun theLatestCapsulePushedClearByRowsUnderItGetsItsFullWidth() {
        // A thinking block / typing line / text came in under it: no longer
        // the last row, and pushed up past the thumbnail.
        assertFalse(covered(620f, 650f, endsList = false))
    }

    @Test fun butStillGivesWayWhilePartlyBesideTheThumbnail() {
        assertTrue(covered(680f, 710f, endsList = false))
    }

    @Test fun theLastRowScrolledFarFromTheThumbnailKeepsItsWidth() {
        assertFalse(covered(200f, 230f, endsList = true, drop = 60f))
    }

    @Test fun aCapsuleOrThumbnailWithNoHeightIsNeverCovered() {
        assertFalse(covered(720f, 720f))
        assertFalse(PreviewTuckRule.capsuleCovered(720f, 750f, 700f, 700f, true, false, 0f))
    }

    @Test fun theLatestToolRowIsFoundOnlyInTheLastMessage() {
        val r = PreviewTuckRule::latestToolRow
        // No tool row in the reply.
        assertNull(r(listOf("m" to false, "m" to false)))
        // The tool row ends the list.
        assertEquals(0, r(listOf("m" to true)))
        // Under the usage row and a thinking block.
        assertEquals(2, r(listOf("m" to false, "m" to false, "m" to true, "m" to true)))
        // A newer message (a prompt sent after the reply) ends the search.
        assertNull(r(listOf("u" to false, "m" to true)))
        // A row of no message ends it too; an empty list has none.
        assertNull(r(listOf(null to false, "m" to true)))
        assertNull(r(emptyList()))
    }

    private val root = "src/main/java/com/openminis/app/ui/chat"
    private fun source(name: String) = java.io.File("$root/$name").readText()

    @Test fun theCapCutsOnlyWhatTheRuleSaysIsCovered() {
        val tuck = source("PreviewTuck.kt")
        assertTrue(tuck.contains("if (!LocalPreviewTuckLatestTool.current) return this"))
        assertTrue(tuck.contains("PreviewTuckRule.capsuleCovered("))
        assertTrue(tuck.contains("pendingDrop = if (tuck.tucked) 0f else tuck.dropPx"))
        assertTrue(tuck.contains("onGloballyPositioned { bounds.value = it.boundsInRoot() }"))
        assertTrue(tuck.contains("if (!covered || left == null) return positioned"))
    }

    @Test fun theListMarksTheLatestToolRowAndTheDrop() {
        val screen = source("ChatScreen.kt")
        assertTrue(screen.contains("remember(flatItems) { PreviewTuckRule.latestToolRowKey(flatItems) }"))
        assertTrue(screen.contains("LocalPreviewTuckLatestTool provides isLatestToolRow"))
        // [FIX-261116-11] The drop is fed with the rest of the tuck's inputs.
        assertTrue(screen.contains("PreviewTuckDriver(previewTuck, previewTuckActive, viewModel.isStreaming)"))
        assertTrue(source("PreviewTuck.kt").contains("SideEffect { tuck.dropPx = risePx }"))
    }

    @Test fun theThumbnailGivesItsVerticalSpan() {
        val widgets = source("ChatComposerWidgets.kt")
        assertTrue(widgets.contains("previewTuck.thumbnailTop = bounds.top"))
        assertTrue(widgets.contains("previewTuck.thumbnailBottom = bounds.bottom"))
    }

    @Test fun noThumbnailReleasesEveryCapsule() {
        val tuck = source("PreviewTuck.kt")
        assertTrue(tuck.contains("left == null || top == null || bottom == null -> false"))
        assertTrue(tuck.contains("thumbnailTop = null\n        thumbnailBottom = null"))
    }
}
