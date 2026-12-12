package com.openminis.app.ui.components

import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.dp

/**
 * [T-android-menu-icons-ios] Leading icon for a menu row.
 *
 * iOS menus draw every item with an SF Symbol of one style and one weight, so
 * the column of glyphs reads as a set. The Android menus mixed filled and
 * outlined Material icons at the default 24 dp, and the filled ones (trash,
 * document, wrench, puzzle piece) looked heavier and larger than the outlined
 * ones beside them. Every row goes through this so they share one size.
 * [UI-261103-04] Callers pass [MenuSymbols] glyphs (Material Symbols Rounded,
 * weight 300, no fill), the one line style the menus share. 22dp: at that
 * weight 20dp drew a hairline next to the 16sp label.
 */
@Composable
fun MenuItemIcon(icon: ImageVector, tint: Color = LocalContentColor.current) {
    Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(MENU_ICON_SIZE))
}

private val MENU_ICON_SIZE = 22.dp

/**
 * [UI-261103-04] The box a menu glyph takes, for a row that shows none but
 * keeps its text in line with the rows that do.
 */
val MenuItemIconSize = MENU_ICON_SIZE
