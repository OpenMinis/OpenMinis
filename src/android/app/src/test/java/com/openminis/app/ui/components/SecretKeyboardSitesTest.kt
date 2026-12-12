package com.openminis.app.ui.components

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261101-12] Every masked field also tells the keyboard it holds a
 * secret. Masking alone leaves the text to the keyboard's learning and
 * suggestions, and that is invisible when reading the screen.
 */
class SecretKeyboardSitesTest {

    @Test fun everyMaskedFieldUsesAPasswordKeyboard() {
        val root = File("src/main/java/com/openminis/app/ui")
        val masked = root.walkTopDown().filter { it.extension == "kt" }
            .filter { it.readText().contains("PasswordVisualTransformation()") }.toList()
        assertTrue(masked.size >= 8)
        for (file in masked) {
            val source = file.readText()
            var from = source.indexOf("PasswordVisualTransformation()")
            while (from >= 0) {
                val nearby = source.substring((from - 500).coerceAtLeast(0), (from + 200).coerceAtMost(source.length))
                assertTrue(
                    "${file.name} masks a field without a password keyboard",
                    nearby.contains("SecretKeyboardOptions") || nearby.contains("KeyboardType.Password"),
                )
                from = source.indexOf("PasswordVisualTransformation()", from + 1)
            }
        }
    }
}
