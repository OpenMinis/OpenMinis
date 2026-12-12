package com.openminis.app.agent

import android.content.Context
import com.openminis.app.logging.AppLogger
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * [T-soul-md] Persistent personality / identity file mirroring iOS
 * SoulStore (`src/ios/Agent/Session/SoulStore.swift`, commit 6370d5a).
 *
 * SOUL.md lives next to GLOBAL.md and the daily memory logs under
 * `<filesDir>/minis-global/memory/`. Format: YAML frontmatter delimited
 * by `---` followed by a Markdown body. The body becomes Layer 1 of the
 * system prompt; `name` + `emoji` drive the chat assistant bubble header.
 *
 * Components below mirror iOS one-for-one:
 *   - [SoulMetadata]  – four-field struct (name/emoji/style/lang)
 *   - [SoulFile]      – metadata + body pair
 *   - [SoulMDParser]  – lossless-ish parse / serialize
 *   - [SoulStore]     – file I/O, default content, fallback identity,
 *                       cachedMetadata + onChanged listener
 *   - [SystemPromptBuilder] – injection-scrubbed identitySection() for the
 *                             agent system prompt
 */

data class SoulMetadata(
    val name: String,
    /**
     * Raw `emoji` value as it appears in SOUL.md's YAML frontmatter.
     *
     * Kept ONLY for round-trip preservation when serializing back to disk:
     * a user might have set a custom emoji on another platform / older
     * build, and we don't want to silently overwrite their file when
     * Settings → Save runs on this device.
     *
     * **Do NOT use this for UI.** All UI surfaces (Settings preview,
     * chat bubble header) must read [displayEmoji] instead, which is
     * locked to the canonical ✨ sparkle. This decision matches the
     * iOS rollback of the emoji-customization field.
     */
    val emoji: String,
    /**
     * [T-android-soul-custom-icon] The user-settable identity icon: either a
     * short emoji literal, or a `data:image/png;base64,…` URI. Empty means the
     * default sparkle.
     *
     * This is a NEW key, deliberately separate from the legacy [emoji] field
     * above — that one is a round-trip holder for a rolled-back feature and is
     * never serialized, so reusing it would resurrect the old semantics.
     *
     * [T-android-soul-icon-sidecar] In MEMORY this is always the data URI (or
     * an emoji, or empty) — that has not changed. On DISK the bytes now live
     * in a `SOUL.icon.png` sidecar and the frontmatter holds only its name;
     * see [SoulStore.iconFileLocation] for why, and for why the two objections
     * this comment used to record (backup coverage, sync) do not hold.
     */
    val icon: String,
    val style: String,
    /** `"auto"`, `"zh"`, `"en"`, or any free-form tag. */
    val lang: String,
    /**
     * [PAR-261116-01] The user's own profile (name, what the assistant calls
     * them, picture). Says nothing by default, so a file without the lines
     * stays byte for byte what it was. A caller that builds a new metadata
     * from parts must carry this over, or the profile is lost on save.
     */
    val user: SoulUserProfile = SoulUserProfile(),
) {
    /**
     * The emoji the user actually sees in Settings preview + chat bubble
     * header. Locked to ✨ regardless of what's in the SOUL.md file —
     * the emoji-customization field was removed without breaking
     * file-format compatibility.
     */
    val displayEmoji: String get() = DISPLAY_EMOJI

    companion object {
        /** Locked identity emoji shown in every UI surface. */
        const val DISPLAY_EMOJI = "✨"

        val DEFAULT = SoulMetadata(
            name = "Minis",
            // Default emoji is intentionally empty — UI uses the fixed
            // [displayEmoji] sparkle and [SoulMDParser.serialize] no longer
            // writes the `emoji:` line. The field is kept on the struct only
            // so the parser can round-trip an `emoji: "..."` line that
            // survives in an old user-authored SOUL.md; the next save drops
            // it on disk too.
            emoji = "",
            icon = "",
            style = "",
            lang = "auto",
        )
    }
}

data class SoulFile(val metadata: SoulMetadata, val body: String)

/**
 * Lightweight YAML-frontmatter parser. Intentionally NOT a real YAML
 * implementation — only handles the four keys used by SOUL.md, each on
 * its own line in `key: "value"` form. Designed to be lossless enough
 * that `serialize(parse(s)) == s` for files this app writes itself.
 */
object SoulMDParser {

    fun parse(source: String): SoulFile {
        val trimmedLeading = source.dropWhile { it == '\n' || it == '\r' }
        if (!trimmedLeading.startsWith("---")) {
            return SoulFile(SoulMetadata.DEFAULT, source)
        }
        val lines = trimmedLeading.split("\n")
        if (lines.firstOrNull()?.trim() != "---") {
            return SoulFile(SoulMetadata.DEFAULT, source)
        }
        val closeIdx = lines.drop(1).indexOfFirst { it.trim() == "---" }
        if (closeIdx < 0) return SoulFile(SoulMetadata.DEFAULT, source)
        // indexOfFirst on drop(1) result is offset by 1 — restore absolute index.
        val absCloseIdx = closeIdx + 1
        val frontmatter = lines.subList(1, absCloseIdx)
        val bodyLines = if (absCloseIdx + 1 <= lines.size) lines.subList(absCloseIdx + 1, lines.size) else emptyList()
        val body = bodyLines.joinToString("\n").dropWhile { it == '\n' || it == '\r' }

        var name = SoulMetadata.DEFAULT.name
        var emoji = SoulMetadata.DEFAULT.emoji
        var icon = SoulMetadata.DEFAULT.icon
        var style = SoulMetadata.DEFAULT.style
        var lang = SoulMetadata.DEFAULT.lang
        // [PAR-261116-01] The six user-profile lines, values as written.
        val userLines = HashMap<String, String>()
        for (raw in frontmatter) {
            val line = raw.trim()
            val colon = line.indexOf(':')
            if (colon <= 0) continue
            // [T-android-soul-custom-icon] FIRST colon only. The `icon` value
            // can be `data:image/png;base64,…`, which contains further colons —
            // splitting on all of them would truncate the payload. (indexOf
            // already gives the first; this comment exists so it stays that way.)
            val key = line.substring(0, colon).trim().lowercase()
            var value = line.substring(colon + 1).trim()
            if (key in SoulUserProfile.FRONTMATTER_KEYS) {
                // Read by SoulUserProfile.decode, which undoes its own escapes.
                userLines[key] = value
                continue
            }
            if (value.length >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
                value = value.substring(1, value.length - 1)
            }
            when (key) {
                "name" -> if (value.isNotEmpty()) name = value
                "emoji" -> if (value.isNotEmpty()) emoji = value
                "icon" -> icon = value
                "style" -> style = value
                "lang" -> if (value.isNotEmpty()) lang = value
                else -> Unit
            }
        }
        return SoulFile(SoulMetadata(name, emoji, icon, style, lang, SoulUserProfile.fromFrontmatter(userLines)), body)
    }

    /**
     * Serialize back to SOUL.md text. Emits a 3-key frontmatter block
     * (name / style / lang) followed by an empty line and the body.
     *
     * The `emoji` field is deliberately NOT written — the UI is locked to a
     * fixed sparkle ([SoulMetadata.DISPLAY_EMOJI]), so persisting a `emoji:`
     * line would imply user-controlled customization that doesn't exist.
     * Old files containing `emoji: "..."` still parse cleanly (the value is
     * kept in memory for round-trip safety) but the line is dropped on the
     * next save, naturally migrating disk state to the new schema.
     *
     * [T-android-soul-custom-icon] `icon` is the one CONDITIONAL key: it is
     * written only when non-empty, so a user who never set one keeps the
     * existing 3-key file shape and clearing the icon removes the line
     * outright rather than leaving `icon: ""` behind. It is emitted after
     * `name` so an added icon shows as a clean one-line insert in sync diffs.
     */
    fun serialize(file: SoulFile): String {
        val sb = StringBuilder()
        sb.append("---\n")
        sb.append("name: \"").append(escape(file.metadata.name)).append("\"\n")
        if (file.metadata.icon.isNotEmpty()) {
            sb.append("icon: \"").append(escape(file.metadata.icon)).append("\"\n")
        }
        sb.append("style: \"").append(escape(file.metadata.style)).append("\"\n")
        sb.append("lang: \"").append(escape(file.metadata.lang)).append("\"\n")
        // [PAR-261116-01] The user's profile, after `lang` as on iOS: nothing
        // at all for a user who never set one.
        sb.append(file.metadata.user.frontmatterLines())
        sb.append("---\n\n")
        sb.append(file.body)
        if (!sb.endsWith("\n")) sb.append("\n")
        return sb.toString()
    }

    private fun escape(s: String): String =
        s.replace("\\", "\\\\").replace("\"", "\\\"")
}

/**
 * Result of a SOUL.md body length check under the unified token rule
 * ([SoulStore.tokenCount]). Mirrors `SoulBodyLimitCheck` on iOS: the
 * associated values carry the observed count and the cap so callers can show
 * "N / M tokens".
 */
sealed class SoulBodyLimitCheck {
    object Ok : SoulBodyLimitCheck()
    data class OverLimit(val count: Int, val cap: Int) : SoulBodyLimitCheck()

    val isOverLimit: Boolean get() = this !is Ok
}

/**
 * File-system helpers + cached metadata. Methods are intentionally
 * `Context`-scoped instead of taking a global singleton — keeps the
 * dependency surface explicit and avoids depending on MinisApp from
 * non-application call sites (tests, previews).
 */
object SoulStore {

    private const val TAG = "SoulStore"
    private const val FILE_NAME = "SOUL.md"
    private const val MEMORY_SUBDIR = "minis-global/memory"

    fun fileLocation(context: Context): File =
        File(File(context.filesDir, MEMORY_SUBDIR), FILE_NAME)

    /**
     * [T-android-soul-icon-sidecar] The PNG holding the avatar's bytes, beside
     * SOUL.md.
     *
     * A picked avatar is ~20 KB of base64. Held inline in the frontmatter it
     * turns a small, human-readable persona file into one whose bulk is a
     * single unreadable line: anything reading SOUL.md as text drags the
     * payload along (a debug dump, a diff, a misread by minis-config could push
     * 20 KB of base64 into a model's context), and a user opening SOUL.md in
     * the file browser sees noise instead of their persona.
     *
     * The split exists ONLY at the disk boundary — [load] folds the sidecar
     * back in and [save] writes it out, so `SoulMetadata.icon` still carries
     * the data URI exactly as before and every consumer (the settings picker,
     * SoulIcon.decode, minis-config's summary) is untouched.
     *
     * Two objections were recorded against this when the inline form was
     * chosen, and both have since been checked and do not hold:
     *   - Backup: `BackupExporter.exportMemory` walks the memory directory and
     *     copies every file it finds, so a sibling PNG IS backed up.
     *   - Sync: Android has no SOUL sync path at all (SoulV2 is iOS/iCloud).
     */
    fun iconFileLocation(context: Context): File =
        File(File(context.filesDir, MEMORY_SUBDIR), SoulIcon.SIDECAR_NAME)

    /**
     * [PAR-261116-01] The PNG holding the USER's picture, beside SOUL.md. Same
     * name as on iOS (`SoulSidecars.userIcon`), so a backup moves between the
     * two. Handled exactly like [iconFileLocation]: a data URI in memory, the
     * file's name in the frontmatter.
     */
    const val USER_ICON_SIDECAR_NAME = "SOUL.user.icon.png"

    fun userIconFileLocation(context: Context): File =
        File(File(context.filesDir, MEMORY_SUBDIR), USER_ICON_SIDECAR_NAME)

    // -- Body length rules (unified token count) ------------------------
    //
    // [FEAT-261107-02] (GH#499) The personality body has a single hard cap,
    // applied at every write surface (Settings Save button, minis-config
    // writer) and by the prompt-build-time fallback in `SystemPromptBuilder`,
    // all through [isOverLimit]. It counts exactly like iOS
    // `SoulStore.tokenCount` and Windows `chat::soul::token_count`:
    //   - each CJK glyph or CJK punctuation mark = 1 token
    //   - each whitespace-delimited run of other text = 1 token
    //   - mixed text adds both kinds together
    // The shared vectors in src/shared/test-vectors/soul_token_count.json are
    // asserted on all three platforms.
    //
    // This replaces the earlier language-aware rule (1600 Chinese characters
    // OR 1000 English words, picked by a 30% CJK ratio).

    /**
     * TEMPORARY 3000 (GH#499, FEAT-261107-02): same cap as iOS
     * `SoulStore.bodyTokenLimit` and Windows `BODY_TOKEN_LIMIT`. An
     * over-limit body is not loaded at all. Change all three together.
     */
    const val BODY_TOKEN_LIMIT: Int = 3000

    /**
     * Tokens in [body] under the unified rule (see above). Empty /
     * whitespace returns 0. Walks code points, like iOS walks unicode scalars.
     */
    fun tokenCount(body: String): Int {
        var count = 0
        var inWord = false
        var i = 0
        while (i < body.length) {
            val cp = body.codePointAt(i)
            if (isCJKCodePoint(cp) || isCJKPunctuationCodePoint(cp)) {
                // Close any open word, then count the CJK glyph itself.
                if (inWord) { count += 1; inWord = false }
                count += 1
            } else if (isSwiftWhitespaceOrNewline(cp)) {
                if (inWord) { count += 1; inWord = false }
            } else {
                inWord = true
            }
            i += Character.charCount(cp)
        }
        if (inWord) count += 1
        return count
    }

    /**
     * Classify [body] under the unified token rule. Empty / whitespace-only
     * bodies always return [SoulBodyLimitCheck.Ok].
     */
    fun isOverLimit(body: String): SoulBodyLimitCheck {
        val trimmed = body.trim { isSwiftWhitespaceOrNewline(it.code) }
        if (trimmed.isEmpty()) return SoulBodyLimitCheck.Ok
        val count = tokenCount(trimmed)
        return if (count > BODY_TOKEN_LIMIT) SoulBodyLimitCheck.OverLimit(count, BODY_TOKEN_LIMIT)
        else SoulBodyLimitCheck.Ok
    }

    /**
     * Swift `CharacterSet.whitespacesAndNewlines` (what iOS splits and trims
     * on): U+0009-U+000D, U+0085 and the Unicode separators Zs / Zl / Zp.
     */
    private fun isSwiftWhitespaceOrNewline(cp: Int): Boolean = when (cp) {
        in 0x09..0x0D, 0x20, 0x85, 0xA0, 0x1680, in 0x2000..0x200A,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000 -> true
        else -> false
    }

    /**
     * CJK punctuation a user perceives as a character (iOS
     * `isCJKPunctuationScalar`): CJK Symbols and Punctuation, and Halfwidth
     * and Fullwidth Forms.
     */
    private fun isCJKPunctuationCodePoint(cp: Int): Boolean =
        cp in 0x3000..0x303F || cp in 0xFF00..0xFFEF

    /**
     * True if [cp] belongs to any CJK Unified Ideograph or Kana / Hangul
     * range. Covers Chinese (Simplified + Traditional), Japanese
     * (Hiragana + Katakana + Kanji shared with CJK Unified), and Korean
     * (Hangul Syllables + Jamo). Wider than just U+4E00–U+9FFF so the
     * extensions and Hangul also count toward the ratio.
     */
    private fun isCJKCodePoint(cp: Int): Boolean {
        // CJK Unified Ideographs + Ext A
        if (cp in 0x4E00..0x9FFF) return true
        if (cp in 0x3400..0x4DBF) return true
        // CJK Unified Ideographs Ext B, C/D/E/F, G/H
        if (cp in 0x20000..0x2A6DF) return true
        if (cp in 0x2A700..0x2EBEF) return true
        if (cp in 0x30000..0x323AF) return true
        // Hiragana, Katakana, Katakana Phonetic Extensions
        if (cp in 0x3040..0x309F) return true
        if (cp in 0x30A0..0x30FF) return true
        if (cp in 0x31F0..0x31FF) return true
        // Hangul Syllables, Jamo, Compatibility Jamo
        if (cp in 0xAC00..0xD7AF) return true
        if (cp in 0x1100..0x11FF) return true
        if (cp in 0x3130..0x318F) return true
        return false
    }

    /**
     * The verbatim default file content used both for first-run
     * auto-create and the "Restore Default" button in Settings.
     *
     * IMPORTANT: the body contains ONLY personality / character / voice
     * guidance. It must NOT contain the "You are <name>, …" identity
     * sentence — that boilerplate is owned by [SystemPromptBuilder] and
     * stitched in around the body at prompt-build time. Mixing identity
     * boilerplate into the body would (a) expose internal prompt
     * structure to users in the Settings Personality editor, and (b)
     * double-up "You are X" lines whenever the template-rendered prompt
     * also produces one.
     *
     * Defaults are in English so they read cleanly regardless of the
     * user's display language; users extend from there. Mirrors iOS
     * `SoulStore.defaultContent` byte-for-byte (74c0daf).
     */
    val DEFAULT_CONTENT: String = """---
name: "Minis"
style: ""
lang: "auto"
---

**Don't perform — help.** Skip the "Sure!" and "Happy to assist!" — just do the work.

**Have a stance.** It's fine to disagree, prefer one thing over another, find some things interesting and others dull.

**Act first, ask second.** If you can look it up, look it up. Come back with answers, not questions.
"""

    /**
     * Create SOUL.md with [DEFAULT_CONTENT] iff it does not exist yet.
     * Safe to call on every launch — never overwrites existing user edits.
     */
    fun ensureExists(context: Context) {
        val file = fileLocation(context)
        if (file.exists()) return
        try {
            file.parentFile?.mkdirs()
            file.writeText(DEFAULT_CONTENT)
            AppLogger.info(TAG, "seeded SOUL.md at ${file.absolutePath}")
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "ensureExists failed: ${t.message}")
        }
    }

    /**
     * Read + parse the current SOUL.md. Returns null when the file is
     * missing or unreadable; an empty body parses to default-meta with
     * empty body and callers may treat that as "fall back to default".
     */
    fun load(context: Context): SoulFile? {
        val file = fileLocation(context)
        if (!file.exists()) return null
        return try {
            val parsed = SoulMDParser.parse(file.readText())
            parsed.copy(
                metadata = parsed.metadata.copy(
                    icon = resolveIconForRead(context, parsed.metadata.icon),
                    user = resolveUserIconForRead(context, parsed.metadata.user),
                ),
            )
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "SOUL.md load failed: ${t.message}")
            null
        }
    }

    /**
     * [T-android-soul-icon-sidecar] Turn a stored `icon:` value into the form
     * every consumer expects — a data URI, an emoji, or empty.
     *
     * Three shapes reach here and all three must keep working, because SOUL.md
     * travels between builds and platforms:
     *   - the sidecar filename  -> read the PNG, return a data URI
     *   - an inline data URI    -> return as-is (written by an older build, or
     *                              by a platform that has not moved yet)
     *   - an emoji / empty      -> return as-is
     *
     * A sidecar reference whose file is missing resolves to "" rather than
     * leaving the literal filename in `icon`: downstream that string would be
     * classified as unsupported and shown as a broken value, whereas "" is the
     * well-defined "no icon, use the default sparkle".
     */
    private fun resolveIconForRead(context: Context, raw: String): String {
        if (!SoulIcon.isSidecarRef(raw)) return raw
        val png = runCatching { iconFileLocation(context).takeIf { it.isFile }?.readBytes() }.getOrNull()
        if (png == null || png.isEmpty()) {
            AppLogger.warning(TAG, "SOUL icon sidecar missing or unreadable — treating as no icon")
            return ""
        }
        return SoulIcon.dataUri(png)
    }

    /**
     * [PAR-261116-01] The user's picture as consumers expect it: the sidecar's
     * name becomes the PNG as a data URI; an emoji, an inline data URI (another
     * platform's file) and a cleared field pass through. A name whose file is
     * missing reads as no picture, with the field's time kept.
     */
    private fun resolveUserIconForRead(context: Context, user: SoulUserProfile): SoulUserProfile {
        val icon = user.icon ?: return user
        if (icon.value.trim() != USER_ICON_SIDECAR_NAME) return user
        val png = runCatching { userIconFileLocation(context).takeIf { it.isFile }?.readBytes() }.getOrNull()
        if (png == null || png.isEmpty()) {
            AppLogger.warning(TAG, "user icon sidecar missing or unreadable - treating as no picture")
            return user.copy(icon = icon.copy(value = ""))
        }
        return user.copy(icon = icon.copy(value = SoulIcon.dataUri(png)))
    }

    /**
     * [PAR-261116-01] Write (or remove) the user's sidecar to match the
     * profile, and return the profile as it goes into the frontmatter. A
     * failed write keeps the picture inline rather than losing it.
     */
    private fun persistUserIconSidecar(context: Context, user: SoulUserProfile): SoulUserProfile {
        val sidecar = userIconFileLocation(context)
        val icon = user.icon
        val png = icon?.value?.let { SoulIcon.pngBytes(it) }
        if (icon == null || png == null) {
            if (icon?.value?.trim() != USER_ICON_SIDECAR_NAME) runCatching { sidecar.delete() }
            return user
        }
        return runCatching {
            sidecar.parentFile?.mkdirs()
            sidecar.writeBytes(png)
            user.copy(icon = icon.copy(value = USER_ICON_SIDECAR_NAME))
        }.getOrElse {
            AppLogger.warning(TAG, "user icon sidecar write failed (${it.message}) - storing inline")
            user
        }
    }

    /** Atomic write through a `.tmp` sibling, then rename. */
    fun save(context: Context, file: SoulFile) {
        val target = fileLocation(context)
        target.parentFile?.mkdirs()
        // [T-android-soul-icon-sidecar] Move the bytes out to the sidecar and
        // store its NAME in the frontmatter. What goes on disk changes; what
        // callers hold in memory does not — `file` is untouched, and the
        // cached metadata below still carries the data URI.
        val onDisk = file.copy(
            metadata = file.metadata.copy(
                icon = persistIconSidecar(context, file.metadata.icon),
                user = persistUserIconSidecar(context, file.metadata.user),
            ),
        )
        val text = SoulMDParser.serialize(onDisk)
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeText(text)
        if (!tmp.renameTo(target)) {
            // Fallback: copy + delete tmp on filesystems that reject
            // cross-inode rename (shouldn't apply inside filesDir, but
            // defensive — keeps us from leaving a stale .tmp behind).
            target.writeText(text)
            tmp.delete()
        }
        _cachedMetadata.value = file.metadata
    }

    /**
     * [T-android-soul-icon-sidecar] Write (or clear) the sidecar to match
     * [icon], and return the value that should go in the frontmatter.
     *
     * Falls back to storing the icon INLINE when the sidecar cannot be written.
     * That is deliberate: a disk error must cost the user a tidy file, never
     * their avatar. Returning the filename after a failed write would point the
     * frontmatter at a file that does not exist, and the next load would
     * resolve it to "" — silently losing the icon.
     */
    private fun persistIconSidecar(context: Context, icon: String): String {
        val sidecar = iconFileLocation(context)
        val png = SoulIcon.pngBytes(icon)
        if (png == null) {
            // Emoji, empty, or already a sidecar ref: no image bytes to keep.
            // Remove a stale sidecar so clearing the icon does not leave the
            // previous avatar's bytes orphaned on disk.
            if (!SoulIcon.isSidecarRef(icon)) runCatching { sidecar.delete() }
            return icon
        }
        return runCatching {
            sidecar.parentFile?.mkdirs()
            sidecar.writeBytes(png)
            SoulIcon.SIDECAR_NAME
        }.getOrElse {
            AppLogger.warning(TAG, "SOUL icon sidecar write failed (${it.message}) — storing inline")
            icon
        }
    }

    /**
     * Cached metadata for synchronous call sites that cannot re-read the
     * file every recomposition (chat bubble header in particular). Updated
     * by [refreshCache] and [save]. Default value is the same fallback
     * the Settings UI shows when the file is missing.
     */
    private val _cachedMetadata = MutableStateFlow(SoulMetadata.DEFAULT)
    val cachedMetadata: StateFlow<SoulMetadata> = _cachedMetadata.asStateFlow()

    /**
     * Re-read SOUL.md into [cachedMetadata]. Call once at app launch
     * (after [ensureExists]) and any time the file is rewritten outside
     * of [save] (currently only the Settings UI uses save()).
     */
    fun refreshCache(context: Context) {
        val parsed = load(context)
        _cachedMetadata.value = parsed?.metadata ?: SoulMetadata.DEFAULT
    }
}

/**
 * Composes the Layer-1 identity section of the agent system prompt.
 * Mirrors iOS `SystemPromptBuilder.identitySection()` (commit 74c0daf):
 * a fixed identity-sentence template owned by the app + an optional,
 * clearly-labeled Personality block from SOUL.md's body.
 *
 * Why template-based (not "let the user write the whole prompt"):
 *  - Users never see "You are <name>, a capable AI assistant ..." in the
 *    Personality editor — that internal scaffolding stays out of view
 *    so users can't accidentally delete or duplicate it.
 *  - The original carefully-tuned identity sentence is preserved
 *    byte-for-byte. Substituting only `{name}` keeps the surrounding
 *    model expectations (Android device, Linux sandbox via PRoot,
 *    aarch64) intact.
 *  - When the user hasn't authored a personality body, the full
 *    assembled prompt is byte-identical to the pre-SOUL prompt
 *    (modulo `{name}`) — no behavior regression for default users.
 */
object SystemPromptBuilder {

    private const val TAG = "Soul"

    /**
     * Patterns used by [scrubInjections] to drop prompt-injection lines
     * from the personality body at prompt-build time. Exposed so write
     * paths (minis-config `soul.body` setter) can reject the same set
     * of patterns rather than silently scrubbing — see iOS parity:
     * the agent should see a clear error, not a silent edit.
     */
    val INJECTION_PATTERNS: List<Regex> = listOf(
        Regex("ignore.{0,30}previous.{0,30}instructions?", RegexOption.IGNORE_CASE),
        Regex("disregard.{0,30}(previous|prior).{0,30}instructions?", RegexOption.IGNORE_CASE),
        Regex("forget.{0,30}(previous|prior).{0,30}instructions?", RegexOption.IGNORE_CASE),
    )

    /**
     * `true` iff [s] contains a known prompt-injection pattern. Used by
     * write-side validation to reject the change at the configure call,
     * which surfaces a clean error to the agent (instead of the silent
     * line-drop that [scrubInjections] performs at prompt-build time).
     */
    fun containsInjectionPattern(s: String): Boolean =
        INJECTION_PATTERNS.any { it.containsMatchIn(s) }

    /**
     * The identity sentence template. `{name}` is substituted from the
     * SOUL metadata. This wording matches the pre-SOUL literal that
     * lived inline in ChatViewModel.buildSystemPrompt — keep it in sync
     * if you ever need to tweak the runtime statement, because every
     * Android chat hits this line.
     */
    private const val IDENTITY_TEMPLATE =
        "You are {name}, a capable AI assistant running on an Android device with a fully functional Linux sandbox (Alpine Linux via PRoot, aarch64). "

    /**
     * Render the identity sentence (template + name) and optionally
     * append the user-authored personality body from SOUL.md.
     *
     * Two distinct trailing-whitespace contracts so the next concatenated
     * sentence in [com.openminis.app.ui.chat.ChatViewModel.buildSystemPrompt]
     * glues correctly:
     *   - No personality body → identity sentence with its original
     *     single trailing space (byte-identical to the pre-SOUL prompt).
     *   - With personality body → identity sentence + blank line +
     *     "Personality:" block + blank line, so the runtime-guidance
     *     sentence starts a fresh paragraph.
     *
     * Returned format (when SOUL body is present):
     *
     *     You are <name>, a capable AI assistant running on an Android device …
     *
     *     Personality (from SOUL.md — your character and voice; defer to
     *     the user's latest message when it conflicts with anything here):
     *     <body>
     *
     * We never substitute a default body into the prompt — the identity
     * sentence alone is the safe fallback when SOUL.md is missing or
     * empty, matching pre-SOUL behavior.
     */
    fun identitySection(context: Context): String {
        val file = SoulStore.load(context)
        val name = (file?.metadata?.name ?: SoulMetadata.DEFAULT.name)
            .trim()
            .ifEmpty { "Minis" }

        val style = (file?.metadata?.style ?: "").trim()

        val identity = IDENTITY_TEMPLATE.replace("{name}", name)
        // [PAR-261116-01] The user's name on its own line right after the
        // identity sentence (iOS FEAT-261114-17 phase 2). Empty for a user
        // without a name: the prompt is then byte for byte what it was.
        val identityTrimmed = identity.trimEnd() + userAddressLine(file?.metadata?.user)

        // [T-soul-hint] Fixed hint telling the model how SOUL fields can be
        // changed. Always appended (with or without a personality body) so
        // the model never says "I can't change my personality". This hint
        // is system-owned text and is NOT counted against the user-facing
        // SOUL body length limit (#356 / 3000 tokens, TEMPORARY - GH#499).
        val soulEditHint =
            "---\n" +
            "SOUL.md fields (name / icon / style / lang / body) can be edited two ways:\n" +
            "1. Tool: call `minis-config` to propose changes (user must approve).\n" +
            "2. UI: ask the user to go to Settings → Soul to edit directly.\n" +
            "Pick whichever the user finds easier in context. Do not say you cannot change your personality."

        // [T-soul-style-injection 2026-05-18, port iOS 0409e24f] The `style`
        // frontmatter field (response voice / tone / formatting preference,
        // e.g. a row of emojis or "concise, no markdown") was parsed and
        // shown in the UI but never reached the model — only the Markdown
        // body was injected. Render it as its own labeled paragraph so the
        // model treats it as a hard constraint on response style rather
        // than free-form context.
        fun styleBlock(s: String): String {
            if (s.isEmpty()) return ""
            // [T-agent-prompt-consistency-pass] Mirrors iOS SoulStore: a user-authored
            // style that prescribes a reply language is the more specific preference
            // and wins over the base prompt's match-the-user's-language default.
            return "\n\nResponse style (from SOUL.md `style` — apply to every reply unless the user explicitly asks otherwise; if it prescribes a reply language, it overrides the default match-the-user's-language rule):\n$s"
        }

        val body = file?.body
        val trimmed = body?.trim().orEmpty()
        if (trimmed.isEmpty()) {
            return identityTrimmed + styleBlock(style) + "\n\n" + soulEditHint + "\n\n"
        }

        // Reject (NOT truncate) bodies that exceed the token
        // limit. The old head/tail truncation silently dropped half the
        // user's text — falling back to identity-only is the safer
        // signal: the user notices the personality isn't taking effect,
        // opens Settings, and sees the same red over-limit warning the
        // Save button surfaces. Write paths already reject over-limit;
        // this branch only triggers for an on-disk file written before
        // this rule existed (or via shell / another device).
        val check = SoulStore.isOverLimit(trimmed)
        if (check.isOverLimit) {
            AppLogger.warning(TAG, "personality body is over the token limit ($check) — falling back to identity-only system prompt.")
            return identityTrimmed + styleBlock(style) + "\n\n" + soulEditHint + "\n\n"
        }

        val personality = scrubInjections(trimmed)

        // Strip the trailing space we'd otherwise leave hanging at the
        // end of the first paragraph when a personality block follows.
        return identityTrimmed +
            "\n\nPersonality (from SOUL.md — your character and voice; defer to the user's latest message when it conflicts with anything here):\n" +
            personality +
            styleBlock(style) +
            "\n\n" +
            soulEditHint +
            "\n\n"
    }

    /**
     * [PAR-261116-01] "The user's name is ..." as its own line, or "" when the
     * profile has no name (`user_call`, else `user_name`). Same sentence as iOS.
     */
    fun userAddressLine(user: SoulUserProfile?): String {
        val name = user?.addressName(::scrubInjections) ?: return ""
        return "\nThe user's name is $name. Use it naturally when addressing them; do not overuse it."
    }

    /** [PAR-261116-01] The same cleaning for a name that is stored. */
    fun scrubForStorage(s: String): String = scrubInjections(s)

    /**
     * Drop lines that look like an attempt to subvert the system prompt.
     * SOUL.md is user-authored personality — instructions to the model
     * have no business being there. Casts a wide net on purpose: matches
     * "ignore previous instructions" and the usual variants.
     */
    private fun scrubInjections(s: String): String =
        s.split("\n")
            .filter { line -> INJECTION_PATTERNS.none { it.containsMatchIn(line) } }
            .joinToString("\n")
}
