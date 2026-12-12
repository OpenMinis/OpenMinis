package com.openminis.app.ui.chat

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.agent.SoulIcon

/**
 * [PAR-261116-01] The user's picture beside their own messages (iOS
 * `UserAvatarMetrics`, FEAT-261114-17 phase 2).
 *
 * The picture sits in a slot at the trailing edge of the row, and the row's
 * leading inset gives up the same width, so the bubble keeps the width it
 * had. Without a picture nothing is added and the row is laid out as before.
 */
internal object UserAvatarMetrics {
    val SIZE = 22.dp
    val GAP = 6.dp
    val SLOT = SIZE + GAP

    /** The long-press card. */
    val CARD_WIDTH = 240.dp
    val CARD_PICTURE = 96.dp

    /** Where a tap on the picture leads: the page that edits it. */
    const val SETTINGS_LINK = "minis://settings/soul"
}

/** The user's picture, round: a decoded image or an emoji. Draws nothing for "". */
@Composable
internal fun UserAvatarGlyph(icon: String, size: Dp, modifier: Modifier = Modifier) {
    if (icon.isEmpty()) return
    // Decoded once per picture: rows recompose on every streaming tick.
    val bitmap = remember(icon) { SoulIcon.decode(icon) }
    Box(modifier.size(size).clip(CircleShape), contentAlignment = Alignment.Center) {
        if (bitmap != null) {
            Image(
                bitmap = bitmap.asImageBitmap(),
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
        } else {
            // The line height is set with the size: a Text otherwise keeps the
            // theme's 24 sp line and the glyph sits low in a small circle.
            val font = (size.value * 0.78f).sp
            Text(text = icon, fontSize = font, lineHeight = font, maxLines = 1)
        }
    }
}

/**
 * [PAR-261116-02] The card a long press on the user's picture shows (iOS
 * FEAT-261115-05b / 05c): the picture large, the display name ("You" when
 * none is set), what the assistant calls the user when that is set, and the
 * way to change them. Local UI only: nothing here is sent anywhere.
 */
@Composable
internal fun UserAvatarCard(
    icon: String,
    displayName: String,
    call: String,
    onEdit: () -> Unit,
    onDismiss: () -> Unit,
) {
    androidx.compose.ui.window.Dialog(onDismissRequest = onDismiss) {
        androidx.compose.material3.Surface(
            shape = androidx.compose.foundation.shape.RoundedCornerShape(20.dp),
            color = androidx.compose.material3.MaterialTheme.colorScheme.surfaceContainerHigh,
        ) {
            androidx.compose.foundation.layout.Column(
                modifier = Modifier
                    .width(UserAvatarMetrics.CARD_WIDTH)
                    .padding(horizontal = 20.dp, vertical = 20.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                UserAvatarGlyph(icon = icon, size = UserAvatarMetrics.CARD_PICTURE)
                androidx.compose.foundation.layout.Spacer(Modifier.height(12.dp))
                Text(
                    text = displayName.ifBlank { androidx.compose.ui.res.stringResource(com.openminis.app.R.string.soul_user_section) },
                    style = androidx.compose.material3.MaterialTheme.typography.titleMedium,
                    maxLines = 2,
                    overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                    textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                )
                if (call.isNotBlank()) {
                    Text(
                        text = androidx.compose.ui.res.stringResource(com.openminis.app.R.string.soul_user_assistant_calls_you, call),
                        style = androidx.compose.material3.MaterialTheme.typography.bodyMedium,
                        color = androidx.compose.material3.MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2,
                        overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                        textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                    )
                }
                androidx.compose.foundation.layout.Spacer(Modifier.height(8.dp))
                androidx.compose.material3.TextButton(onClick = onEdit) {
                    Text(androidx.compose.ui.res.stringResource(com.openminis.app.R.string.soul_user_edit_in_settings))
                }
            }
        }
    }
}
