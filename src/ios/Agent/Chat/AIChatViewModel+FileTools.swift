import Foundation
import SQLite3

private let logger = AppLogger(category: "AIChatVM")

// MARK: - File Tool Execution

extension AIChatViewModel {

    // MARK: - File Tool Execution
    //
    // iSH uses a fakefs format (SQLite meta.db + data/ directory).
    // File content lives at data/<linux-path> and metadata (mode, uid, gid)
    // lives in meta.db (tables: paths, stats).
    //
    // We read/write files directly via FileManager on the data/ directory,
    // then ensure metadata exists in meta.db for new files. This avoids all
    // shell escaping issues and is significantly faster than shell commands.

    struct FileToolResult {
        let output: String
        let success: Bool
    }

    /// [T-offload-placeholder-write-guard issue #374] Refuse a write whose
    /// payload is an offload placeholder rather than real content.
    ///
    /// `offloadContextIfNeeded` rewrites a historical `file_write`'s `content`
    /// argument to the `[CONTEXT OFFLOADED] … saved to: <path>` stub to reclaim
    /// the tokens. From then on that is what the model sees, so a re-issued call
    /// carries a ~130-character reference where the file body used to be — and
    /// nothing downstream could tell the difference, so the stub overwrote the
    /// user's real file and was reported as a success whose byte count matched
    /// the stub. Returns `nil` (write proceeds) for any genuine content.
    ///
    /// Leading whitespace is trimmed before the test so a payload the provider
    /// prefixed with a newline is still caught.
    static func offloadPlaceholderRefusal(
        field: String, value: String, path: String
    ) -> FileToolResult? {
        // [T-offload-stub-system-reminder issue #374] Both stub formats are
        // refused: the current <system-reminder> notice and the legacy
        // "[CONTEXT OFFLOADED]" text still present in older persisted history
        // and in sync payloads from a peer on an older build.
        guard Self.isOffloadedStub(value) else { return nil }
        let prefix = offloadedStubPrefix
        logger.warning("[FileTools] REFUSED offload-placeholder write field=\(field) path=\(path)")
        return FileToolResult(
            output: """
            Error: `\(field)` is an offload placeholder ("\(prefix) …"), not real content — \
            the original text was moved out of context to free tokens and only this reference \
            remains in the conversation. Nothing was written to \(path); the file is unchanged. \
            Use file_read on the path named inside the placeholder to recover the real content, \
            then re-issue this write with it.
            """,
            success: false
        )
    }

    /// One snapshot of /var/minis taken around a shell command, for the
    /// "[minis] New/modified files" list.
    struct MinisFileSnapshot: Sendable {
        /// Linux path → modification date, regular files only.
        var files: [String: Date] = [:]
        /// Mount scopes this snapshot covered, as resolved Linux paths. The
        /// snapshot after the command scans exactly these.
        var mountScopes: [String] = []
        /// Scopes that did not finish within the budget: "" is the local
        /// tree, anything else a mount scope (or, if it never resolved, the
        /// path the command named).
        var incompleteScopes: Set<String> = []
        /// Whether the scan itself ran on the main thread ([SnapPerf]).
        var scannedOnMain = false
    }

    /// [GH #460] Wall-clock budget for one snapshot. A stat on a slow SMB /
    /// iCloud mount cannot be interrupted, so the caller stops waiting at
    /// this point and the scan is abandoned on its worker thread.
    nonisolated static let minisSnapshotBudget: TimeInterval = 10

    /// [GH #460] Mounts a shell command names, as Linux paths: each
    /// `/var/minis/mounts/<name>[/sub/path]` where `<name>` is an existing
    /// mount. Mounts the command does not name are never touched by the
    /// snapshot. Reads the mounts directory itself (local readdir of the
    /// link names), never a mount's target.
    nonisolated static func mountScanScopes(command: String, hostBase: URL) -> [String] {
        let prefix = minisMountsLinuxDir + "/"
        guard command.contains(prefix) else { return [] }
        let mountsHost = hostBase.appendingPathComponent("mounts", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: mountsHost.path) else { return [] }
        let stops = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\";|&<>()`$*?[]{}"))
        var scopes: [String] = []
        // Longest names first, so "Docs 2" wins over "Docs".
        for name in names.sorted(by: { $0.count > $1.count }) {
            let head = prefix + name
            var searchFrom = command.startIndex
            while let r = command.range(of: head, range: searchFrom..<command.endIndex) {
                searchFrom = r.upperBound
                var sub = ""
                var i = r.upperBound
                if i < command.endIndex {
                    // "/var/minis/mounts/Docs" must not match inside ".../Docs 2".
                    guard let u = command[i].unicodeScalars.first, u == "/" || stops.contains(u) else { continue }
                    while i < command.endIndex, let u = command[i].unicodeScalars.first, !stops.contains(u) {
                        sub.append(command[i]); i = command.index(after: i)
                    }
                }
                while sub.hasSuffix("/") { sub.removeLast() }
                let parts = sub.split(separator: "/").map(String.init)
                guard !parts.contains("..") else { continue }
                let scope = parts.isEmpty ? head : head + "/" + parts.joined(separator: "/")
                if !scopes.contains(scope) { scopes.append(scope) }
            }
        }
        // A scope inside another one is already covered.
        return scopes.filter { s in !scopes.contains { $0 != s && s.hasPrefix($0 + "/") } }
    }

    /// [GH #460] Snapshot the local /var/minis tree and the given mount
    /// scopes, off the main thread, in at most `minisSnapshotBudget`.
    ///
    /// Before this, the snapshot ran on the main actor and followed every
    /// entry of /var/minis/mounts with fileExists / resolvingSymlinksInPath,
    /// i.e. a stat on each SMB / iCloud mount's root before and after every
    /// shell command; a slow mount blocked the main thread until the
    /// watchdog killed the app. Now:
    /// - local tree: the enumerator's prefetched keys are used, nothing is
    ///   re-stat'ed, and /var/minis/mounts is skipped;
    /// - mounts: only `scopes` (see `mountScanScopes`). With
    ///   `resolveScopes` (the snapshot before the command) each scope is
    ///   narrowed to its deepest existing directory, and the result's
    ///   `mountScopes` is what the snapshot after the command must scan.
    nonisolated static func takeMinisSnapshot(
        hostBase: URL, scopes: [String], resolveScopes: Bool
    ) async -> MinisFileSnapshot {
        let state = MinisSnapshotState(scopes: scopes)
        let deadline = Date().addingTimeInterval(minisSnapshotBudget)
        return await withCheckedContinuation { (cont: CheckedContinuation<MinisFileSnapshot, Never>) in
            state.continuation = cont
            // userInitiated: the tool result waits on this scan.
            DispatchQueue.global(qos: .userInitiated).async {
                scanMinisSnapshot(hostBase: hostBase, scopes: scopes, resolveScopes: resolveScopes,
                                  deadline: deadline, state: state)
                state.finish()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + minisSnapshotBudget) {
                state.finish()
            }
        }
    }

    /// Worker side of `takeMinisSnapshot`; may outlive the caller's wait.
    nonisolated private static func scanMinisSnapshot(
        hostBase: URL, scopes: [String], resolveScopes: Bool, deadline: Date, state: MinisSnapshotState
    ) {
        state.setScannedOnMain(pthread_main_np() != 0)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let keySet = Set(keys)

        // Every file under `root`, keyed by `linuxRoot` + its relative path.
        // Symlinks are not followed, except a local one outside the mounts
        // directory pointing at a file (kept as before).
        func walk(_ root: URL, linuxRoot: String, skipMounts: Bool) -> Bool {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return true }
            // The enumerator hands back URLs under the root's real path
            // (/var → /private/var), so strip that, resolved once here with
            // realpath(3): resolvingSymlinksInPath drops a leading /private
            // again and would not match.
            var rootPaths = [root.resolvingSymlinksInPath().path, root.path]
            if let real = realpath(root.path, nil) {
                rootPaths.insert(String(cString: real), at: 0)
                free(real)
            }
            var found: [String: Date] = [:]
            var complete = true
            while let obj = enumerator.nextObject() {
                if Date() >= deadline { complete = false; break }
                guard let url = obj as? URL else { continue }
                let path = url.path
                guard let rootPath = rootPaths.first(where: { path.hasPrefix($0 + "/") }) else { continue }
                let rel = String(path.dropFirst(rootPath.count))
                if skipMounts, rel == "/mounts" { enumerator.skipDescendants(); continue }
                let values = try? url.resourceValues(forKeys: keySet)
                if values?.isSymbolicLink == true {
                    guard skipMounts else { continue }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
                } else if values?.isDirectory == true {
                    continue
                }
                found[linuxRoot + rel] = values?.contentModificationDate ?? .distantPast
            }
            state.add(found)
            return complete
        }

        if walk(hostBase, linuxRoot: minisLinuxBaseDir, skipMounts: true) {
            state.markDone("")
        }

        for scope in scopes {
            if Date() >= deadline { return }
            var linuxScope = scope
            if resolveScopes {
                // Deepest existing directory of what the command named: a
                // file it is about to create has no node yet, so its parent
                // directory is what the snapshot after the command compares.
                var isDir: ObjCBool = false
                while linuxScope.count > minisMountsLinuxDir.count + 1 {
                    let host = hostBase.appendingPathComponent(String(linuxScope.dropFirst(minisLinuxBaseDir.count + 1)))
                    if fm.fileExists(atPath: host.path, isDirectory: &isDir), isDir.boolValue { break }
                    linuxScope = (linuxScope as NSString).deletingLastPathComponent
                }
                guard linuxScope.count > minisMountsLinuxDir.count + 1 else { state.drop(scope); continue }
                state.resolve(scope, to: linuxScope)
            }
            let host = hostBase.appendingPathComponent(String(linuxScope.dropFirst(minisLinuxBaseDir.count + 1)))
                .resolvingSymlinksInPath()
            if walk(host, linuxRoot: linuxScope, skipMounts: false) {
                state.markDone(scope)
            }
        }
    }

    /// Resolve a minis:// URL string to a host filesystem URL.
    /// Global dirs (memory/skills/shared) live in the App Group container;
    /// session dirs live under minisPersistentBase/<sessionId>/<host>/.
    private func resolveMinisURL(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString), url.scheme == "minis",
              let host = url.host else { return nil }
        // Tolerate double-encoded links. Prefer a variant that exists on disk;
        // otherwise return the first (single-decoded) so the write path still
        // gets a valid destination for a not-yet-created file.
        // [T-fix-double-encoding]
        let base: URL
        switch host {
        case "memory": base = Self.minisMemoryPersistentDir
        case "skills": base = Self.minisSkillsPersistentDir
        case "shared": base = Self.minisSharedPersistentDir
        case "mcp-servers": base = Self.minisMcpServersPersistentDir
        case "docs":  // [DOC-261103-01] readable before the shell has mounted it
            MinisManual.syncIfNeeded()
            base = MinisManual.hostDir
        default:
            guard let sid = fsSessionId else { return nil }
            base = Self.minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true)
                .appendingPathComponent(host, isDirectory: true)
        }
        let subPaths = MinisURLPathDecoding.subPathCandidates(for: url)
        let candidates = subPaths.map { base.appendingPathComponent($0) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
            ?? candidates.first
    }

    /// Convert a Linux path under /var/minis/ to a minis:// URL, or nil if not under /var/minis/.
    func linuxPathToMinisURL(_ path: String) -> String? {
        let prefix = "/var/minis/"
        guard path.hasPrefix(prefix) else { return nil }
        let rest = String(path.dropFirst(prefix.count))  // "attachments/foo.png"
        guard let slashIdx = rest.firstIndex(of: "/") else { return nil }
        let namespace = String(rest[rest.startIndex..<slashIdx])
        let filename = String(rest[rest.index(after: slashIdx)...])  // "foo.png"
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
        return "minis://\(namespace)/\(encoded)"
    }

    /// Resolve a Linux path for direct file reads (read_image, file_read, file_write).
    /// For /var/minis/ paths, queries ISHExecutionCoordinator's active bind mount table
    /// to get the actual host URL, avoiding races when mounts switch between concurrent sessions.
    /// Falls back to resolveHostPath for non-/var/minis/ paths (e.g. /tmp, /root).
    func resolvePathForDirectRead(_ linuxPath: String) async -> URL? {
        if linuxPath.hasPrefix("/var/minis/") || linuxPath == "/var/minis" {
            // [FIX-261107-23] This loop's own sandbox, not whichever session
            // was mounted last: with sub agents running in parallel the
            // global one belonged to another chat.
            if let resolved = await ISHExecutionCoordinator.shared.hostURL(for: linuxPath, sessionId: fsSessionId) {
                let exists = FileManager.default.fileExists(atPath: resolved.path)
                logger.notice("📂[RESOLVE] \(linuxPath) → \(resolved.path) exists=\(exists) sid=\(self.sessionId ?? "nil")")
                if exists { return resolved }
                // Mount table returned a stale path — fall through to session/rootfs fallbacks
                logger.notice("📂[RESOLVE] stale mount entry, trying fallbacks…")
            }
            // Mount table has no entry — fall back to resolveMinisURL with self.sessionId
            // [T-minisurl-wrong-active-session] This calls the INSTANCE
            // overload above (String argument), which already scopes session
            // hosts to self.sessionId — do not route it through the static
            // resolver, whose activeSessionId fallback is the frontmost-UI
            // session and wrong for background agent loops.
            if let minisURL = linuxPathToMinisURL(linuxPath),
               let resolved = resolveMinisURL(minisURL) {
                let exists = FileManager.default.fileExists(atPath: resolved.path)
                logger.notice("📂[RESOLVE-sessionFallback] \(linuxPath) → \(resolved.path) exists=\(exists) sid=\(self.sessionId ?? "nil")")
                // [FIX-261107-23] A sub agent's files saved before the fix
                // are in its own folder, not its parent's.
                if !exists, let own = sessionId, own != fsSessionId,
                   let legacy = MinisFsRouter.shared.hostURL(forGuest: linuxPath, sid: own),
                   FileManager.default.fileExists(atPath: legacy.path) {
                    logger.notice("📂[RESOLVE-childLegacy] \(linuxPath) → \(legacy.path)")
                    return legacy
                }
                return resolved
            }
        }
        let fallback = resolveHostPath(linuxPath)
        let exists = fallback.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        logger.notice("📂[RESOLVE-hostPath] \(linuxPath) → hostPath=\(fallback?.path ?? "nil") exists=\(exists)")
        return fallback
    }

    /// Resolve a minis:// URL or /var/minis/ Linux path for direct reads.
    /// Unifies both URL schemes into a single async resolution path.
    func resolveMinisPath(_ pathOrURL: String) async -> URL? {
        if pathOrURL.hasPrefix("minis://") {
            // Convert minis:// URL to Linux path, then resolve via mount table
            guard let url = URL(string: pathOrURL), let host = url.host else { return nil }
            let subPath = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
            let linuxPath = "/var/minis/\(host)" + (subPath.isEmpty ? "" : "/\(subPath)")
            return await resolvePathForDirectRead(linuxPath)
        }
        return await resolvePathForDirectRead(pathOrURL)
    }

    /// Resolve a Linux path (e.g. /tmp/test.py) to the host URL under data/.
    /// Returns nil for invalid paths.
    func resolveHostPath(_ linuxPath: String) -> URL? {
        guard linuxPath.hasPrefix("/"), !linuxPath.contains("..") else { return nil }
        // Strip leading / — fix_path() convention from iSH
        let relative = String(linuxPath.dropFirst())
        if relative.isEmpty {
            return RootfsManager.shared.dataPath
        }
        return RootfsManager.shared.dataPath.appendingPathComponent(relative)
    }

    /// Ensure a path exists in meta.db so iSH can see it.
    /// SQLITE_TRANSIENT tells SQLite to copy blob data immediately.
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Bind a Linux path as a blob to a prepared statement parameter.
    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    /// Creates entries in both `stats` and `paths` tables if missing.
    func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool) {
        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Check if path already exists
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)

        if sqlite3_step(checkStmt) == SQLITE_ROW {
            return // Already exists in meta.db
        }

        // Build 16-byte ish_stat blob: mode(u32) + uid(u32) + gid(u32) + rdev(u32)
        // Regular file: S_IFREG | 0644 = 0o100644
        // Directory:    S_IFDIR | 0755 = 0o040755
        let mode: UInt32 = isDirectory ? 0o040755 : 0o100644
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = mode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        // Insert stat
        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        // Insert path with last_insert_rowid() as inode
        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    /// Ensure all ancestor directories of a path exist in meta.db.
    func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        // Create from root towards leaf
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    /// file_write: register the written file and its whole parent chain in
    /// meta.db. [FIX-261027-05] FileToolIO.writeData creates a missing parent
    /// on the host even without `create_dirs`, and this used to register the
    /// parents only when `create_dirs` was set - and then passed the parent,
    /// so the parent itself was left out. A host directory with no meta.db row
    /// is a ghost in the guest: `ls` skips it, `stat` says ENOENT, `mkdir`
    /// says EEXIST, yet the file inside reads fine. Registering is idempotent,
    /// so it runs on every write, which also repairs a ghost left by an older
    /// build the next time a file is written there. Mounted folders are bound
    /// into the guest, not stored in fakefs, so they get no parent rows (as in
    /// the shell snapshot path); their file row is unchanged.
    func registerWrittenFileInMetaDB(_ linuxPath: String) {
        if !linuxPath.hasPrefix(Self.minisMountsLinuxDir + "/") {
            ensureParentDirsInMetaDB(for: linuxPath)
        }
        ensureFakefsMetadata(for: linuxPath, isDirectory: false)
    }

    /// Execute a file_read tool call via direct FileManager access.
    func executeFileRead(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String else {
            return FileToolResult(output: "Error: Missing required 'path' parameter", success: false)
        }

        // [T-netmount-p2] A network disk is read through its Go mount object;
        // its directory in the rootfs is only an empty mount point.
        var remoteData: Data?
        var remote: NetworkFileSlice?
        if case .remote(let entry, let inner) = Self.networkRoute(forToolPath: path) {
            // [T-netmount-read-window] Fetch only what this call returns, not a
            // fixed 16 MB prefix: tail reads from the end, head stops once the
            // asked lines (or max_length) are there.
            let ask = NetworkFileWindow.Request(
                tail: ((dict["direction"] as? String)?.lowercased() ?? "head") == "tail",
                offset: max(1, (dict["offset"] as? Int) ?? 1),
                lines: dict["lines"] as? Int,
                maxChars: min((dict["max_length"] as? Int) ?? Self.kMaxToolResultChars, 80_000))
            switch await Self.readNetworkFile(entry, path: inner, toolPath: path, request: ask, limit: Self.networkFileReadLimit) {
            case .failure(let message):
                return FileToolResult(output: message, success: false)
            case .success(let slice):
                remote = slice
                remoteData = slice.data
                if !slice.fromStart || !slice.toEOF {
                    AppLogger(category: "FileTool").info("[FileTool] network file \(path): read \(slice.data.count) of \(slice.fileSize) bytes (fromStart=\(slice.fromStart) toEOF=\(slice.toEOF))")
                }
            }
        }
        let hostURL: URL
        if remoteData != nil {
            hostURL = URL(fileURLWithPath: "/dev/null")  // unused for a network file
        } else if let resolved = await resolvePathForDirectRead(path) {
            hostURL = resolved
        } else {
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }

        let offset = max(1, (dict["offset"] as? Int) ?? 1)
        let maxLines = dict["lines"] as? Int  // nil means no line limit
        // T-FILEREAD-CAP: hard upper bound on returned content length.
        // Pre-cap, the agent could ask for `max_length=1_000_000` and we'd
        // happily inline a 400 KB base64 image into a tool_result —
        // observed on Android as a 43 s StaticLayout / LineBreaker stall
        // when that 800 KB string later renders as a single message bubble.
        // Mirror the Android FileReadTool 80 KB cap so both platforms refuse
        // the same oversized reads regardless of the agent-supplied value.
        let kMaxFileReadChars = 80_000
        let requested = (dict["max_length"] as? Int) ?? Self.kMaxToolResultChars
        let maxLength = min(requested, kMaxFileReadChars)
        let direction = (dict["direction"] as? String)?.lowercased() ?? "head"

        guard remoteData != nil || FileManager.default.fileExists(atPath: hostURL.path) else {
            return FileToolResult(output: "Error: No such file: \(path)", success: false)
        }

        // [T-filetool-io-offmain] Read off the main thread with a timeout; an
        // iCloud file is downloaded first and read under file coordination.
        // A plain read() of a not-yet-downloaded iCloud file froze the main
        // thread until the watchdog killed the app (see FileToolIO).
        let fileData: Data
        if let remoteData {
            fileData = remoteData
        } else {
            do {
                fileData = try await FileToolIO.run("Reading \(path)", url: hostURL) { try FileToolIO.readData(hostURL, cancellation: $0) }
            } catch let ioError as FileToolIO.IOError {
                AppLogger(category: "FileTool").warning("[FileTool] read failed path=\(path): \(ioError)")
                return FileToolResult(output: "Error reading \(path): \(ioError)", success: false)
            } catch {
                return FileToolResult(output: "Error reading \(path): \(error.localizedDescription)", success: false)
            }
        }

        // Check for binary content (null bytes in first 512 bytes)

        let sampleSize = min(fileData.count, 512)
        let sample = fileData.prefix(sampleSize)
        if sample.contains(0) {
            let hexPreview = fileData.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            return FileToolResult(
                output: "[\(path) | \(fileData.count) bytes | binary file]\nHex preview: \(hexPreview)",
                success: true
            )
        }

        guard let fullText = String(data: fileData, encoding: .utf8) else {
            return FileToolResult(output: "Error: \(path) is not valid UTF-8 text", success: false)
        }

        var allLines = fullText.components(separatedBy: "\n")
        // A network head read that stopped before EOF ends on a newline (see
        // NetworkFileWindow): its trailing "" is not a line of the file.
        let partialHead = remote.map { $0.fromStart && !$0.toEOF } ?? false
        let partialTail = remote.map { !$0.fromStart } ?? false
        if partialHead, allLines.count > 1, allLines.last == "" { allLines.removeLast() }
        if partialHead, offset > allLines.count {
            return FileToolResult(output: "Error: offset \(offset) is past the first \(fileData.count) bytes file_read reads of a network file (\(path), \(remote?.fileSize ?? 0) bytes). Read that part in the shell instead, e.g. sed -n '\(offset),+\(maxLines ?? 100)p' \(path)", success: false)
        }
        let totalLines = allLines.count

        // Apply offset/direction and line limit
        let selectedLines: ArraySlice<String>
        let displayStart: Int  // 1-based line number of first returned line
        let displayEnd: Int    // 1-based line number of last returned line

        if direction == "tail" {
            let lineLimit = maxLines ?? allLines.count
            let sliced = allLines.suffix(lineLimit)
            selectedLines = sliced
            displayStart = allLines.count - sliced.count + 1
            displayEnd = allLines.count
        } else {
            let startIdx = min(offset - 1, allLines.count)
            let lineLimit = maxLines ?? (allLines.count - startIdx)
            let endIdx = min(startIdx + lineLimit, allLines.count)
            selectedLines = allLines[startIdx..<endIdx]
            displayStart = startIdx + 1
            displayEnd = endIdx
        }
        var content = selectedLines.joined(separator: "\n")

        // Apply max_length truncation.
        //
        // [T-fileread-truncation-header] The header used to keep reporting the
        // line range chosen BEFORE this truncation, so a 1324-line file cut at
        // 80 000 chars still announced "showing lines 1-1324 of 1324" — the
        // agent read that as "the whole file arrived" and never paged on. The
        // `(truncated at N chars)` note contradicted the range right next to
        // it, and offered nothing actionable.
        //
        // So the truncated branch now recomputes which lines actually survived
        // and hands back the offset to resume from. Everything here is inside
        // `content.count > maxLength`; the untruncated path is byte-identical
        // to before.
        var wasTruncated = false
        var effectiveStart = displayStart
        var effectiveEnd = displayEnd
        var nextOffset: Int?
        if content.count > maxLength {
            wasTruncated = true
            if direction == "tail" {
                // tail means "the end of the file". Taking a prefix here threw
                // away the very lines that were asked for and returned the
                // start of the tail window instead.
                content = String(content.suffix(maxLength))
                // Drop a leading partial line so the first line is whole.
                if let firstNewline = content.firstIndex(of: "\n"),
                   content.distance(from: content.startIndex, to: firstNewline) < content.count - 1 {
                    content = String(content[content.index(after: firstNewline)...])
                }
                effectiveStart = displayEnd - content.components(separatedBy: "\n").count + 1
                // No next_offset for tail: paging forward from the end of the
                // file is meaningless, and inventing one would send the agent
                // somewhere it did not ask to go.
            } else {
                content = String(content.prefix(maxLength))
                // Back off to the last complete line. A half-line would either
                // be re-read whole on the next page (duplicated) or silently
                // stitched onto the next chunk (corrupted).
                if let lastNewline = content.lastIndex(of: "\n") {
                    content = String(content[content.startIndex..<lastNewline])
                }
                effectiveEnd = displayStart + content.components(separatedBy: "\n").count - 1
                if effectiveEnd < totalLines || partialHead { nextOffset = effectiveEnd + 1 }
            }
        }
        // The file goes on past what was read: there is always a next page.
        if partialHead, nextOffset == nil, direction != "tail" { nextOffset = effectiveEnd + 1 }

        var rangeInfo = "showing lines \(effectiveStart)-\(effectiveEnd) of \(totalLines)"
        var header = "[\(path) | \(fileData.count) bytes | \(totalLines) lines | \(rangeInfo)"
        if let remote, partialHead || partialTail {
            // [T-netmount-read-window] Only part of a network file was read:
            // never claim a total line count, and say where the part is.
            let shown = effectiveEnd - effectiveStart + 1
            rangeInfo = partialTail
                ? "showing the last \(shown) lines (read from the end; earlier lines not counted)"
                : "showing lines \(effectiveStart)-\(effectiveEnd) of at least \(totalLines) (file continues)"
            header = "[\(path) | \(remote.fileSize) bytes, network file | \(rangeInfo)"
            if !wasTruncated, let nextOffset { header += " | next_offset=\(nextOffset)" }
        }
        if wasTruncated {
            header += " | truncated at \(maxLength) chars"
            if let nextOffset {
                // Named to match the tool's own `offset` parameter so the model
                // can copy it straight into the next call.
                header += ", next_offset=\(nextOffset)"
            } else {
                header += ", retry with a smaller lines value"
            }
        }
        header += "]"

        var output = "\(header)\n\(content)"
        if let minisURL = linuxPathToMinisURL(path) {
            output += "\nminis_url: \(minisURL)"
        }
        return FileToolResult(output: output, success: true)
    }

    /// Execute a file_write tool call via direct FileManager + meta.db update.
    func executeFileWrite(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String,
              let content = dict["content"] as? String else {
            return FileToolResult(output: "Error: Missing required 'path' and/or 'content' parameters", success: false)
        }

        #if DEBUG
        print("[FileWrite] ▶ START path=\(path) sessionId=\(self.sessionId ?? "<nil>") contentBytes=\(content.utf8.count)")
        #endif

        // [T-offload-placeholder-write-guard issue #374] Refuse to write an
        // offload placeholder as file content. Offloading rewrites a historical
        // file_write's `content` to the stub, so a re-issued call carries the
        // reference instead of the body and would overwrite the real file with
        // it. The main gate is in +ConcurrentTools.swift before dispatch; this
        // is defense-in-depth for every other caller of this handler (debug
        // RPCs, sub-agent tool paths) so the check cannot be routed around.
        if let offloadRefusal = Self.offloadPlaceholderRefusal(
            field: "content", value: content, path: path
        ) {
            return offloadRefusal
        }
        if let refusal = Self.networkMountWriteRefusal(path: path) { return refusal }  // [T-netmount-p2]
        if let manual = MinisManual.writeRefusal(path: path) {  // [DOC-261103-01]
            return FileToolResult(output: manual, success: false)
        }

        // Pre-reject writes to read-only mounts using the Linux path directly.
        // This avoids the firmlink / symlink / case-sensitivity pitfalls of
        // comparing resolved host URLs, and catches the bypass regardless of
        // which branch `resolvePathForDirectRead` takes below.
        if MountedFolderCoordinator.isLinuxPathUnderReadOnlyMount(path) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        // If the target is under /var/minis/mounts/ (user-mounted external
        // folders bind-mounted by iSH), the mount table may not yet be
        // populated for this session — `performMount` only runs lazily when
        // the first shell command executes. Without this prime, `hostURL(for:)`
        // returns nil and we fall back to `resolveHostPath` which writes to
        // the fakefs data/ directory, silently diverging from the real host
        // folder. Force a mount prime here so the lookup hits the real path.
        if path.hasPrefix("/var/minis/mounts/"), let sid = self.sessionId {
            #if DEBUG
            let beforeSnap = await ISHExecutionCoordinator.shared.debugMountSnapshot()
            print("[FileWrite] ensureMounted BEFORE sid=\(sid) mountedSid=\(beforeSnap.sessionId ?? "<nil>") mountedPaths.count=\(beforeSnap.paths.count) keys=\(Array(beforeSnap.paths.keys))")
            #endif
            await ISHExecutionCoordinator.shared.ensureMounted(for: sid)
            #if DEBUG
            let afterSnap = await ISHExecutionCoordinator.shared.debugMountSnapshot()
            print("[FileWrite] ensureMounted AFTER sid=\(sid) mountedSid=\(afterSnap.sessionId ?? "<nil>") mountedPaths.count=\(afterSnap.paths.count) keys=\(Array(afterSnap.paths.keys))")
            for (k, v) in afterSnap.paths {
                print("[FileWrite]   mount[\(k)] -> \(v.path)")
            }
            #endif
        } else {
            #if DEBUG
            if path.hasPrefix("/var/minis/mounts/") {
                print("[FileWrite] ensureMounted SKIPPED path=\(path) — sessionId is nil")
            }
            #endif
        }

        // Write-specific resolution for /var/minis/mounts/ targets:
        // `resolvePathForDirectRead` gates its mount-table result on
        // `fileExists(resolved)` — fine for reads, wrong for writes because a
        // brand-new file doesn't exist yet. That gate silently falls through
        // to `resolveMinisURL` which returns a per-session fake path
        // (`minisPersistentBase/<sid>/mounts/...`) that's not inside the
        // fakefs `data/` dir, so the defense-in-depth check below also misses
        // it and the write "succeeds" to a location nobody sees.
        //
        // For writes we want the mount-table URL even when the target file
        // doesn't exist yet — the parent directory will be `mkdir -p`'d below,
        // and the file will be created at the real host path (bind-mounted
        // into iSH and visible in iOS Files).
        let hostURL: URL?
        if path.hasPrefix("/var/minis/mounts/") {
            let mountURL = await ISHExecutionCoordinator.shared.hostURL(for: path)
            #if DEBUG
            print("[FileWrite] hostURL(for:\(path)) → \(mountURL?.path ?? "<nil>")")
            #endif
            if let mountURL {
                hostURL = mountURL
                logger.notice("📂[RESOLVE-write] \(path) → \(mountURL.path) (mount table, unconditional for writes)")
                #if DEBUG
                print("[FileWrite] using MOUNT-TABLE URL: \(mountURL.path)")
                #endif
            } else {
                hostURL = await resolvePathForDirectRead(path)
                #if DEBUG
                print("[FileWrite] mount table miss, resolvePathForDirectRead → \(hostURL?.path ?? "<nil>")")
                #endif
            }
        } else {
            hostURL = await resolvePathForDirectRead(path)
            #if DEBUG
            print("[FileWrite] non-mounts path, resolvePathForDirectRead → \(hostURL?.path ?? "<nil>")")
            #endif
        }

        guard let hostURL else {
            #if DEBUG
            print("[FileWrite] ✗ ABORT hostURL is nil for path=\(path)")
            #endif
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }
        #if DEBUG
        print("[FileWrite] FINAL hostURL=\(hostURL.path)")
        #endif

        // Defense-in-depth: also check after host-URL resolution in case the
        // path didn't match the Linux-prefix form but still resolved into a
        // mounted folder.
        if MountedFolderCoordinator.isUnderReadOnlyMount(hostURL) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        let appendMode = (dict["append"] as? Bool) ?? false
        let createDirs = (dict["create_dirs"] as? Bool) ?? false

        guard let contentData = content.data(using: .utf8) else {
            return FileToolResult(output: "Error: Content is not valid UTF-8", success: false)
        }

        // Defense-in-depth: if the Linux path is under /var/minis/mounts/ but
        // the resolved hostURL landed anywhere other than the real external
        // folder (the fakefs `data/var/minis/mounts/` shadow, or a per-session
        // `minisPersistentBase/<sid>/mounts/` fallback path), the mount-table
        // lookup missed and we'd be writing to an orphan file invisible to
        // both iSH and the real host folder. Reject rather than silently
        // "succeed".
        if path.hasPrefix("/var/minis/mounts/") {
            let resolvedPath = hostURL.standardizedFileURL.path
            let fakefsMountsPrefix = RootfsManager.shared.dataPath
                .appendingPathComponent("var/minis/mounts").standardizedFileURL.path
            let sessionFallbackPrefix = Self.minisPersistentBase
                .standardizedFileURL.path
            #if DEBUG
            print("[FileWrite] defenseCheck resolved=\(resolvedPath)")
            print("[FileWrite] defenseCheck fakefsMountsPrefix=\(fakefsMountsPrefix)")
            print("[FileWrite] defenseCheck sessionFallbackPrefix=\(sessionFallbackPrefix)")
            print("[FileWrite] defenseCheck hitFakefs=\(resolvedPath.hasPrefix(fakefsMountsPrefix)) hitSessionFallback=\(resolvedPath.hasPrefix(sessionFallbackPrefix))")
            #endif
            if resolvedPath.hasPrefix(fakefsMountsPrefix)
                || resolvedPath.hasPrefix(sessionFallbackPrefix) {
                #if DEBUG
                print("[FileWrite] ✗ DEFENSE REJECT path=\(path) resolved=\(resolvedPath)")
                #endif
                return FileToolResult(
                    output: "Error: mount for \(path) is not active — the file would be written to an internal location invisible to both iSH and the real folder. Ensure the folder is mounted in Settings → Mount External Folders, then retry.",
                    success: false
                )
            }
        }

        // [T-filetool-io-offmain] Create the parent directory (if needed) and
        // write off the main thread with a timeout; an iCloud target is
        // written under file coordination. The directory is now created after
        // the read-only and mount checks above, not before them.
        do {
            try await FileToolIO.run("Writing \(path)", writes: true, url: hostURL) {
                try FileToolIO.writeData(contentData, to: hostURL, append: appendMode,
                                         createDirs: createDirs, cancellation: $0)
            }
            #if DEBUG
            print("[FileWrite] \(appendMode ? "APPENDED" : "WROTE") \(contentData.count) bytes to \(hostURL.path)")
            #endif
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] write failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error writing \(path): \(ioError)", success: false)
        } catch {
            #if DEBUG
            print("[FileWrite] ✗ WRITE ERROR path=\(path) url=\(hostURL.path) err=\(error.localizedDescription)")
            #endif
            return FileToolResult(output: "Error writing \(path): \(error.localizedDescription)", success: false)
        }

        registerWrittenFileInMetaDB(path)

        let bytesWritten = contentData.count
        let action = appendMode ? "Appended" : "Wrote"
        var result = "\(action) to \(path) (\(bytesWritten) bytes)"
        if let minisURL = linuxPathToMinisURL(path) {
            result += "\nminis_url: \(minisURL)"
        }
        return FileToolResult(output: result, success: true)
    }

    func executeFileEdit(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String,
              let oldString = dict["old_string"] as? String,
              let newString = dict["new_string"] as? String else {
            return FileToolResult(output: "Error: Missing required parameters (path, old_string, new_string)", success: false)
        }

        // [T-offload-placeholder-write-guard issue #374] See executeFileWrite.
        // Only the REPLACEMENT text is checked: a placeholder in `old_string` is
        // just a search that will not match, which is reported normally below.
        if let offloadRefusal = Self.offloadPlaceholderRefusal(
            field: "new_string", value: newString, path: path
        ) {
            return offloadRefusal
        }
        if let refusal = Self.networkMountWriteRefusal(path: path) { return refusal }  // [T-netmount-p2]
        if let manual = MinisManual.writeRefusal(path: path) {  // [DOC-261103-01]
            return FileToolResult(output: manual, success: false)
        }

        // Pre-reject edits to read-only mounts via Linux path first — immune
        // to firmlink / case-sensitivity issues that can hide mount membership.
        if MountedFolderCoordinator.isLinuxPathUnderReadOnlyMount(path) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        guard let hostURL = await resolvePathForDirectRead(path) else {
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }

        // Defense-in-depth after host-URL resolution.
        if MountedFolderCoordinator.isUnderReadOnlyMount(hostURL) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        guard FileManager.default.fileExists(atPath: hostURL.path) else {
            return FileToolResult(output: "Error: File does not exist: \(path). Use file_write to create new files.", success: false)
        }

        guard !oldString.isEmpty else {
            return FileToolResult(output: "Error: old_string must not be empty. Use file_write to create or overwrite files.", success: false)
        }

        let replaceAll = (dict["replace_all"] as? Bool) ?? false

        // [T-filetool-io-offmain] Read, match/replace and write back off the
        // main thread, with a timeout. An iCloud file is downloaded first and
        // edited under one coordinated read+write. This String(contentsOf:)
        // used to run on the main actor: on 2026-10-02 an edit of a mounted
        // Surge iCloud config blocked in read() for 75s and FrontBoard's
        // watchdog killed the app, twice. The matching code itself moved
        // unchanged into FileToolIO.applyEdit.
        let outcome: FileToolIO.EditOutcome
        do {
            outcome = try await FileToolIO.run("Editing \(path)", writes: true, url: hostURL) {
                try FileToolIO.editFile(hostURL, path: path, oldString: oldString, newString: newString,
                                        replaceAll: replaceAll, cancellation: $0)
            }
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] edit failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error editing \(path): \(ioError)", success: false)
        } catch {
            return FileToolResult(output: "Error editing \(path): \(error.localizedDescription)", success: false)
        }
        guard case let .edited(replacementCount, bytes, fuzzyNote) = outcome else {
            if case let .failed(message) = outcome {
                return FileToolResult(output: message, success: false)
            }
            return FileToolResult(output: "Error editing \(path)", success: false)
        }

        ensureFakefsMetadata(for: path, isDirectory: false)

        let replacements = replacementCount == 1 ? "1 replacement" : "\(replacementCount) replacements"
        var result = "Edited \(path) (\(replacements), \(bytes) bytes)"
        if let note = fuzzyNote {
            result += " — \(note)"
        }
        if let minisURL = linuxPathToMinisURL(path) {
            result += "\nminis_url: \(minisURL)"
        }
        return FileToolResult(output: result, success: true)
    }

}

// MARK: - Network mounts [T-netmount-p2]

extension AIChatViewModel {
    /// How much of a network file a tool reads at most (file_read shows at
    /// most 80 000 characters of it anyway; read_image needs the whole image).
    nonisolated static let networkFileReadLimit = 16 << 20

    enum NetworkToolRead {
        case success(NetworkFileSlice)
        case failure(String)
    }

    /// A tool's path argument (guest path or minis:// URL) → network mount.
    nonisolated static func networkRoute(forToolPath path: String) -> NetworkMountRoute {
        var guest = path
        if path.hasPrefix("minis://"), let url = URL(string: path), let host = url.host {
            guest = "/var/minis/\(host)" + url.path
        }
        return NetworkMountRoute.route(forGuestPath: guest)
    }

    /// Reads a network file for a tool, off the main thread. A failure is the
    /// tool's error text, ending with the mount's status summary (design §9-3).
    nonisolated static func readNetworkFile(_ entry: NetworkMountEntry, path inner: String, toolPath: String,
                                            request: NetworkFileWindow.Request, limit: Int) async -> NetworkToolRead {
        await Task.detached(priority: .userInitiated) { () -> NetworkToolRead in
            let size: Int64
            switch NetworkMountIO.stat(entry, path: inner) {
            case .failure(let f):
                return .failure(networkErrorText(entry, f, toolPath: toolPath))
            case .success(let item) where item.isDir:
                return .failure("Error: \(toolPath) is a directory. List it in the shell (ls \(toolPath)).")
            case .success(let item):
                size = item.size
            }
            let result = NetworkFileWindow.read(request: request, fileSize: size, limit: limit) {
                (offset: Int64, length: Int) -> Result<Data, NetworkMountFailure> in
                NetworkMountIO.readAt(entry, path: inner, offset: offset, length: length)
            }
            switch result {
            case .failure(let f): return .failure(networkErrorText(entry, f, toolPath: toolPath))
            case .success(let slice): return .success(slice)
            }
        }.value
    }

    nonisolated static func networkErrorText(_ entry: NetworkMountEntry, _ f: NetworkMountFailure, toolPath: String) -> String {
        if f.errno == 2 { return "Error: No such file: \(toolPath)" }
        return "Error reading \(toolPath).\n" + NetworkMountSummary.errorSummary(entry: entry, failure: f, status: NetworkMountIO.status(entry))
    }

    /// file_write / file_edit on a network disk: read-only (phase 1 and 2).
    nonisolated static func networkMountWriteRefusal(path: String) -> FileToolResult? {
        guard case .remote(let entry, _) = networkRoute(forToolPath: path) else { return nil }
        let summary = NetworkMountSummary.errorSummary(entry: entry, failure: NetworkMountFailure(errno: 30, cause: "none", message: ""), status: nil)
        return FileToolResult(output: "Error: \(path) is on a network disk, which is read-only (EROFS).\n\(summary)", success: false)
    }

    /// read_image and other readers that need a local file: copies a network
    /// file into Caches/netfs-copies and returns that URL, or the error text.
    nonisolated static func localCopyOfNetworkFile(_ entry: NetworkMountEntry, path inner: String, toolPath: String,
                                                   limit: Int = networkFileReadLimit) async -> (url: URL?, error: String?) {
        let result = await Task.detached(priority: .userInitiated) {
            NetworkMountIO.fetchCopy(entry, path: inner, limit: limit)
        }.value
        switch result {
        case .success(let url):
            return (url, nil)
        case .failure(.failure(let f)):
            return (nil, networkErrorText(entry, f, toolPath: toolPath))
        case .failure(.isDirectory):
            return (nil, "Error: \(toolPath) is a directory. List it in the shell (ls \(toolPath)).")
        case .failure(.tooLarge(let limit)):
            return (nil, "Error: \(toolPath) is larger than \(limit >> 20) MB. Copy it to /var/minis/workspace/ in the shell first.")
        case .failure(.write(let msg)):
            return (nil, "Error reading \(toolPath): \(msg)")
        }
    }

    /// [T-netmount-p2] The status lines for network disks that show up failing
    /// in a shell command's output, or nil.
    nonisolated static func networkMountShellHint(_ output: String) -> String? {
        let hits = NetworkMountShellHint.failures(in: output, entries: NetworkMountStore.shared.snapshot)
        let lines = hits.compactMap { NetworkMountShellHint.hint(entry: $0.entry, errnoText: $0.text, status: NetworkMountIO.status($0.entry)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

// BEGIN network-file-window
/// [T-netmount-read-window] What file_read fetches of a network file. It used
/// to read a fixed 16 MB prefix and slice lines locally: `tail` of a 100 MB log
/// returned lines from around 16 MB labelled as the end, an offset past 16 MB
/// came back empty (looking like EOF), a cut inside a UTF-8 character failed
/// the whole read, and a 50-line head still downloaded 16 MB.
struct NetworkFileSlice: Equatable {
    var data: Data
    /// Starts at byte 0 (line numbers are real).
    var fromStart: Bool
    /// Ends at the end of the file (the line count is the file's).
    var toEOF: Bool
    var fileSize: Int64
}

enum NetworkFileWindow {
    struct Request: Equatable {
        var tail: Bool
        var offset: Int
        var lines: Int?
        var maxChars: Int
    }

    static let chunk = 1 << 20
    static let firstTailWindow = 256 << 10

    /// `readAt(offset, length)` returns up to `length` bytes (fewer at EOF).
    static func read<E: Error>(request q: Request, fileSize: Int64, limit: Int,
                               readAt: (Int64, Int) -> Result<Data, E>) -> Result<NetworkFileSlice, E> {
        if q.tail && fileSize > 0 {
            var window = min(Int64(firstTailWindow), fileSize)
            while true {
                let start = max(0, fileSize - window)
                let got: Data
                switch readAt(start, Int(fileSize - start)) {
                case .failure(let e): return .failure(e)
                case .success(let d): got = d
                }
                let atStart = start == 0
                if atStart || window >= Int64(limit) || tailIsEnough(got, lines: q.lines, maxChars: q.maxChars) {
                    let body = atStart ? got : dropLeadingPartialLine(trimLeadingContinuation(got))
                    return .success(NetworkFileSlice(data: body, fromStart: atStart, toEOF: true, fileSize: fileSize))
                }
                window = min(window * 4, Int64(limit), fileSize)
            }
        }
        // head (or a tail whose size is unknown: read from the start).
        var data = Data()
        var eof = false
        while data.count < limit {
            let want = min(chunk, limit - data.count)
            switch readAt(Int64(data.count), want) {
            case .failure(let e): return .failure(e)
            case .success(let d):
                data.append(d)
                if d.count < want { eof = true }
            }
            if eof || (!q.tail && headIsEnough(data, offset: q.offset, lines: q.lines, maxChars: q.maxChars)) { break }
        }
        if fileSize > 0 && Int64(data.count) >= fileSize { eof = true }
        if !eof { data = cutAfterLastNewline(trimIncompleteUTF8Tail(data)) }
        return .success(NetworkFileSlice(data: data, fromStart: true, toEOF: eof, fileSize: max(fileSize, Int64(data.count))))
    }

    static func newlineCount(_ d: Data) -> Int { d.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) } }

    /// head is complete once the asked lines end in a newline, or - with no line
    /// limit - once more than max_length characters' worth of bytes (4 per
    /// character at most) follow the offset line.
    static func headIsEnough(_ d: Data, offset: Int, lines: Int?, maxChars: Int) -> Bool {
        if let lines { return newlineCount(d) >= offset - 1 + max(lines, 0) }
        var seen = 0
        var from = d.startIndex
        if offset > 1 {
            guard let i = d.indices.first(where: { d[$0] == 0x0A && { seen += 1; return seen == offset - 1 }() }) else { return false }
            from = d.index(after: i)
        }
        return d.distance(from: from, to: d.endIndex) > maxChars * 4
    }

    /// tail is complete once the window holds the asked lines whole (one more
    /// newline than lines), or - with no line limit - max_length characters.
    static func tailIsEnough(_ d: Data, lines: Int?, maxChars: Int) -> Bool {
        if let lines { return newlineCount(d) >= max(lines, 0) + 1 }
        return d.count > maxChars * 4
    }

    /// A read that stopped inside a UTF-8 character: drop its first bytes.
    static func trimIncompleteUTF8Tail(_ d: Data) -> Data {
        guard !d.isEmpty else { return d }
        var i = d.endIndex
        var back = 0
        while i > d.startIndex, back < 4 {
            i = d.index(before: i); back += 1
            let b = d[i]
            if b & 0xC0 == 0x80 { continue }            // continuation byte
            let need = b < 0x80 ? 1 : (b & 0xE0 == 0xC0 ? 2 : (b & 0xF0 == 0xE0 ? 3 : (b & 0xF8 == 0xF0 ? 4 : 1)))
            return back < need ? d[d.startIndex..<i] : d
        }
        return d
    }

    /// A window that starts inside a UTF-8 character: drop its trailing bytes.
    static func trimLeadingContinuation(_ d: Data) -> Data {
        var i = d.startIndex
        var n = 0
        while i < d.endIndex, n < 3, d[i] & 0xC0 == 0x80 { i = d.index(after: i); n += 1 }
        return d[i...]
    }

    /// A window that starts mid-line: begin after its first newline.
    static func dropLeadingPartialLine(_ d: Data) -> Data {
        guard let nl = d.firstIndex(of: 0x0A) else { return d }
        return d[d.index(after: nl)...]
    }

    /// A head that stopped before EOF: keep whole lines only.
    static func cutAfterLastNewline(_ d: Data) -> Data {
        guard let nl = d.lastIndex(of: 0x0A) else { return d }
        return d[d.startIndex...nl]
    }
}
// END network-file-window

/// [GH #460] Shared by a snapshot's worker and its caller. The first
/// `finish()` - the worker returning, or the budget running out - answers the
/// caller with what was collected so far; a later one does nothing.
final class MinisSnapshotState: @unchecked Sendable {
    private let lock = NSLock()
    private let order: [String]
    private var files: [String: Date] = [:]
    private var pending: Set<String>
    private var resolved: [String: String] = [:]
    private var dropped: Set<String> = []
    private var scannedOnMain = false
    var continuation: CheckedContinuation<AIChatViewModel.MinisFileSnapshot, Never>?

    init(scopes: [String]) {
        order = scopes
        pending = Set(scopes).union([""])
    }

    func add(_ found: [String: Date]) {
        lock.lock(); defer { lock.unlock() }
        files.merge(found) { $1 }
    }

    func markDone(_ scope: String) {
        lock.lock(); defer { lock.unlock() }
        pending.remove(scope)
    }

    /// The command named a path with no existing directory on the mount.
    func drop(_ scope: String) {
        lock.lock(); defer { lock.unlock() }
        pending.remove(scope)
        dropped.insert(scope)
    }

    func setScannedOnMain(_ onMain: Bool) {
        lock.lock(); defer { lock.unlock() }
        scannedOnMain = onMain
    }

    func resolve(_ scope: String, to linuxPath: String) {
        lock.lock(); defer { lock.unlock() }
        resolved[scope] = linuxPath
    }

    func finish() {
        lock.lock()
        guard let cont = continuation else { lock.unlock(); return }
        continuation = nil
        var snapshot = AIChatViewModel.MinisFileSnapshot()
        snapshot.files = files
        snapshot.scannedOnMain = scannedOnMain
        var scopes: [String] = []
        for scope in order where !dropped.contains(scope) {
            let s = resolved[scope] ?? scope
            if !scopes.contains(s) { scopes.append(s) }
        }
        snapshot.mountScopes = scopes
        snapshot.incompleteScopes = Set(pending.map { $0.isEmpty ? "" : (resolved[$0] ?? $0) })
        lock.unlock()
        cont.resume(returning: snapshot)
    }
}
