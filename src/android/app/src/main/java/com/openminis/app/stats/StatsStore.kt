package com.openminis.app.stats

import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import org.json.JSONObject

/**
 * [FEAT-261115-06] The statistics client's one file. Written whole to a
 * temporary file and moved into place, so a crash mid-write leaves the
 * previous version. Only ever created when the build is configured.
 */
internal class StatsStore(private val dir: File) {
    private val file = File(dir, "state.json")

    fun load(): StatsState {
        if (!file.isFile) return StatsState()
        return try {
            StatsState.fromJson(JSONObject(file.readText()))
        } catch (_: Exception) {
            // Unreadable: start over rather than fail; nothing in it is worth a crash.
            StatsState()
        }
    }

    /**
     * [FIX-261115-10] False when the file could not be written (full disk,
     * I/O error). It never throws: statistics are not worth a crash, and the
     * callers run on a scope where an exception would end the process.
     */
    @Synchronized
    fun save(state: StatsState): Boolean = try {
        dir.mkdirs()
        val tmp = File(dir, "state.json.tmp")
        tmp.writeText(state.toJson().toString())
        try {
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } catch (_: Exception) {
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
        true
    } catch (_: Exception) {
        false
    }
}
