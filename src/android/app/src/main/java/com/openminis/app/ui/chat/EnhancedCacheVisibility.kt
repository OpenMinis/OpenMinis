package com.openminis.app.ui.chat

import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType

/**
 * [FEAT-261125-05] Whether the per-chat Enhanced Cache (1-hour Anthropic
 * prompt cache TTL) menu item is offered for a session's resolved provider
 * instance.
 *
 * Every Anthropic-type instance qualifies, whether it talks to the official
 * API or to a relay behind a custom Base URL (OpenMinis/OpenMinis#598). The
 * earlier rule also required a blank `customBaseURL`; relays that forward
 * `cache_control.ttl` and the `extended-cache-ttl-2025-04-11` beta could then
 * never use it. Whether a given relay honours the 1-hour TTL is up to that
 * relay; the toggle stays off by default and per chat.
 */
internal object EnhancedCacheVisibility {
    fun isOffered(instance: ProviderInstance?): Boolean =
        instance != null && instance.providerType == ProviderType.anthropic
}
