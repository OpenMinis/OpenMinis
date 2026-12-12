package com.openminis.app.crash

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Time stamps for crash and exit files (GH #426). Reports read side by side
 * used to mix UTC and local time with no offset anywhere, so a timeline built
 * from them was wrong by hours. Every crash file now says its offset.
 *
 * - [file]: local time plus its UTC offset, `2026-10-28_17-02-22+0800`. The
 *   part before the offset is the old `yyyy-MM-dd_HH-mm-ss`, so names still
 *   sort newest-first by name, as the log list expects.
 * - [iso]: ISO-8601 with offset, `2026-10-28T17:02:22+08:00`, for the
 *   `Time:` lines.
 *
 * The native handler (crash_handler.cpp) writes the same two forms.
 */
object CrashStamp {
    fun file(epochMs: Long): String = SimpleDateFormat("yyyy-MM-dd_HH-mm-ssZ", Locale.US).format(Date(epochMs))

    fun iso(epochMs: Long): String = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXXX", Locale.US).format(Date(epochMs))

    /** The `Time:` value: ISO-8601 with offset, then the epoch in seconds. */
    fun timeLine(epochMs: Long): String = "${iso(epochMs)} (epoch ${epochMs / 1000})"
}
