package com.openminis.app.data

import android.content.Context
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ProviderConfig
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray

/**
 * [FEAT-261125-40] The models the user picked by hand in the chat's model
 * picker, newest first, for its "Recent Used" section.
 *
 * Only a tap in the picker records (ChatScreen's onSelectEntry and the
 * "use anyway" confirmation behind it). Automatic selection, fallback,
 * default-model resolution, scheduled tasks and sub agents never call
 * [RecentModelsStore.recordManual].
 *
 * A model is named by provider instance + model id ([key]), not by the
 * entry's uuid: an entry re-created by a model-list refresh gets a new uuid
 * but is the same model to the user. Entries that are gone, hidden or whose
 * provider was removed or switched off are skipped when the list is shown
 * ([resolve]), never offered as rows.
 */
object RecentModels {
    /** At most this many are kept; a new pick pushes the oldest out. */
    const val LIMIT = 10

    /** Rows shown before "Show N More". */
    const val COLLAPSED = 3

    fun key(entry: ModelEntry): String = "${entry.providerInstanceId}|${entry.baseModel.id}"

    /** [keys] after a manual pick of [key]: moved (or added) to the front, capped at [LIMIT]. */
    fun recorded(keys: List<String>, key: String): List<String> =
        (listOf(key) + keys.filter { it != key }).take(LIMIT)

    /**
     * The entries [keys] still name, in order: provider enabled, entry not
     * hidden. Keys that no longer resolve are left out.
     */
    fun resolve(keys: List<String>, config: ProviderConfig): List<ModelEntry> {
        val enabled = config.instances.filter { it.isEnabled }.map { it.id }.toSet()
        val byKey = LinkedHashMap<String, ModelEntry>()
        for (e in config.modelEntries) {
            if (e.isHidden || e.providerInstanceId !in enabled) continue
            byKey.putIfAbsent(key(e), e)
        }
        return keys.asSequence().mapNotNull { byKey[it] }.distinctBy { it.id }.take(LIMIT).toList()
    }

    /** The rows the section shows: [COLLAPSED] until expanded, then all (at most [LIMIT]). */
    fun visible(resolved: List<ModelEntry>, expanded: Boolean): List<ModelEntry> =
        resolved.take(if (expanded) LIMIT else COLLAPSED)

    /** How many more "Show N More" reveals (0 = no expand control). */
    fun hiddenCount(resolved: List<ModelEntry>): Int = (minOf(resolved.size, LIMIT) - COLLAPSED).coerceAtLeast(0)

    internal fun decode(raw: String?): List<String> =
        runCatching {
            val a = JSONArray(raw ?: return emptyList())
            (0 until a.length()).mapNotNull { a.optString(it).takeIf(String::isNotEmpty) }.distinct().take(LIMIT)
        }.getOrDefault(emptyList())

    internal fun encode(keys: List<String>): String = JSONArray(keys).toString()
}

/**
 * [FEAT-261125-40] This device's recent manual picks. Local only: its own
 * SharedPreferences file, kept out of Android's cloud backup
 * (res/xml/backup_rules.xml, data_extraction_rules.xml) and not part of any
 * sync or backup export.
 */
class RecentModelsStore private constructor(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val _keys = MutableStateFlow(RecentModels.decode(prefs.getString(KEY, null)))
    val keys: StateFlow<List<String>> = _keys.asStateFlow()

    /** A model the user tapped in the picker. The only way in. */
    fun recordManual(entry: ModelEntry) {
        val next = synchronized(this) {
            RecentModels.recorded(_keys.value, RecentModels.key(entry)).also { _keys.value = it }
        }
        prefs.edit().putString(KEY, RecentModels.encode(next)).apply()
    }

    companion object {
        const val PREFS = "recent_models"
        private const val KEY = "manual_picks.v1"

        @Volatile private var instance: RecentModelsStore? = null
        fun get(context: Context): RecentModelsStore =
            instance ?: synchronized(this) { instance ?: RecentModelsStore(context).also { instance = it } }

        /** A store read afresh from disk, as after a restart (tests). */
        @androidx.annotation.VisibleForTesting
        internal fun reopened(context: Context): RecentModelsStore = RecentModelsStore(context)
    }
}
