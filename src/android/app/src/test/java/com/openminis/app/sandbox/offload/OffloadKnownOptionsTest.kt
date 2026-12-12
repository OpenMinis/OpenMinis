package com.openminis.app.sandbox.offload

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261101-11] An offload rejects an option it does not read. */
class OffloadKnownOptionsTest {

    private val known = OffloadKnownOptions.Known(values = setOf("lat", "text", "n"), flags = setOf("all"))

    private fun unknown(vararg args: String) = OffloadKnownOptions.firstUnknown(args.toList(), known)

    @Test fun readOptionsPass() {
        assertNull(unknown("list", "--lat", "1", "--all", "--text=x", "-n", "3"))
    }

    @Test fun outputFlagsAndHelpAlwaysPass() {
        assertNull(unknown("--compact", "-q", "--quiet", "--json", "--help", "-h"))
    }

    @Test fun anUnknownOptionIsReported() {
        assertEquals("--latt", unknown("list", "--latt", "1"))
        assertEquals("-x", unknown("-x"))
    }

    @Test fun anUnknownKeyEqualsValueNamesOnlyTheKey() {
        assertEquals("--foo", unknown("--foo=bar"))
    }

    @Test fun aValueIsSkippedWhateverItLooksLike() {
        assertNull(unknown("--text", "--hello", "--lat", "-33.8"))
        assertEquals("--foo", unknown("--text", "--hello", "--foo"))
    }

    @Test fun aKeyEqualsValueDoesNotConsumeTheNextToken() {
        assertEquals("--foo", unknown("--text=a", "--foo"))
    }

    @Test fun argumentsThatOnlyLookLikeOptionsPass() {
        assertNull(unknown("-", "-5", "-.5", "-1.25", "--- a b", "-a b"))
    }

    @Test fun everythingAfterDoubleDashIsPositional() {
        assertNull(unknown("--", "--foo"))
    }

    @Test fun passThroughToolsAndUnknownCommandsAreNotChecked() {
        assertNull(OffloadKnownOptions.rejection("android-shizuku-cli", listOf("--anything")))
        assertNull(OffloadKnownOptions.rejection("minis-debug", listOf("--anything")))
        assertNull(OffloadKnownOptions.rejection("no-such-tool", listOf("--anything")))
    }

    @Test fun rejectionIsAnInvalidArgsErrorThatListsWhatIsAccepted() {
        val result = OffloadKnownOptions.rejection("android-weather", listOf("--latitude", "1"))
        assertNotNull(result)
        assertEquals(2, result!!.exitCode)
        assertTrue(result.output.contains("invalid_args"))
        assertTrue(result.output.contains("unknown option: --latitude"))
        assertTrue(result.output.contains("--lat"))
    }

    @Test fun aToolWithoutOptionsSaysSo() {
        val result = OffloadKnownOptions.rejection("android-device", listOf("--foo"))
        assertTrue(result!!.output.contains("android-device takes no options"))
    }

    @Test fun negativeNumberIsAValueForTheParser() {
        val args = OffloadArgs(listOf("--lat", "-33.8", "--lng", "151.2", "--full", "--x"))
        assertEquals(-33.8, args.getDouble("lat")!!, 0.0)
        assertFalse(args.hasFlag("lat"))
        assertTrue(args.hasFlag("full"))
    }

    @Test fun tableCoversEveryOptionTheHandlersRead() {
        val handlers = mapOf(
            "android-alarm" to "Alarm", "android-calendar" to "Calendar", "android-clipboard" to "Clipboard",
            "android-contacts" to "Contacts", "android-device" to "Device", "android-location" to "Location",
            "android-notification" to "Notification", "android-open" to "Open", "android-photos" to "Photos",
            "android-player" to "Player", "android-speak" to "Speak", "android-speech" to "Speech",
            "android-weather" to "Weather", "android-a11y-cli" to "Accessibility", "minis-model-use" to "ModelUse",
            "minis-browser-use" to "BrowserUse", "minis-config" to "Config", "minis-sessions-cli" to "Sessions",
            "minis-scheduled" to "ScheduledTask", "trash" to "Trash",
        )
        assertEquals(handlers.keys, OffloadKnownOptions.TABLE.keys)
        val read = Regex("""\bargs\.(?:get|getInt|getLong|getDouble|getBool|hasFlag)\(((?:\s*"[\w-]+"\s*,?)+)\s*\)""")
        val name = Regex(""""([\w-]+)"""")
        val always = setOf("h", "help", "json", "compact", "quiet", "q")
        for ((command, handler) in handlers) {
            val source = File("src/main/java/com/openminis/app/sandbox/offload/${handler}OffloadHandler.kt").readText()
            val known = OffloadKnownOptions.TABLE.getValue(command)
            val options = read.findAll(source).flatMap { name.findAll(it.groupValues[1]) }.map { it.groupValues[1] }
            val missing = options.toSet() - known.values - known.flags - always
            assertEquals("$command reads options the table does not list", emptySet<String>(), missing)
        }
    }
}
