package com.openminis.app.ext

/**
 * [FEAT-261115-03] Where app events go. This repository has no receiver: the
 * default is [NoopAppEventSink], and a build that wants the events replaces
 * [current] from its own start-up code.
 *
 * Contract for an implementation: return at once (hand any work to a thread
 * of its own), never block the caller, which can be the main thread. Callers
 * go through [AppEvents], which also swallows anything an implementation
 * throws, so a faulty sink cannot change what the app does.
 */
interface AppEventSink {
    /** The app came to the foreground (process lifecycle ON_START). */
    fun onForeground()

    /** The app went to the background (process lifecycle ON_STOP). */
    fun onBackground()

    /** A feature was used. [name] is one of the constants in [AppFeature], nothing else. */
    fun onFeatureUsed(name: String)

    companion object {
        /** The receiver in use. Volatile: written once at start-up, read from any thread. */
        @Volatile
        var current: AppEventSink = NoopAppEventSink
    }
}

/** The default: does nothing. */
object NoopAppEventSink : AppEventSink {
    override fun onForeground() = Unit
    override fun onBackground() = Unit
    override fun onFeatureUsed(name: String) = Unit
}

/**
 * The feature names [AppEventSink.onFeatureUsed] receives. Public names of
 * existing features; nothing about how or on what a feature was used is ever
 * passed with them.
 */
object AppFeature {
    const val SHELL = "shell"
    const val BROWSER = "browser"
    const val SKILL = "skill"
    const val MCP = "mcp"
    const val VOICE = "voice"

    val ALL: List<String> = listOf(SHELL, BROWSER, SKILL, MCP, VOICE)

    /** The CLI an agent runs to call an MCP server's tool from the shell. */
    private const val MCP_CLI = "minis-mcp-cli"

    /**
     * True when a shell command invokes the MCP CLI: its first word is the
     * CLI. On Android an MCP tool runs through this CLI inside the shell, so
     * the shell tool is where the app sees MCP being used.
     */
    fun isMcpCommand(command: String): Boolean =
        command.trimStart().substringBefore(' ').substringBefore('\n').substringBefore('\t') == MCP_CLI
}

/** How app code reports events: never throws, costs one volatile read and a call. */
object AppEvents {
    fun foreground() = deliver { it.onForeground() }

    fun background() = deliver { it.onBackground() }

    fun featureUsed(name: String) = deliver { it.onFeatureUsed(name) }

    private inline fun deliver(block: (AppEventSink) -> Unit) {
        try {
            block(AppEventSink.current)
        } catch (_: Throwable) {
            // A receiver's failure is its own; the app carries on unchanged.
        }
    }
}
