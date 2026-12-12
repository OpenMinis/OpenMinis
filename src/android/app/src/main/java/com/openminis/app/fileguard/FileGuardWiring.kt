package com.openminis.app.fileguard

import android.content.Context
import android.content.SharedPreferences
import com.openminis.app.data.MountedFoldersStore
import com.openminis.app.logging.AppLogger
import com.openminis.app.sandbox.ExecutionCoordinator
import com.openminis.app.sandbox.offload.OffloadCallerSession
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** [FEAT-261121-06] The switches of Settings > Delete Protection. Keys and
 *  defaults are iOS's (FileGuardWiring.swift). */
object FileGuardSettings {
    const val PREFS = "file_guard"
    const val KEY_SHARED = "files.protect.shared"
    const val KEY_MEMORY = "files.protect.memory"
    const val KEY_SKILLS = "files.protect.skills"
    const val KEY_MCP_SERVERS = "files.protect.mcpServers"
    const val KEY_WORKSPACE = "files.protect.workspace"

    /** Key -> default: the user's own folders are protected as shipped, a
     *  chat's workspace is not. */
    val DEFAULTS: Map<String, Boolean> = linkedMapOf(
        KEY_SHARED to true,
        KEY_MEMORY to true,
        KEY_SKILLS to true,
        KEY_MCP_SERVERS to true,
        KEY_WORKSPACE to false,
    )

    fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isOn(prefs: SharedPreferences, key: String): Boolean = prefs.getBoolean(key, DEFAULTS[key] ?: false)
}

/**
 * [FEAT-261121-06] Between the app and the delete guard: builds the table of
 * protected folders from the settings and the mounts, writes the variables
 * that switch proot's extension on, keeps track of which command is running
 * in which shell, and turns one question from proot into one answer.
 */
object FileGuardWiring {
    private const val TAG = "FileGuard"
    const val ENV_ROOTS = "PROOT_DELETE_GUARD_ROOTS"
    const val ENV_SOCKET = "PROOT_DELETE_GUARD_SOCKET"
    private const val COPY_DEADLINE_SECONDS = 320.0

    private val center = FileGuardCenter.shared

    @Volatile private var appContext: Context? = null
    @Volatile private var envRoots: String? = null

    private val _prompt = MutableStateFlow<FileGuardPrompt?>(null)

    /** The question to show; null = none. */
    val prompt: StateFlow<FileGuardPrompt?> = _prompt

    /** Kept so the registration is not collected. */
    private var prefsListener: SharedPreferences.OnSharedPreferenceChangeListener? = null

    // MARK: Start-up and configuration

    /** Once, at launch, after the mounts store exists. */
    fun install(context: Context) {
        val app = context.applicationContext
        appContext = app
        val trash = TrashRuntime.install(app)
        center.setEnvironment(
            FileGuardEnvironment(
                runningCommands = ::runningCommands,
                commandOver = { id -> commands[id]?.over ?: true },
                stopCommand = ::stopCommand,
                log = { AppLogger.info(TAG, it) },
                // [FEAT-261121-07] The Trash's half of an allowed delete.
                trashCommit = { trash.commit(it) },
                trashCanTake = { trash.canTake(it) },
                // [FEAT-261121-08] "Turn On Trash and Allow": the listener
                // below then rebuilds the table from the setting.
                enableTrash = { FileGuardSettings.prefs(app).edit().putBoolean(TrashSettings.KEY_ENABLED, true).apply() },
            ),
        )
        center.onPromptChange = { _prompt.value = it }
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key != null && (key in FileGuardSettings.DEFAULTS || key in TrashSettings.KEYS)) refresh()
            // A shorter retention or a smaller limit takes effect now.
            if (key == TrashSettings.KEY_RETENTION_DAYS || key == TrashSettings.KEY_MAX_TOTAL_MB) trash.sweepIfDue(0)
        }
        prefsListener = listener
        FileGuardSettings.prefs(app).registerOnSharedPreferenceChangeListener(listener)
        FileGuardServer.start()
        refresh()
        // What is past its time, and copies the app was killed in the middle of.
        trash.removeUnfinishedCopies()
        trash.sweepIfDue(0)
    }

    /** The app is in front again: the Trash's clean-up, at most every six hours here. */
    fun appDidBecomeActive() {
        TrashRuntime.sharedOrNull?.sweepIfDue(6 * 3600)
    }

    /** Rebuilds the table: a switch changed, or a mount did. */
    fun refresh() {
        val app = appContext ?: return
        val prefs = FileGuardSettings.prefs(app)
        val mounts = com.openminis.app.sandbox.PRootKernel.mountedFoldersStore?.entries?.value ?: emptyList()
        val config = buildConfiguration(
            filesDir = app.filesDir,
            isOn = { FileGuardSettings.isOn(prefs, it) },
            mounts = mounts,
            trashEnabled = TrashSettings.isEnabled(prefs),
            trashRetentionDays = TrashSettings.retentionDays(prefs),
            suggestTrash = TrashSettings.suggest(prefs),
            trashDevice = TrashFs.lstat(app.filesDir.path)?.dev,
        )
        center.setConfiguration(config)
        envRoots = rootsVariable(config)
        AppLogger.info(
            TAG,
            "table: " + config.roots.joinToString(" ") { "${it.id}=${if (it.isProtected) "on" else "off"}" } +
                " workspace=${if (config.workspaceProtected) "on" else "off"}" +
                " trash=${if (config.trashEnabled) "on" else "off"}",
        )
    }

    internal fun buildConfiguration(
        filesDir: File,
        isOn: (String) -> Boolean,
        mounts: List<MountedFoldersStore.Entry>,
        resolve: (String) -> String? = FileGuardPaths::realpath,
        trashEnabled: Boolean = false,
        trashRetentionDays: Int = TrashSettings.RETENTION_DAYS_DEFAULT,
        suggestTrash: Boolean = true,
        /** The device the Trash is on; null = not known (nothing is then
         *  said to be on another volume). */
        trashDevice: Long? = null,
        deviceOf: (String) -> Long? = { TrashFs.lstat(it)?.dev },
    ): FileGuardConfiguration {
        fun root(id: FileGuardRootID, written: String, protect: Boolean, guest: String, name: String? = null): FileGuardRoot {
            val tidy = FileGuardPaths.tidy(written)
            val canonical = FileGuardPaths.resolvedAllowingMissing(tidy, resolve)
            // Known beforehand so the dialog can say that a delete here is a
            // copy; the move's own answer is what decides.
            val device = if (trashDevice == null) null else deviceOf(canonical)
            return FileGuardRoot(
                id, canonical, protect, guest, name, aliases = listOf(tidy).filter { it != canonical },
                crossVolume = device != null && device != trashDevice,
            )
        }
        val global = File(filesDir, "minis-global").absolutePath
        val roots = ArrayList<FileGuardRoot>()
        roots.add(root(FileGuardRootID.Shared, "$global/shared", isOn(FileGuardSettings.KEY_SHARED), "/var/minis/shared"))
        roots.add(root(FileGuardRootID.Memory, "$global/memory", isOn(FileGuardSettings.KEY_MEMORY), "/var/minis/memory"))
        roots.add(root(FileGuardRootID.Skills, "$global/skills", isOn(FileGuardSettings.KEY_SKILLS), "/var/minis/skills"))
        roots.add(
            root(FileGuardRootID.McpServers, "$global/mcp-servers", isOn(FileGuardSettings.KEY_MCP_SERVERS), "/var/minis/mcp-servers"),
        )
        for (mount in mounts) {
            val host = mount.resolvedHostPath ?: continue
            // A folder mounted read-only cannot lose a file to the guest.
            if (!mount.effectiveWritable) continue
            roots.add(
                root(FileGuardRootID.Mount(mount.id), host, mount.confirmDestructive, "/var/minis/mounts/${mount.name}", mount.name),
            )
        }
        val sessionsWritten = FileGuardPaths.tidy(File(filesDir, "minis-sessions").absolutePath)
        val sessionsCanonical = FileGuardPaths.resolvedAllowingMissing(sessionsWritten, resolve)
        return FileGuardConfiguration(
            roots = roots,
            sessionsBase = sessionsCanonical,
            sessionsBaseAliases = listOf(sessionsWritten).filter { it != sessionsCanonical },
            workspaceProtected = isOn(FileGuardSettings.KEY_WORKSPACE),
            trashEnabled = trashEnabled,
            trashRetentionDays = trashRetentionDays,
            suggestTrash = suggestTrash,
        )
    }

    /**
     * PROOT_DELETE_GUARD_ROOTS: every folder of the table in every spelling,
     * a folder that is not protected now marked "?" (watch-only: asked about
     * so that switching its protection on reaches a running shell, let
     * through when the app cannot be asked).
     */
    internal fun rootsVariable(config: FileGuardConfiguration): String {
        val items = LinkedHashSet<String>()
        for (root in config.roots) {
            for (spelling in root.spellings) items.add((if (root.isProtected) "" else "?") + spelling)
        }
        for (base in config.sessionsBaseSpellings) items.add((if (config.workspaceProtected) "" else "?") + base)
        // A path with a ':' cannot be written into the list; proot's own
        // limit is 64 entries.
        return items.filter { ':' !in it }.take(64).joinToString(":")
    }

    /**
     * Puts the guard into a proot launch environment. Every launcher calls it
     * after the user's and per-call variables, so neither can switch it off.
     * The socket is named even when the server is down: proot then refuses
     * protected deletes instead of letting them through.
     */
    fun applyEnv(env: MutableMap<String, String>) {
        val roots = envRoots
        if (roots.isNullOrEmpty()) {
            env.remove(ENV_ROOTS)
            env.remove(ENV_SOCKET)
            return
        }
        env[ENV_ROOTS] = roots
        env[ENV_SOCKET] = FileGuardServer.socketName
    }

    // MARK: Commands

    private class Command(
        val id: String,
        val shellSessionId: String,
        val startTime: Double,
        /** Runs in a proot of its own, which ends with it. */
        val ownProcess: Boolean,
    ) {
        @Volatile var over = false
    }

    private val commands = ConcurrentHashMap<String, Command>()

    /**
     * A shell command of [shellSessionId] is about to run. [ownProcess]: in a
     * proot started for it alone (the fresh-process strategy), not in a
     * pooled shell that outlives it.
     */
    fun commandWillStart(shellSessionId: String, ownProcess: Boolean): String {
        val command = Command(UUID.randomUUID().toString(), shellSessionId, System.currentTimeMillis() / 1000.0, ownProcess)
        commands[command.id] = command
        return command.id
    }

    /**
     * The command has returned. Gives the note for its output (what its
     * deletes ran into; null when nothing was refused) and releases whatever
     * was still waiting on it.
     */
    fun commandDidEnd(id: String): String? {
        val note = center.takeNote(id)
        commands[id]?.over = true
        center.commandDidEnd(id)
        commands.remove(id)
        return note
    }

    private fun runningCommands(shellSessionId: String): List<FileGuardRunningCommand> =
        commands.values.filter { it.shellSessionId == shellSessionId && !it.over }
            .map { FileGuardRunningCommand(it.id, 0, it.startTime) }

    private fun stopCommand(id: String) {
        val command = commands[id] ?: return
        AppLogger.info(TAG, "stopping the command of session ${command.shellSessionId.take(8)} from the dialog")
        ExecutionCoordinator.stopCurrentCommand(command.shellSessionId)
    }

    /** The chat was deleted: what it was allowed is forgotten, and what its
     *  workspace put in the Trash goes with it. */
    fun sessionDidEnd(sessionId: String) {
        center.sessionDidEnd(sessionId)
        TrashRuntime.sharedOrNull?.sessionDeleted(sessionId)
    }

    // MARK: One question

    /** The answer to one question from proot. Blocks while the user is asked. */
    fun answer(request: FileGuardWireRequest, peerGone: () -> Boolean): Pair<FileGuardVerdict, FileGuardHint?> {
        val operation = FileGuardOperation.fromWire(request.operation)
            ?: return FileGuardVerdict.DENY to null
        val shellSession = request.session.takeIf { it.isNotBlank() }
        // A helper's shell runs in its parent's folders, and the user knows
        // only the parent's chat.
        val chat = OffloadCallerSession.resolve(shellSession).sid
        val result = try {
            center.evaluate(
                FileGuardRequest(
                    operation = operation,
                    hostPath = request.hostPath,
                    isDirectory = request.isDirectory,
                    sessionId = chat,
                    shellSessionId = shellSession,
                    prootPid = request.prootPid,
                    birthTime = request.birthTime,
                    shouldAbort = peerGone,
                    canFakeRemoval = request.version >= FileGuardWire.VERSION_REMOVED,
                    // proot gives up on an answer after 330 seconds.
                    copyDeadline = System.nanoTime() / 1e9 + COPY_DEADLINE_SECONDS,
                ),
            )
        } catch (t: Throwable) {
            // Every failure to get an answer is a refusal.
            AppLogger.error(TAG, "evaluate failed: ${t.javaClass.simpleName}: ${t.message}")
            return FileGuardVerdict.DENY to null
        }
        // "Allow once" is cached in proot only when that proot is the allowed
        // command's own; in a pooled shell the next command must ask again.
        val perProcess = result.commandId?.let { commands[it]?.ownProcess } ?: true
        return result.verdict to FileGuardHints.hint(result, request.hostPath, center.currentConfiguration, perProcess)
    }

    fun answerPrompt(id: String, answer: FileGuardAnswer) = center.answer(id, answer)

    /** "Don't Suggest Trash Again": the offer leaves this dialog and the
     *  next ones; the question itself stays. */
    fun hideTrashSuggestion() {
        val app = appContext ?: return
        FileGuardSettings.prefs(app).edit().putBoolean(TrashSettings.KEY_HIDE_SUGGESTION, true).apply()
        refresh()
    }
}
