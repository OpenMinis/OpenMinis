package com.openminis.app.sandbox.offload

import com.openminis.app.sandbox.NativeOffloadResult
import org.json.JSONObject

/**
 * [PAR-261101-11] Every native offload rejects an option it does not read,
 * instead of running without it. A typo, or an option borrowed from another
 * tool, used to be dropped without a word and the command ran as if it had
 * never been given.
 *
 * The check runs once, in NativeOffloadServer, before the handler. The table
 * lists what each handler reads, and OffloadKnownOptionsTest pins it to the
 * handler sources. Options a handler only documents stay accepted.
 *
 * Not listed, on purpose: android-shizuku-cli and minis-debug pass their
 * arguments on to another command that parses them itself.
 */
internal object OffloadKnownOptions {

    /** [values] take the next token, whatever it looks like. */
    data class Known(val values: Set<String>, val flags: Set<String>)

    /** Accepted by every tool: help, and the output flags of [OffloadOutput]. */
    private val ALWAYS = setOf("h", "help", "json") + OffloadOutput.OUTPUT_FLAGS

    /** `-`, numbers and anything with whitespace in it are arguments. */
    private fun isOption(token: String): Boolean =
        token.length > 1 && token[0] == '-' && !OffloadArgs.isNegativeNumber(token) && token.none { it.isWhitespace() }

    /** The first option in [args] (argv without the program name) [known] does not read. */
    internal fun firstUnknown(args: List<String>, known: Known): String? {
        var i = 0
        while (i < args.size) {
            val token = args[i++]
            if (token == "--") return null
            if (!isOption(token)) continue
            val name = token.trimStart('-')
            val key = name.substringBefore('=')
            if (key in ALWAYS || key in known.flags) continue
            if (key !in known.values) return token.substringBefore('=')
            if ('=' !in name) i++
        }
        return null
    }

    /** The error to answer with instead of running [command], or null to run it. */
    fun rejection(command: String, args: List<String>): NativeOffloadResult? {
        val known = TABLE[command] ?: return null
        val unknown = firstUnknown(args, known) ?: return null
        val accepted = (known.values + known.flags).sorted().joinToString(", ") { "--$it" }
        val hint = if (accepted.isEmpty()) "$command takes no options" else "$command accepts $accepted"
        val body = JSONObject()
            .put("error", "invalid_args")
            .put("message", "unknown option: $unknown. $hint")
            .toString()
        return NativeOffloadResult(2, OffloadOutput.formatBody(body, OffloadArgs(args)) + "\n")
    }

    internal val TABLE: Map<String, Known> = mapOf(
        "android-alarm" to Known(
            values = setOf(
                "duration", "label", "repeat", "time",
            ),
            flags = setOf(
                "all", "id",
            ),
        ),
        "android-calendar" to Known(
            values = setOf(
                "alarm", "calendar", "calendar-id", "days", "description", "end", "id", "limit",
                "location", "max", "notes", "offset", "start", "title",
            ),
            flags = setOf(
                "all-day", "not-all-day", "today",
            ),
        ),
        "android-clipboard" to Known(
            values = setOf(
                "label", "text",
            ),
            flags = emptySet(),
        ),
        "android-contacts" to Known(
            values = setOf(
                "limit", "max", "n", "offset",
            ),
            flags = emptySet(),
        ),
        "android-device" to Known(
            values = emptySet(),
            flags = emptySet(),
        ),
        "android-location" to Known(
            values = setOf(
                "address", "lat", "lng", "lon", "timeout",
            ),
            flags = emptySet(),
        ),
        "android-notification" to Known(
            values = setOf(
                "after", "at", "body", "id", "limit", "max", "offset", "title",
            ),
            flags = setOf(
                "all",
            ),
        ),
        "android-open" to Known(
            values = emptySet(),
            flags = emptySet(),
        ),
        "android-photos" to Known(
            values = setOf(
                "album-name", "days", "end", "id", "ids", "lat", "limit", "lng", "lon", "max",
                "name", "offset", "path", "query", "radius", "size", "start", "type",
            ),
            flags = setOf(
                "confirm",
            ),
        ),
        "android-player" to Known(
            values = emptySet(),
            // [FEAT-261111-08] play ... --float: a chat floating window.
            flags = setOf("float"),
        ),
        "android-speak" to Known(
            values = setOf(
                "language", "pitch", "rate", "text", "voice", "volume",
            ),
            flags = setOf(
                "status", "stop",
            ),
        ),
        "android-speech" to Known(
            values = setOf(
                "duration", "engine", "language", "max", "source", "timeout",
            ),
            flags = setOf(
                "on-device", "probe",
            ),
        ),
        "android-weather" to Known(
            values = setOf(
                "days", "hours", "lat", "lng", "lon",
            ),
            flags = emptySet(),
        ),
        "android-a11y-cli" to Known(
            values = setOf(
                "activity", "button", "class", "container", "depth", "desc", "desc-contains",
                "direction", "display", "distance", "duration", "end-hold-ms", "format", "hold-ms", "id", "index",
                "interval", "limit", "max-items", "max-scrolls", "node", "package", "scale",
                "separator", "text", "text-contains", "timeout", "times", "type", "visible-only",
            ),
            flags = setOf(
                "ancestors", "annotate", "append", "auto-confirm", "auto-dismiss", "auto-scroll",
                "b", "checked", "children", "clear", "clickable", "confirm", "contains", "deny",
                "double", "editable", "enabled", "inline", "long", "scrollable", "version",
            ),
        ),
        "minis-model-use" to Known(
            values = setOf(
                // [FIX-261105-16] prompt: a one-turn input without --input;
                // codex-image-route: DEV_TOOLS-only endpoint switch.
                "codex-image-route", "input", "max-tokens", "modality", "model", "output",
                "prompt", "provider", "system", "system-file", "temperature",
            ),
            flags = emptySet(),
        ),
        "minis-browser-use" to Known(
            values = setOf(
                "amount", "cookies", "cookies-file", "cookies_file", "coordinate-x",
                "coordinate-y", "coordinate_x", "coordinate_y", "direction", "height",
                "item-selector", "item_selector", "json", "keywords", "max-depth", "max_depth",
                "script", "scroll-count", "scroll_count", "selector", "tab-id", "tab_id", "text",
                "timeout", "ua", "url", "user-agent", "user_agent", "width", "x", "y",
            ),
            flags = setOf(
                "file", "fuzzy", "reset", "with-base64", "with_base64",
            ),
        ),
        "minis-config" to Known(
            values = setOf(
                "actor", "batch", "caption", "f", "file", "filter", "limit", "p", "page",
                "page-size", "s", "scope", "session",
            ),
            flags = emptySet(),
        ),
        "trash" to Known(
            values = setOf(
                "batch", "entry",
            ),
            flags = setOf(
                "to-shared",
            ),
        ),
        "minis-sessions-cli" to Known(
            values = setOf(
                "end", "group", "icon", "id", "ids", "keywords", "limit", "m", "message", "model", "offset",
                "prompt", "session", "start", "title",
            ),
            flags = setOf(
                "force", "full", "icon-auto", "recursive", "title-auto", "tools",
            ),
        ),
        "minis-scheduled" to Known(
            values = setOf(
                "after", "command", "command-timeout", "count", "days", "end", "id", "interval",
                "l", "label", "m", "message", "model", "of", "p", "prompt", "prompt-file", "r", "repeat", "s",
                "session", "shell", "shell-timeout", "start", "t", "target", "thinking", "time",
                "tool", "tool-args", "trigger",
            ),
            flags = setOf(
                "disabled",
            ),
        ),
    )
}
