package com.openminis.app.sandbox.offload

/**
 * [FIX-261111-01] How `android-shizuku-cli exec` turns its argv into the one
 * string it runs with `sh -c` (ref OpenMinis/OpenMinis#515).
 *
 * The handler used to join the raw argv with spaces, which broke two ways:
 *   - its own options went into the command: `exec --timeout-ms 5000 dumpsys
 *     battery` ran `sh -c "--timeout-ms 5000 dumpsys battery"`;
 *   - the guest shell had already split the words, so a quoted argument lost
 *     its quotes: `exec sh -c "a b"` arrived as [sh, -c, "a b"] and ran
 *     `sh -c a b` (command `a`, `$0` = b).
 *
 * Rules:
 *   - Our options are read only in LEADING position, before the command:
 *     `--timeout-ms N`, `--timeout-ms=N`, `--compact`, `-q`, `--quiet`. A
 *     `--` ends them explicitly. The first other token starts the command, so
 *     the command's own `-q` (`grep -q`) is never taken. Options after the
 *     command are left in it, as before.
 *   - One command token is run verbatim (`exec "logcat -d | grep X"`).
 *   - Several tokens are joined with spaces; a token is single-quoted only
 *     when it holds whitespace or a quote, which the old join could never run
 *     as written. Tokens such as `|`, `>` or `$VAR` stay bare, so the
 *     documented "metacharacters work" semantics (`exec ls "|" wc`) hold.
 */
internal object ExecArgv {

    /** Leading output options of `exec`. They shape the reply through
     *  OffloadArgs/OffloadOutput as before; here they are only kept out of
     *  the command. */
    private val FLAGS = setOf("--compact", "-q", "--quiet")
    private const val TIMEOUT = "--timeout-ms"

    /**
     * [command] is null when nothing is left after the options. [error] is set
     * when an option is malformed; the command is not run then.
     */
    data class Parsed(
        val command: String?,
        val timeoutMs: Long?,
        val error: String? = null,
    )

    fun parse(rest: List<String>): Parsed {
        var i = 0
        var timeout: Long? = null
        while (i < rest.size) {
            val token = rest[i]
            when {
                token == "--" -> { i++; break }
                token in FLAGS -> i++
                token == TIMEOUT -> {
                    val value = rest.getOrNull(i + 1)
                        ?: return Parsed(null, null, "$TIMEOUT needs a value in milliseconds")
                    timeout = value.toLongOrNull()
                        ?: return Parsed(null, null, "$TIMEOUT takes milliseconds, not '$value'")
                    i += 2
                }
                token.startsWith("$TIMEOUT=") -> {
                    val value = token.substringAfter('=')
                    timeout = value.toLongOrNull()
                        ?: return Parsed(null, null, "$TIMEOUT takes milliseconds, not '$value'")
                    i++
                }
                else -> break
            }
        }
        val words = rest.drop(i)
        return Parsed(join(words), timeout)
    }

    /** The `sh -c` string for [words], or null when there are none. */
    fun join(words: List<String>): String? = when (words.size) {
        0 -> null
        1 -> words[0]
        else -> words.joinToString(" ") { if (needsQuoting(it)) quote(it) else it }
    }

    private fun needsQuoting(word: String): Boolean =
        word.any { it.isWhitespace() || it == '\'' || it == '"' }

    /** POSIX single quoting: `it's` -> `'it'\''s'`. */
    fun quote(word: String): String = "'" + word.replace("'", "'\\''") + "'"
}
