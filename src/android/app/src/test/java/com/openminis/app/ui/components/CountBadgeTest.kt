package com.openminis.app.ui.components

import androidx.compose.ui.unit.IntSize
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261101-03] A numeric badge is a true circle for one digit and an equally tall capsule beyond. */
class CountBadgeTest {
    private fun size(label: String, width: Int, height: Int = 44): IntSize =
        CountBadgeMetrics.size(label.length, width, height, minHeight = 44, sidePadding = 14)

    @Test fun oneDigitIsACircle() {
        assertEquals(IntSize(44, 44), size("1", 12))
    }

    @Test fun oneDigitStaysACircleWhenItsTextOutgrowsTheBadge() {
        assertEquals(IntSize(60, 60), size("8", 30, height = 60))
        assertEquals(IntSize(70, 70), size("8", 70, height = 60))
    }

    @Test fun moreDigitsKeepTheHeightAndWiden() {
        assertEquals(IntSize(64, 44), size("12", 36))
        assertEquals(IntSize(82, 44), size("99+", 54))
    }

    @Test fun aNarrowTwoDigitLabelIsNeverNarrowerThanTall() {
        assertEquals(IntSize(44, 44), size("11", 10))
    }

    @Test fun largerSystemTextGrowsHeightAndWidthTogether() {
        val single = size("1", 24, height = 88)
        assertEquals(single.width, single.height)
        assertEquals(88, size("12", 48, height = 88).height)
    }

    @Test fun labelsStopAt99() {
        assertEquals("1", CountBadgeMetrics.label(1))
        assertEquals("99", CountBadgeMetrics.label(99))
        assertEquals("99+", CountBadgeMetrics.label(100))
    }

    @Test fun numericBadgesAllUseIt() {
        val root = "src/main/java/com/openminis/app/ui"
        val home = File("$root/sessions/SessionListScreen.kt").readText()
        val browser = File("$root/browser/BrowserSheet.kt").readText()
        assertTrue(Regex("""CountBadge\(\s*unreadCount""").containsMatchIn(home))
        assertTrue(home.contains("CountBadge(n)"))
        assertTrue(browser.contains("CountBadge(badgeCount)"))
        assertFalse(home.contains("Badge { Text("))
        assertFalse(browser.contains("Badge { Text("))
    }
}
