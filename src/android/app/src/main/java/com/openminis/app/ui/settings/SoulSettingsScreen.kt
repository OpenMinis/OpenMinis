package com.openminis.app.ui.settings

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.R
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.ui.components.MinisOutlinedButton
import com.openminis.app.ui.components.MinisTextButton
import com.openminis.app.ui.components.safeLaunchPicker
import com.openminis.app.agent.SoulBodyLimitCheck
import com.openminis.app.agent.SoulIcon
import com.openminis.app.agent.SoulIconCropIO
import com.openminis.app.agent.SoulFile
import com.openminis.app.agent.SoulMDParser
import com.openminis.app.agent.SoulMetadata
import com.openminis.app.agent.SoulStore
import com.openminis.app.agent.SoulUserProfile
import com.openminis.app.agent.SoulUserRules
import com.openminis.app.agent.SystemPromptBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.withContext

/**
 * [T-soul-md] Settings page for editing SOUL.md. Mirrors iOS
 * `SoulSettingsView` (commit 6370d5a):
 *   - Header preview card showing `✨ [name]` + `[style]` (emoji is
 *     locked to ✨; the editable emoji field was removed to keep
 *     identity surface consistent across the app)
 *   - Identity fields: name, style, lang (Auto / Chinese / English)
 *   - Personality prompt (multiline) with soft-warning + hard-truncate
 *     length indicators (>2000 chars = yellow, >4000 = red)
 *   - "Restore Default" with confirmation dialog
 *   - "Save" writes to SOUL.md via [SoulStore.save] and refreshes the
 *     in-memory metadata cache so chat bubble headers update without a
 *     restart.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SoulSettingsScreen(onBack: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var name by remember { mutableStateOf(SoulMetadata.DEFAULT.name) }
    var style by remember { mutableStateOf(SoulMetadata.DEFAULT.style) }
    var lang by remember { mutableStateOf(SoulMetadata.DEFAULT.lang) }
    var body by remember { mutableStateOf("") }
    var loaded by remember { mutableStateOf(false) }
    var showRestoreDialog by remember { mutableStateOf(false) }
    var saveError by remember { mutableStateOf<String?>(null) }
    // Preserve the raw `emoji` field exactly as it appears in SOUL.md so
    // Save round-trips without clobbering a value the user may have set
    // on another device (or an older build). Not surfaced in the UI —
    // the identity emoji shown to the user is locked to ✨ everywhere
    // (see [SoulMetadata.displayEmoji]).
    var preservedEmoji by remember { mutableStateOf(SoulMetadata.DEFAULT.emoji) }
    // [T-android-soul-custom-icon] The user-settable identity icon: an emoji
    // literal, a data:image/png;base64 URI, or empty for the default sparkle.
    var icon by remember { mutableStateOf(SoulMetadata.DEFAULT.icon) }
    var showIconMenu by remember { mutableStateOf(false) }
    var showEmojiSheet by remember { mutableStateOf(false) }
    var iconError by remember { mutableStateOf<String?>(null) }

    // [PAR-261116-01] "You": the user's own picture, display name and what
    // the assistant calls them. Drafts beside the profile the page loaded;
    // Save applies only the fields that differ, on the profile as it is on
    // disk then (SoulUserProfile.applySettingsEdits), so a field changed
    // meanwhile through minis-config and not touched here is kept.
    var loadedUser by remember { mutableStateOf(SoulUserProfile()) }
    var userName by remember { mutableStateOf("") }
    var userCall by remember { mutableStateOf("") }
    var userIcon by remember { mutableStateOf("") }
    var showUserIconMenu by remember { mutableStateOf(false) }
    var showUserEmojiSheet by remember { mutableStateOf(false) }
    // Which picture the image picker was opened for.
    var pickingUserIcon by remember { mutableStateOf(false) }

    // [T-android-soul-save-in-appbar] What was loaded from disk, kept so
    // "has the user changed anything" is a comparison rather than a flag.
    //
    // A boolean set by every onValueChange would report dirty after a round
    // trip that lands back on the original text (type a character, delete it),
    // and would need a reset at each of the several places state is
    // reassigned — the load, the restore-default, and the save itself. A
    // snapshot compared by value cannot drift out of sync with the fields.
    var baseline by remember { mutableStateOf<SoulFile?>(null) }

    // [T-android-soul-custom-icon] Image import. [FIX-261123-AVATAR-ANDROID]
    // A picked image is decoded off the main thread (downsampled to 2048 px,
    // EXIF applied, first frame) and opens the crop screen; the chosen square
    // is cut and encoded off the main thread into the same <= 96 px PNG data
    // URI as before. Cancel keeps the current picture.
    val iconUnreadableMsg = stringResource(R.string.soul_icon_error_unreadable)
    val iconTooLargeMsg = stringResource(R.string.soul_icon_error_too_large)
    var cropSource by remember { mutableStateOf<android.graphics.Bitmap?>(null) }
    val imagePicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.PickVisualMedia(),
    ) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch {
            val bmp = withContext(Dispatchers.IO) { SoulIconCropIO.loadForCropping(context, uri) }
            if (bmp == null || bmp.width <= 0 || bmp.height <= 0) {
                iconError = iconUnreadableMsg
            } else {
                cropSource = bmp
            }
        }
    }
    cropSource?.let { source ->
        SoulIconCropDialog(
            image = source,
            onCancel = { cropSource = null },
            onConfirm = { rect ->
                cropSource = null
                val forUser = pickingUserIcon
                scope.launch {
                    val result = withContext(Dispatchers.Default) { SoulIconCropIO.encodeCropped(source, rect) }
                    when (result) {
                        is SoulIcon.EncodeResult.Success ->
                            if (forUser) userIcon = result.dataUri else icon = result.dataUri
                        is SoulIcon.EncodeResult.Failure -> iconError = when (result.reason) {
                            SoulIcon.Rejection.TOO_LARGE -> iconTooLargeMsg
                            SoulIcon.Rejection.UNREADABLE -> iconUnreadableMsg
                        }
                    }
                }
            },
        )
    }

    // Initial load + (defensive) ensureExists. The Application-level call
    // already seeded on first run, but loading from a freshly cleared app
    // shouldn't crash.
    LaunchedEffect(Unit) {
        val parsed = withContext(Dispatchers.IO) {
            SoulStore.ensureExists(context)
            SoulStore.load(context) ?: SoulMDParser.parse(SoulStore.DEFAULT_CONTENT)
        }
        name = parsed.metadata.name
        preservedEmoji = parsed.metadata.emoji
        icon = parsed.metadata.icon
        style = parsed.metadata.style
        lang = parsed.metadata.lang
        body = parsed.body
        loadedUser = parsed.metadata.user
        userName = loadedUser.shownValue(SoulUserProfile.KEY_NAME)
        userCall = loadedUser.shownValue(SoulUserProfile.KEY_CALL)
        userIcon = loadedUser.shownValue(SoulUserProfile.KEY_ICON)
        // [T-android-soul-save-in-appbar] Snapshot what disk holds, so the
        // dirty check starts from the loaded state rather than from the
        // pre-load defaults (which would read as "changed" immediately).
        //
        // Rebuilt through the same normalisation Save applies (ifBlank
        // fallbacks) rather than stored raw: a file whose `lang` is empty on
        // disk would otherwise compare unequal to the field state the instant
        // it loaded, and the screen would open already dirty.
        baseline = SoulFile(
            metadata = SoulMetadata(
                name = parsed.metadata.name.ifBlank { SoulMetadata.DEFAULT.name },
                emoji = parsed.metadata.emoji.ifBlank { SoulMetadata.DEFAULT.emoji },
                icon = parsed.metadata.icon,
                style = parsed.metadata.style,
                lang = parsed.metadata.lang.ifBlank { SoulMetadata.DEFAULT.lang },
            ),
            body = parsed.body,
        )
        loaded = true
    }

    // Language-aware length check used by both the editor counter and the
    // Save button's enabled state. See [SoulStore.isOverLimit] for the rule.
    val bodyLimitCheck by remember(body) { derivedStateOf { SoulStore.isOverLimit(body) } }

    val currentFile = SoulFile(
        metadata = SoulMetadata(
            name = name.ifBlank { SoulMetadata.DEFAULT.name },
            emoji = preservedEmoji.ifBlank { SoulMetadata.DEFAULT.emoji },
            icon = icon,
            style = style,
            lang = lang.ifBlank { SoulMetadata.DEFAULT.lang },
        ),
        body = body,
    )
    // The persona is compared without the user's profile (both sides carry an
    // empty one); the profile has its own check, field against draft.
    val userDrafts = mapOf(
        SoulUserProfile.KEY_NAME to userName,
        SoulUserProfile.KEY_CALL to userCall,
        SoulUserProfile.KEY_ICON to userIcon,
    )
    val userDirty = SoulUserProfile.draftsChanged(loadedUser, userDrafts, SystemPromptBuilder::scrubForStorage)
    val isDirty = loaded && baseline != null && (currentFile != baseline || userDirty)
    var showDiscardDialog by remember { mutableStateOf(false) }

    val save: () -> Unit = {
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    // [PAR-261116-01] The profile on disk now, with this
                    // page's changed fields applied to it.
                    val onDisk = SoulStore.load(context)?.metadata?.user ?: SoulUserProfile()
                    val user = onDisk.applySettingsEdits(
                        loadedUser, userDrafts, System.currentTimeMillis(), SystemPromptBuilder::scrubForStorage,
                    )
                    SoulStore.save(context, currentFile.copy(metadata = currentFile.metadata.copy(user = user)))
                }
                onBack()
            } catch (t: Throwable) {
                saveError = t.message ?: "save failed"
            }
        }
        Unit
    }

    // [T-android-soul-save-in-appbar] Leaving with unsaved edits asks first.
    // Routed through one lambda so the app bar's back arrow and the system
    // back gesture cannot disagree about whether the guard applies.
    val attemptBack: () -> Unit = {
        if (isDirty) showDiscardDialog = true else onBack()
    }
    BackHandler(enabled = isDirty) { showDiscardDialog = true }

    SettingsScaffold(
        title = stringResource(R.string.soul_settings_title),
        onBack = attemptBack,
        actions = {
            // Save lives in the app bar, where a top-level commit action
            // belongs and where it stays reachable without scrolling the
            // (long) prompt editor to the bottom.
            MinisTextButton(
                onClick = save,
                enabled = loaded && isDirty && !bodyLimitCheck.isOverLimit,
            ) { Text(stringResource(R.string.soul_save)) }
        },
    ) {
        SettingsSection(
            header = stringResource(R.string.soul_section_preview),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // [T-android-soul-custom-icon] A bare glyph does not read as
                // tappable — reported on iOS review — so the icon sits on a
                // filled circle with a hairline border and a pencil badge.
                // The circle doubles as the backdrop for transparent PNGs,
                // which by definition have no background of their own.
                Box(modifier = Modifier.width(48.dp), contentAlignment = Alignment.Center) {
                    Box(
                        modifier = Modifier
                            .size(44.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.surfaceVariant)
                            .border(
                                width = 1.dp,
                                color = MaterialTheme.colorScheme.outlineVariant,
                                shape = CircleShape,
                            )
                            .clickable { showIconMenu = true },
                        contentAlignment = Alignment.Center,
                    ) {
                        SoulIconGlyph(icon = icon, sizeDp = 30.dp, emojiSp = 24.sp)
                        // Badge kept INSIDE the circle's bounds: on iOS an
                        // overhanging badge was clipped to a sliver by the
                        // enclosing button label.
                        Icon(
                            imageVector = Icons.Filled.Edit,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onPrimary,
                            modifier = Modifier
                                .align(Alignment.BottomEnd)
                                .padding(2.dp)
                                .size(14.dp)
                                .clip(CircleShape)
                                .background(MaterialTheme.colorScheme.primary)
                                .padding(2.5.dp),
                        )
                    }
                    SoulIconMenu(
                        expanded = showIconMenu,
                        hasIcon = icon.isNotEmpty(),
                        onDismiss = { showIconMenu = false },
                        onChooseEmoji = { showIconMenu = false; showEmojiSheet = true },
                        onChooseImage = {
                            showIconMenu = false
                            pickingUserIcon = false
                            imagePicker.safeLaunchPicker(
                                PickVisualMediaRequest(
                                    ActivityResultContracts.PickVisualMedia.ImageOnly,
                                ),
                                context,
                                "SoulSettings",
                            )
                        },
                        onUseDefault = { showIconMenu = false; icon = "" },
                    )
                }
                Column(modifier = Modifier.padding(start = 4.dp)) {
                    Text(
                        text = name.ifBlank { "Minis" },
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    if (style.isNotBlank()) {
                        Text(
                            text = style,
                            fontSize = 13.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
        }

        SettingsSection(
            header = stringResource(R.string.soul_section_identity),
        ) {
            Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text(stringResource(R.string.soul_field_name)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(8.dp))
                // Emoji field intentionally removed — identity emoji is
                // locked to ✨; only name / style / lang are editable.
                OutlinedTextField(
                    value = style,
                    onValueChange = { style = it },
                    label = { Text(stringResource(R.string.soul_field_style)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(8.dp))
                LangPicker(lang = lang, onLangChange = { lang = it })
            }
        }

        // [PAR-261116-01] iOS Settings > Soul > You.
        SettingsSection(
            header = stringResource(R.string.soul_user_section),
            footer = stringResource(R.string.soul_user_footer),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable { showUserIconMenu = true }
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.soul_user_picture),
                    fontSize = 16.sp,
                    color = MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.weight(1f),
                )
                Box {
                    if (userIcon.isEmpty()) {
                        Text(
                            text = stringResource(R.string.soul_user_picture_not_set),
                            fontSize = 14.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    } else {
                        com.openminis.app.ui.chat.UserAvatarGlyph(icon = userIcon, size = 36.dp)
                    }
                    SoulIconMenu(
                        expanded = showUserIconMenu,
                        hasIcon = userIcon.isNotEmpty(),
                        onDismiss = { showUserIconMenu = false },
                        onChooseEmoji = { showUserIconMenu = false; showUserEmojiSheet = true },
                        onChooseImage = {
                            showUserIconMenu = false
                            pickingUserIcon = true
                            imagePicker.safeLaunchPicker(
                                PickVisualMediaRequest(
                                    ActivityResultContracts.PickVisualMedia.ImageOnly,
                                ),
                                context,
                                "SoulSettings",
                            )
                        },
                        onUseDefault = { showUserIconMenu = false; userIcon = "" },
                        clearLabel = stringResource(R.string.soul_user_remove_picture),
                    )
                }
            }
            Column(modifier = Modifier.padding(horizontal = 12.dp).padding(bottom = 8.dp)) {
                OutlinedTextField(
                    value = userName,
                    onValueChange = { userName = it },
                    label = { Text(stringResource(R.string.soul_user_display_name)) },
                    placeholder = { Text(stringResource(R.string.soul_user_optional)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(
                    value = userCall,
                    // The assistant is told this name: at most 40 characters, cut as typed.
                    onValueChange = { typed ->
                        val clusters = SoulUserRules.characters(typed)
                        userCall = if (clusters.size > SoulUserRules.MAX_CALL_CHARS) {
                            clusters.take(SoulUserRules.MAX_CALL_CHARS).joinToString("")
                        } else typed
                    },
                    label = { Text(stringResource(R.string.soul_user_call_me)) },
                    placeholder = { Text(stringResource(R.string.soul_user_optional)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }

        SettingsSection(
            header = stringResource(R.string.soul_section_personality),
            footer = stringResource(R.string.soul_personality_footer, SoulStore.BODY_TOKEN_LIMIT),
        ) {
            Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                // [T-android-editor-keyboard-overlap] The page scrolls and
                // pads for the keyboard (SettingsScaffold); this field asks
                // it to keep the caret's line in view, not just the field.
                com.openminis.app.ui.components.DocumentEditorField(
                    value = body,
                    onValueChange = { body = it },
                    modifier = Modifier.fillMaxWidth(),
                    textStyle = MaterialTheme.typography.bodyMedium.copy(
                        fontFamily = FontFamily.Monospace,
                    ),
                    placeholder = stringResource(R.string.soul_body_placeholder),
                    contentPadding = androidx.compose.foundation.layout.PaddingValues(16.dp),
                    outlined = true,
                    ownScroll = false,
                    minHeight = 240.dp,
                )
                Spacer(Modifier.height(6.dp))
                val isOverLimit = bodyLimitCheck.isOverLimit
                val warnColor: Color =
                    if (isOverLimit) Color(0xFFFF3B30)
                    else MaterialTheme.colorScheme.onSurfaceVariant
                val indicatorText: String = when (val c = bodyLimitCheck) {
                    is SoulBodyLimitCheck.Ok -> {
                        // Show the unit that matches whichever rule the
                        // current body is being measured against — mirrors
                        // iOS soulBodyCountText.
                        soulBodyCountTextAndroid(body)
                    }
                    // [FEAT-261107-02] One token rule, like iOS: "N / 3000 tokens".
                    is SoulBodyLimitCheck.OverLimit -> stringResource(
                        R.string.soul_over_limit_tokens, c.count, c.cap,
                    )
                }
                Text(
                    text = indicatorText,
                    fontSize = 12.sp,
                    color = warnColor,
                )
            }
        }

        SettingsSection {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                MinisOutlinedButton(
                    onClick = { showRestoreDialog = true },
                    // [T-android-soul-save-in-appbar] Full width now that Save
                    // has moved to the app bar and this is the only button left
                    // in the row.
                    modifier = Modifier.fillMaxWidth(),
                ) { Text(stringResource(R.string.soul_restore_default)) }
            }
        }
    }

    // [T-android-soul-save-in-appbar] Unsaved-changes guard.
    //
    // Each button leads with the verdict and then names the consequence
    // ("OK, discard" / "Cancel, keep editing"), so the row scans correctly
    // whether the user reads the leading word or the trailing one — a bare
    // "Discard"/"Keep editing" pair reads fine but gives no cue about which
    // side is the safe one.
    //
    // Dismissing the dialog by tapping outside keeps the edits — the
    // conservative reading of an ambiguous gesture.
    if (showDiscardDialog) {
        AlertDialog(
            onDismissRequest = { showDiscardDialog = false },
            title = { Text(stringResource(R.string.soul_discard_confirm_title)) },
            text = { Text(stringResource(R.string.soul_discard_confirm_body)) },
            confirmButton = {
                MinisTextButton(onClick = {
                    showDiscardDialog = false
                    onBack()
                }) { Text(stringResource(R.string.soul_discard_confirm)) }
            },
            dismissButton = {
                MinisTextButton(onClick = { showDiscardDialog = false }) {
                    Text(stringResource(R.string.soul_discard_cancel))
                }
            },
        )
    }

    if (showRestoreDialog) {
        AlertDialog(
            onDismissRequest = { showRestoreDialog = false },
            title = { Text(stringResource(R.string.soul_restore_confirm_title)) },
            text = { Text(stringResource(R.string.soul_restore_confirm_body)) },
            confirmButton = {
                MinisButton(onClick = {
                    val parsed = SoulMDParser.parse(SoulStore.DEFAULT_CONTENT)
                    name = parsed.metadata.name
                    preservedEmoji = parsed.metadata.emoji
                    icon = parsed.metadata.icon
                    style = parsed.metadata.style
                    lang = parsed.metadata.lang
                    body = parsed.body
                    showRestoreDialog = false
                }) { Text(stringResource(R.string.soul_restore_default)) }
            },
            dismissButton = {
                MinisOutlinedButton(onClick = { showRestoreDialog = false }) {
                    Text(stringResource(R.string.soul_cancel))
                }
            },
        )
    }

    saveError?.let { err ->
        AlertDialog(
            onDismissRequest = { saveError = null },
            title = { Text(stringResource(R.string.soul_save_error_title)) },
            text = { Text(err) },
            confirmButton = {
                MinisButton(onClick = { saveError = null }) { Text(stringResource(R.string.soul_ok)) }
            },
        )
    }

    // [T-android-soul-custom-icon] Image rejection is explained after the
    // fact here. There is no longer a transparency requirement to state up
    // front — any image is accepted (see soul_icon_image_hint) — so the only
    // remaining rejections are "couldn't be read" and "too large", neither of
    // which can be predicted before the user picks a file.
    iconError?.let { err ->
        AlertDialog(
            onDismissRequest = { iconError = null },
            title = { Text(stringResource(R.string.soul_icon_error_title)) },
            text = { Text(err) },
            confirmButton = {
                MinisButton(onClick = { iconError = null }) { Text(stringResource(R.string.soul_ok)) }
            },
        )
    }

    if (showEmojiSheet) {
        SoulEmojiPickerSheet(
            current = if (SoulIcon.isDataUri(icon)) "" else icon,
            onDismiss = { showEmojiSheet = false },
            onPick = { chosen -> icon = chosen; showEmojiSheet = false },
        )
    }

    if (showUserEmojiSheet) {
        SoulEmojiPickerSheet(
            current = if (SoulIcon.isDataUri(userIcon)) "" else userIcon,
            onDismiss = { showUserEmojiSheet = false },
            onPick = { chosen -> userIcon = chosen; showUserEmojiSheet = false },
            title = stringResource(R.string.soul_user_emoji_title),
            placeholder = "",
        )
    }
}

/**
 * [T-android-soul-custom-icon] The icon itself, rendered the same way
 * everywhere it appears: a decoded bitmap, an emoji, or the default sparkle.
 *
 * The bitmap decode is `remember`ed on the icon string. Without that, the
 * chat header would re-decode base64 on every recomposition — and headers
 * recompose on every streaming tick.
 */
@Composable
internal fun SoulIconGlyph(
    icon: String,
    sizeDp: Dp,
    emojiSp: TextUnit,
    sparkleTint: Brush? = null,
) {
    val bitmap = remember(icon) { SoulIcon.decode(icon) }
    when {
        // [FIX-261123-AVATAR-ANDROID] A circle, like the user's picture and
        // like iOS: two shapes side by side in a chat read as a mistake.
        // Clipping here is also what makes an opaque image acceptable at all;
        // stored pictures are untouched, the shape is presentation only.
        bitmap != null -> Image(
            bitmap = bitmap.asImageBitmap(),
            contentDescription = null,
            modifier = Modifier
                .size(sizeDp)
                .clip(CircleShape),
        )
        icon.isNotEmpty() -> Text(text = icon, fontSize = emojiSp)
        // Unset: byte-for-byte the previous sparkle, so a user who never
        // touches this sees no visual change at all.
        sparkleTint != null -> Icon(
            imageVector = Icons.Filled.AutoAwesome,
            contentDescription = null,
            tint = Color.White,
            modifier = Modifier
                .size(sizeDp)
                .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
                .drawWithContent {
                    drawContent()
                    drawRect(brush = sparkleTint, blendMode = BlendMode.SrcIn)
                },
        )
        else -> Text(text = SoulMetadata.DISPLAY_EMOJI, fontSize = emojiSp)
    }
}

@Composable
private fun SoulIconMenu(
    expanded: Boolean,
    hasIcon: Boolean,
    onDismiss: () -> Unit,
    onChooseEmoji: () -> Unit,
    onChooseImage: () -> Unit,
    onUseDefault: () -> Unit,
    /** [PAR-261116-01] The user's picture says "Remove Picture"; the Soul icon "Use Default". */
    clearLabel: String = stringResource(R.string.soul_icon_use_default),
) {
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuItem(
            text = { Text(stringResource(R.string.soul_icon_choose_emoji)) },
            onClick = onChooseEmoji,
        )
        DropdownMenuItem(
            text = {
                Column {
                    Text(stringResource(R.string.soul_icon_choose_image))
                    // Stated up front: any image, the user picks the square, it
                    // is shown as a circle (no alpha requirement).
                    Text(
                        text = stringResource(R.string.soul_icon_image_hint),
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            },
            onClick = onChooseImage,
        )
        // Only offered when there is something to clear.
        if (hasIcon) {
            DropdownMenuItem(
                text = { Text(clearLabel) },
                onClick = onUseDefault,
            )
        }
    }
}

/**
 * Two rows of suggestions, tap-to-fill, a live preview at render size, and a
 * free-form field that normalizes per keystroke.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SoulEmojiPickerSheet(
    current: String,
    onDismiss: () -> Unit,
    onPick: (String) -> Unit,
    title: String = stringResource(R.string.soul_icon_emoji_title),
    /** What the preview shows with nothing chosen: the default sparkle, or nothing for the user's picture. */
    placeholder: String = SoulMetadata.DISPLAY_EMOJI,
) {
    var draft by remember { mutableStateOf(current) }
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp)
                .padding(bottom = 28.dp),
        ) {
            Text(
                text = title,
                fontSize = 17.sp,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurface,
            )
            Spacer(Modifier.height(16.dp))

            // Preview at the size the icon is actually drawn on the card.
            Box(
                modifier = Modifier
                    .align(Alignment.CenterHorizontally)
                    .size(56.dp)
                    .clip(CircleShape)
                    .background(MaterialTheme.colorScheme.surfaceVariant),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = draft.ifEmpty { placeholder },
                    fontSize = 30.sp,
                )
            }
            Spacer(Modifier.height(20.dp))

            SoulIcon.SUGGESTED_EMOJI.chunked(8).forEach { row ->
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceEvenly,
                ) {
                    row.forEach { e ->
                        Box(
                            modifier = Modifier
                                .size(40.dp)
                                .clip(CircleShape)
                                .background(
                                    if (e == draft) MaterialTheme.colorScheme.primaryContainer
                                    else Color.Transparent,
                                )
                                .clickable { draft = e },
                            contentAlignment = Alignment.Center,
                        ) { Text(text = e, fontSize = 22.sp) }
                    }
                }
                Spacer(Modifier.height(8.dp))
            }

            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                value = draft,
                // Normalized PER KEYSTROKE rather than validated on submit:
                // a second emoji replaces the first, and non-emoji input is
                // dropped silently instead of being accepted then rejected.
                onValueChange = { draft = SoulIcon.normalizeEmojiInput(it) },
                label = { Text(stringResource(R.string.soul_icon_emoji_field)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )

            Spacer(Modifier.height(20.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                MinisOutlinedButton(onClick = onDismiss, modifier = Modifier.weight(1f)) {
                    Text(stringResource(R.string.soul_cancel))
                }
                MinisButton(
                    onClick = { onPick(draft) },
                    enabled = draft.isNotEmpty(),
                    modifier = Modifier.weight(1f),
                ) { Text(stringResource(R.string.soul_icon_set)) }
            }
        }
    }
}

/// Render the within-budget counter, "N / 3000 tokens" (iOS soulBodyCountText).
/// Standalone helper so it stays out of the Composable hot-path's expression budget.
@Composable
private fun soulBodyCountTextAndroid(body: String): String {
    // [FEAT-261107-02] The same count the limit check uses (SoulStore.tokenCount).
    val count = SoulStore.tokenCount(body)
    if (count == 0) return stringResource(R.string.soul_count_zero)
    return stringResource(R.string.soul_count_tokens, count, SoulStore.BODY_TOKEN_LIMIT)
}

/** [T-soul-lang-button-wrap] Side padding of the language buttons. */
internal val LANG_BUTTON_SIDE_PADDING = 8.dp

@Composable
private fun LangButtonLabel(label: String) {
    Text(label, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LangPicker(lang: String, onLangChange: (String) -> Unit) {
    val options = listOf(
        "auto" to stringResource(R.string.soul_lang_auto),
        "zh" to stringResource(R.string.soul_lang_zh),
        "en" to stringResource(R.string.soul_lang_en),
    )
    val current = options.firstOrNull { it.first == lang } ?: options.first()
    var expanded by remember { mutableStateOf(false) }
    // Render the picker as a simple labeled row of buttons. Three options
    // (auto / Chinese / English) fit comfortably without a dropdown — avoids
    // depending on material3 ExposedDropdownMenu, which has a fragile
    // alignment story across compose versions.
    Column(modifier = Modifier.fillMaxWidth()) {
        Text(
            text = stringResource(R.string.soul_field_lang),
            fontSize = 13.sp,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(start = 4.dp, bottom = 4.dp),
        )
        // [T-soul-lang-button-wrap] Three equal-width buttons leave little room
        // once the default 24dp side padding is taken: on narrow phones
        // "English" broke mid-word ("Englis" / "h"). Keep labels on one line
        // and use a tighter side padding.
        val padding = PaddingValues(horizontal = LANG_BUTTON_SIDE_PADDING, vertical = 8.dp)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            options.forEach { (key, label) ->
                if (key == current.first) {
                    MinisButton(
                        onClick = { onLangChange(key) },
                        modifier = Modifier.weight(1f),
                        contentPadding = padding,
                    ) { LangButtonLabel(label) }
                } else {
                    MinisOutlinedButton(
                        onClick = { onLangChange(key) },
                        modifier = Modifier.weight(1f),
                        contentPadding = padding,
                    ) { LangButtonLabel(label) }
                }
            }
        }
    }
    expanded // suppress unused-var warning
}
