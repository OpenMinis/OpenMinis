package com.openminis.app.accessibility

import android.Manifest

/**
 * What `android-shizuku-cli` may not do for an Agent, while everything else it
 * does stays available.
 *
 * Whether Minis can control the screen is the user's call. An Agent that could
 * write these settings, or grant Minis the permission behind the "Keep
 * accessibility online" switch, would be enabling its own screen control, and a
 * prompt injection could make it do that. Reading stays allowed: it changes
 * nothing and `service status` already reports the same facts.
 *
 * The check on `exec` covers the direct forms only. `exec` is an arbitrary shell
 * as the `shell` user, so a command built to hide these words gets through; what
 * contains that is the user's own permission on android-shizuku-cli as a whole.
 */
internal object ProtectedAccessibilitySettings {

    const val MESSAGE =
        "Accessibility settings can't be changed by this command. " +
            "The user controls them under Settings → Accessibility."

    private val KEYS = setOf("enabled_accessibility_services", "accessibility_enabled")
    private val WRITE_VERBS = setOf("put", "delete", "reset", "insert", "update")
    private val PERMISSION = Manifest.permission.WRITE_SECURE_SETTINGS.lowercase()

    fun isProtectedKey(namespace: String?, key: String?): Boolean =
        namespace == "secure" && key?.trim()?.lowercase() in KEYS

    fun isProtectedGrant(pkg: String?, permission: String?, ownPackage: String): Boolean =
        pkg == ownPackage && permission?.trim()?.lowercase() == PERMISSION

    /** A shell line that writes a protected key, or grants Minis the permission. */
    fun isProtectedCommand(command: String, ownPackage: String): Boolean {
        // Quotes and backslashes change nothing for the shell but split the words.
        val plain = command.lowercase().filterNot { it == '\'' || it == '"' || it == '\\' }
        val words = plain.split(Regex("[^a-z0-9_.]+")).toSet()
        val grantsPermission = "grant" in words && PERMISSION in words &&
            ownPackage.lowercase() in words
        return grantsPermission || (words.any { it in KEYS } && words.any { it in WRITE_VERBS })
    }
}
