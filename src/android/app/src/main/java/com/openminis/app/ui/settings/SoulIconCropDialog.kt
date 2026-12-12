package com.openminis.app.ui.settings

import android.graphics.Bitmap
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.openminis.app.R
import com.openminis.app.agent.SoulIconCropMath
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * [FIX-261123-AVATAR-ANDROID] The crop screen a picked avatar picture opens
 * first, as on iOS (`SoulIconCropSheet`): a square frame with a circle guide
 * (pictures are shown as circles), drag to move, pinch to zoom 1-8x, double
 * tap for 2x / back, Reset, Cancel (keeps the current picture) and Choose.
 *
 * Only state and drawing live here; the geometry is [SoulIconCropMath] and
 * the crop and encode run off the main thread in the caller.
 */
@Composable
internal fun SoulIconCropDialog(
    image: Bitmap,
    onCancel: () -> Unit,
    onConfirm: (SoulIconCropMath.CropRect) -> Unit,
) {
    Dialog(
        onDismissRequest = onCancel,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        SoulIconCropContent(image = image, onCancel = onCancel, onConfirm = onConfirm)
    }
}

/** The screen's words; render tests pass them in (they cannot read app resources). */
internal data class SoulIconCropLabels(
    val title: String,
    val hint: String,
    val cancel: String,
    val choose: String,
    val reset: String,
)

@Composable
internal fun soulIconCropLabels() = SoulIconCropLabels(
    title = stringResource(R.string.soul_icon_crop_title),
    hint = stringResource(R.string.soul_icon_crop_hint),
    cancel = stringResource(R.string.cancel),
    choose = stringResource(R.string.soul_icon_crop_choose),
    reset = stringResource(R.string.soul_icon_crop_reset),
)

/**
 * The screen itself, without the dialog window (render tests draw this).
 * [initialZoom] / [initialOffset] are for those tests; the app starts at 1 / 0.
 */
@Composable
internal fun SoulIconCropContent(
    image: Bitmap,
    onCancel: () -> Unit,
    onConfirm: (SoulIconCropMath.CropRect) -> Unit,
    initialZoom: Float = 1f,
    initialOffset: Offset = Offset.Zero,
    labels: SoulIconCropLabels = soulIconCropLabels(),
) {
    val imageBitmap = remember(image) { image.asImageBitmap() }
    val imageW = image.width.toFloat()
    val imageH = image.height.toFloat()
    var zoom by remember { mutableFloatStateOf(SoulIconCropMath.clampZoom(initialZoom)) }
    var offsetX by remember { mutableFloatStateOf(initialOffset.x) }
    var offsetY by remember { mutableFloatStateOf(initialOffset.y) }
    // Edge of the frame in px from the last layout; read when Choose is tapped.
    var frameSide by remember { mutableFloatStateOf(0f) }
    val title = labels.title
    val hint = labels.hint

    fun setOffset(x: Float, y: Float, side: Float) {
        val (cx, cy) = SoulIconCropMath.clampOffset(x, y, imageW, imageH, side, zoom)
        offsetX = cx
        offsetY = cy
    }

    run {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .safeDrawingPadding(),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(onClick = onCancel) {
                    Text(labels.cancel, color = Color.White, fontSize = 16.sp)
                }
                Text(
                    text = title,
                    color = Color.White,
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                TextButton(
                    onClick = {
                        SoulIconCropMath.cropRect(image.width, image.height, frameSide, zoom, offsetX, offsetY)
                            ?.let(onConfirm)
                    },
                    enabled = frameSide > 0f,
                ) {
                    Text(
                        labels.choose,
                        color = Color.White,
                        fontSize = 16.sp,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            }
            BoxWithConstraints(
                modifier = Modifier.weight(1f).fillMaxWidth(),
                contentAlignment = Alignment.Center,
            ) {
                val density = LocalDensity.current
                val margin = with(density) { 24.dp.toPx() }
                val side = (min(constraints.maxWidth, constraints.maxHeight) - margin * 2).coerceAtLeast(1f)
                SideEffect {
                    // A new frame size (rotation, window resize) re-clamps the
                    // offset so the picture still covers the frame.
                    if (frameSide != side) setOffset(offsetX, offsetY, side)
                    frameSide = side
                }
                Canvas(
                    modifier = Modifier
                        .fillMaxSize()
                        .clipToBounds()
                        .semantics { contentDescription = "$title. $hint" }
                        .pointerInput(image, side) {
                            detectTransformGestures { _, pan, zoomChange, _ ->
                                val old = zoom
                                zoom = SoulIconCropMath.clampZoom(old * zoomChange)
                                // Zoom about the frame centre: the point under it stays put.
                                val k = zoom / old
                                setOffset(offsetX * k + pan.x, offsetY * k + pan.y, side)
                            }
                        }
                        .pointerInput(image, side) {
                            detectTapGestures(onDoubleTap = {
                                if (zoom > 1f) {
                                    zoom = 1f
                                    offsetX = 0f
                                    offsetY = 0f
                                } else {
                                    zoom = 2f
                                    setOffset(offsetX * 2f, offsetY * 2f, side)
                                }
                            })
                        },
                ) {
                    val scale = SoulIconCropMath.baseScale(imageW, imageH, side) * zoom
                    // Drawn with the clamped offset, so no frame of a layout
                    // change can show past the picture's edge.
                    val (drawX, drawY) = SoulIconCropMath.clampOffset(offsetX, offsetY, imageW, imageH, side, zoom)
                    val drawnW = imageW * scale
                    val drawnH = imageH * scale
                    val cx = size.width / 2f
                    val cy = size.height / 2f
                    drawImage(
                        image = imageBitmap,
                        dstOffset = IntOffset(
                            (cx - drawnW / 2f + drawX).roundToInt(),
                            (cy - drawnH / 2f + drawY).roundToInt(),
                        ),
                        dstSize = IntSize(drawnW.roundToInt(), drawnH.roundToInt()),
                        filterQuality = FilterQuality.High,
                    )
                    val frame = Rect(Offset(cx - side / 2f, cy - side / 2f), Size(side, side))
                    // Dim everything outside the square, then outline the
                    // square and the circle inside it.
                    val dim = Path().apply {
                        fillType = PathFillType.EvenOdd
                        addRect(Rect(Offset.Zero, size))
                        addRect(frame)
                    }
                    drawPath(dim, Color.Black.copy(alpha = 0.6f))
                    drawRect(
                        color = Color.White.copy(alpha = 0.9f),
                        topLeft = frame.topLeft,
                        size = frame.size,
                        style = Stroke(width = 1.dp.toPx()),
                    )
                    drawCircle(
                        color = Color.White.copy(alpha = 0.45f),
                        radius = side / 2f,
                        center = frame.center,
                        style = Stroke(
                            width = 1.dp.toPx(),
                            pathEffect = PathEffect.dashPathEffect(floatArrayOf(4.dp.toPx(), 4.dp.toPx())),
                        ),
                    )
                }
            }
            Column(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(
                    text = hint,
                    color = Color.White.copy(alpha = 0.6f),
                    fontSize = 13.sp,
                    textAlign = TextAlign.Center,
                )
                Box(modifier = Modifier.padding(top = 4.dp)) {
                    TextButton(
                        onClick = { zoom = 1f; offsetX = 0f; offsetY = 0f },
                        enabled = zoom != 1f || offsetX != 0f || offsetY != 0f,
                    ) {
                        Text(
                            labels.reset,
                            color = if (zoom != 1f || offsetX != 0f || offsetY != 0f) Color.White
                            else Color.White.copy(alpha = 0.35f),
                            fontSize = 16.sp,
                        )
                    }
                }
            }
        }
    }
}
