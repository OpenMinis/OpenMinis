package com.openminis.app.ui.preview

import com.openminis.app.ui.preview.PreviewSheetPullRules.Owner
import org.junit.Assert.assertEquals
import org.junit.Test

/** [FEAT-261102-02 Android] Who owns a drag that starts on a previewed page. */
class PreviewSheetPullRulesTest {

    @Test
    fun `a pull down at the top with no inner scroller away from its top closes the sheet`() {
        assertEquals(Owner.SHEET, PreviewSheetPullRules.decide(dx = 2f, dy = 30f, pageAtTop = true, innerScrollerAwayFromTop = false))
    }

    @Test
    fun `mid-page, up, sideways and inner scrollers stay the page's`() {
        assertEquals(Owner.PAGE, PreviewSheetPullRules.decide(0f, 30f, pageAtTop = false, innerScrollerAwayFromTop = false))
        assertEquals(Owner.PAGE, PreviewSheetPullRules.decide(0f, -30f, pageAtTop = true, innerScrollerAwayFromTop = false))
        assertEquals(Owner.PAGE, PreviewSheetPullRules.decide(40f, 30f, pageAtTop = true, innerScrollerAwayFromTop = false))
        assertEquals(Owner.PAGE, PreviewSheetPullRules.decide(0f, 30f, pageAtTop = true, innerScrollerAwayFromTop = true))
    }

    @Test
    fun `no answer from the page yet counts as the page's`() {
        assertEquals(Owner.PAGE, PreviewSheetPullRules.decide(0f, 30f, pageAtTop = true, innerScrollerAwayFromTop = null))
    }
}
