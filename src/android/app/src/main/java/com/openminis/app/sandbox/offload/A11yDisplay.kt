package com.openminis.app.sandbox.offload

/**
 * [FEAT-261111-04] Which display an `android-a11y-cli` command acts on
 * (ref OpenMinis/OpenMinis#515). Pure, so the rules are unit-tested without
 * an AccessibilityService.
 *
 * Without `--display` nothing here is consulted and every command takes its
 * legacy code path. With it, the command acts on that display or fails with
 * an explicit error; it never silently falls back to the default display.
 */
internal object A11yDisplay {

    /** getWindowsOnAllDisplays, AccessibilityWindowInfo.getDisplayId and GestureDescription.Builder.setDisplayId. */
    const val MIN_SDK = 30

    /** How a subcommand treats `--display`. */
    enum class Support {
        /** Reads or acts on the chosen display. */
        TARGETS,
        /** Handles the option itself (`ui screenshot`, `ui displays`) or is not a known verb. */
        OWN,
        /** Cannot target a display: NOT_SUPPORTED. */
        REJECT,
    }

    fun support(sub: String, verb: String?): Support = when (sub) {
        "ui" -> when (verb) {
            "dump", "find", "info", "node" -> Support.TARGETS
            else -> Support.OWN
        }
        "tap", "scroll", "gesture", "wait", "dialog", "extract" -> Support.TARGETS
        "input" -> when (verb) {
            "text", "clear" -> Support.TARGETS
            // BACK / HOME / RECENTS / NOTIFICATIONS are global actions, which
            // the platform performs on the default display only.
            "key" -> Support.REJECT
            else -> Support.OWN
        }
        "event", "notify", "service" -> Support.REJECT
        else -> Support.OWN
    }

    /** The outcome of [select]. */
    sealed class Selection {
        /** No `--display`: the legacy path. */
        object Legacy : Selection()
        data class On(val displayId: Int) : Selection()
        data class Error(val code: String, val message: String) : Selection()
    }

    /**
     * @param raw the `--display` value, null when not given
     * @param missingValue `--display` was given without a value
     * @param knownIds the displays accessibility reports windows for; only
     *   read once the id and the API level are valid
     */
    fun select(
        raw: String?,
        missingValue: Boolean,
        sdk: Int,
        command: String,
        support: Support,
        knownIds: () -> Set<Int>,
    ): Selection {
        if (raw == null && !missingValue) return Selection.Legacy
        if (support == Support.OWN) return Selection.Legacy
        if (support == Support.REJECT) {
            return Selection.Error(
                "NOT_SUPPORTED",
                "`$command` cannot target a display" +
                    if (command.startsWith("input key")) " (global actions run on the default display only)" else "",
            )
        }
        val id = raw?.toIntOrNull()
        if (id == null || id < 0) {
            return Selection.Error(
                "INVALID_ARGS",
                if (missingValue) "--display needs a display id (see `ui displays`)"
                else "--display takes a display id (a number >= 0), not '$raw'",
            )
        }
        if (sdk < MIN_SDK) {
            return Selection.Error("NOT_SUPPORTED", "--display needs Android 11 (API $MIN_SDK); this device runs API $sdk.")
        }
        val known = knownIds()
        if (id !in known) {
            return Selection.Error(
                "DISPLAY_NOT_FOUND",
                "display $id has no windows visible to accessibility; known: " +
                    (known.sorted().joinToString(", ").ifEmpty { "none" }) +
                    ". Private or untrusted virtual displays are not reported. See `ui displays`.",
            )
        }
        return Selection.On(id)
    }

    /** One row of `ui displays`. Absent DisplayManager facts are left out. */
    data class Row(
        val displayId: Int,
        val windowCount: Int,
        val foregroundPackage: String?,
        val name: String?,
        val width: Int?,
        val height: Int?,
    )

    /** What accessibility reports for a display. */
    data class A11ySide(val windowCount: Int, val foregroundPackage: String?)

    /** What DisplayManager reports for a display. */
    data class DmSide(val displayId: Int, val name: String?, val width: Int?, val height: Int?)

    /**
     * Every display either side knows, by id. A display DisplayManager lists
     * but accessibility does not gets windowCount 0: it exists, but no
     * --display command can act on it.
     */
    fun mergeDisplays(a11y: Map<Int, A11ySide>, dm: List<DmSide>): List<Row> {
        val byId = dm.associateBy { it.displayId }
        return (a11y.keys + byId.keys).toSortedSet().map { id ->
            val a = a11y[id]
            val d = byId[id]
            Row(id, a?.windowCount ?: 0, a?.foregroundPackage, d?.name, d?.width, d?.height)
        }
    }
}
