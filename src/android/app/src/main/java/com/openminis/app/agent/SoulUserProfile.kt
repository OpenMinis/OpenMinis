package com.openminis.app.agent

/**
 * [PAR-261116-01] The user's own profile in SOUL.md - a port of iOS
 * `SoulUserProfile` / `SoulUserRules` (src/ios/Agent/Session/SoulStore.swift,
 * FEAT-261114-17). Pure: no file, no clock, no Android class.
 *
 * Three more frontmatter fields, about the USER rather than the assistant.
 * Each is two lines, a value and the time of the user's last change:
 *
 *     user_name: "Mia"                   what the UI shows for the user
 *     user_name_at: 1794650000123        epoch milliseconds
 *     user_call: "Mi"                    how the assistant addresses the user
 *     user_call_at: 1794650000456
 *     user_icon: "SOUL.user.icon.png"    an emoji, or the PNG sidecar's name
 *     user_icon_at: 1794650000789        on disk
 *
 * The per-field time is what lets iOS merge the profile field by field when
 * SOUL.md syncs. Android has no SOUL sync, but the file travels in backups
 * and to iOS, so it is written in exactly the same form:
 *
 *     never set        neither line exists                  (null)
 *     set              value line + _at line                (value, at)
 *     cleared by user  value line "" + _at line             ("", at)
 */
data class SoulUserField(
    /** "" = the user cleared it (a tombstone, kept so the clear can win a later merge). */
    val value: String,
    /** Epoch milliseconds of the user's change; 0 = a hand-written line without a time. */
    val at: Long,
) {
    val isCleared: Boolean get() = value.isEmpty()
}

data class SoulUserProfile(
    /** `user_name`: the name the UI shows for the user. Not sent to the model. */
    val name: SoulUserField? = null,
    /** `user_call`: how the assistant addresses the user. */
    val call: SoulUserField? = null,
    /** `user_icon`: an emoji or a `data:image/png;base64,` URI (in memory). */
    val icon: SoulUserField? = null,
) {
    /** None of the six lines exists. Never the same as "cleared". */
    val saysNothing: Boolean get() = name == null && call == null && icon == null

    operator fun get(key: String): SoulUserField? = when (key) {
        KEY_NAME -> name
        KEY_CALL -> call
        else -> icon
    }

    fun with(key: String, field: SoulUserField?): SoulUserProfile = when (key) {
        KEY_NAME -> copy(name = field)
        KEY_CALL -> copy(call = field)
        else -> copy(icon = field)
    }

    /**
     * The lines for SOUL.md, in a fixed order. "" for a profile that says
     * nothing, so a user who never set one keeps a byte-identical file.
     */
    fun frontmatterLines(): String = buildString {
        for (key in VALUE_KEYS) {
            val f = get(key) ?: continue
            append(key).append(": ").append(encode(f.value)).append('\n')
            append(key).append("_at: ").append(f.at).append('\n')
        }
    }

    /**
     * The user changes one field. Its time moves forward even if the clock
     * stepped back. Clearing a field that was never set writes nothing, and a
     * value that did not change keeps its time. Returns this very object when
     * nothing changed.
     */
    fun set(key: String, newValue: String, now: Long): SoulUserProfile {
        val old = get(key)
        if (old == null && newValue.isEmpty()) return this
        if (old != null && old.value == newValue) return this
        return with(key, SoulUserField(newValue, maxOf(now, (old?.at ?: 0L) + 1)))
    }

    /** What a settings field shows for [key]: the value, or "" for never set / cleared. */
    fun shownValue(key: String): String = get(key)?.takeUnless { it.isCleared }?.value.orEmpty()

    /**
     * How the assistant addresses the user: `user_call`, else `user_name`;
     * null when neither has a value. Cleaned like every stored name and without
     * bidirectional override / isolate controls. This is the ONLY part of the
     * profile that reaches the model; the picture never does.
     */
    fun addressName(scrub: (String) -> String = { it }): String? {
        for (field in listOf(call, name)) {
            val value = field?.value?.takeIf { it.isNotEmpty() } ?: continue
            val cleaned = StringBuilder()
            SoulUserRules.cleanText(value, SoulUserRules.MAX_CALL_CHARS, scrub).codePoints().forEach { cp ->
                if (cp !in 0x202A..0x202E && cp !in 0x2066..0x2069) cleaned.appendCodePoint(cp)
            }
            val text = cleaned.toString().trim(' ', '\t')
            if (text.isNotEmpty()) return text
        }
        return null
    }

    /**
     * The "You" section is saved (Settings, or one minis-config field).
     * [loaded] is the profile the caller showed, [drafts] its fields now. Only
     * a field whose draft differs from what was shown is changed - on THIS
     * profile, the file as it is now - and only through [set].
     */
    fun applySettingsEdits(
        loaded: SoulUserProfile,
        drafts: Map<String, String>,
        now: Long,
        scrub: (String) -> String = { it },
    ): SoulUserProfile {
        var out = this
        for (key in VALUE_KEYS) {
            val draft = drafts[key] ?: continue
            val value = cleanedDraft(key, draft, scrub)
            if (value == loaded.shownValue(key)) continue
            out = out.set(key, value, now)
        }
        return out
    }

    companion object {
        const val KEY_NAME = "user_name"
        const val KEY_CALL = "user_call"
        const val KEY_ICON = "user_icon"
        val VALUE_KEYS = listOf(KEY_NAME, KEY_CALL, KEY_ICON)
        val FRONTMATTER_KEYS: Set<String> = (VALUE_KEYS + VALUE_KEYS.map { it + "_at" }).toSet()

        /** A draft as it would be stored: names cleaned, the picture as the picker produced it. */
        fun cleanedDraft(key: String, draft: String, scrub: (String) -> String = { it }): String =
            if (key == KEY_ICON) draft else SoulUserRules.cleanText(draft, SoulUserRules.MAX_NAME_CHARS, scrub)

        /** True when a draft differs from what the page showed for that field. */
        fun draftsChanged(loaded: SoulUserProfile, drafts: Map<String, String>, scrub: (String) -> String = { it }): Boolean =
            VALUE_KEYS.any { key -> drafts[key]?.let { cleanedDraft(key, it, scrub) != loaded.shownValue(key) } ?: false }

        // One value on one line: a JSON string literal, written by hand so
        // every platform produces the same bytes (iOS `SoulUserProfile.encode`).
        // NOT the escape the four older fields use, which the parser never undoes.
        fun encode(s: String): String = buildString {
            append('"')
            var i = 0
            while (i < s.length) {
                val cp = s.codePointAt(i)
                when {
                    cp == 0x22 -> append("\\\"")
                    cp == 0x5C -> append("\\\\")
                    cp == 0x0A -> append("\\n")
                    cp == 0x0D -> append("\\r")
                    cp == 0x09 -> append("\\t")
                    // Other controls, DEL and the two Unicode line breaks, so
                    // the value can never end or split the line it is on.
                    cp < 0x20 || cp == 0x7F || cp == 0x2028 || cp == 0x2029 ->
                        append("\\u").append(cp.toString(16).padStart(4, '0'))
                    else -> appendCodePoint(cp)
                }
                i += Character.charCount(cp)
            }
            append('"')
        }

        /**
         * The value of a line. A quoted value is read as the literal [encode]
         * writes; anything else (a hand-written line) by the older rule: one
         * pair of quotes stripped, else taken as it is.
         */
        fun decode(raw: String): String {
            if (raw.length < 2 || !raw.startsWith("\"") || !raw.endsWith("\"")) return raw
            val inner = raw.substring(1, raw.length - 1)
            val cps = inner.codePoints().toArray()
            val out = StringBuilder()
            fun hex4(at: Int): Int? {
                if (at + 4 > cps.size) return null
                var v = 0
                for (k in at until at + 4) {
                    val d = Character.digit(cps[k], 16)
                    if (d < 0 || cps[k] > 0x7F) return null
                    v = v * 16 + d
                }
                return v
            }
            var i = 0
            while (i < cps.size) {
                val u = cps[i]
                if (u != '\\'.code) {
                    // An unescaped quote inside: not our literal.
                    if (u == '"'.code) return inner
                    out.appendCodePoint(u); i += 1; continue
                }
                if (i + 1 >= cps.size) return inner
                when (cps[i + 1]) {
                    '"'.code -> { out.append('"'); i += 2 }
                    '\\'.code -> { out.append('\\'); i += 2 }
                    '/'.code -> { out.append('/'); i += 2 }
                    'n'.code -> { out.append('\n'); i += 2 }
                    'r'.code -> { out.append('\r'); i += 2 }
                    't'.code -> { out.append('\t'); i += 2 }
                    'b'.code -> { out.append('\b'); i += 2 }
                    'f'.code -> { out.append('\u000C'); i += 2 }
                    'u'.code -> {
                        var code = hex4(i + 2) ?: return inner
                        i += 6
                        // A surrogate pair written as two \u escapes.
                        if (code in 0xD800 until 0xDC00 && i + 1 < cps.size && cps[i] == '\\'.code && cps[i + 1] == 'u'.code) {
                            val low = hex4(i + 2)
                            if (low != null && low in 0xDC00 until 0xE000) {
                                code = 0x10000 + ((code - 0xD800) shl 10) + (low - 0xDC00)
                                i += 6
                            }
                        }
                        // A lone surrogate is not a scalar value.
                        if (code in 0xD800..0xDFFF) return inner
                        out.appendCodePoint(code)
                    }
                    else -> return inner
                }
            }
            return out.toString()
        }

        /** From the raw frontmatter values of the six keys (as written, quotes included). */
        fun fromFrontmatter(lines: Map<String, String>): SoulUserProfile {
            var p = SoulUserProfile()
            for (key in VALUE_KEYS) {
                val value = lines[key]?.let(::decode)
                val at = lines[key + "_at"]?.let { decode(it).trim(' ', '\t').toLongOrNull() }
                p = when {
                    value == null && at == null -> p                                  // never set
                    value == null -> p.with(key, SoulUserField("", at!!))             // a time without a value: cleared
                    else -> p.with(key, SoulUserField(value, at ?: 0L))
                }
            }
            return p
        }
    }
}

/** What may be stored in the user's profile. Port of iOS `SoulUserRules`. */
object SoulUserRules {
    const val MAX_NAME_CHARS = 40
    const val MAX_CALL_CHARS = 40
    /** Same cap as the assistant's icon. */
    const val MAX_ICON_CHARS = SoulIcon.MAX_DATA_URI_CHARS
    /** Most scalars a single character may carry; more is a pile of combining marks. */
    const val MAX_SCALARS_PER_CHARACTER = 16

    data class Cleaned(val text: String, val removedInvisible: Int)

    fun cleanText(raw: String, limit: Int, scrub: (String) -> String = { it }): String = clean(raw, limit, scrub).text

    /**
     * A name as it is stored: no line break or control character, text that
     * looks like a prompt injection dropped ([scrub]), no invisible characters,
     * at most [limit] characters (grapheme clusters). Also how many invisible
     * scalars were removed, so a caller can say that something was taken out.
     *
     * Invisible = Unicode's default-ignorable code points (zero-width space /
     * joiner / non-joiner, word joiner, BOM, soft hyphen, bidirectional marks
     * and controls, Hangul fillers, variation selectors, the TAG characters
     * U+E0000-E007F, which can spell out a sentence nobody sees). Kept, because
     * emoji and some scripts need them and they cannot carry text:
     *   - U+200D between two emoji;
     *   - U+200C / U+200D between two non-Latin letters (Persian, Indic);
     *   - U+FE0E / U+FE0F after an emoji base;
     *   - the tag letters of a subdivision flag right after U+1F3F4.
     * Blank characters that are not default-ignorable (the space separators
     * and the braille blank U+2800) are spaces: one between two words stays as
     * a single ASCII space; at either end or doubled up they go and count as
     * removed.
     *
     * iOS reads the emoji properties from the system's Unicode tables; here
     * they come from a range list ([isEmojiLike]), so an emoji outside the
     * common blocks may lose a joiner that iOS would keep.
     */
    fun clean(raw: String, limit: Int, scrub: (String) -> String = { it }): Cleaned {
        val scalars = scrub(raw).codePoints().toArray()
        val out = ArrayList<Int>(scalars.size)
        // Parallel to `out`: true where a space stands for a non-ASCII blank.
        val wideBlank = ArrayList<Boolean>(scalars.size)
        var removed = 0
        fun put(cp: Int, wide: Boolean = false) { out.add(cp); wideBlank.add(wide) }
        var i = 0
        while (i < scalars.size) {
            val u = scalars[i]
            val last = out.lastOrNull()
            when (Character.getType(u).toByte()) {
                Character.CONTROL, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR -> { put(' '.code); i += 1; continue }
                Character.SPACE_SEPARATOR -> if (u != 0x20) { put(' '.code, wide = true); i += 1; continue }
                else -> Unit
            }
            if (u == 0x2800) { put(' '.code, wide = true); i += 1; continue }
            if (!isDefaultIgnorable(u)) { put(u); i += 1; continue }
            if (u == 0x200D && i + 1 < scalars.size &&
                (isEmojiBase(last) || last == 0xFE0F) && isEmojiBase(scalars[i + 1])
            ) { put(u); i += 1; continue }
            if ((u == 0x200C || u == 0x200D) && i + 1 < scalars.size &&
                isScriptLetter(last) && isScriptLetter(scalars[i + 1])
            ) { put(u); i += 1; continue }
            if ((u == 0xFE0E || u == 0xFE0F) && last != null && isEmojiLike(last, includeAscii = true)) { put(u); i += 1; continue }
            if (u in 0xE0000..0xE007F) {
                var j = i
                while (j < scalars.size && scalars[j] in 0xE0000..0xE007F) j += 1
                val run = scalars.copyOfRange(i, j)
                val letters = run.copyOfRange(0, run.size - 1)
                val isFlag = last == 0x1F3F4 && run.last() == 0xE007F && letters.size in 1..6 &&
                    letters.all { it in 0xE0061..0xE007A || it in 0xE0030..0xE0039 }
                if (isFlag) run.forEach { put(it) } else removed += run.size
                i = j; continue
            }
            removed += 1; i += 1
        }
        // Runs of spaces: none at either end, one between words. A non-ASCII
        // blank that does not end up as that one space counts as removed.
        val collapsed = StringBuilder()
        var k = 0
        while (k < out.size) {
            if (out[k] != ' '.code) { collapsed.appendCodePoint(out[k]); k += 1; continue }
            var j = k
            while (j < out.size && out[j] == ' '.code) j += 1
            val wide = (k until j).count { wideBlank[it] }
            val interior = k > 0 && j < out.size
            if (interior) collapsed.append(' ')
            val becameTheSpace = interior && wide == j - k
            removed += wide - (if (becameTheSpace) 1 else 0)
            k = j
        }
        val kept = characters(collapsed.toString())
            .filter { it.codePointCount(0, it.length) <= MAX_SCALARS_PER_CHARACTER }
        return Cleaned(kept.take(limit).joinToString("").trim(' ', '\t'), removed)
    }

    /**
     * [text] as the characters a reader sees, for the length limit: a base
     * with the marks that follow it (any script's combining marks, variation
     * selectors, skin tones, tag letters, the keycap), anything joined by a
     * zero-width joiner, and a pair of regional indicators as one flag.
     *
     * Written out rather than taken from a BreakIterator: the JVM's and
     * Android's disagree on emoji (see [SoulIcon.graphemeClusters], which is
     * emoji-only and counts an Indic vowel sign or an Arabic mark as a
     * character of its own - wrong for names).
     */
    fun characters(text: String): List<String> {
        val cps = text.codePoints().toArray()
        val out = ArrayList<String>()
        fun isMark(cp: Int): Boolean = when (Character.getType(cp).toByte()) {
            Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK, Character.ENCLOSING_MARK -> true
            else -> cp == 0x200C || cp in 0xFE00..0xFE0F || cp in 0x1F3FB..0x1F3FF || cp in 0xE0020..0xE007F
        }
        var i = 0
        while (i < cps.size) {
            val start = i
            val first = cps[i]
            i += 1
            if (first in 0x1F1E6..0x1F1FF && i < cps.size && cps[i] in 0x1F1E6..0x1F1FF) {
                i += 1
            } else {
                while (i < cps.size) {
                    if (isMark(cps[i])) { i += 1; continue }
                    // A joiner takes the next scalar into this character.
                    if (cps[i] == 0x200D && i + 1 < cps.size) { i += 2; continue }
                    break
                }
            }
            out.add(String(cps, start, i - start))
        }
        return out
    }

    sealed class IconCheck {
        data class Ok(val value: String) : IconCheck()
        data class TooLarge(val chars: Int) : IconCheck()
        object NotAnIcon : IconCheck()
    }

    /** "" (no picture), a PNG data URI within the cap, or one emoji. */
    fun validateIcon(raw: String): IconCheck = when {
        raw.isEmpty() -> IconCheck.Ok("")
        SoulIcon.isDataUri(raw) -> if (raw.length <= MAX_ICON_CHARS) IconCheck.Ok(raw) else IconCheck.TooLarge(raw.length)
        SoulIcon.graphemeClusters(raw).size == 1 && SoulIcon.isEmojiGlyph(raw) -> IconCheck.Ok(raw)
        else -> IconCheck.NotAnIcon
    }

    private fun isScriptLetter(cp: Int?): Boolean {
        if (cp == null || cp <= 0x7F) return false
        return when (Character.getType(cp).toByte()) {
            Character.UPPERCASE_LETTER, Character.LOWERCASE_LETTER, Character.TITLECASE_LETTER,
            Character.MODIFIER_LETTER, Character.OTHER_LETTER,
            Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK, Character.ENCLOSING_MARK -> true
            else -> false
        }
    }

    private fun isEmojiBase(cp: Int?): Boolean = cp != null && isEmojiLike(cp, includeAscii = false)

    /**
     * Emoji by block. [includeAscii] adds the keycap bases (digits, # and *),
     * which are emoji only with a following U+FE0F.
     */
    private fun isEmojiLike(cp: Int, includeAscii: Boolean): Boolean = when {
        cp <= 0x7F -> includeAscii && (cp in 0x30..0x39 || cp == 0x23 || cp == 0x2A)
        cp == 0xA9 || cp == 0xAE || cp == 0x203C || cp == 0x2049 || cp == 0x2122 || cp == 0x2139 -> true
        cp in 0x2190..0x21FF || cp in 0x2300..0x23FF || cp == 0x24C2 || cp in 0x25A0..0x25FF -> true
        cp in 0x2600..0x27BF || cp in 0x2900..0x297F || cp in 0x2B00..0x2BFF -> true
        cp == 0x3030 || cp == 0x303D || cp == 0x3297 || cp == 0x3299 -> true
        cp in 0x1F000..0x1FAFF -> true
        else -> false
    }

    /** Unicode Default_Ignorable_Code_Point (DerivedCoreProperties). */
    private fun isDefaultIgnorable(cp: Int): Boolean = when (cp) {
        0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFEFF, 0xFFA0 -> true
        in 0x180B..0x180F, in 0x200B..0x200F, in 0x202A..0x202E, in 0x2060..0x206F,
        in 0xFE00..0xFE0F, in 0xFFF0..0xFFF8, in 0x1BCA0..0x1BCA3, in 0x1D173..0x1D17A,
        in 0xE0000..0xE0FFF -> true
        else -> false
    }
}

/**
 * [PAR-261116-02] SOUL.md opened as raw text (the memory sheet, Settings >
 * Memory). Port of iOS 307354e74.
 *
 * The editor does not show the user's profile lines - twelve lines of dates
 * and an encoded name are not the persona, and a line deleted or mangled by
 * hand would be a field lost or a time gone wrong. They are taken out for the
 * editor ([hidden]) and put back, as they are on disk at that moment, when
 * the text is saved ([restored]). A profile changed elsewhere while the
 * editor was open is therefore kept.
 */
object SoulRawEdit {
    private fun keyOf(line: String): String? {
        val colon = line.indexOf(':')
        if (colon <= 0) return null
        return line.substring(0, colon).trim().lowercase()
    }

    /** Index of the opening and the closing `---`, or null without a frontmatter block. */
    private fun fence(lines: List<String>): Pair<Int, Int>? {
        val open = lines.indexOfFirst { it.isNotBlank() }
        if (open < 0 || lines[open].trim() != "---") return null
        val close = (open + 1 until lines.size).firstOrNull { lines[it].trim() == "---" } ?: return null
        return open to close
    }

    private fun isProfileLine(line: String) = keyOf(line.trim()) in SoulUserProfile.FRONTMATTER_KEYS

    /** [text] without the profile's lines. Unchanged when it has none. */
    fun hidden(text: String): String {
        val lines = text.split("\n")
        val (open, close) = fence(lines) ?: return text
        val kept = lines.filterIndexed { i, line -> !(i in (open + 1) until close && isProfileLine(line)) }
        return if (kept.size == lines.size) text else kept.joinToString("\n")
    }

    /** The profile's lines of [text], as written. */
    internal fun profileLines(text: String): List<String> {
        val lines = text.split("\n")
        val (open, close) = fence(lines) ?: return emptyList()
        return lines.subList(open + 1, close).filter(::isProfileLine)
    }

    /**
     * [edited] as it is saved: with the profile lines [onDisk] holds now, at
     * the end of the frontmatter. Lines the user typed for the same keys are
     * dropped in favour of the stored ones - the profile is changed in
     * Settings > Soul or through minis-config, where each change gets its
     * time. A text without frontmatter gets a block for them, so the profile
     * survives a body-only edit.
     */
    fun restored(edited: String, onDisk: String): String {
        val keep = profileLines(onDisk)
        val clean = hidden(edited)
        if (keep.isEmpty()) return clean
        val lines = clean.split("\n").toMutableList()
        val fence = fence(lines)
        if (fence == null) return "---\n" + keep.joinToString("\n") + "\n---\n\n" + clean.trimStart('\n', '\r')
        lines.addAll(fence.second, keep)
        return lines.joinToString("\n")
    }
}
