package com.openminis.app.ui.components

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource

/**
 * [T-android-picker-scroll-guard] Stops a FLING inside a bottom sheet's list
 * from continuing into the sheet and dismissing it, without taking away the
 * deliberate drag-down-to-close gesture.
 *
 * The problem: a `LazyColumn` inside a `ModalBottomSheet` hands its leftover
 * scroll to the sheet. Flick the model list upward, hit the top, and the
 * remaining fling velocity becomes a downward drag on the sheet — the picker
 * closes while the user was only scrolling.
 *
 * The first fix for this consumed EVERY unconsumed downward delta, which cured
 * the flick but also disabled drag-to-dismiss: once the list was at the top,
 * pulling the sheet down with a finger did nothing, leaving the scrim tap and
 * the back gesture as the only ways out. That trades a rare accident for a
 * permanent regression of the platform-standard gesture.
 *
 * So the guard discriminates by SOURCE rather than by direction alone:
 *
 *  - [NestedScrollSource.SideEffect] — momentum from a fling the user has
 *    already let go of. They are no longer steering, so carrying it into a
 *    dismissal is never what they asked for. Consumed.
 *  - [NestedScrollSource.UserInput] — the finger is still down and the user is
 *    actively dragging. Passed through, so drag-to-dismiss works exactly as the
 *    platform intends.
 *
 * Only downward (`available.y > 0`) deltas are considered at all; upward
 * leftovers belong to the sheet's own expand behaviour.
 *
 * [T-android-picker-scroll-guard-liststate] A finger drag LEFTOVERS still had
 * one accident left: scrolling the list DOWN (content moves up; the finger
 * pulls toward the sheet edge) when the list is already at the top is fine —
 * the list consumes nothing and the sheet drags shut, exactly as designed.
 * But the same finger-drag applied while the list is NOT at the top reads
 * ambiguously: the leftover the list did not consume in the same frame the
 * finger started can reach the sheet and start dismissing it mid-scroll,
 * which on tall slow lists felt like the sheet "sliding away underneath"
 * before the list reached its top. With a [LazyListState], the guard can
 * distinguish the two: when the list can still scroll backward (not at the
 * top), a finger-drag leftover is a scroll overshoot, not a dismissal, and
 * is consumed; once the list IS at the top, the drag passes through and
 * dismisses the sheet as the platform intends. Null list state keeps the
 * historical fling-only behaviour.
 */
/** Pure policy kept separate so gesture ownership can be tested without a UI. */
internal fun sheetScrollGuardConsumption(
    available: Offset,
    source: NestedScrollSource,
    listCanScrollBackward: Boolean,
): Offset {
    if (available.y <= 0f) return Offset.Zero
    // Fling momentum must never carry the sheet into dismissal.
    if (source == NestedScrollSource.SideEffect) return Offset(0f, available.y)
    // A downward finger-drag may dismiss only when the list is at its top.
    return if (listCanScrollBackward) Offset(0f, available.y) else Offset.Zero
}

@Composable
fun rememberSheetScrollGuard(listState: LazyListState? = null): NestedScrollConnection =
    remember(listState) {
        object : NestedScrollConnection {
            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                return sheetScrollGuardConsumption(
                    available = available,
                    source = source,
                    listCanScrollBackward = listState?.canScrollBackward == true,
                )
            }
        }
    }
