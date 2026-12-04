package com.openminis.app.ui.components

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-picker-scroll-guard-liststate] + [T-android-picker-jank-groups-item]
 * The model picker sheet's two scroll complaints: a drag-down dismissing the
 * sheet before the list reaches its top, and scroll stalls from the groups
 * section being one monolithic lazy item.
 */
class SheetScrollGuardTest {

    @Test
    fun `guard consumes finger-drag leftovers while the list is not at its top`() {
        val src = ProductionSources.read("ui/components/SheetScrollGuard.kt")
        // The LazyListState-aware overload: backward-scrollable list means the
        // leftover downward delta is scroll overshoot, not a dismissal.
        assertTrue(
            "rememberSheetScrollGuard must accept a LazyListState",
            src.contains("fun rememberSheetScrollGuard(listState: LazyListState?"),
        )
        assertTrue(
            "finger drag (UserInput) must be swallowed while canScrollBackward",
            src.contains("listState?.canScrollBackward == true"),
        )
    }

    @Test
    fun `fling momentum is consumed regardless of list position`() {
        assertEquals(
            Offset(0f, 12f),
            sheetScrollGuardConsumption(Offset(0f, 12f), NestedScrollSource.SideEffect, false),
        )
        assertEquals(
            Offset(0f, 12f),
            sheetScrollGuardConsumption(Offset(0f, 12f), NestedScrollSource.SideEffect, true),
        )
    }

    @Test
    fun `finger drag is consumed mid-list but passes through at the top`() {
        assertEquals(
            Offset(0f, 12f),
            sheetScrollGuardConsumption(Offset(0f, 12f), NestedScrollSource.UserInput, true),
        )
        assertEquals(
            Offset.Zero,
            sheetScrollGuardConsumption(Offset(0f, 12f), NestedScrollSource.UserInput, false),
        )
    }

    @Test
    fun `upward or zero leftovers are never consumed`() {
        assertEquals(
            Offset.Zero,
            sheetScrollGuardConsumption(Offset(0f, -12f), NestedScrollSource.SideEffect, true),
        )
        assertEquals(
            Offset.Zero,
            sheetScrollGuardConsumption(Offset.Zero, NestedScrollSource.UserInput, true),
        )
    }

    @Test
    fun `model picker passes its list state to the guard`() {
        val chat = ProductionSources.read("ui/chat/ChatModelPickerSheet.kt")
        assertTrue(
            "ChatModelPickerSheet must wire pickerListState into the guard",
            chat.contains("rememberSheetScrollGuard(pickerListState)"),
        )
        val unified = ProductionSources.read("ui/components/UnifiedModelPickerSheet.kt")
        assertTrue(
            "UnifiedModelPickerSheet must wire its list state into the guard",
            unified.contains("rememberSheetScrollGuard(unifiedPickerListState)"),
        )
    }

    @Test
    fun `model groups section is one lazy item per group, not one monolith`() {
        val chat = ProductionSources.read("ui/chat/ChatModelPickerSheet.kt")
        assertTrue(
            "groups must be emitted as per-group lazy items with stable keys",
            chat.contains("itemsIndexed(filteredGroups, key = { _, g -> \"group_${'$'}{g.id}\" })"),
        )
        assertTrue(
            "the header must be its own item (top corners) not part of a giant item",
            chat.contains("item(key = \"groups_header\")"),
        )
    }
}
