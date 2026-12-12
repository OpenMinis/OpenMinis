package com.openminis.app.ui.floating

import android.os.Build
import android.view.WindowManager
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.OpenInFull
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import com.openminis.app.R

/**
 * [FEAT-261111-08] Long-press on an icon (a "3D Touch" style peek): the page
 * dims (and blurs on Android 12+), the content's preview rises, with "Open"
 * (same as a tap; tapping the preview opens too) and a red "Close" that
 * destroys the item. A tap outside dismisses.
 */
@Composable
internal fun FloatingLongPressPreview(
    item: FloatingItem,
    onOpen: () -> Unit,
    onClose: () -> Unit,
    onDismiss: () -> Unit,
) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        val view = LocalView.current
        DisposableEffect(view) {
            (view.parent as? DialogWindowProvider)?.window?.let { w ->
                w.setDimAmount(0.45f)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    w.addFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
                    w.attributes = w.attributes.apply { blurBehindRadius = 48 }
                }
            }
            onDispose { }
        }
        Box(
            Modifier
                .fillMaxSize()
                .clickable(onClick = onDismiss, indication = null, interactionSource = null),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                modifier = Modifier.widthIn(max = 320.dp).padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                val aspect = item.content.aspectRatio.coerceIn(0.4f, 2.5f)
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    shadowElevation = 12.dp,
                    color = MaterialTheme.colorScheme.surface,
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 460.dp)
                        .aspectRatio(aspect, matchHeightConstraintsFirst = aspect < 0.7f)
                        .clip(RoundedCornerShape(18.dp))
                        .clickable(role = Role.Button, onClick = onOpen),
                ) {
                    item.content.PreviewBody(Modifier.fillMaxSize())
                }
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                    shadowElevation = 8.dp,
                    modifier = Modifier.width(240.dp),
                ) {
                    Column {
                        PreviewMenuRow(
                            text = stringResource(R.string.floating_open),
                            icon = Icons.Outlined.OpenInFull,
                            color = MaterialTheme.colorScheme.onSurface,
                            onClick = onOpen,
                        )
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                        PreviewMenuRow(
                            text = stringResource(R.string.floating_close),
                            icon = Icons.Outlined.Close,
                            color = MaterialTheme.colorScheme.error,
                            onClick = onClose,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun PreviewMenuRow(text: String, icon: ImageVector, color: Color, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text, color = color, fontSize = 16.sp, modifier = Modifier.weight(1f))
        Icon(icon, contentDescription = null, tint = color, modifier = Modifier.size(20.dp))
    }
}

/** The snapshot taken at the last collapse, scaled to fit; or the type symbol and title. */
@Composable
internal fun FloatingDefaultPreview(content: FloatingContent, modifier: Modifier) {
    val shot = content.previewSnapshot
    if (shot != null) {
        Image(
            bitmap = shot.asImageBitmap(),
            contentDescription = content.title,
            contentScale = ContentScale.Fit,
            modifier = modifier.background(MaterialTheme.colorScheme.surface),
        )
        return
    }
    Column(
        modifier = modifier.background(MaterialTheme.colorScheme.surfaceContainer).padding(20.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(
            content.symbol.vector(),
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(44.dp),
        )
        Spacer(Modifier.height(12.dp))
        Text(
            content.title,
            color = MaterialTheme.colorScheme.onSurface,
            fontSize = 15.sp,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
