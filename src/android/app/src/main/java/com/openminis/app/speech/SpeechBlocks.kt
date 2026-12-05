package com.openminis.app.speech

/**
 * [T-android-tts-paragraph-pipeline] The blocks of a reply that are never part
 * of what is spoken, and how to recognise one wherever it starts.
 *
 * A reply is not only prose. Models leak their reasoning (`<think>…</think>`),
 * serialise tool calls as text (`<tool_call>…</tool_call>`,
 * `<invoke>…</invoke>`), and the app's own envelopes (`<system-reminder>`)
 * turn up where a listener should not hear them. Operit's `TtsCleaner`
 * resolves the reply BODY first and only then cleans it, because the order is
 * what makes it correct: a tag-stripping pass run first would leave the
 * thought's inner text standing as ordinary prose and the whole chain of
 * thought would be read aloud.
 *
 * Two callers need this, so it lives in one place rather than being derived
 * twice (the way [SpeechSentenceSplitter] was, before its two copies drifted):
 *
 *  - [VoiceTextSanitizer] removes each block, content included.
 *  - [SpeechParagraphSplitter] must never cut a unit out of the MIDDLE of one.
 *    While streaming, an opener whose closer has not arrived yet holds the
 *    buffer (the text after it cannot be told apart from the block's content
 *    until the block closes); once closed, the whole block is stepped over.
 *
 * Pure, so it is unit-testable without a device.
 */
internal object SpeechBlocks {

    /** [blockEnd] result for a block whose closer has not arrived yet. */
    const val UNCLOSED = -2

    private const val FENCE = "```"
    private const val COMMENT_OPEN = "<!--"
    private const val COMMENT_CLOSE = "-->"
    private const val MATH = "$$"

    /**
     * Tag names whose CONTENT is not part of the reply. Reasoning, tool calls
     * and their results, the wire forms models use when they write a call as
     * text, and the app's own envelopes. Anything else (`<details>`, `<br>`,
     * a comparison such as `a<b`) is left alone here: the sanitizer strips a
     * real HTML tag and keeps its text, and `a<b` is prose.
     */
    private val NON_BODY_TAGS = setOf(
        // reasoning
        "think", "thinking", "thought", "reasoning",
        // tool calls written as text (Qwen, Hermes, GLM, the Anthropic XML form)
        "tool_call", "tool_calls", "toolcall", "tool_use", "tool_result", "tool_results",
        "function_call", "function_calls", "functioncall", "function", "functions", "invoke",
        "parameter", "parameters", "param", "params", "argument", "arguments", "arg", "args",
        "tool", "tools",
        "antml:invoke", "antml:parameter", "antml:thinking",
        // app / system envelopes
        "system-reminder", "system_reminder", "system", "user-attached-files",
        "scheduled_task", "agent_callback", "status", "meta", "search", "memory",
        "attachment", "attachments", "reply_to",
    )

    /** A parsed `<tag …>`, `</tag>` or `<tag … />`. */
    internal class Tag(val name: String, val closing: Boolean, val selfClosing: Boolean, val end: Int)

    /**
     * Parse the tag starting at [start] (which must be `<`). Null when the
     * characters do not form a tag — a comparison, a stray `<`, or one that is
     * still streaming and has no `>` yet.
     */
    internal fun parseTag(text: CharSequence, start: Int): Tag? {
        var i = start + 1
        var closing = false
        if (i < text.length && text[i] == '/') {
            closing = true
            i++
        }
        if (i >= text.length || !text[i].isAsciiLetter()) return null
        val nameStart = i
        while (i < text.length && (text[i].isLetterOrDigit() || text[i] == '_' || text[i] == '-' ||
                text[i] == ':' || text[i] == '.')
        ) i++
        val name = text.subSequence(nameStart, i).toString()
        var selfClosing = false
        if (i < text.length && text[i] == '/') {
            selfClosing = true
            i++
        }
        if (i >= text.length) return null
        if (text[i] == '>') return Tag(name, closing, selfClosing, i + 1)
        // Attributes follow. They run to the next `>` outside quotes, and may
        // not contain another `<` — that is prose, not a tag.
        if (closing || selfClosing || !text[i].isWhitespace()) return null
        var quote = ' '
        while (i < text.length) {
            val c = text[i]
            if (quote != ' ') {
                if (c == quote) quote = ' '
            } else when (c) {
                '"', '\'' -> quote = c
                '<' -> return null
                '>' -> return Tag(name, false, false, i + 1)
            }
            i++
        }
        return null
    }

    /**
     * End (exclusive) of the non-body block starting at [start]: a fenced code
     * block, an HTML comment, display math (`$$…$$`), or a tag from
     * [NON_BODY_TAGS] together with its content.
     *
     * Returns [UNCLOSED] when the block opens but its closer is not in [text],
     * and -1 when [start] does not open one.
     */
    fun blockEnd(text: CharSequence, start: Int): Int {
        if (start < 0 || start >= text.length) return -1
        return when (text[start]) {
            '`' -> if (isFence(text, start)) closeAt(text, start + FENCE.length, FENCE) else -1
            '$' -> if (start + 1 < text.length && text[start + 1] == '$') {
                closeAt(text, start + MATH.length, MATH)
            } else -1
            '<' -> when {
                startsWith(text, start, COMMENT_OPEN) ->
                    closeAt(text, start + COMMENT_OPEN.length, COMMENT_CLOSE)
                else -> tagBlockEnd(text, start)
            }
            else -> -1
        }
    }

    private fun closeAt(text: CharSequence, from: Int, closer: String): Int {
        var i = from
        while (i + closer.length <= text.length) {
            if (startsWith(text, i, closer)) return i + closer.length
            i++
        }
        return UNCLOSED
    }

    /** The tag at [start] is a non-body one: its end, [UNCLOSED], or -1. */
    private fun tagBlockEnd(text: CharSequence, start: Int): Int {
        val tag = parseTag(text, start) ?: return -1
        if (tag.name.lowercase() !in NON_BODY_TAGS) return -1
        // A closer on its own, or a self-closing tag, has no content to drop.
        if (tag.closing || tag.selfClosing) return tag.end
        return findClosingTag(text, tag.end, tag.name)?.let { it + 1 } ?: UNCLOSED
    }

    /** Index of the `>` of `</name …>`, matched without regard to case. */
    private fun findClosingTag(text: CharSequence, from: Int, name: String): Int? {
        var i = from
        while (i < text.length) {
            if (text[i] == '<' && i + 1 < text.length && text[i + 1] == '/' &&
                startsWithIgnoreCase(text, i + 2, name)
            ) {
                var j = i + 2 + name.length
                while (j < text.length && text[j].isWhitespace()) j++
                if (j < text.length && text[j] == '>') return j
            }
            i++
        }
        return null
    }

    /**
     * End (exclusive) of the inline code span whose opening backtick run starts
     * at [start]. A span is closed by the next run of exactly the same length
     * on the same line, and is never cut: its content is spoken verbatim, so a
     * sentence end or a `<think>` inside it belongs to the code, not to the
     * prose.
     *
     * Returns [UNCLOSED] when the matching run is not there, and -1 when
     * [start] is not a backtick or opens a fenced block.
     */
    fun inlineCodeEnd(text: CharSequence, start: Int): Int {
        if (start < 0 || start >= text.length || text[start] != '`' || isFence(text, start)) return -1
        var runEnd = start
        while (runEnd < text.length && text[runEnd] == '`') runEnd++
        val run = runEnd - start
        var i = runEnd
        while (i < text.length && text[i] != '\n') {
            if (text[i] == '`') {
                var j = i
                while (j < text.length && text[j] == '`') j++
                if (j - i == run) return j
                i = j
            } else {
                i++
            }
        }
        return UNCLOSED
    }

    /**
     * True when the block at [start] sits MID-LINE, i.e. words precede it on
     * its own line ([lineStart]). Only a tag can: fences, comments and math
     * always own what follows them.
     *
     * This decides what an opener that never closes means. `<think>` opening a
     * line (or a whole unit) is reasoning that was cut short — what follows is
     * not prose. `<think>` after words on a line is a reply EXPLAINING the tag
     * ("wrap the result in <think> tags"), and the rest of that sentence must
     * survive — the same distinction `ThinkPrefixStreamParser` draws for the
     * display path.
     */
    fun startsInline(text: CharSequence, start: Int, lineStart: Int): Boolean {
        if (text[start] != '<' || startsWith(text, start, COMMENT_OPEN)) return false
        return !isBlank(text, lineStart, start)
    }

    /** Start of the line [at] is on. */
    fun lineStartOf(text: CharSequence, at: Int): Int {
        var i = at - 1
        while (i >= 0 && text[i] != '\n') i--
        return i + 1
    }

    /** True when [from, until) holds whitespace only. */
    fun isBlank(text: CharSequence, from: Int, until: Int): Boolean {
        for (i in from until until) if (!text[i].isWhitespace()) return false
        return true
    }

    private fun isFence(text: CharSequence, idx: Int): Boolean =
        idx + 2 < text.length && text[idx] == '`' && text[idx + 1] == '`' && text[idx + 2] == '`'

    private fun startsWith(text: CharSequence, at: Int, literal: String): Boolean {
        if (at + literal.length > text.length) return false
        for (k in literal.indices) if (text[at + k] != literal[k]) return false
        return true
    }

    private fun startsWithIgnoreCase(text: CharSequence, at: Int, literal: String): Boolean {
        if (at + literal.length > text.length) return false
        for (k in literal.indices) {
            if (text[at + k].lowercaseChar() != literal[k].lowercaseChar()) return false
        }
        return true
    }

    private fun Char.isAsciiLetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'
}
