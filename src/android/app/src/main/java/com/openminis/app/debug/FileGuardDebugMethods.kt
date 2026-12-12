package com.openminis.app.debug

import com.openminis.app.BuildConfig
import com.openminis.app.fileguard.FileGuardAnswer
import com.openminis.app.fileguard.FileGuardCenter
import com.openminis.app.fileguard.FileGuardServer
import com.openminis.app.fileguard.FileGuardWiring
import org.json.JSONArray
import org.json.JSONObject

/**
 * [FEAT-261121-06] `debug.fileGuard`: the delete guard's state for device
 * tests, and the two things a test cannot do from outside - answer the
 * question without a finger, and take the socket down to see that a
 * protected delete is then refused. DEV_TOOLS builds only.
 */
internal object FileGuardDebugMethods {
    fun exec(params: JSONObject): JSONObject {
        if (!BuildConfig.DEV_TOOLS) throw RPCException(-32601, "debug.fileGuard is only available in debug builds")
        return when (val action = params.optString("action", "status")) {
            "status" -> status()
            "answer" -> {
                val prompt = FileGuardWiring.prompt.value ?: throw RPCException(-32000, "no question is up")
                val answer = when (params.optString("answer")) {
                    "allowOnce" -> FileGuardAnswer.ALLOW_ONCE
                    "allowForSession" -> FileGuardAnswer.ALLOW_FOR_SESSION
                    "deny" -> FileGuardAnswer.DENY
                    "stopCommand" -> FileGuardAnswer.STOP_COMMAND
                    "enableTrashAndAllow" -> FileGuardAnswer.ENABLE_TRASH_AND_ALLOW
                    else -> throw RPCException(-32602, "answer must be allowOnce, allowForSession, deny, stopCommand or enableTrashAndAllow")
                }
                FileGuardWiring.answerPrompt(prompt.id, answer)
                status()
            }
            "server" -> {
                if (!params.has("enabled")) throw RPCException(-32602, "enabled is required")
                val enabled = params.getBoolean("enabled")
                FileGuardServer.setDisabledForTesting(!enabled)
                if (enabled) FileGuardServer.start()
                status()
            }
            "hints" -> {
                if (!params.has("enabled")) throw RPCException(-32602, "enabled is required")
                FileGuardServer.hintsDisabledForTesting = !params.getBoolean("enabled")
                status()
            }
            // [FEAT-261121-07] What the Trash holds, and the answer to the
            // `trash empty` / `trash purge` confirmation.
            "trash" -> trash()
            "trashConfirm" -> {
                val gate = com.openminis.app.fileguard.TrashConfirmGate.shared
                val question = gate.currentQuestion ?: throw RPCException(-32000, "no trash confirmation is up")
                if (!params.has("confirm")) throw RPCException(-32602, "confirm is required")
                gate.respond(question.id, params.getBoolean("confirm"))
                JSONObject().put("action", question.action).put("items", question.itemCount).put("bytes", question.byteCount)
            }
            // [FEAT-261121-08] The copy in hand; cancelling it as the card's
            // button would; slowing copies down so there is time to do so.
            "cancelCopy" -> {
                val runtime = com.openminis.app.fileguard.TrashRuntime.sharedOrNull ?: throw RPCException(-32000, "no Trash")
                val p = runtime.visibleProgress ?: throw RPCException(-32000, "no copy is being shown")
                runtime.cancelCopy(p.id)
                trash()
            }
            "copyThrottle" -> {
                val runtime = com.openminis.app.fileguard.TrashRuntime.sharedOrNull ?: throw RPCException(-32000, "no Trash")
                runtime.debugThrottleMs = params.optInt("ms", 0).coerceIn(0, 2000)
                trash()
            }
            "hideSuggestion" -> {
                FileGuardWiring.hideTrashSuggestion()
                status()
            }
            "trashSweep" -> {
                com.openminis.app.fileguard.TrashRuntime.sharedOrNull?.sweepIfDue(0)
                trash()
            }
            else -> throw RPCException(-32602, "unknown action '$action' (status, answer, server, hints, trash, trashConfirm, trashSweep, cancelCopy, copyThrottle, hideSuggestion)")
        }
    }

    private fun trash(): JSONObject {
        val runtime = com.openminis.app.fileguard.TrashRuntime.sharedOrNull ?: return JSONObject().put("installed", false)
        val batches = JSONArray()
        for (b in runtime.store.batches()) {
            val entries = JSONArray()
            for (e in b.entries) {
                entries.put(
                    JSONObject().put("id", e.id).put("op", e.op).put("type", e.type).put("guest", e.guest).put("root", e.root)
                        .put("rel", e.rel).put("size", e.size).put("initiator", e.initiator).put("xvol", e.xvol == true)
                        .put("copyMs", e.copyMs ?: JSONObject.NULL),
                )
            }
            batches.put(
                JSONObject().put("id", b.id).put("size", b.size).put("deletedAt", b.deletedAt).put("orphans", JSONArray(b.orphans))
                    .put("partial", b.partialReason ?: JSONObject.NULL).put("entries", entries),
            )
        }
        val question = com.openminis.app.fileguard.TrashConfirmGate.shared.currentQuestion
        val copy = runtime.visibleProgress
        return JSONObject()
            .put("copying", runtime.isCopying)
            .put("throttleMs", runtime.debugThrottleMs)
            .put(
                "copy",
                if (copy == null) JSONObject.NULL
                else JSONObject().put("folder", copy.folder).put("filesDone", copy.filesDone).put("bytesDone", copy.bytesDone)
                    .put("currentName", copy.currentName).put("currentBytes", copy.currentBytes).put("currentSize", copy.currentSize),
            )
            .put("installed", true)
            .put("root", runtime.store.root.path)
            .put("batches", batches)
            .put(
                "confirm",
                if (question == null) JSONObject.NULL
                else JSONObject().put("action", question.action).put("items", question.itemCount).put("bytes", question.byteCount),
            )
    }

    private fun status(): JSONObject {
        val config = FileGuardCenter.shared.currentConfiguration
        val roots = JSONArray()
        for (root in config.roots) {
            roots.put(
                JSONObject().put("id", root.id.toString()).put("protected", root.isProtected).put("crossVolume", root.crossVolume)
                    .put("guestPath", root.guestPath).put("hostPath", root.hostPath).put("aliases", JSONArray(root.aliases)),
            )
        }
        val prompt = FileGuardWiring.prompt.value
        return JSONObject()
            .put("listening", FileGuardServer.isListening)
            .put("socket", FileGuardServer.socketName)
            .put("answered", FileGuardServer.answered.get())
            .put("lastServiceMicros", FileGuardServer.lastServiceMicros.get())
            .put("lastBirthSeconds", FileGuardServer.lastBirthSeconds.get())
            .put("hints", !FileGuardServer.hintsDisabledForTesting)
            .put("workspaceProtected", config.workspaceProtected)
            .put("trashEnabled", config.trashEnabled)
            .put("trashRetentionDays", config.trashRetentionDays)
            .put("suggestTrash", config.suggestTrash)
            .put("sessionsBase", config.sessionsBase)
            .put("roots", roots)
            .put(
                "prompt",
                if (prompt == null) JSONObject.NULL else JSONObject()
                    .put("id", prompt.id).put("root", prompt.rootID.toString()).put("folder", prompt.folderGuestPath)
                    .put("operation", prompt.operation.name).put("initiator", prompt.initiator.toString())
                    .put("samplePaths", JSONArray(prompt.samplePaths)).put("waitingCount", prompt.waitingCount)
                    .put("othersWaiting", prompt.othersWaiting).put("canStopCommand", prompt.canStopCommand)
                    .put("stage", prompt.stage.name).put("trashEnabled", prompt.trashEnabled)
                    .put("crossVolume", prompt.crossVolume).put("canAllowForSession", prompt.canAllowForSession)
                    .put("suggestTrash", prompt.suggestTrash),
            )
    }
}
