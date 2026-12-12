package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261121-08] Settings > Storage does not print "0 B" for sizes it has
 * not measured yet. The full scan publishes every figure at once at its end
 * (35 s on a Pixel 4a with 2,667 sessions); until then the overview rows show
 * a placeholder.
 */
class StorageOverviewLoadingTest {

    @Test fun `a row shows the placeholder while loading and the figure after`() {
        var measured = 0
        assertEquals("…", StorageOverviewValue.text(isLoading = true) { measured++; "0 B" })
        assertEquals("the figure is not even formatted while loading", 0, measured)
        assertEquals("14.65 GB", StorageOverviewValue.text(isLoading = false) { "14.65 GB" })
    }

    @Test fun `the initial state is loading, with nothing measured`() {
        val initial = StorageUsageViewModel.UiState()
        assertTrue(initial.isLoading)
        assertEquals(0L, initial.shellSize + initial.shellTempSize + initial.dbSize + initial.logsCachesSize + initial.totalSessionSize)
    }

    @Test fun `every measured overview row goes through the placeholder`() {
        val src = ProductionSources.read("ui/settings/StorageManagementScreen.kt")
        val overview = src.substringAfter("item(key = \"overview\")").substringBefore("if (state.orphanBytes > 0) {")
        for (field in listOf("shellSize", "shellTempSize", "dbSize", "totalSessionSize", "logsCachesSize")) {
            assertTrue(field, overview.contains("value = StorageOverviewValue.text(state.isLoading) { Formatter.formatFileSize(context, state.$field) },"))
        }
        assertFalse(overview.contains("value = Formatter.formatFileSize(context, state."))
    }
}
