package com.openminis.app.ui.settings

import androidx.compose.material.icons.outlined.PictureInPictureAlt
import com.openminis.app.R
import com.openminis.app.data.repository.AppIconRepository
import com.openminis.app.ui.components.MinisTextButton

import android.content.Context
import android.content.SharedPreferences
import android.app.LocaleManager
import android.os.Build
import android.os.LocaleList
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.automirrored.outlined.Send
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.outlined.Bolt
import androidx.compose.material.icons.outlined.CloseFullscreen
import androidx.compose.material.icons.outlined.MarkChatUnread
import androidx.compose.material.icons.outlined.BrightnessAuto
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.DarkMode
import androidx.compose.material.icons.outlined.FormatSize
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.Home
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.StopCircle
import androidx.compose.material.icons.outlined.Launch
import androidx.compose.material.icons.outlined.Psychology
import androidx.compose.material.icons.outlined.LightMode
import androidx.compose.material.icons.outlined.ScreenLockPortrait
import androidx.compose.material.icons.outlined.UnfoldLess
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.painter.BitmapPainter
import androidx.compose.ui.graphics.painter.Painter
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.content.res.ResourcesCompat
import androidx.core.graphics.drawable.toBitmap
import androidx.compose.ui.unit.sp
import androidx.compose.ui.res.stringResource
import kotlin.math.roundToInt

// -- Preference Keys --
const val PREF_APPEARANCE = "appearance_prefs"
const val KEY_THEME_MODE = "theme_mode"            // 0=System, 1=Light, 2=Dark
// [UI-261102-08] off / subtle / standard / strong (GlassLevel). Unset is Standard.
const val KEY_GLASS_STYLE = "appearance.glass_style"
const val KEY_LAUNCH_SESSION = "launch_session"    // 0=Auto, 1=LastSession, 2=NewChat, 3=Home
// iOS-aligned key names — match `@AppStorage("returnKeyBehavior")` and
// `@AppStorage("keepScreenAwakeDuringTasks")` in ContentView.swift so
// future cross-platform sync (if it ever lands) reads the same values.
const val KEY_RETURN_KEY_BEHAVIOR = "returnKeyBehavior"  // Int 0=Newline (default), 1=Send
const val KEY_KEEP_SCREEN_AWAKE = "keepScreenAwakeDuringTasks"  // Boolean, default false
const val KEY_TOOL_PREVIEW = "tool_preview"        // Boolean, default true
// [PAR-261101-09] The thumbnail sits on the trailing side of the tool status
// bar, swapping places with the pager. Boolean, default false.
const val KEY_TOOL_PREVIEW_TRAILING = "tool_preview_trailing"
/**
 * [T-port-fold-tools] Fold consecutive tool calls into one row.
 * [PAR-261022-05] Default ON on every platform; a stored choice is kept.
 */
const val KEY_FOLD_TOOLS = "fold_consecutive_tools" // Boolean, default true
const val FOLD_TOOLS_DEFAULT = true
// [T-keyboard-auto-pop default flip] Default ON — most users want the
// composer ready for a follow-up immediately after the model finishes.
// Key name mirrors iOS `@AppStorage("chat.autoFocusAfterReply")` so a
// future cross-platform sync reads the same pref.
const val KEY_AUTO_FOCUS_AFTER_REPLY = "chat.autoFocusAfterReply"  // Boolean, default true
// T-chat-title-pill: shows a sticky session-title pill above the chat list
// while the user scrolls back through history. Cross-platform key name
// (matches iOS @AppStorage("appearance.show_chat_title")) so future config
// sync reads the same value.
const val KEY_SHOW_CHAT_TITLE = "appearance.show_chat_title"  // Boolean, default true
// [T-thinking-auto-expand-toggle] When true (default, historical behavior) a
// NEW streaming thinking block auto-expands while the model reasons; when false
// it stays collapsed until tapped. Key name mirrors iOS
// `@AppStorage("chat.autoExpandThinking")` so future config sync reads the same
// value. Read at block-mount time in ThinkingBlock.
const val KEY_AUTO_EXPAND_THINKING = "chat.autoExpandThinking"  // Boolean, default true
// [T-android-auto-grouping] [FIX-261108-02] The ONE global auto-grouping
// switch. When a chat's title is first generated, also file it into a
// matching EXISTING group - any group ([FEAT-261108-18]: the per-group
// FolderEntity.autoAssign flag is no longer read). Rides the title-generation call - no
// second round-trip. Key name matches iOS `autoGroupingEnabled`
// (AutoGroupingSetting.key) so a future config sync reads the same value.
//
// Three surfaces read and write this key and nothing else: Settings >
// Appearance > Global Auto-Grouping, the first row of the group picker's
// Groups list, and minis-config `chat.autoGrouping`. The two screens observe
// it ([rememberGlobalAutoGrouping]), so a change from any one shows in the
// others at once.
//
// Default OFF again (FIX-261108-02, matching iOS): filing chats moves user
// data, so the user opts in. Supersedes the 2026-08-16 default-ON decision.
const val KEY_AUTO_GROUPING = "autoGroupingEnabled"  // Boolean, default AUTO_GROUPING_DEFAULT
const val AUTO_GROUPING_DEFAULT = false
// [PAR-261028-08] The home list's Unread section (iOS FEAT-261024-04). Key
// names match iOS UnreadSectionModel's UserDefaults keys. On by default; the
// size counts unread rows (3 / 5 / 10, default 5); the fold is per device.
const val KEY_UNREAD_SECTION_ENABLED = "unreadSectionEnabled"  // Boolean, default true
const val KEY_UNREAD_SECTION_MAX_VISIBLE = "unreadSectionMaxVisible"  // Int, default 5
const val KEY_UNREAD_SECTION_COLLAPSED = "unreadSectionCollapsed"  // Boolean, default false
val UNREAD_SECTION_SIZES = listOf(3, 5, 10)
const val UNREAD_SECTION_DEFAULT_SIZE = 5
const val KEY_FONT_CHAT_INPUT = "font_chat_input"  // Int scale level -2..3
const val KEY_FONT_MESSAGE = "font_message"        // Int scale level -2..3
const val KEY_FONT_APP_BASE = "font_app_base"      // Int scale level -2..3
// "" = system, else a BCP-47 tag: "en", "zh", "zh-Hant", "ja", "ko", "fr",
// "de", "ru", "es". Region-qualified tags are stored in BCP-47 form so both
// LocaleList.forLanguageTags (API 33+) and LocaleWrap.parseLocale (pre-33)
// resolve them; every value here must also appear in res/xml/locales_config.xml
// or Android will not offer the language in system per-app settings.
const val KEY_LANGUAGE = "app_language"

/** True when Enter (without Shift) should send the message. iOS calls this
 *  `returnKeyBehavior == 1`. Default 0 = Enter inserts a newline (matches
 *  iOS shipping default + most desktop chat clients). */
fun returnKeySendsMessage(context: Context): Boolean =
    getAppearancePrefs(context).getInt(KEY_RETURN_KEY_BEHAVIOR, 0) == 1

fun keepScreenAwakeEnabled(context: Context): Boolean =
    getAppearancePrefs(context).getBoolean(KEY_KEEP_SCREEN_AWAKE, false)

/** [T-android-auto-grouping] The global switch - see [KEY_AUTO_GROUPING]. */
fun autoGroupingEnabled(context: Context): Boolean =
    getAppearancePrefs(context).getBoolean(KEY_AUTO_GROUPING, AUTO_GROUPING_DEFAULT)

/** [FIX-261108-02] Writes the global switch; every surface goes through this. */
fun setAutoGroupingEnabled(context: Context, on: Boolean) {
    getAppearancePrefs(context).edit().putBoolean(KEY_AUTO_GROUPING, on).apply()
}

/** Default ON — pill shows up on scroll for everyone unless explicitly disabled. */
fun showChatTitleEnabled(context: Context): Boolean =
    getAppearancePrefs(context).getBoolean(KEY_SHOW_CHAT_TITLE, true)

/** [T-thinking-auto-expand-toggle] Default ON = historical behavior: a new
 *  streaming thinking block opens expanded. Off = it stays collapsed until the
 *  user taps it. */
fun autoExpandThinkingEnabled(context: Context): Boolean =
    getAppearancePrefs(context).getBoolean(KEY_AUTO_EXPAND_THINKING, true)

/** Font scale levels matching iOS: XS(-2) Small(-1) Default(0) Medium(1) Large(2) XL(3) */
/**
 * [T-android-app-icon-tile-max-width] Upper bound for one app-icon preview tile.
 *
 * Matches the 192px the preview bitmap is rasterized at — a launcher icon's
 * native size, and there is no higher-resolution source to draw from — so the
 * artwork is never asked to scale far past its own resolution. Without a cap the
 * weight(1f) tiles reached ~380dp on a tablet and the icons visibly blurred.
 */
private val APP_ICON_TILE_MAX_WIDTH = 192.dp

// [T-eu-locales] Slider labels are resources (they read "Default" in every
// language before); XS and XL are size codes, the same everywhere.
private val fontScaleLabelRes: List<Int?> = listOf(
    null, R.string.appearance_font_scale_small, R.string.common_default,
    R.string.appearance_font_scale_medium, R.string.appearance_font_scale_large, null,
)
private val fontScaleCodes = listOf("XS", "", "", "", "", "XL")
private val fontScaleValues = listOf(-2, -1, 0, 1, 2, 3)
private val fontScaleMultipliers = listOf(0.88f, 0.94f, 1.0f, 1.06f, 1.12f, 1.21f)

private data class LanguageOption(val code: String, val flag: String, val label: String)
// "System" label is resolved at call-site via stringResource so it follows
// the user's chosen UI language. The remaining entries are language self-names
// and stay as literals \u2014 Chinese is always "\u7B80\u4F53\u4E2D\u6587", regardless of UI locale.
private val languageOptions = listOf(
    LanguageOption("", "\uD83C\uDF10", ""),
    LanguageOption("en", "\uD83C\uDDFA\uD83C\uDDF8", "English"),
    LanguageOption("zh", "\uD83C\uDDE8\uD83C\uDDF3", "简体中文"),
    // zh-Hant: values-zh-rTW has carried a Traditional Chinese translation
    // all along, but the picker never listed it and locales_config.xml never
    // declared it, so those users could not select it at all. The tag is
    // BCP-47 on purpose \u2014 LocaleList.forLanguageTags and
    // LocaleWrap.parseLocale both resolve it to the zh-rTW resources,
    // whereas a bare "zh" would land on Simplified.
    // [T-android-zh-hant-flag] Flag is HK (\uD83C\uDDED\uD83C\uDDF0), matching
    // iOS ContentView's own zh-Hant entry.
    //
    // It was TW (\uD83C\uDDF9\uD83C\uDDFC), which rendered as an EMPTY BOX on a
    // Huawei MatePad \u2014 Chinese-market ROMs generally ship fonts with that
    // flag glyph withheld, so the row had no icon at all.
    //
    // HK is the same glyph iOS already uses for this row, so it is the smallest
    // change that also keeps the platforms aligned. If it turns out to be
    // withheld on the same devices, the answer is to drop the flag for this row
    // rather than hunt for a third region \u2014 a script is not a country.
    //
    // A region flag is a poor label for a script in any case (zh-Hant is used
    // in TW, HK and MO alike), but keeping the two platforms on the same glyph
    // beats inventing a third answer here.
    LanguageOption("zh-Hant", "\uD83C\uDDED\uD83C\uDDF0", "\u7E41\u9AD4\u4E2D\u6587"),
    LanguageOption("ja", "\uD83C\uDDEF\uD83C\uDDF5", "日本語"),
    LanguageOption("ko", "\uD83C\uDDF0\uD83C\uDDF7", "한국어"),
    LanguageOption("fr", "\uD83C\uDDEB\uD83C\uDDF7", "Français"),
    LanguageOption("de", "\uD83C\uDDE9\uD83C\uDDEA", "Deutsch"),
    // ru: flag \uD83C\uDDF7\uD83C\uDDFA (RU), self-name \u0420\u0443\u0441\u0441\u043A\u0438\u0439 (Russkiy)
    LanguageOption("ru", "\uD83C\uDDF7\uD83C\uDDFA", "\u0420\u0443\u0441\u0441\u043A\u0438\u0439"),
    // es: flag \uD83C\uDDEA\uD83C\uDDF8 (ES), self-name Espanol
    LanguageOption("es", "\uD83C\uDDEA\uD83C\uDDF8", "Espa\u00F1ol"),
    // id: flag \uD83C\uDDEE\uD83C\uDDE9 (ID), self-name Bahasa Indonesia.
    //
    // The tag is "id", but the resources live in res/values-in. Android's
    // resource resolver normalises Indonesian to the legacy code "in" at every
    // API level \u2014 a values-id directory is never consulted and the app would
    // silently fall back to English. Verified on Android 13 and 17 that "id"
    // resolves to values-in through both code paths this picker feeds:
    // LocaleList.forLanguageTags (API 33+, MainActivity) and new Locale(code)
    // (LocaleWrap, pre-33). Keep the tag modern here and the directory legacy.
    LanguageOption("id", "\uD83C\uDDEE\uD83C\uDDE9", "Bahasa Indonesia"),
    // ms: flag \uD83C\uDDF2\uD83C\uDDFE (MY), self-name Bahasa Melayu. No legacy-code caveat \u2014 the
    // tag and the directory (values-ms) agree, and Indonesian does not resolve
    // to it, so the two stay separate despite the shared vocabulary.
    LanguageOption("ms", "\uD83C\uDDF2\uD83C\uDDFE", "Bahasa Melayu"),
    // fil: flag \uD83C\uDDF5\uD83C\uDDED (PH), self-name Filipino. The tag is "fil", not "tl" \u2014 both
    // resolve to values-fil at runtime, but fil is the standardised national
    // language and the code CLDR and the Play Store use.
    LanguageOption("fil", "\uD83C\uDDF5\uD83C\uDDED", "Filipino"),
    // th: flag \uD83C\uDDF9\uD83C\uDDED (TH), self-name \u0E44\u0E17\u0E22. No naming caveat \u2014 values-th serves
    // both "th" and "th-TH".
    LanguageOption("th", "\uD83C\uDDF9\uD83C\uDDED", "\u0E44\u0E17\u0E22"),
    // vi: flag \uD83C\uDDFB\uD83C\uDDF3 (VN), self-name Ti\u1EBFng Vi\u1EC7t. values-vi serves
    // both "vi" and "vi-VN". One plural category (other) [FEAT-261121-01,
    // OpenMinis/OpenMinis#594].
    LanguageOption("vi", "\uD83C\uDDFB\uD83C\uDDF3", "Ti\u1EBFng Vi\u1EC7t"),
    // tr: flag \uD83C\uDDF9\uD83C\uDDF7 (TR), self-name T\u00FCrk\u00E7e. Note the
    // dotted/dotless i \u2014 see LocaleAwareCase.uppercaseForDisplay for why the
    // section headers must not use a bare .uppercase() in this language.
    LanguageOption("tr", "\uD83C\uDDF9\uD83C\uDDF7", "T\u00FCrk\u00E7e"),
    // pl: flag \uD83C\uDDF5\uD83C\uDDF1 (PL), self-name Polski.
    LanguageOption("pl", "\uD83C\uDDF5\uD83C\uDDF1", "Polski"),
    // ro: flag \uD83C\uDDF7\uD83C\uDDF4 (RO), self-name Rom\u00E2n\u0103.
    LanguageOption("ro", "\uD83C\uDDF7\uD83C\uDDF4", "Rom\u00E2n\u0103"),
    // pt-BR: flag \uD83C\uDDE7\uD83C\uDDF7 (BR), self-name Portugu\u00EAs (Brasil). Region-qualified on
    // purpose \u2014 the resources live in values-pt-rBR and the wording is
    // Brazilian, so the tag should say so rather than claim generic "pt".
    LanguageOption("pt-BR", "\uD83C\uDDE7\uD83C\uDDF7", "Portugu\u00EAs (Brasil)"),
    // hr: flag \uD83C\uDDED\uD83C\uDDF7 (HR), self-name Hrvatski. Three CLDR plural
    // categories (one/few/other) and NO "many" \u2014 unlike Polish, so the
    // counts pl sends to `many` land on `other` here.
    LanguageOption("hr", "\uD83C\uDDED\uD83C\uDDF7", "Hrvatski"),
    // it: flag \uD83C\uDDEE\uD83C\uDDF9 (IT), self-name Italiano.
    LanguageOption("it", "\uD83C\uDDEE\uD83C\uDDF9", "Italiano"),
    // nl: flag \uD83C\uDDF3\uD83C\uDDF1 (NL), self-name Nederlands.
    LanguageOption("nl", "\uD83C\uDDF3\uD83C\uDDF1", "Nederlands"),
    // hu: flag \uD83C\uDDED\uD83C\uDDFA (HU), self-name Magyar.
    LanguageOption("hu", "\uD83C\uDDED\uD83C\uDDFA", "Magyar"),
    // cs: flag \uD83C\uDDE8\uD83C\uDDFF (CZ), self-name \u010Ce\u0161tina.
    LanguageOption("cs", "\uD83C\uDDE8\uD83C\uDDFF", "\u010Ce\u0161tina"),
    // fa: flag \uD83C\uDDEE\uD83C\uDDF7 (IR), self-name \u0641\u0627\u0631\u0633\u06CC (Farsi).
    // A right-to-left language. Settings screens are mirrored (SettingsRtl);
    // chat and everything else stay left-to-right (LocaleWrap.forceLtr).
    LanguageOption("fa", "\uD83C\uDDEE\uD83C\uDDF7", "\u0641\u0627\u0631\u0633\u06CC"),
    // ar: flag \uD83C\uDDF8\uD83C\uDDE6 (SA), self-name \u0627\u0644\u0639\u0631\u0628\u064A\u0629 (al-Arabiya).
    // Right-to-left like fa, mirrored on the same settings screens only (SettingsRtl).
    LanguageOption("ar", "\uD83C\uDDF8\uD83C\uDDE6", "\u0627\u0644\u0639\u0631\u0628\u064A\u0629"),
    // ug: no flag, self-name \u0626\u06C7\u064A\u063A\u06C7\u0631\u0686\u06D5 (Uyghurche).
    // Right-to-left like fa/ar, mirrored on the same settings screens only (SettingsRtl).
    LanguageOption("ug", "", "\u0626\u06C7\u064A\u063A\u06C7\u0631\u0686\u06D5"),
)

fun getAppearancePrefs(context: Context): SharedPreferences =
    context.getSharedPreferences(PREF_APPEARANCE, Context.MODE_PRIVATE)

fun getThemeMode(context: Context): Int =
    getAppearancePrefs(context).getInt(KEY_THEME_MODE, 0)

fun getFontScale(context: Context, key: String): Float =
    fontScaleForLevel(getAppearancePrefs(context).getInt(key, 0))

fun fontScaleForLevel(level: Int): Float {
    val idx = fontScaleValues.indexOf(level).coerceIn(0, fontScaleMultipliers.lastIndex)
    return fontScaleMultipliers[idx]
}

@Composable
fun AppearanceScreen(
    onBack: () -> Unit,
    onThemeChanged: (Int) -> Unit = {},
) {
    val context = LocalContext.current
    val prefs = remember { getAppearancePrefs(context) }

    var themeMode by remember { mutableIntStateOf(prefs.getInt(KEY_THEME_MODE, 0)) }
    var launchSession by remember { mutableIntStateOf(prefs.getInt(KEY_LAUNCH_SESSION, 0)) }
    var returnKeyBehavior by remember { mutableIntStateOf(prefs.getInt(KEY_RETURN_KEY_BEHAVIOR, 0)) }
    var keepScreenAwake by remember { mutableStateOf(prefs.getBoolean(KEY_KEEP_SCREEN_AWAKE, false)) }
    var toolPreview by remember { mutableStateOf(prefs.getBoolean(KEY_TOOL_PREVIEW, true)) }
    var foldTools by remember { mutableStateOf(prefs.getBoolean(KEY_FOLD_TOOLS, FOLD_TOOLS_DEFAULT)) }
    var autoFocusAfterReply by remember { mutableStateOf(prefs.getBoolean(KEY_AUTO_FOCUS_AFTER_REPLY, true)) }
    var confirmBeforeStopping by remember {
        mutableStateOf(prefs.getBoolean(com.openminis.app.ui.chat.StopConfirmPolicy.SETTINGS_KEY, com.openminis.app.ui.chat.StopConfirmPolicy.DEFAULT_ENABLED))
    }
    var autoExpandThinking by remember { mutableStateOf(prefs.getBoolean(KEY_AUTO_EXPAND_THINKING, true)) }
    var showChatTitle by remember { mutableStateOf(prefs.getBoolean(KEY_SHOW_CHAT_TITLE, true)) }
    // [FIX-261108-02] Observed, not a one-shot read: the group picker and
    // minis-config write the same key.
    val autoGrouping by rememberGlobalAutoGrouping()
    var unreadSection by remember { mutableStateOf(prefs.getBoolean(KEY_UNREAD_SECTION_ENABLED, true)) }
    var unreadSectionSize by remember {
        mutableIntStateOf(prefs.getInt(KEY_UNREAD_SECTION_MAX_VISIBLE, UNREAD_SECTION_DEFAULT_SIZE))
    }
    var chatInputLevel by remember { mutableIntStateOf(prefs.getInt(KEY_FONT_CHAT_INPUT, 0)) }
    var messageLevel by remember { mutableIntStateOf(prefs.getInt(KEY_FONT_MESSAGE, 0)) }
    var appBaseLevel by remember { mutableIntStateOf(prefs.getInt(KEY_FONT_APP_BASE, 0)) }
    var selectedLanguage by remember { mutableStateOf(prefs.getString(KEY_LANGUAGE, "") ?: "") }
    var selectedAppIcon by remember { mutableStateOf(AppIconRepository.current(context)) }

    val fontsModified = chatInputLevel != 0 || messageLevel != 0 || appBaseLevel != 0

    val tilePurple = Color(0xFF5856D6)
    val tileBlue = Color(0xFF007AFF)
    val tileOrange = Color(0xFFFF9500)
    val tileGreen = Color(0xFF34C759)
    val tileTeal = Color(0xFF5AC8FA)

    SettingsScaffold(title = stringResource(R.string.appearance_title), onBack = onBack) {

        // -- Theme --
        // Each row carries its own leading icon + tile colour, mirroring the
        // Provider / Permissions screens. Earlier only the first row had an
        // icon and rows 2–3 fell through to a 24dp Spacer, which read as a
        // visual hiccup at the section boundary.
        SettingsSection(
            header = stringResource(R.string.appearance_section_theme),
            footer = stringResource(R.string.appearance_theme_footer),
        ) {
            data class ThemeRow(val label: String, val icon: ImageVector, val tint: Color)
            val themeRows = listOf(
                ThemeRow(stringResource(R.string.appearance_theme_system), Icons.Outlined.BrightnessAuto, tilePurple),
                ThemeRow(stringResource(R.string.appearance_theme_light), Icons.Outlined.LightMode, tileOrange),
                ThemeRow(stringResource(R.string.appearance_theme_dark), Icons.Outlined.DarkMode, tilePurple),
            )
            themeRows.forEachIndexed { idx, row ->
                SettingsChoiceRow(
                    title = row.label,
                    selected = themeMode == idx,
                    onSelect = {
                        themeMode = idx
                        prefs.edit().putInt(KEY_THEME_MODE, idx).apply()
                        onThemeChanged(idx)
                    },
                    leading = {
                        androidx.compose.material3.Icon(
                            row.icon,
                            contentDescription = null,
                            tint = row.tint,
                        )
                    },
                    showDivider = idx < themeRows.size - 1,
                )
            }
        }

        // -- Glass effect (UI-261102-08) --
        GlassEffectSection(prefs)

        // -- Launch Session --
        // Same per-row icon treatment as the Theme section. Bolt = Auto
        // (system picks), History = Last Session (revisit), ChatBubble =
        // New Chat (compose), Home = Home screen.
        SettingsSection(
            header = stringResource(R.string.appearance_section_launch),
            footer = stringResource(R.string.appearance_launch_footer),
        ) {
            data class LaunchRow(val label: String, val icon: ImageVector, val tint: Color)
            val launchRows = listOf(
                LaunchRow(stringResource(R.string.appearance_launch_auto), Icons.Outlined.Bolt, tileBlue),
                LaunchRow(stringResource(R.string.appearance_launch_last), Icons.Outlined.History, tileTeal),
                LaunchRow(stringResource(R.string.appearance_launch_new), Icons.Outlined.ChatBubbleOutline, tileGreen),
                LaunchRow(stringResource(R.string.appearance_launch_home), Icons.Outlined.Home, tileBlue),
            )
            launchRows.forEachIndexed { idx, row ->
                SettingsChoiceRow(
                    title = row.label,
                    selected = launchSession == idx,
                    onSelect = {
                        launchSession = idx
                        prefs.edit().putInt(KEY_LAUNCH_SESSION, idx).apply()
                    },
                    leading = {
                        androidx.compose.material3.Icon(
                            row.icon,
                            contentDescription = null,
                            tint = row.tint,
                        )
                    },
                    showDivider = idx < launchRows.size - 1,
                )
            }
        }

        // -- Return Key (mirrors iOS AppearanceSettingsView stringResource(R.string.appearance_section_return_key) section) --
        // 0=Newline (default), 1=Send. Hardware Shift+Enter always inserts a
        // newline regardless of this setting — matches iOS behavior and
        // overrides the read in ChatScreen's onKeyEvent handler.
        SettingsSection(
            header = stringResource(R.string.appearance_section_return_key),
            footer = stringResource(R.string.appearance_return_key_footer),
        ) {
            data class ReturnRow(val label: String, val value: Int)
            val returnRows = listOf(
                ReturnRow(stringResource(R.string.appearance_return_key_newline), 0),
                ReturnRow(stringResource(R.string.appearance_return_key_send), 1),
            )
            returnRows.forEachIndexed { idx, row ->
                SettingsChoiceRow(
                    title = row.label,
                    selected = returnKeyBehavior == row.value,
                    onSelect = {
                        returnKeyBehavior = row.value
                        prefs.edit().putInt(KEY_RETURN_KEY_BEHAVIOR, row.value).apply()
                    },
                    leading = {
                        if (idx == 0) {
                            androidx.compose.material3.Icon(
                                Icons.AutoMirrored.Outlined.KeyboardReturn,
                                contentDescription = null,
                                tint = tilePurple,
                            )
                        } else {
                            androidx.compose.material3.Icon(
                                Icons.AutoMirrored.Outlined.Send,
                                contentDescription = null,
                                tint = tileGreen,
                            )
                        }
                    },
                    showDivider = idx < returnRows.size - 1,
                )
            }
        }

        // -- Keep Screen Awake --
        // Holds FLAG_KEEP_SCREEN_ON on the activity window while any session
        // has an active task (mirrors iOS UIApplication.isIdleTimerDisabled
        // pattern in KeepScreenAwakeController). Default off — battery cost
        // is real and most users don't need it.
        SettingsSection(
            header = stringResource(R.string.appearance_section_keep_awake),
            footer = stringResource(R.string.appearance_keep_awake_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.ScreenLockPortrait,
                iconColor = tileGreen,
                title = stringResource(R.string.appearance_keep_awake_title),
                checked = keepScreenAwake,
                onCheckedChange = {
                    keepScreenAwake = it
                    prefs.edit().putBoolean(KEY_KEEP_SCREEN_AWAKE, it).apply()
                },
                showDivider = false,
            )
        }

        // -- Context --
        // [PAR-261111-04] The way back from "Compact & Enable Auto-Compact"
        // (iOS ba25cc829): the chat menu toggles it too, and minis-config
        // chat.autoCompact; all three read AutoCompactPrefs.enabled.
        val autoCompact by com.openminis.app.data.AutoCompactPrefs.enabled.collectAsState()
        SettingsSection(
            header = stringResource(R.string.appearance_section_context),
            footer = stringResource(R.string.appearance_auto_compact_footer, stringResource(R.string.context_compact_and_enable_auto)),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.CloseFullscreen,
                iconColor = tileGreen,
                title = stringResource(R.string.chat_menu_auto_compact),
                checked = autoCompact,
                onCheckedChange = { com.openminis.app.data.AutoCompactPrefs.setEnabled(context, it) },
                showDivider = false,
            )
        }

        // -- Tool Status Bar --
        SettingsSection(
            header = stringResource(R.string.appearance_section_tool_preview),
            footer = stringResource(R.string.appearance_tool_preview_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.Visibility,
                iconColor = tileTeal,
                title = stringResource(R.string.appearance_tool_preview_title),
                checked = toolPreview,
                onCheckedChange = {
                    toolPreview = it
                    prefs.edit().putBoolean(KEY_TOOL_PREVIEW, it).apply()
                },
                showDivider = false,
            )
        }

        // [T-port-fold-tools] -- Tool Calls --
        // Fold a run of consecutive tool calls into one "Ran N tools" line.
        // An open chat re-folds at once through its prefs listener.
        SettingsSection(
            header = stringResource(R.string.tool_fold_section),
            footer = stringResource(R.string.tool_fold_setting_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.UnfoldLess,
                iconColor = tileTeal,
                title = stringResource(R.string.tool_fold_setting_title),
                checked = foldTools,
                onCheckedChange = {
                    foldTools = it
                    prefs.edit().putBoolean(KEY_FOLD_TOOLS, it).apply()
                },
                showDivider = false,
            )
        }

        // [T-thinking-auto-expand-toggle] -- Deep Thinking --
        // Whether a NEW streaming thinking block opens expanded (historical
        // behavior, default ON) or stays collapsed. Only affects the streaming
        // auto-expand; manual taps always work either way. Mirrors iOS
        // AppearanceSettingsView "Deep Thinking" section.
        SettingsSection(
            header = stringResource(R.string.appearance_section_deep_thinking),
            footer = stringResource(R.string.appearance_auto_expand_thinking_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.Psychology,
                iconColor = tilePurple,
                title = stringResource(R.string.appearance_auto_expand_thinking_title),
                checked = autoExpandThinking,
                onCheckedChange = {
                    autoExpandThinking = it
                    prefs.edit().putBoolean(KEY_AUTO_EXPAND_THINKING, it).apply()
                },
                showDivider = false,
            )
        }

        // [T-keyboard-auto-pop default flip] -- Auto-Focus After Reply --
        // Default ON — most users want the composer ready for a follow-up
        // immediately after the model finishes.
        SettingsSection(
            header = stringResource(R.string.appearance_section_auto_focus_after_reply),
            footer = stringResource(R.string.appearance_auto_focus_after_reply_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.Keyboard,
                iconColor = tileBlue,
                title = stringResource(R.string.appearance_auto_focus_after_reply_title),
                checked = autoFocusAfterReply,
                onCheckedChange = {
                    autoFocusAfterReply = it
                    prefs.edit().putBoolean(KEY_AUTO_FOCUS_AFTER_REPLY, it).apply()
                },
                showDivider = false,
            )
        }

        // -- Confirm Before Stopping (T-stop-confirm) --
        // The composer's stop button asks "Stop this task?" first. Default OFF
        // since [T-stop-mode-longpress]; same key and default as iOS Settings >
        // Appearance, also switched from the stop button's long-press.
        SettingsSection(
            footer = stringResource(R.string.appearance_confirm_before_stopping_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.StopCircle,
                iconColor = Color(0xFFFF3B30),
                title = stringResource(R.string.appearance_confirm_before_stopping_title),
                checked = confirmBeforeStopping,
                onCheckedChange = {
                    confirmBeforeStopping = it
                    prefs.edit().putBoolean(com.openminis.app.ui.chat.StopConfirmPolicy.SETTINGS_KEY, it).apply()
                },
                showDivider = false,
            )
        }

        // -- Widgets (FEAT-WIDGET-V1-ANDROID) --
        // Privacy switch for the home-screen widgets: titles only, no message
        // previews. Default OFF. Lives in the widgets' own prefs file.
        SettingsSection(
            footer = stringResource(R.string.widget_hide_content_footer),
        ) {
            var hideWidgetContent by remember {
                mutableStateOf(com.openminis.app.widget.WidgetPrefs.hideContent(context))
            }
            SettingsSwitchRow(
                icon = Icons.Outlined.VisibilityOff,
                iconColor = tileBlue,
                title = stringResource(R.string.widget_hide_content_title),
                checked = hideWidgetContent,
                onCheckedChange = {
                    hideWidgetContent = it
                    com.openminis.app.widget.WidgetPrefs.setHideContent(context, it)
                    com.openminis.app.widget.WidgetRefresher.refreshNow(context)
                },
                showDivider = false,
            )
        }

        // -- Chat Title (T-chat-title-pill) --
        // Sticky session-title pill that appears at the top of the chat
        // when the user scrolls back through history. Default ON; toggle
        // also reachable via `minis-config set appearance.show_chat_title`.
        SettingsSection(
            header = stringResource(R.string.appearance_section_chat_title),
            footer = stringResource(R.string.appearance_show_chat_title_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.ChatBubbleOutline,
                iconColor = tileBlue,
                title = stringResource(R.string.appearance_show_chat_title),
                subtitle = stringResource(R.string.appearance_show_chat_title_subtitle),
                checked = showChatTitle,
                onCheckedChange = {
                    showChatTitle = it
                    prefs.edit().putBoolean(KEY_SHOW_CHAT_TITLE, it).apply()
                },
                showDivider = false,
            )
        }

        // -- [FEAT-261111-08] Floating Windows (iOS Settings > Appearance) --
        // Off: every floating item closes, every entry hides, previews open
        // and close as before.
        SettingsSection(footer = stringResource(R.string.floating_settings_desc)) {
            SettingsSwitchRow(
                icon = Icons.Outlined.PictureInPictureAlt,
                iconColor = tileBlue,
                title = stringResource(R.string.floating_settings_title),
                checked = com.openminis.app.ui.floating.FloatingStore.enabled,
                onCheckedChange = { com.openminis.app.ui.floating.FloatingStore.updateEnabled(it) },
                showDivider = false,
            )
        }

        // -- Global Auto-Grouping (T-android-auto-grouping, FIX-261108-02) --
        // Rides the title-generation call, so enabling it costs no extra
        // request. Port of iOS AppearanceSettingsView's "Grouping" section.
        SettingsSection(
            header = stringResource(R.string.appearance_section_grouping),
            footer = stringResource(R.string.appearance_auto_grouping_footer),
        ) {
            SettingsSwitchRow(
                icon = Icons.Outlined.Folder,
                iconColor = tileBlue,
                title = stringResource(R.string.appearance_auto_grouping),
                subtitle = stringResource(R.string.appearance_auto_grouping_subtitle),
                checked = autoGrouping,
                onCheckedChange = { setAutoGroupingEnabled(context, it) },
                showDivider = false,
            )
        }

        // -- Unread section (PAR-261028-08); TEMPORARILY "Recent" (FEAT-261107-09) --
        SettingsSection(footer = stringResource(if (com.openminis.app.ui.sessions.HomeSection.RECENT) R.string.appearance_recent_section_footer else R.string.appearance_unread_section_footer)) {
            SettingsSwitchRow(
                icon = Icons.Outlined.MarkChatUnread,
                iconColor = Color(0xFFFF3B30),
                title = stringResource(if (com.openminis.app.ui.sessions.HomeSection.RECENT) R.string.appearance_recent_section else R.string.appearance_unread_section),
                checked = unreadSection,
                onCheckedChange = {
                    unreadSection = it
                    prefs.edit().putBoolean(KEY_UNREAD_SECTION_ENABLED, it).apply()
                },
                showDivider = unreadSection,
            )
            if (unreadSection) {
                SettingsRow(
                    title = stringResource(if (com.openminis.app.ui.sessions.HomeSection.RECENT) R.string.appearance_recent_section_size else R.string.appearance_unread_section_size),
                    showDivider = false,
                    trailing = {
                        androidx.compose.material3.SingleChoiceSegmentedButtonRow {
                            UNREAD_SECTION_SIZES.forEachIndexed { i, n ->
                                SegmentedButton(
                                    selected = unreadSectionSize == n,
                                    onClick = {
                                        unreadSectionSize = n
                                        prefs.edit().putInt(KEY_UNREAD_SECTION_MAX_VISIBLE, n).apply()
                                    },
                                    shape = androidx.compose.material3.SegmentedButtonDefaults.itemShape(i, UNREAD_SECTION_SIZES.size),
                                    icon = {},
                                ) { Text("$n") }
                            }
                        }
                    },
                )
            }
        }

        // -- Font Size --
        SettingsSection(
            header = stringResource(R.string.appearance_section_font_size),
            footer = stringResource(R.string.appearance_font_size_footer),
        ) {
            SettingsRow(
                icon = Icons.Outlined.FormatSize,
                iconColor = tileOrange,
                title = stringResource(R.string.appearance_font_scale_title),
                subtitle = stringResource(R.string.appearance_font_scale_subtitle),
                onClick = null,
                showChevron = false,
                showDivider = true,
            )
            FontScaleSliderRow(
                label = stringResource(R.string.appearance_font_chat_input),
                level = chatInputLevel,
                onLevelChange = {
                    chatInputLevel = it
                    prefs.edit().putInt(KEY_FONT_CHAT_INPUT, it).apply()
                },
                showDivider = true,
            )
            FontScaleSliderRow(
                label = stringResource(R.string.appearance_font_message),
                level = messageLevel,
                onLevelChange = {
                    messageLevel = it
                    prefs.edit().putInt(KEY_FONT_MESSAGE, it).apply()
                },
                showDivider = true,
            )
            FontScaleSliderRow(
                label = stringResource(R.string.appearance_font_app_base),
                level = appBaseLevel,
                onLevelChange = {
                    appBaseLevel = it
                    prefs.edit().putInt(KEY_FONT_APP_BASE, it).apply()
                },
                showDivider = fontsModified,
            )
            if (fontsModified) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.Center,
                ) {
                    MinisTextButton(onClick = {
                        chatInputLevel = 0; messageLevel = 0; appBaseLevel = 0
                        prefs.edit()
                            .putInt(KEY_FONT_CHAT_INPUT, 0)
                            .putInt(KEY_FONT_MESSAGE, 0)
                            .putInt(KEY_FONT_APP_BASE, 0)
                            .apply()
                    }) {
                        Text(stringResource(R.string.appearance_font_reset), color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }

        // -- App Icon (T-android-dynamic-app-icon) --
        // Grid picker mirrors the iOS Settings → Appearance → App Icon
        // section but uses a 3-column grid layout per spec. Each tile is
        // an adaptive-icon preview (loaded as Bitmap via ResourcesCompat
        // since painterResource can't decode mipmap-anydpi-v26 XMLs);
        // the currently-selected tile gets a checkmark badge in the
        // top-right corner. Tapping a tile flips the corresponding
        // activity-alias enabled state via PackageManager — the launcher
        // refreshes its icon cache within a few seconds.
        SettingsSection(
            header = stringResource(R.string.appearance_section_app_icon),
            footer = stringResource(R.string.appearance_app_icon_footer),
        ) {
            data class IconOption(
                val variant: AppIconRepository.Variant,
                val titleRes: Int,
                val mipmapRes: Int,
            )
            val iconOptions = listOf(
                IconOption(
                    AppIconRepository.Variant.Auto,
                    R.string.appearance_app_icon_auto,
                    R.mipmap.ic_launcher,
                ),
                IconOption(
                    AppIconRepository.Variant.ClassicLight,
                    R.string.appearance_app_icon_light,
                    R.mipmap.ic_launcher_classic_light,
                ),
                IconOption(
                    AppIconRepository.Variant.ClassicDark,
                    R.string.appearance_app_icon_dark,
                    R.mipmap.ic_launcher_classic_dark,
                ),
            )
            // [T-android-app-icon-tile-max-width] Cap each tile and centre the
            // row.
            //
            // The tiles are weight(1f) + aspectRatio(1f), so on a tablet they
            // grew to ~380dp each. The preview bitmap is rasterized at 192px
            // (a launcher icon's native size — there is no larger source), so
            // at that size it is being upscaled roughly 4.6x on this display
            // and visibly blurs. The cap keeps the artwork at or under its own
            // resolution; the row centres so the three stay together as a group
            // instead of drifting apart across a wide settings pane.
            //
            // Phones are unaffected: a third of a phone-width row is already
            // well under the cap, so widthIn is inert there and the layout is
            // byte-identical.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(
                    12.dp,
                    Alignment.CenterHorizontally,
                ),
            ) {
                for (option in iconOptions) {
                    val isSelected = selectedAppIcon == option.variant
                    val iconPainter: Painter = remember(option.mipmapRes) {
                        // painterResource() can't decode adaptive-icon
                        // XML drawables (mipmap-anydpi-v26), so rasterize
                        // the drawable into a Bitmap first.
                        val drawable = ResourcesCompat.getDrawable(
                            context.resources,
                            option.mipmapRes,
                            context.theme,
                        )
                        if (drawable != null) {
                            BitmapPainter(
                                drawable.toBitmap(width = 192, height = 192).asImageBitmap()
                            )
                        } else {
                            BitmapPainter(
                                android.graphics.Bitmap
                                    .createBitmap(1, 1, android.graphics.Bitmap.Config.ARGB_8888)
                                    .asImageBitmap()
                            )
                        }
                    }
                    Column(
                        modifier = Modifier
                            .weight(1f, fill = false)
                            // 192dp = the preview bitmap's own 192px, so the
                            // artwork is never scaled past 1:1 at mdpi and only
                            // mildly at higher densities. `fill = false` on the
                            // weight is what lets the tile stop growing at the
                            // cap instead of being forced to its full share.
                            .widthIn(max = APP_ICON_TILE_MAX_WIDTH)
                            .clickable {
                                if (selectedAppIcon != option.variant) {
                                    selectedAppIcon = option.variant
                                    AppIconRepository.apply(context, option.variant)
                                }
                            },
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .aspectRatio(1f)
                                .clip(RoundedCornerShape(18.dp))
                                .border(
                                    width = if (isSelected) 2.dp else 0.5.dp,
                                    color = if (isSelected) {
                                        MaterialTheme.colorScheme.primary
                                    } else {
                                        MaterialTheme.colorScheme.outlineVariant
                                    },
                                    shape = RoundedCornerShape(18.dp),
                                ),
                        ) {
                            Image(
                                painter = iconPainter,
                                contentDescription = null,
                                modifier = Modifier
                                    .fillMaxSize()
                                    .clip(RoundedCornerShape(18.dp)),
                            )
                            if (isSelected) {
                                Box(
                                    modifier = Modifier
                                        .align(Alignment.TopEnd)
                                        .padding(4.dp)
                                        .size(22.dp)
                                        .background(
                                            color = Color.White,
                                            shape = CircleShape,
                                        ),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Icon(
                                        Icons.Filled.CheckCircle,
                                        contentDescription = null,
                                        tint = MaterialTheme.colorScheme.primary,
                                        modifier = Modifier.size(22.dp),
                                    )
                                }
                            }
                        }
                        Text(
                            stringResource(option.titleRes),
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (isSelected) {
                                MaterialTheme.colorScheme.primary
                            } else {
                                MaterialTheme.colorScheme.onSurface
                            },
                        )
                    }
                }
            }
        }

        // -- Language --
        SettingsSection(
            header = stringResource(R.string.appearance_section_language),
            footer = stringResource(R.string.appearance_language_footer),
        ) {
            languageOptions.forEachIndexed { idx, lang ->
                SettingsChoiceRow(
                    title = if (lang.code.isEmpty()) stringResource(R.string.appearance_theme_system) else lang.label,
                    selected = selectedLanguage == lang.code,
                    onSelect = {
                        selectedLanguage = lang.code
                        prefs.edit().putString(KEY_LANGUAGE, lang.code).apply()
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            val lm = context.getSystemService(LocaleManager::class.java)
                            lm?.applicationLocales = if (lang.code.isEmpty()) {
                                LocaleList.getEmptyLocaleList()
                            } else {
                                LocaleList.forLanguageTags(lang.code)
                            }
                        } else {
                            // T-n01-andmenu-l10n: pre-Tiramisu has no
                            // LocaleManager. The new language is read
                            // from SharedPreferences by
                            // [LocaleWrap.wrap] on the next
                            // attachBaseContext call, so recreate the
                            // Activity so its base Configuration picks
                            // up the change immediately.
                            (context as? android.app.Activity)?.recreate()
                        }
                    },
                    leading = {
                        Text(lang.flag, fontSize = 22.sp, modifier = Modifier.width(30.dp))
                    },
                    showDivider = idx < languageOptions.size - 1,
                )
            }
        }

        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun FontScaleSliderRow(
    label: String,
    level: Int,
    onLevelChange: (Int) -> Unit,
    showDivider: Boolean,
) {
    val idx = fontScaleValues.indexOf(level).coerceIn(0, fontScaleValues.lastIndex)
    var sliderPos by remember(level) { mutableFloatStateOf(idx.toFloat()) }
    val labelIdx = sliderPos.roundToInt().coerceIn(0, fontScaleCodes.lastIndex)
    val currentLabel = fontScaleLabelRes[labelIdx]?.let { stringResource(it) } ?: fontScaleCodes[labelIdx]

    Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(label, style = MaterialTheme.typography.bodyMedium)
            Text(
                currentLabel,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )
        }
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
            Text("A", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Slider(
                value = sliderPos,
                onValueChange = { sliderPos = it },
                onValueChangeFinished = {
                    val newIdx = sliderPos.roundToInt().coerceIn(0, fontScaleValues.lastIndex)
                    sliderPos = newIdx.toFloat()
                    onLevelChange(fontScaleValues[newIdx])
                },
                valueRange = 0f..5f,
                steps = 4,
                modifier = Modifier
                    .weight(1f)
                    .padding(horizontal = 8.dp),
            )
            Text("A", fontSize = 20.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
    if (showDivider) {
        val dividerColor = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
        androidx.compose.foundation.layout.Box(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = 16.dp, end = 14.dp)
                .height(0.5.dp)
                .background(dividerColor),
        )
    }
}
