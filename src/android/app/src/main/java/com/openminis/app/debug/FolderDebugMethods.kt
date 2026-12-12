package com.openminis.app.debug

import android.content.Context
import com.openminis.app.BuildConfig
import com.openminis.app.MinisApp
import com.openminis.app.data.db.FolderEntity
import com.openminis.app.data.repository.ChatRepository
import org.json.JSONArray
import org.json.JSONObject

/**
 * [FIX-261104-31] `debug.folders.*`: the home list's groups, for tests of
 * auto-grouping. Same names, params and result keys as iOS
 * (DebugRPCProviderChat.foldersList / foldersCreate / foldersSetAutoGrouping).
 *
 * `create` goes through [ChatRepository.createFolder], the call the group
 * picker's create form makes (SessionListViewModel.applyGroupChoice). The
 * list refreshes from Room by itself. DEV_TOOLS builds only.
 *
 * [FEAT-261108-18] Auto-grouping is one global switch: `setAutoAssign` (a
 * group's own flag) is gone, `list` / `create` no longer carry `autoAssign`,
 * and `setAutoGrouping` writes the global key the Settings switch and the
 * picker's first row use.
 */
internal object FolderDebugMethods {

    private fun repo(context: Context): ChatRepository {
        if (!BuildConfig.DEV_TOOLS) throw RPCException(-32601, "debug.folders.* is only available in debug builds")
        return (context.applicationContext as? MinisApp
            ?: throw RPCException(-32000, "MinisApp not initialized")).chatRepository
    }

    suspend fun list(context: Context): JSONObject = list(repo(context))

    suspend fun create(context: Context, params: JSONObject): JSONObject = create(repo(context), params)

    suspend fun setAutoGrouping(context: Context, params: JSONObject): JSONObject {
        repo(context) // the DEV_TOOLS gate
        if (!params.has("enabled")) throw RPCException(-32602, "enabled is required")
        com.openminis.app.ui.settings.setAutoGroupingEnabled(context, params.getBoolean("enabled"))
        return JSONObject().put("enabled", com.openminis.app.ui.settings.autoGroupingEnabled(context))
    }

    internal suspend fun list(repo: ChatRepository): JSONObject {
        val rows = JSONArray()
        for (f in repo.listFolders()) {
            rows.put(row(f).put("memberCount", repo.sessionIdsInFolder(f.id).size))
        }
        return JSONObject().put("count", rows.length()).put("folders", rows)
    }

    internal suspend fun create(repo: ChatRepository, params: JSONObject): JSONObject {
        val name = params.optString("name").trim()
        if (name.isEmpty()) throw RPCException(-32602, "name is required")
        val desc = if (params.has("desc") && !params.isNull("desc")) params.optString("desc") else null
        val folder = repo.createFolder(name, desc)
        return row(folder)
    }

    private fun row(f: FolderEntity) = JSONObject()
        .put("id", f.id)
        .put("name", f.name)
        .put("origin", f.origin)
        .put("pinned", f.pinnedAt != null)
        .put("desc", f.description ?: JSONObject.NULL)
}
