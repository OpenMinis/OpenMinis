package com.openminis.app.ui.chat

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-selection-add-to-input-first] Selection menu order: Copy → Add to
 * Chat Input → Copy Full Text → Read Aloud (iOS order). [UI-261108-05] The
 * menu is a vertical list now, so every action shows; there is no inline count
 * left to test.
 */
class SelectionToolbarLayoutTest {

    @Test fun `add to input is built right after copy, before copy full text`() {
        val src = File("src/main/java/com/openminis/app/ui/chat/MinisTextKitGesture.kt").readText()
        val body = src.substringAfter("val items = buildList {")
        val copy = body.indexOf("add(SelectionAction(labelCopy,")
        val add = body.indexOf("add(SelectionAction(labelAddToInput,")
        val full = body.indexOf("label = labelCopyFullText")
        val read = body.indexOf("SelectionAction(labelReadAloud")
        assertTrue("copy < addToInput < copyFull < readAloud: $copy $add $full $read",
            copy in 0 until add && add < full && full < read)
    }

    @Test fun `touch and right-click both render the vertical menu`() {
        val src = File("src/main/java/com/openminis/app/ui/chat/MinisTextKitGesture.kt").readText()
        // [PAR-261111-01] The touch menu also gets its height cap beside the selection.
        assertTrue(src.contains("CursorSelectionMenu(items, glass, backdropSnapshot, backdrop, menuMaxHeight)"))
        assertTrue("no horizontal bar is left", !src.contains("horizontalScroll(toolbarScroll)"))
    }
}
