package com.openminis.app.fileguard

import com.openminis.app.ProductionSources
import com.openminis.app.data.MountedFoldersStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * [FEAT-261121-06] The delete guard's edges: the bytes exchanged with proot,
 * what proot is told it may stop asking about, the table built from the
 * settings, and that every proot launcher switches the guard on last.
 */
class FileGuardWireTest {
    private fun frame(op: Int = 1, session: String = "sess-1", path: String = "/data/a/shared/f.txt", magic: Int = FileGuardWire.MAGIC_REQUEST): ByteArray {
        val s = session.toByteArray(); val p = path.toByteArray()
        val b = ByteBuffer.allocate(36 + 4 + s.size + 4 + p.size).order(ByteOrder.LITTLE_ENDIAN)
        b.putInt(magic).putInt(1).putInt(op).putInt(4242).putInt(77).putInt(1).putLong(1_700_000_000L).putInt(500_000_000)
        b.putInt(s.size).put(s).putInt(p.size).put(p)
        return b.array()
    }

    @Test fun `a request is read as proot writes it`() {
        val r = FileGuardWire.readRequest(ByteArrayInputStream(frame(op = 3)))!!
        assertEquals(3, r.operation)
        assertEquals(4242, r.traceePid)
        assertEquals(77, r.prootPid)
        assertTrue(r.isDirectory)
        assertEquals("sess-1", r.session)
        assertEquals("/data/a/shared/f.txt", r.hostPath)
        assertEquals(1_700_000_000.5, r.birthTime!!, 1e-6)
    }

    @Test fun `a proot that knows the Trash says so, and an unknown version is refused`() {
        // The frame above is version 1: answered, but never with "removed".
        assertEquals(1, FileGuardWire.readRequest(ByteArrayInputStream(frame()))!!.version)
        fun withVersion(v: Int) = frame().also { ByteBuffer.wrap(it).order(ByteOrder.LITTLE_ENDIAN).putInt(4, v) }
        val v2 = FileGuardWire.readRequest(ByteArrayInputStream(withVersion(2)))!!
        assertEquals(2, v2.version)
        assertTrue(v2.version >= FileGuardWire.VERSION_REMOVED)
        assertEquals("/data/a/shared/f.txt", v2.hostPath)
        for (v in listOf(0, 3)) {
            try {
                FileGuardWire.readRequest(ByteArrayInputStream(withVersion(v)))
                throw AssertionError("expected ProtocolException for version $v")
            } catch (_: FileGuardWire.ProtocolException) {}
        }
        // "Removed" is 1 on the wire (DG_REMOVED) and carries no prefix.
        val removed = ByteBuffer.wrap(FileGuardWire.encodeResponse(FileGuardVerdict.REMOVED.wire, null)).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(FileGuardWire.MAGIC_RESPONSE, removed.int)
        assertEquals(1, removed.int)
        assertEquals(0, removed.int)
        assertEquals(0, removed.int)
    }

    @Test fun `no creation time is unknown, not the epoch`() {
        val r = FileGuardWireRequest(1, 1, 1, false, 0, 0, "", "/x")
        assertNull(r.birthTime)
    }

    @Test fun `a connection closed between requests ends quietly, inside one it is an error`() {
        assertNull(FileGuardWire.readRequest(ByteArrayInputStream(ByteArray(0))))
        try {
            FileGuardWire.readRequest(ByteArrayInputStream(frame().copyOf(20)))
            throw AssertionError("expected EOFException")
        } catch (_: EOFException) {}
    }

    @Test(expected = FileGuardWire.ProtocolException::class)
    fun `something that is not a request is refused`() {
        FileGuardWire.readRequest(ByteArrayInputStream(frame(magic = 0x12345678)))
    }

    @Test fun `the answer is the verdict, then how long and for which prefix proot may stop asking`() {
        val plain = ByteBuffer.wrap(FileGuardWire.encodeResponse(-1, null)).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(16, plain.capacity())
        assertEquals(FileGuardWire.MAGIC_RESPONSE, plain.int)
        assertEquals(-1, plain.int); assertEquals(0, plain.int); assertEquals(0, plain.int)
        val hinted = ByteBuffer.wrap(FileGuardWire.encodeResponse(0, FileGuardHint("/a/b", 1000))).order(ByteOrder.LITTLE_ENDIAN)
        hinted.int; assertEquals(0, hinted.int); assertEquals(1000, hinted.int); assertEquals(4, hinted.int)
        // A prefix too long for proot's buffer is not sent.
        assertEquals(16, FileGuardWire.encodeResponse(0, FileGuardHint("/" + "x".repeat(5000), 1000)).size)
    }

    @Test fun `the verdicts are the numbers proot expects`() {
        assertEquals(0, FileGuardVerdict.PROCEED.wire)
        assertEquals(0, FileGuardVerdict.PROCEED_AFTER_WAIT.wire)
        assertEquals(-1, FileGuardVerdict.DENY.wire)
        assertEquals(-2, FileGuardVerdict.INTERRUPTED.wire)
        // The C side, when this checkout has the proot submodule.
        val c = generateSequence(File("").absoluteFile) { it.parentFile }
            .map { File(it, "deps/proot/src/extension/delete_guard/delete_guard.h") }.firstOrNull { it.isFile }
        if (c != null) {
            val h = c.readText()
            assertTrue(h.contains("#define DG_PROCEED      0"))
            assertTrue(h.contains("#define DG_DENY         (-1)"))
            assertTrue(h.contains("#define DG_INTERRUPTED  (-2)"))
            assertTrue(h.contains("0x51524744u"))
            assertTrue(h.contains("0x53524744u"))
        }
    }

    // MARK: Hints

    private val base = "/data/data/app/files/minis-sessions"
    private val baseAlias = "/data/user/0/app/files/minis-sessions"
    private val shared = FileGuardRoot(
        FileGuardRootID.Shared, "/data/data/app/files/minis-global/shared", true, "/var/minis/shared",
        aliases = listOf("/data/user/0/app/files/minis-global/shared"),
    )
    private val memoryOff = FileGuardRoot(FileGuardRootID.Memory, "/data/data/app/files/minis-global/memory", false, "/var/minis/memory")

    private fun config(workspace: Boolean = false, roots: List<FileGuardRoot> = listOf(shared, memoryOff)) =
        FileGuardConfiguration(roots, base, listOf(baseAlias), workspace)

    private fun result(pass: FileGuardPass?, path: String, config: FileGuardConfiguration, bySession: Boolean = false,
                       verdict: FileGuardVerdict = FileGuardVerdict.PROCEED) =
        FileGuardResult(verdict, pass, FileGuardClassifier.place(null, path, config), bySession)

    private fun hint(pass: FileGuardPass?, path: String, config: FileGuardConfiguration = config(), bySession: Boolean = false,
                     verdict: FileGuardVerdict = FileGuardVerdict.PROCEED) =
        FileGuardHints.hint(result(pass, path, config, bySession, verdict), path, config)

    @Test fun `an unprotected folder - proot stops asking for a few seconds, in its own spelling`() {
        assertEquals(FileGuardHint("/data/data/app/files/minis-global/memory", 3000),
            hint(FileGuardPass.UNPROTECTED, "/data/data/app/files/minis-global/memory/a/b.md"))
        assertEquals(FileGuardHint("$baseAlias/s1/workspace", 3000), hint(FileGuardPass.UNPROTECTED, "$baseAlias/s1/workspace/x/y"))
        assertEquals(FileGuardHint("$base/s1/attachments", 3000), hint(FileGuardPass.UNPROTECTED, "$base/s1/attachments/y"))
    }

    @Test fun `no hint that would cover a protected folder`() {
        val outer = FileGuardRoot(FileGuardRootID.Mount("o"), "/storage/emulated/0", false, "/var/minis/mounts/All")
        val inner = FileGuardRoot(FileGuardRootID.Mount("i"), "/storage/emulated/0/Vault", true, "/var/minis/mounts/Vault")
        assertNull(hint(FileGuardPass.UNPROTECTED, "/storage/emulated/0/Music/a.mp3", config(roots = listOf(outer, inner))))
        // Another bucket of a chat stays hintable while workspaces are protected.
        assertEquals(FileGuardHint("$base/s1/attachments", 3000),
            hint(FileGuardPass.UNPROTECTED, "$base/s1/attachments/y", config(workspace = true)))
    }

    @Test fun `an allowed folder - one second, three for a chat-long allowance`() {
        val path = "/data/user/0/app/files/minis-global/shared/dir/a"
        assertEquals(FileGuardHint("/data/user/0/app/files/minis-global/shared", 1000), hint(FileGuardPass.ALLOWED, path))
        assertEquals(FileGuardHint("/data/user/0/app/files/minis-global/shared", 3000), hint(FileGuardPass.ALLOWED, path, bySession = true))
        assertEquals(FileGuardHint("/data/user/0/app/files/minis-global/shared", 1000),
            hint(FileGuardPass.ALLOWED, path, verdict = FileGuardVerdict.PROCEED_AFTER_WAIT))
    }

    @Test fun `allow once is not cached for a pooled shell, where the next command shares the proot`() {
        val path = "/data/user/0/app/files/minis-global/shared/dir/a"
        val c = config()
        val once = result(FileGuardPass.ALLOWED, path, c)
        assertNull(FileGuardHints.hint(once, path, c, allowedOnceIsPerProcess = false))
        assertEquals(1000, FileGuardHints.hint(once, path, c, allowedOnceIsPerProcess = true)!!.ttlMs)
        // "Allow this folder for this chat" holds for the next command too: still cached.
        val chat = result(FileGuardPass.ALLOWED, path, c, bySession = true)
        assertEquals(3000, FileGuardHints.hint(chat, path, c, allowedOnceIsPerProcess = false)!!.ttlMs)
        // Folders that are not asked about are not affected.
        val free = "/data/data/app/files/minis-global/memory/a.md"
        assertEquals(3000, FileGuardHints.hint(result(FileGuardPass.UNPROTECTED, free, c), free, c, allowedOnceIsPerProcess = false)!!.ttlMs)
    }

    @Test fun `a build directory of a protected workspace - thirty seconds for that directory only`() {
        val c = config(workspace = true)
        assertEquals(FileGuardHint("$base/s1/workspace/app/node_modules", 30_000),
            hint(FileGuardPass.EXEMPT, "$base/s1/workspace/app/node_modules/x/y.js", c))
        // Exempt for a reason judged file by file: no hint.
        assertNull(hint(FileGuardPass.EXEMPT, "$base/s1/workspace/a.swp", c))
        assertNull(hint(FileGuardPass.EXEMPT, "/data/data/app/files/minis-global/shared/repo/.git/index.lock"))
    }

    @Test fun `a refusal is never cached`() {
        assertNull(hint(null, "/data/data/app/files/minis-global/shared/a", verdict = FileGuardVerdict.DENY))
        assertNull(hint(null, "/data/data/app/files/minis-global/shared/a", verdict = FileGuardVerdict.INTERRUPTED))
    }

    // MARK: The table and proot's variables

    private fun mountEntry(name: String, host: String?, writable: Boolean = true, confirm: Boolean = true) =
        MountedFoldersStore.Entry(id = "id-$name", name = name, sourceDisplayName = name, treeUri = "content://x/$name",
            isWritable = writable, resolvedHostPath = host, confirmDestructive = confirm)

    @Test fun `as shipped the user's folders are protected and a workspace is not`() {
        assertEquals(
            mapOf("files.protect.shared" to true, "files.protect.memory" to true, "files.protect.skills" to true,
                "files.protect.mcpServers" to true, "files.protect.workspace" to false),
            FileGuardSettings.DEFAULTS,
        )
        assertTrue(mountEntry("a", "/x").confirmDestructive)
    }

    @Test fun `the table holds the four folders, writable mounts, and both spellings`() {
        val filesDir = File("/data/user/0/app/files")
        val resolve: (String) -> String? = { if (it == "/data/user/0/app") "/data/data/app" else null }
        val c = FileGuardWiring.buildConfiguration(
            filesDir, { FileGuardSettings.DEFAULTS[it]!! },
            listOf(mountEntry("Docs", "/storage/emulated/0/Docs"), mountEntry("RO", "/storage/emulated/0/RO", writable = false),
                mountEntry("Free", "/storage/emulated/0/Free", confirm = false), mountEntry("Gone", null)),
            resolve,
        )
        assertEquals(listOf("shared", "memory", "skills", "mcp-servers", "mount:id-Docs", "mount:id-Free"), c.roots.map { it.id.toString() })
        assertEquals("/data/data/app/files/minis-global/shared", c.roots[0].hostPath)
        assertEquals(listOf("/data/user/0/app/files/minis-global/shared"), c.roots[0].aliases)
        assertTrue(c.roots.take(5).all { it.isProtected })
        assertFalse(c.roots[5].isProtected)
        assertEquals("Docs", c.roots[4].displayName)
        assertEquals("/var/minis/mounts/Docs", c.roots[4].guestPath)
        assertEquals("/data/data/app/files/minis-sessions", c.sessionsBase)
        assertFalse(c.workspaceProtected)

        val variable = FileGuardWiring.rootsVariable(c).split(":")
        assertTrue(variable.contains("/data/data/app/files/minis-global/shared"))
        assertTrue(variable.contains("/data/user/0/app/files/minis-global/shared"))
        assertTrue(variable.contains("/storage/emulated/0/Docs"))
        // Not protected now: watched, so switching it on reaches a running shell.
        assertTrue(variable.contains("?/storage/emulated/0/Free"))
        assertTrue(variable.contains("?/data/data/app/files/minis-sessions"))
        assertTrue(variable.contains("?/data/user/0/app/files/minis-sessions"))
        assertFalse(variable.any { it.contains("/RO") })
    }

    @Test fun `the table carries the Trash's switch and which folders are on another volume`() {
        val filesDir = File("/data/user/0/app/files")
        val mounts = listOf(mountEntry("Docs", "/storage/emulated/0/Docs"))
        val off = FileGuardWiring.buildConfiguration(filesDir, { true }, mounts, { null })
        // As shipped: off, seven days, and nothing said to be on another volume.
        assertFalse(off.trashEnabled)
        assertEquals(7, off.trashRetentionDays)
        assertTrue(off.roots.none { it.crossVolume })
        val on = FileGuardWiring.buildConfiguration(
            filesDir, { true }, mounts, { null },
            trashEnabled = true, trashRetentionDays = 30, trashDevice = 64809L,
            deviceOf = { if (it.startsWith("/storage/")) 111L else 64809L },
        )
        assertTrue(on.trashEnabled)
        assertEquals(30, on.trashRetentionDays)
        assertEquals(listOf("mount:id-Docs"), on.roots.filter { it.crossVolume }.map { it.id.toString() })
        // Switching the Trash changes the table (a running question follows it)
        // but not what proot is told to watch.
        assertTrue(off != on.copy(roots = off.roots))
        assertEquals(FileGuardWiring.rootsVariable(off), FileGuardWiring.rootsVariable(on))
    }

    @Test fun `the Trash is off as shipped, with iOS's keys and limits`() {
        assertEquals("files.trash.enabled", TrashSettings.KEY_ENABLED)
        assertEquals("files.trash.retentionDays", TrashSettings.KEY_RETENTION_DAYS)
        assertEquals("files.trash.maxTotalMB", TrashSettings.KEY_MAX_TOTAL_MB)
        assertEquals("files.trash.maxItemMB", TrashSettings.KEY_MAX_ITEM_MB)
        assertFalse(TrashSettings.ENABLED_DEFAULT)
        assertEquals(7, TrashSettings.RETENTION_DAYS_DEFAULT)
        assertEquals(2048, TrashSettings.MAX_TOTAL_MB_DEFAULT)
        assertEquals(512, TrashSettings.MAX_ITEM_MB_DEFAULT)
        assertEquals(1L shl 30, TrashSettings.RESERVE_BYTES)
        // [FEAT-261121-08] The dialog's offer, and the key that silences it.
        assertEquals("files.trash.hideSuggestion", TrashSettings.KEY_HIDE_SUGGESTION)
        assertTrue(TrashSettings.KEY_HIDE_SUGGESTION in TrashSettings.KEYS)
        val filesDir = File("/data/user/0/app/files")
        assertTrue(FileGuardWiring.buildConfiguration(filesDir, { true }, emptyList(), { null }).suggestTrash)
        assertFalse(FileGuardWiring.buildConfiguration(filesDir, { true }, emptyList(), { null }, suggestTrash = false).suggestTrash)
    }

    @Test fun `every proot launcher switches the guard on, after the user's variables`() {
        for (file in listOf("FreshProcessShell.kt", "PersistentShell.kt", "ShellExecutor.kt", "TerminalSession.kt")) {
            val src = ProductionSources.read("sandbox/$file")
            val guard = src.indexOf("FileGuardWiring.applyEnv(")
            assertTrue("$file does not apply the guard", guard > 0)
            assertTrue("$file: the guard must come after the read-only manual", guard > src.indexOf("MinisManual.applyReadOnlyEnv("))
        }
    }

    @Test fun `a command's deletes are filed under it and its note is appended in every case`() {
        val src = ProductionSources.read("sandbox/ExecutionCoordinator.kt")
        val start = src.indexOf("FileGuardWiring.commandWillStart(")
        assertTrue(start > 0)
        // The guard is told whether the command has a proot of its own.
        assertTrue(src.substring(start, start + 300).contains("ownProcess = executionStrategy == ShellExecutionStrategy.FRESH_PROCESS"))
        val end = src.indexOf("FileGuardWiring.commandDidEnd(guardCommand)")
        assertTrue(end > 0)
        assertTrue("ended in a finally", src.lastIndexOf("} finally {", end) > start)
    }
}
