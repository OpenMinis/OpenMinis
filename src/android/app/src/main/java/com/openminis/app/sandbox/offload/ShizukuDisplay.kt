package com.openminis.app.sandbox.offload

import org.json.JSONArray
import org.json.JSONObject

/**
 * [FEAT-261111-03] `android-shizuku-cli --display <id>` and the logical ids
 * in `display list` (ref OpenMinis/OpenMinis#515). Pure, so the argv and the
 * dumpsys parsing are unit-tested without a device.
 *
 * Without `--display` every argv built here is exactly the one the handler
 * built before, and `display list` keeps every old field and value; the new
 * fields are only added.
 */
internal object ShizukuDisplay {

    /** `input -d <id>` exists from Android 10; below it `input` has no display option. */
    const val INPUT_DISPLAY_MIN_SDK = 29

    /** The parsed `--display` option. */
    sealed class Target {
        /** Not given: the legacy argv. */
        object None : Target()
        data class Id(val id: Int) : Target()
        /** Given but not a display id; the reply is INVALID_ARGS with [message]. */
        data class Invalid(val message: String) : Target()
    }

    fun target(args: OffloadArgs): Target {
        // `--display` with no value parses as a flag.
        if (args.hasFlag("display")) return Target.Invalid("--display needs a display id (see `display list`)")
        val raw = args.get("display") ?: return Target.None
        val id = raw.toIntOrNull()
        if (id == null || id < 0) return Target.Invalid("--display takes a display id (a number >= 0), not '$raw'")
        return Target.Id(id)
    }

    /**
     * `input [-d DISPLAY_ID] <command> [<arg>...]` (the syntax `input` prints
     * itself). [command] is e.g. `[tap, x, y]`.
     */
    fun inputArgv(command: List<String>, displayId: Int?): List<String> =
        if (displayId == null) listOf("input") + command
        else listOf("input", "-d", displayId.toString()) + command

    /** Prefix of `am start`; `--display` is an `am start` option since Android 8. */
    fun amStartPrefix(displayId: Int?): MutableList<String> =
        if (displayId == null) mutableListOf("am", "start", "-W")
        else mutableListOf("am", "start", "-W", "--display", displayId.toString())

    // ── display list ──────────────────────────────────────────────────────

    /**
     * The `display list` array. The first five fields are computed exactly
     * as before, from the same truncating block regex: it stops at the first
     * `}`, which on current Android is inside `supportedModes [...]`, so
     * density and refresh rate often read -1. That is kept as is: changing
     * it would change existing values.
     *
     * Added when they can be read, never invented:
     *   - `uniqueId` and `name` of the display device (`DisplayDeviceInfo{"<name>": uniqueId="<id>"`);
     *   - `displayId`, the LOGICAL id that `--display`, `input -d` and
     *     `am start --display` take, from the "Logical Displays" section,
     *     joined on uniqueId.
     */
    fun parseDisplayList(dumpsys: String): JSONArray {
        val logical = logicalIdsByUniqueId(dumpsys)
        val displays = JSONArray()
        for (block in BLOCK.findAll(dumpsys)) {
            val text = block.value
            val w = Regex("""(\d+) x (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            val h = Regex("""(\d+) x (\d+)""").find(text)?.groupValues?.get(2)?.toIntOrNull()
            val dpi = Regex("""density (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            val rate = Regex("""(\d+(?:\.\d+)?) fps""").find(text)?.groupValues?.get(1)?.toDoubleOrNull()
            val rotation = Regex("""rotation (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            val obj = JSONObject()
                .put("width", w ?: -1)
                .put("height", h ?: -1)
                .put("density", dpi ?: -1)
                .put("refreshRate", rate ?: -1.0)
                .put("rotation", rotation ?: 0)
            val uniqueId = DEVICE_UNIQUE_ID.find(text)?.groupValues?.get(1)
            val name = DEVICE_NAME.find(text)?.groupValues?.get(1)
            uniqueId?.let { u -> logical[u]?.let { obj.put("displayId", it) } }
            uniqueId?.let { obj.put("uniqueId", it) }
            name?.let { obj.put("name", it) }
            displays.put(obj)
        }
        return displays
    }

    /** The pre-existing device-block pattern, unchanged. */
    private val BLOCK = Regex("""DisplayDeviceInfo\{"[^"]*"[^}]*\}""")
    private val DEVICE_NAME = Regex("""^DisplayDeviceInfo\{"([^"]*)"""")
    private val DEVICE_UNIQUE_ID = Regex("""uniqueId="([^"]+)"""")

    /** `Display <n>:` header lines of the Logical Displays section. */
    private val LOGICAL_HEADER = Regex("""(?m)^\s*Display (\d+):\s*$""")
    private val LOGICAL_ID = Regex("""mDisplayId=(\d+)""")
    private val INFO_UNIQUE_ID = Regex("""mBaseDisplayInfo=DisplayInfo\{.*?uniqueId "([^"]+)"""")

    /** uniqueId -> logical display id, for each logical display whose base info names it. */
    internal fun logicalIdsByUniqueId(dumpsys: String): Map<String, Int> {
        val section = dumpsys.substringAfter("Logical Displays:", missingDelimiterValue = "")
        if (section.isEmpty()) return emptyMap()
        val headers = LOGICAL_HEADER.findAll(section).toList()
        val out = LinkedHashMap<String, Int>()
        for ((i, h) in headers.withIndex()) {
            val end = headers.getOrNull(i + 1)?.range?.first ?: section.length
            val body = section.substring(h.range.last + 1, end)
            val id = LOGICAL_ID.find(body)?.groupValues?.get(1)?.toIntOrNull()
                ?: h.groupValues[1].toIntOrNull() ?: continue
            val unique = INFO_UNIQUE_ID.find(body)?.groupValues?.get(1) ?: continue
            out.putIfAbsent(unique, id)
        }
        return out
    }
}
