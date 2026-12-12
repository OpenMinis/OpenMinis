package com.openminis.app.stats

/**
 * [FEAT-261115-06] The build-time configuration of usage statistics: the
 * endpoint and this version's signing key, injected by the official build
 * (MINIS_STATS_ENDPOINT / MINIS_STATS_VERSION_KEY, see app/build.gradle.kts).
 *
 * Both are empty in this repository and in any build that does not inject
 * them. Then [configured] is false and the statistics client does nothing:
 * no install id, no file, no Settings section, no notice, no request.
 */
internal class StatsSettings(endpoint: String, versionKeyHex: String) {
    val endpoint: String = endpoint.trim().trimEnd('/')
    val versionKey: ByteArray? = versionKeyHex.trim().takeIf { it.isNotEmpty() }?.let { StatsCrypto.unhex(it) }

    val configured: Boolean
        get() = endpoint.startsWith("https://") && versionKey != null

    companion object {
        /** [FEAT-261115-11] The privacy policy link for "Learn more", or null (not injected / not https). */
        val privacyUrl: String?
            get() = com.openminis.app.BuildConfig.STATS_PRIVACY_URL.trim().takeIf { it.startsWith("https://") }

        fun fromBuild() = StatsSettings(
            com.openminis.app.BuildConfig.STATS_ENDPOINT,
            com.openminis.app.BuildConfig.STATS_VERSION_KEY,
        )
    }
}
