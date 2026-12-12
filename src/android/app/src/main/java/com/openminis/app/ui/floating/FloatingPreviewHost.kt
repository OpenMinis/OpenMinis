package com.openminis.app.ui.floating

import androidx.compose.runtime.Composable
import androidx.compose.runtime.key

/**
 * [FEAT-261111-08] Presents the open floating item's original preview over
 * the chat page, as the page presents its own previews (a ModalBottomSheet or
 * a fullscreen Dialog, each its own window). Mounted once by the chat page;
 * only the chat on screen has a presented item. Its Floating Window button
 * collapses it to the icon; Back, the close button and a swipe close the item.
 */
@Composable
fun FloatingPreviewHost() {
    if (FloatingStore.activeKey == null) return
    val item = FloatingStore.presentedItem ?: return
    key(item.id) {
        item.content.OriginalPreview(
            onCollapse = { FloatingStore.returnToIcon(item, null) },
            onClose = { FloatingStore.previewDismissed(item) },
        )
    }
}
