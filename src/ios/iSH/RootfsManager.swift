//
//  RootfsManager.swift
//  MinisApp
//
//  Manages Alpine Linux rootfs installation and paths
//

import Foundation
import Compression
import SQLite3

class RootfsManager {
    static let shared = RootfsManager()
    private let logger = AppLogger(category: "RootfsManager")

    /// [T-mcp-cli-help-and-readonly-ios] Guest path of the bundled minis-mcp-cli
    /// Python lib. Its files are mounted read-only (see applyDefaultMountOverlay).
    private static let mcpCliLibDir = "/usr/local/lib/minis-mcp-cli"
    private static let mcpCliLibPrefix = "/usr/local/lib/minis-mcp-cli/"

    /// [T-rootfs-reset-terminal-crash] Set once `reset()` deletes the rootfs
    /// directory from disk. The `ISHKernel` singleton boots exactly once per
    /// process and irreversibly becomes PID 1 via `become_first_process()`, so
    /// after a reset it is still `isBooted == true` but its fakefs is mounted
    /// against a `data/`/`meta.db` tree that no longer exists on disk. Reusing
    /// that stale mount (skipping install+boot because `isBooted` is true)
    /// crashes on the next `executeCommand`. Once this flag is set, the terminal
    /// must refuse to start a shell until the app is relaunched — there is no
    /// in-process way to un-boot or re-mount the kernel. Never cleared within a
    /// process lifetime; it is reset naturally on the next cold launch.
    private(set) var didResetWhileBooted = false

    private init() {}

    var rootfsPath: URL {
        let documents = AppDirectories.documents
        return documents.appendingPathComponent("alpine-rootfs")
    }

    var dataPath: URL {
        return rootfsPath.appendingPathComponent("data")
    }

    /// Current rootfs architecture tag — change this when switching guest arch
    private let currentArch = "aarch64"

    private var archTagPath: URL {
        return rootfsPath.appendingPathComponent(".arch")
    }

    var isInstalled: Bool {
        guard FileManager.default.fileExists(atPath: dataPath.path) else { return false }
        // Check architecture matches
        guard let tag = try? String(contentsOf: archTagPath, encoding: .utf8) else { return false }
        return tag.trimmingCharacters(in: .whitespacesAndNewlines) == currentArch
    }

    /// Why `isInstalled` came back false, as a short loggable string.
    ///
    /// [T-rootfs-arch-tag-observability] `isInstalled` collapses several very
    /// different situations into one `false`, and the caller that acts on it
    /// (`installIfNeeded`) then deletes the whole rootfs. When that happened on
    /// a test device on 2026-08-21, the logs could not say WHICH condition had
    /// tripped — the rootfs had booted fine hours earlier, so the arch tag went
    /// missing at some point in between and nothing recorded it. This
    /// distinguishes the cases so the next occurrence is diagnosable rather
    /// than another forensic reconstruction.
    private func archTagDiagnostic() -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataPath.path) { return "data-dir-missing" }
        if !fm.fileExists(atPath: archTagPath.path) { return "arch-file-missing" }
        do {
            let raw = try String(contentsOf: archTagPath, encoding: .utf8)
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.isEmpty { return "arch-file-empty" }
            return tag == currentArch ? "ok(\(tag))" : "arch-mismatch(found=\(tag) want=\(currentArch))"
        } catch {
            // Exists but unreadable — permissions, or a partially written file.
            return "arch-file-unreadable(\(error.localizedDescription))"
        }
    }

    /// Get the existing rootfs directory out of the way so a fresh copy can be
    /// installed at `rootfsPath`.
    ///
    /// [T-rootfs-undeletable-blocks-install] Tries a plain recursive delete
    /// first, and if that fails, MOVES the tree aside instead of giving up.
    ///
    /// Why the fallback is necessary: a recursive delete has to traverse every
    /// entry, so one unreachable entry anywhere in the tree fails the whole
    /// operation. Observed on a device on 2026-08-21 — a leftover test tree
    /// under `data/root/` nested ~10 levels of 80-character directory names
    /// deep pushed absolute paths past PATH_MAX (1024), and `removeItem` failed
    /// with POSIX 63 ENAMETOOLONG ("File name too long"), surfaced by
    /// Foundation as the thoroughly misleading "the file name
    /// \"alpine-rootfs\" is invalid". Because the old code let that error
    /// propagate, `installIfNeeded()` aborted BEFORE unzipping, so the rootfs
    /// could never be reinstalled: every launch retried the same delete, hit
    /// the same error, and iSH stayed permanently unbootable. Reinstalling from
    /// the UI did not help either — that button calls this very function.
    ///
    /// `rename(2)` only touches the directory ENTRY, never the contents, so it
    /// is unaffected by anything pathological inside — depth, name length, or
    /// permissions. Moving the tree aside therefore succeeds where deleting it
    /// cannot, and the install can proceed. We then attempt a best-effort
    /// cleanup of the moved-aside tree; if that also fails the tree is left in
    /// place (leaking disk) rather than blocking the user, and is logged so it
    /// can be reclaimed later.
    private func discardOldRootfs() throws {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: rootfsPath)
            return
        } catch {
            let ns = error as NSError
            logger.warning(
                "[Rootfs] delete failed for \(rootfsPath.path) — "
                + "domain=\(ns.domain) code=\(ns.code) "
                + "underlying=\(String(describing: ns.userInfo[NSUnderlyingErrorKey])) "
                + "desc=\(error.localizedDescription). Falling back to move-aside."
            )
        }

        // Same parent directory: rename(2) cannot cross filesystems, and a
        // Documents -> tmp move would risk EXDEV on some configurations.
        let parent = rootfsPath.deletingLastPathComponent()
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = parent.appendingPathComponent(".alpine-rootfs-broken-\(stamp)")
        do {
            try fm.moveItem(at: rootfsPath, to: aside)
            logger.warning("[Rootfs] moved undeletable rootfs aside to \(aside.lastPathComponent); install will continue")
        } catch {
            // Nothing left to try: we can neither delete nor move the old tree,
            // so installing on top of it would produce a mixed-version rootfs.
            // Fail loudly rather than silently corrupting it.
            logger.error("[Rootfs] move-aside ALSO failed for \(rootfsPath.path): \(error.localizedDescription)")
            throw error
        }

        // Best-effort reclaim. Expected to fail for exactly the reason the
        // original delete did; that is acceptable — correctness (a working
        // rootfs) matters more than the disk this leaks.
        //
        // [review] Also retry EVERY previously stranded tree, not just the one
        // we just created. The name is timestamped, so each occurrence makes a
        // new directory; without this sweep a device that hits this repeatedly
        // accumulates one full rootfs copy per occurrence with nothing ever
        // reclaiming them. A retry is worth attempting because the usual reason
        // the delete failed is a path that is too long *from this container's
        // prefix* — after an app container migration the prefix changes, and a
        // tree that was undeletable before can become deletable.
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(".alpine-rootfs-broken-") {
            let stranded = parent.appendingPathComponent(name)
            if (try? fm.removeItem(at: stranded)) != nil {
                logger.info("[Rootfs] reclaimed stranded \(name)")
                continue
            }
            let bytes = (try? stranded.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? 0
            logger.warning(
                "[Rootfs] could not reclaim \(name) (~\(bytes) bytes); "
                + "left on disk. Delete it from the guest shell (paths are short there) "
                + "or via Files if space is needed."
            )
        }
    }

    func installIfNeeded() throws {
        if FileManager.default.fileExists(atPath: rootfsPath.path) && !isInstalled {
            logger.warning("[Rootfs] arch tag missing or mismatched — will delete and reinstall \(currentArch). archTag=\(archTagDiagnostic()) path=\(rootfsPath.path)")
            try discardOldRootfs()
        }

        guard !isInstalled else {
            logger.info("[Rootfs] already installed (\(currentArch)) at \(rootfsPath.path)")
            repairGhostDirectoriesBeforeBoot()
            registerMinisBaseBeforeBoot()
            return
        }

        guard let zipURL = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw NSError(
                domain: "RootfsManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "alpine-rootfs.zip not found in bundle"]
            )
        }

        logger.info("[Rootfs] installing from \(zipURL.path)")

        // Create destination directory
        try FileManager.default.createDirectory(
            at: rootfsPath,
            withIntermediateDirectories: true,
            attributes: nil
        )

        // Unzip using custom ZIP reader
        try unzipFile(at: zipURL, to: rootfsPath)

        // Write architecture tag so we detect mismatches on future launches
        try currentArch.write(to: archTagPath, atomically: true, encoding: .utf8)

        // Pre-create /var/minis/ shared directory structure
        let minisSubdirs = ["var/minis/attachments", "var/minis/offloads", "var/minis/workspace", "var/minis/skills", "var/minis/shared",
                            Self.minisMountsDataSubpath]
        for subdir in minisSubdirs {
            let dirPath = dataPath.appendingPathComponent(subdir)
            try? FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        }
        // [FIX-261027-19] Created on the host only; register them.
        registerMinisBaseBeforeBoot()

        // Flag fresh install so first-boot tasks (e.g. mirror auto-detect) can trigger.
        UserDefaults.standard.set(true, forKey: "rootfs.freshInstall")

        logger.info("[Rootfs] installation complete (\(currentArch)) at \(rootfsPath.path)")
    }

    /// [FIX-261027-06] Register host directories that `meta.db` is missing
    /// (see FakefsGhostDirRepair), once per rootfs, before the kernel boots.
    /// Every boot path calls installIfNeeded() right before booting, most of
    /// them on the main thread, so a main-thread run gets a shorter budget;
    /// whatever is left continues on the next boot. A fresh install is not
    /// checked here: its meta.db comes complete, and the next launch checks
    /// it once anyway (a reset that restores /root copies it in unregistered).
    private func repairGhostDirectoriesBeforeBoot() {
        guard !ISHKernel.shared.isBooted else { return }
        var repair = FakefsGhostDirRepair(rootfs: rootfsPath)
        repair.timeBudget = Thread.isMainThread ? 1.5 : 5
        let start = CFAbsoluteTimeGetCurrent()
        let outcome = repair.run()
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        switch outcome {
        case .alreadyDone:
            break
        case let .completed(repaired, inserted, visited):
            logger.info("[GhostDirRepair] done: repaired \(repaired) of \(visited) directories (\(inserted) rows with their contents) in \(ms)ms")
        case let .paused(repaired, inserted, visited, cursor):
            logger.info("[GhostDirRepair] paused at the limit: repaired \(repaired) of \(visited) directories (\(inserted) rows with their contents) in \(ms)ms, continuing after \(cursor) next boot")
        case let .failed(reason):
            logger.warning("[GhostDirRepair] rolled back after \(ms)ms, retrying next boot: \(reason)")
        }
    }

    /// `/var/minis/mounts` under `data/`.
    private static let minisMountsDataSubpath = "var/minis/mounts"

    /// [FIX-261027-19] Give `/var/minis` and the directories under it that the
    /// host made (the install's pre-created buckets, the mount points
    /// ensureMinisSymlinks and the mounts code create) their meta.db rows
    /// before the kernel boots. Until now only performMount registered
    /// `/var/minis`, and only when a chat session mounts its folders: a
    /// terminal that is not a chat's (the Mac's Terminal window) saw
    /// `ls /var/minis` fail with ENOENT although the directory was on the host,
    /// and FakefsGhostDirRepair skips `/var/minis` on purpose. Only the
    /// directories themselves are registered, not what is in them (bound or
    /// routed per session, which performMount handles); host symlinks (a
    /// bind mount in place) are left alone. Cheap and idempotent, so it runs
    /// on every boot.
    private func registerMinisBaseBeforeBoot() {
        guard !ISHKernel.shared.isBooted else { return }
        // The mounted-folder code makes /var/minis/mounts after the boot
        // (performMountedFolderSymlinkRefresh), which left it out of the first
        // boot's registration. It is only ever a plain directory of mount
        // points, never replaced by a bind mount, so make it here, first.
        try? FileManager.default.createDirectory(
            at: dataPath.appendingPathComponent(Self.minisMountsDataSubpath), withIntermediateDirectories: true)
        switch FakefsTreeRegistrar(rootfs: rootfsPath).registerMountPoints(under: "/var/minis") {
        case let .registered(inserted, _, _) where inserted > 0:
            logger.info("[Rootfs] registered \(inserted) /var/minis directories in meta.db")
        case .registered:
            break
        case let .failed(reason):
            logger.warning("[Rootfs] could not register /var/minis in meta.db (rolled back): \(reason)")
        }
    }

    /// Reset (delete) the rootfs, forcing a fresh install on next launch
    /// - Parameter keepUserData: If true, backs up /root directory before deletion
    /// - Returns: URL of backup directory if keepUserData was true, nil otherwise
    @discardableResult
    func reset(keepUserData: Bool = false) throws -> URL? {
        logger.warning("[Rootfs] reset requested — deleting \(rootfsPath.path)")

        var backupURL: URL?

        if keepUserData {
            // Backup /root directory
            let userDataPath = dataPath.appendingPathComponent("root")
            if FileManager.default.fileExists(atPath: userDataPath.path) {
                let backupPath = FileManager.default.temporaryDirectory
                    .appendingPathComponent("rootfs-backup-\(Date().timeIntervalSince1970)")
                    .appendingPathComponent("root")

                try FileManager.default.createDirectory(
                    at: backupPath.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                try FileManager.default.copyItem(at: userDataPath, to: backupPath)
                backupURL = backupPath
                logger.info("[Rootfs] user data backed up to \(backupPath.path)")
            }
        }

        // Delete rootfs. Uses the same move-aside fallback as installIfNeeded:
        // a reset exists precisely to recover from a broken rootfs, so it must
        // not be the one operation that a broken rootfs can block.
        if FileManager.default.fileExists(atPath: rootfsPath.path) {
            try discardOldRootfs()
            logger.warning("[Rootfs] rootfs removed from \(rootfsPath.path)")
        }

        // [T-rootfs-reset-terminal-crash] If the kernel already booted this
        // session, its fakefs is now mounted against a deleted tree. The kernel
        // cannot be re-mounted or un-booted in-process, so mark the session
        // poisoned; the terminal start path checks this and refuses to reuse the
        // stale mount (which would crash) until the app is relaunched.
        if ISHKernel.shared.isBooted {
            didResetWhileBooted = true
            logger.warning("Rootfs reset while kernel booted; terminal disabled until app relaunch")
        }

        logger.info("[Rootfs] reset complete — installIfNeeded() will reinstall")

        return backupURL
    }

    /// Restore user data from a backup
    /// - Parameter backupURL: URL of backup created by reset(keepUserData: true)
    func restoreUserData(from backupURL: URL) throws {
        guard isInstalled else {
            throw NSError(
                domain: "RootfsManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Rootfs not installed. Run installIfNeeded() first."]
            )
        }

        let userDataPath = dataPath.appendingPathComponent("root")

        // Remove existing /root directory
        if FileManager.default.fileExists(atPath: userDataPath.path) {
            try FileManager.default.removeItem(at: userDataPath)
        }

        // Copy backup to rootfs
        try FileManager.default.copyItem(at: backupURL, to: userDataPath)

        // [FIX-261027-08] The copy lands on the host only; without meta.db
        // rows the guest cannot see any of it (and FakefsGhostDirRepair,
        // which may already be done for this rootfs, covers directories
        // only). Register the whole restored tree in one transaction.
        switch FakefsTreeRegistrar(rootfs: rootfsPath).register(linuxRoot: "/root") {
        case let .registered(inserted, corrected, kept):
            logger.info("[Rootfs] restored /root registered in meta.db: inserted \(inserted), corrected \(corrected), kept \(kept)")
        case let .failed(reason):
            logger.error("[Rootfs] restored /root could not be registered in meta.db (rolled back): \(reason)")
            throw NSError(
                domain: "RootfsManager",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "The files were restored but the Linux environment cannot see them yet: \(reason)"]
            )
        }

        logger.info("[Rootfs] user data restored from \(backupURL.path)")
    }

    /// Overlay default configuration files from the bundle onto the rootfs.
    /// Runs on every boot so app updates with new defaults take effect.
    func applyDefaultMountOverlay() {
        let totalStart = CFAbsoluteTimeGetCurrent()
        logger.info("[DefaultMount] applyDefaultMountOverlay() called")

        guard let overlayURL = Bundle.main.url(forResource: "default_mount", withExtension: nil) else {
            logger.info("[DefaultMount] No default_mount found in bundle")
            return
        }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: overlayURL, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return
        }

        var fileCount = 0
        var copyTotalMs: Double = 0
        var metaDbTotalMs: Double = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }

            // relativePath e.g. "/etc/pip/pip.conf"
            let relativePath = fileURL.path.replacingOccurrences(of: overlayURL.path, with: "")
            let destURL = dataPath.appendingPathComponent(relativePath)

            do {
                let copyStart = CFAbsoluteTimeGetCurrent()
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: fileURL, to: destURL)
                copyTotalMs += (CFAbsoluteTimeGetCurrent() - copyStart) * 1000
                fileCount += 1

                // Determine the fakefs mode. iOS strips POSIX execute bits
                // from some bundle resources during install, so reading
                // `attributesOfItem` is unreliable for the +x case. Fall
                // back to a path-based heuristic: anything shipped under
                // a standard *bin directory is forced to 0755 so scripts
                // like /usr/local/bin/minis-open are always executable.
                var posixMode: UInt16 = 0o644
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                   let num = attrs[.posixPermissions] as? NSNumber {
                    posixMode = num.uint16Value
                }
                let binDirs = ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/", "/usr/local/sbin/"]
                if binDirs.contains(where: { relativePath.hasPrefix($0) }) {
                    posixMode = 0o755
                }
                // [T-mcp-cli-help-and-readonly-ios] The bundled minis-mcp-cli
                // Python lib is app-managed and shipped read-only so users
                // cannot tamper with it from inside iSH (e.g. `vi`). Register
                // these regular files as 0o444 (read-only) — iSH's access_check
                // then rejects writes in-guest. The host copy is unaffected, so
                // the every-boot overwrite still updates them on app upgrade.
                // Scoped to this lib subtree ONLY; the sh wrapper under
                // /usr/local/bin/ stays 0o755 (handled by binDirs above).
                if relativePath.hasPrefix(Self.mcpCliLibPrefix) {
                    posixMode = 0o444
                }
                let fakefsMode: UInt32 = 0o100000 | UInt32(posixMode)

                // Register in fakefs meta.db so iSH kernel can see the file
                let metaStart = CFAbsoluteTimeGetCurrent()
                ensureParentDirsInMetaDB(for: relativePath)
                ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: fakefsMode)
                metaDbTotalMs += (CFAbsoluteTimeGetCurrent() - metaStart) * 1000
            } catch {
                logger.error("[DefaultMount] ERROR \(relativePath): \(error)")
            }
        }

        // [T-mcp-cli-help-and-readonly-ios] The per-file loop above stamped the
        // minis-mcp-cli lib FILES read-only (0o444), but ensureParentDirsInMetaDB
        // creates the containing directories with the default writable mode
        // (0o040755) — which would still let the guest create/delete files
        // inside them. Re-register the lib directories as 0o555 (read+execute,
        // no write) so the whole subtree is read-only to the guest. Idempotent:
        // ensureFakefsMetadata updates the stat row in place each boot.
        for dir in [Self.mcpCliLibDir, "\(Self.mcpCliLibDir)/transport", "\(Self.mcpCliLibDir)/utils"] {
            ensureFakefsMetadata(for: dir, isDirectory: true, mode: 0o040555)
        }

        // Remove PEP 668 EXTERNALLY-MANAGED marker so pip install works without
        // --break-system-packages. Safe in this embedded Alpine rootfs.
        let markerStart = CFAbsoluteTimeGetCurrent()
        removeExternallyManagedMarker()
        let markerMs = (CFAbsoluteTimeGetCurrent() - markerStart) * 1000

        let totalMs = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000
        let avgCopyMs = fileCount > 0 ? copyTotalMs / Double(fileCount) : 0
        let avgMetaMs = fileCount > 0 ? metaDbTotalMs / Double(fileCount) : 0
        logger.info("[DefaultMount] Done. \(fileCount) file(s) overlaid in \(String(format: "%.1f", totalMs))ms — copy: \(String(format: "%.1f", copyTotalMs))ms (avg \(String(format: "%.2f", avgCopyMs))ms/file), metaDB: \(String(format: "%.1f", metaDbTotalMs))ms (avg \(String(format: "%.2f", avgMetaMs))ms/file), marker: \(String(format: "%.1f", markerMs))ms")
    }

    /// [T-aojit-restore] Copy the regular files of a bundle directory into the
    /// rootfs at `linuxDir` and register them in meta.db, the way
    /// applyDefaultMountOverlay does, so the guest can read them. Unlike the
    /// overlay this runs on demand, and the caller removes the files again
    /// from inside the guest (rm keeps meta.db in step).
    func stageFiles(from dir: URL, toLinuxDir linuxDir: String) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: dir.path) {
            let src = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let relativePath = "\(linuxDir)/\(name)"
            let dest = dataPath.appendingPathComponent(String(relativePath.dropFirst()))
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: src, to: dest)
            ensureParentDirsInMetaDB(for: relativePath)
            ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: 0o100644)
        }
    }

    /// Remove the PEP 668 EXTERNALLY-MANAGED marker file from all Python versions.
    private func removeExternallyManagedMarker() {
        let fm = FileManager.default
        let usrLib = dataPath.appendingPathComponent("usr/lib")
        guard let contents = try? fm.contentsOfDirectory(atPath: usrLib.path) else { return }
        for entry in contents where entry.hasPrefix("python3") {
            let marker = usrLib.appendingPathComponent(entry).appendingPathComponent("EXTERNALLY-MANAGED")
            if fm.fileExists(atPath: marker.path) {
                try? fm.removeItem(at: marker)
                logger.info("[DefaultMount] removed EXTERNALLY-MANAGED from \(entry)")
            }
        }
    }

    // MARK: - Fakefs meta.db helpers

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool, mode: UInt32? = nil) {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        let effectiveMode: UInt32 = mode ?? (isDirectory ? 0o040755 : 0o100644)
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = effectiveMode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        // If the path already exists, update its stat row in place so we can
        // refresh mode bits (e.g. when a newer app version ships an updated
        // default_mount file with different permissions).
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)
        if sqlite3_step(checkStmt) == SQLITE_ROW {
            let existingInode = sqlite3_column_int64(checkStmt, 0)
            var updateStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE stats SET stat = ? WHERE inode = ?", -1, &updateStmt, nil) == SQLITE_OK,
                  let updateStmt else { return }
            defer { sqlite3_finalize(updateStmt) }
            sqlite3_bind_blob(updateStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
            sqlite3_bind_int64(updateStmt, 2, existingInode)
            sqlite3_step(updateStmt)
            return
        }

        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    /// Remove a path (and, if it's a directory subtree, all of its descendants)
    /// from fakefs `meta.db`. Also drops orphaned `stats` rows. Safe to call on
    /// paths that don't exist in meta.db (it's a no-op in that case).
    func removeFakefsPath(_ linuxPath: String) {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Collect inodes of rows that will be deleted so we can drop their
        // stat rows too (meta.db has no FK cascade).
        var inodes: [Int64] = []
        let prefix = linuxPath.hasSuffix("/") ? linuxPath : linuxPath + "/"
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db,
            "SELECT inode FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &selectStmt, nil) == SQLITE_OK, let selectStmt {
            bindPathBlob(selectStmt, index: 1, path: linuxPath)
            sqlite3_bind_int(selectStmt, 2, Int32(Array(prefix.utf8).count))
            bindPathBlob(selectStmt, index: 3, path: prefix)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                inodes.append(sqlite3_column_int64(selectStmt, 0))
            }
            sqlite3_finalize(selectStmt)
        }
        if inodes.isEmpty { return }

        var deletePathsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db,
            "DELETE FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &deletePathsStmt, nil) == SQLITE_OK, let deletePathsStmt {
            bindPathBlob(deletePathsStmt, index: 1, path: linuxPath)
            sqlite3_bind_int(deletePathsStmt, 2, Int32(Array(prefix.utf8).count))
            bindPathBlob(deletePathsStmt, index: 3, path: prefix)
            sqlite3_step(deletePathsStmt)
            sqlite3_finalize(deletePathsStmt)
        }

        var deleteStatsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM stats WHERE inode = ?", -1, &deleteStatsStmt, nil) == SQLITE_OK,
           let deleteStatsStmt {
            for inode in inodes {
                sqlite3_reset(deleteStatsStmt)
                sqlite3_bind_int64(deleteStatsStmt, 1, inode)
                sqlite3_step(deleteStatsStmt)
            }
            sqlite3_finalize(deleteStatsStmt)
        }
    }

    /// Register every existing file/directory under `hostRoot` into `meta.db`,
    /// using Linux paths relative to `dataPath`. Used after copying a directory
    /// subtree from the host filesystem (e.g. FileBrowser import/copy/move)
    /// so that the iSH kernel can see the new entries.
    func registerSubtreeInMetaDB(hostRoot: URL) {
        let fm = FileManager.default
        let dataPrefix = dataPath.standardized.path
        let rootStd = hostRoot.standardized.path
        guard rootStd == dataPrefix || rootStd.hasPrefix(dataPrefix + "/") else { return }

        func linuxPath(for hostPath: String) -> String? {
            if hostPath == dataPrefix { return "/" }
            guard hostPath.hasPrefix(dataPrefix + "/") else { return nil }
            return String(hostPath.dropFirst(dataPrefix.count))
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootStd, isDirectory: &isDir) else { return }
        guard let rootLinux = linuxPath(for: rootStd) else { return }

        ensureParentDirsInMetaDB(for: rootLinux)
        ensureFakefsMetadata(for: rootLinux, isDirectory: isDir.boolValue)
        guard isDir.boolValue else { return }

        var stack: [URL] = [URL(fileURLWithPath: rootStd)]
        while let dir = stack.popLast() {
            guard let children = try? fm.contentsOfDirectory(at: dir,
                                                             includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: []) else { continue }
            for child in children {
                let childStd = child.standardized.path
                guard let childLinux = linuxPath(for: childStd) else { continue }
                var childIsDir: ObjCBool = false
                fm.fileExists(atPath: childStd, isDirectory: &childIsDir)
                ensureFakefsMetadata(for: childLinux, isDirectory: childIsDir.boolValue)
                if childIsDir.boolValue {
                    stack.append(URL(fileURLWithPath: childStd))
                }
            }
        }
    }

    /// Get the size of the rootfs installation
    /// - Returns: Size in bytes
    func getRootfsSize() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: rootfsPath.path) else { return 0 }

        var totalSize: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: rootfsPath, includingPropertiesForKeys: [.fileSizeKey])

        while let fileURL = enumerator?.nextObject() as? URL {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let fileSize = attributes[.size] as? Int64 {
                totalSize += fileSize
            }
        }

        return totalSize
    }

    private func unzipFile(at sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default

        guard let archive = ZIPArchive(url: sourceURL) else {
            throw NSError(
                domain: "RootfsManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open zip archive"]
            )
        }

        // Find common prefix to strip (e.g., "alpine-rootfs/")
        let prefix = "alpine-rootfs/"

        for entry in archive.entries {
            var relativePath = entry.path

            // Strip the common prefix if present
            if relativePath.hasPrefix(prefix) {
                relativePath = String(relativePath.dropFirst(prefix.count))
            }

            // Skip empty paths (the root directory itself)
            guard !relativePath.isEmpty else { continue }

            let entryPath = destinationURL.appendingPathComponent(relativePath)

            // Create parent directories if needed
            let parentDir = entryPath.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }

            // Extract entry
            if entry.isDirectory {
                try fileManager.createDirectory(at: entryPath, withIntermediateDirectories: true)
            } else {
                if let data = try archive.extractData(for: entry) {
                    try data.write(to: entryPath)
                }
            }
        }
    }
}

// Minimal ZIP archive reader with safe unaligned memory access
private class ZIPArchive {
    /// Own logger: this is a separate type from RootfsManager, and its failures
    /// (a corrupt archive, an unsupported compression method) are exactly the
    /// kind that must survive in the daily log file rather than vanishing into
    /// a print() the way the rootfs lifecycle messages used to.
    private let logger = AppLogger(category: "RootfsZIP")

    struct Entry {
        let path: String
        let isDirectory: Bool
        let compressedSize: Int
        let uncompressedSize: Int
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
    }

    private let fileHandle: FileHandle
    private(set) var entries: [Entry] = []

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.fileHandle = handle

        do {
            try parseZipFile()
        } catch {
            logger.error("[RootfsZIP] parse error: \(error)")
            return nil
        }
    }

    deinit {
        try? fileHandle.close()
    }

    // Safe unaligned read helpers
    private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        return UInt32(data[offset]) |
               (UInt32(data[offset + 1]) << 8) |
               (UInt32(data[offset + 2]) << 16) |
               (UInt32(data[offset + 3]) << 24)
    }

    private func parseZipFile() throws {
        fileHandle.seekToEndOfFile()
        let fileSize = fileHandle.offsetInFile

        // Search for End of Central Directory
        let searchSize: UInt64 = Swift.min(fileSize, 65557)
        fileHandle.seek(toFileOffset: fileSize - searchSize)
        let searchData = fileHandle.readDataToEndOfFile()

        guard let eocdOffset = findEOCD(in: searchData) else {
            throw NSError(domain: "ZIPArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP"])
        }

        let eocdStart = Int(fileSize - searchSize) + eocdOffset

        fileHandle.seek(toFileOffset: UInt64(eocdStart))
        let eocdData = fileHandle.readData(ofLength: 22)
        guard eocdData.count == 22 else { throw NSError(domain: "ZIPArchive", code: 2, userInfo: nil) }

        let centralDirOffset = readUInt32(eocdData, at: 16)
        let entryCount = readUInt16(eocdData, at: 10)

        fileHandle.seek(toFileOffset: UInt64(centralDirOffset))

        for _ in 0..<entryCount {
            guard let entry = readCentralDirectoryEntry() else { break }
            entries.append(entry)
        }
    }

    private func findEOCD(in data: Data) -> Int? {
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        for i in stride(from: data.count - 22, through: 0, by: -1) {
            if data[i] == signature[0] && data[i+1] == signature[1] &&
               data[i+2] == signature[2] && data[i+3] == signature[3] {
                return i
            }
        }
        return nil
    }

    private func readCentralDirectoryEntry() -> Entry? {
        let headerData = fileHandle.readData(ofLength: 46)
        guard headerData.count == 46 else { return nil }

        let sig = readUInt32(headerData, at: 0)
        guard sig == 0x02014B50 else { return nil }

        let compressionMethod = readUInt16(headerData, at: 10)
        let compressedSize = readUInt32(headerData, at: 20)
        let uncompressedSize = readUInt32(headerData, at: 24)
        let fileNameLength = readUInt16(headerData, at: 28)
        let extraLength = readUInt16(headerData, at: 30)
        let commentLength = readUInt16(headerData, at: 32)
        let localHeaderOffset = readUInt32(headerData, at: 42)

        let fileNameData = fileHandle.readData(ofLength: Int(fileNameLength))
        let fileName = String(data: fileNameData, encoding: .utf8) ?? ""

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(extraLength + commentLength))

        return Entry(
            path: fileName,
            isDirectory: fileName.hasSuffix("/"),
            compressedSize: Int(compressedSize),
            uncompressedSize: Int(uncompressedSize),
            compressionMethod: compressionMethod,
            localHeaderOffset: UInt64(localHeaderOffset)
        )
    }

    func extractData(for entry: Entry) throws -> Data? {
        fileHandle.seek(toFileOffset: entry.localHeaderOffset)

        let localHeader = fileHandle.readData(ofLength: 30)
        guard localHeader.count == 30 else { return nil }

        let fileNameLen = readUInt16(localHeader, at: 26)
        let extraLen = readUInt16(localHeader, at: 28)

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(fileNameLen + extraLen))

        let compressedData = fileHandle.readData(ofLength: entry.compressedSize)

        if entry.compressionMethod == 0 {
            return compressedData
        } else if entry.compressionMethod == 8 {
            return decompressDeflate(compressedData, expectedSize: entry.uncompressedSize)
        } else {
            logger.error("[RootfsZIP] unsupported compression method: \(entry.compressionMethod)")
            return nil
        }
    }

    private func decompressDeflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }

        var decompressed = Data(count: expectedSize)
        let result = decompressed.withUnsafeMutableBytes { destPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                let dstSize = expectedSize
                let status = compression_decode_buffer(
                    destPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    dstSize,
                    srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
                return status
            }
        }

        if result > 0 {
            decompressed.count = result
            return decompressed
        }
        return nil
    }
}

// MARK: - [FIX-261027-06] Fakefs ghost directory repair

/// One-off repair of fakefs "ghost" directories: directories that exist under
/// the rootfs `data/` on the host but have no `paths` row in `meta.db`. The
/// guest cannot see them (`ls` skips them, `stat` says ENOENT) yet `mkdir`
/// says EEXIST. Builds before FIX-261027-05 left one behind on every
/// `file_write` into a new directory (the file's own row is there), and a
/// `/root` restore before FIX-261027-08 left whole trees with no rows at all,
/// files included. fakefs never adds missing rows on its own
/// (`fakefs_rebuild` only walks existing ones).
///
/// A ghost directory is registered together with its whole subtree, files
/// too (rows already there are kept as they are); a directory that already
/// has a row is only walked for ghost subdirectories, its files are not
/// touched.
///
/// Runs before the kernel boots, so it never writes `meta.db` alongside the
/// kernel's own connection. It walks the directories under `data/` in
/// preorder over sorted names, does not follow symlinks, and skips
/// `/var/minis` (bound per session, mounted folders) and the virtual file
/// system mount points. Each row stands on its own - a half-registered
/// subtree is a correct state, just an incomplete one - so the work is
/// committed in chunks of `chunkRows`, and the directory count and the time
/// budget are kept strictly, also inside a large directory: a run stops at a
/// chunk boundary and saves a cursor (the last directory fully done, and the
/// ghost subtree it is in), and the next boot carries on from there. An
/// SQLite error rolls back the current chunk only; the state still points at
/// the last commit, so the next boot retries from there. The state lives in
/// a file next to `meta.db`, so a reinstalled rootfs starts over by itself.
///
/// Foundation + SQLite3 only, so the Standalone tests compile it as shipped.
struct FakefsGhostDirRepair {
    struct State: Codable, Equatable {
        var version: Int
        var done: Bool
        /// Last directory fully done when a run stopped early (Linux path).
        var cursor: String?
        /// The ghost directory being registered when the state was saved -
        /// the one the cursor is in, or the next one, cut off part way. It
        /// has a row now, but everything below it still gets registered,
        /// files too.
        var ghostRoot: String?
    }

    enum Outcome: Equatable {
        /// An earlier run finished; nothing was opened.
        case alreadyDone
        /// The walk reached the end; the state is now done. `repaired` ghost
        /// directories were found, `inserted` rows added for them and their
        /// subtrees, `visited` directories looked at - in this run.
        case completed(repaired: Int, inserted: Int, visited: Int)
        /// A limit stopped the walk; everything up to `cursor` is committed
        /// and the next run continues after it.
        case paused(repaired: Int, inserted: Int, visited: Int, cursor: String)
        /// An SQLite error rolled back the current chunk (earlier chunks of
        /// the run stay), or there was nothing to open.
        case failed(String)
    }

    /// 2 since files in ghost subtrees are registered too: a rootfs that the
    /// directory-only version (1) marked done is checked again.
    static let stateVersion = 2
    /// Guest paths whose host directories are not fakefs content.
    static let skippedLinuxPaths: Set<String> = ["/var/minis", "/proc", "/sys", "/dev"]

    let rootfs: URL
    var maxDirectories = 20_000
    var timeBudget: TimeInterval = 5
    /// Rows per transaction.
    var chunkRows = 500
    var now: () -> Date = Date.init

    var dataURL: URL { rootfs.appendingPathComponent("data") }
    var metaDBURL: URL { rootfs.appendingPathComponent("meta.db") }
    var stateURL: URL { rootfs.appendingPathComponent(".ghost-dir-repair.json") }

    func loadState() -> State? {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(State.self, from: data),
              state.version == Self.stateVersion else { return nil }
        return state
    }

    private func saveState(_ state: State) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    /// A directory still to walk; `ghostRoot` is set inside a ghost subtree.
    private struct Frame {
        let url: URL
        let linux: String
        let ghostRoot: String?
    }

    private struct Stop: Error {}

    func run() -> Outcome {
        let state = loadState()
        if state?.done == true { return .alreadyDone }
        guard FileManager.default.fileExists(atPath: metaDBURL.path),
              FileManager.default.fileExists(atPath: dataURL.path) else {
            return .failed("no rootfs at \(rootfs.path)")
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return .failed("cannot open meta.db")
        }
        defer { sqlite3_close(db) }
        let writer: FakefsRowWriter
        do { writer = try FakefsRowWriter(db: db) } catch { return .failed(FakefsRowWriter.message(error)) }
        defer { writer.finalize() }

        let cursor = state?.cursor
        let cursorParts = cursor.map(Self.components)
        let savedGhostRoot = state?.ghostRoot
        let started = now()
        var repaired = 0, inserted = 0, visited = 0, rowsInChunk = 0
        // The last directory fully done (the cursor), and the ghost root of
        // the directory in progress, saved with every commit: a ghost root
        // cut off part way has a row by then, so only the state still says
        // its files are to be registered.
        var done: String? = cursor
        var ghostInProgress: String? = savedGhostRoot
        var inTransaction = false
        func savedGhostRootCovers(_ parts: [Substring]) -> Bool {
            guard let savedGhostRoot else { return false }
            return Self.isSameOrBelow(parts, Self.components(savedGhostRoot))
        }

        func overBudget() -> Bool { now().timeIntervalSince(started) >= timeBudget }
        func begin() throws {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
                throw FakefsRowWriter.SQLiteError(message: "BEGIN: \(String(cString: sqlite3_errmsg(db)))")
            }
            inTransaction = true
        }
        func commit(finished: Bool) throws {
            if inTransaction {
                guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                    throw FakefsRowWriter.SQLiteError(message: "COMMIT: \(String(cString: sqlite3_errmsg(db)))")
                }
                inTransaction = false
            }
            rowsInChunk = 0
            if finished {
                saveState(State(version: Self.stateVersion, done: true))
            } else {
                saveState(State(version: Self.stateVersion, done: false, cursor: done, ghostRoot: ghostInProgress))
            }
        }
        func write(_ linux: String, mode: UInt32) throws {
            if !inTransaction { try begin() }
            if try writer.ensure(linux, mode: mode) != .kept {
                inserted += 1
                rowsInChunk += 1
            }
            if rowsInChunk >= chunkRows { try commit(finished: false) }
        }

        // Preorder over sorted names, so a cursor marks a stable position.
        var stack = Self.entries(of: dataURL, linux: "").dirs.reversed().map { Frame(url: $0.0, linux: $0.1, ghostRoot: nil) }
        do {
            while let frame = stack.popLast() {
                if Self.skippedLinuxPaths.contains(frame.linux) { continue }
                if let cursorParts {
                    let parts = Self.components(frame.linux)
                    if Self.subtreeDone(parts, cursor: cursorParts) { continue }
                    // The cursor and its ancestors were done by the run that
                    // stopped there; only their children are left. Not
                    // counted, so every resumed run gets past the cursor.
                    if parts.count <= cursorParts.count, zip(parts, cursorParts).allSatisfy(==) {
                        let ghostRoot = frame.ghostRoot ?? (savedGhostRootCovers(parts) ? savedGhostRoot : nil)
                        let dirs = Self.entries(of: frame.url, linux: frame.linux).dirs
                        stack.append(contentsOf: dirs.reversed().map { Frame(url: $0.0, linux: $0.1, ghostRoot: ghostRoot) })
                        continue
                    }
                }
                if visited >= maxDirectories || overBudget() { throw Stop() }
                visited += 1

                var ghostRoot = frame.ghostRoot
                    ?? (savedGhostRootCovers(Self.components(frame.linux)) ? savedGhostRoot : nil)
                if ghostRoot == nil {
                    if try writer.exists(frame.linux) {
                        let dirs = Self.entries(of: frame.url, linux: frame.linux).dirs
                        stack.append(contentsOf: dirs.reversed().map { Frame(url: $0.0, linux: $0.1, ghostRoot: nil) })
                        done = frame.linux
                        ghostInProgress = nil
                        continue
                    }
                    repaired += 1
                    ghostRoot = frame.linux
                }
                ghostInProgress = ghostRoot
                // Inside a ghost subtree: this directory and its files.
                let listing = Self.entries(of: frame.url, linux: frame.linux)
                try write(frame.linux, mode: FakefsTreeRegistrar.directoryMode)
                for (n, file) in listing.files.enumerated() {
                    // Kept inside a large directory too; a directory cut off
                    // here is done again next run (its rows are kept).
                    if n % 64 == 63, overBudget() { throw Stop() }
                    try write(file, mode: FakefsTreeRegistrar.fileMode)
                }
                stack.append(contentsOf: listing.dirs.reversed().map { Frame(url: $0.0, linux: $0.1, ghostRoot: ghostRoot) })
                done = frame.linux
            }
            try commit(finished: true)
            return .completed(repaired: repaired, inserted: inserted, visited: visited)
        } catch is Stop {
            do { try commit(finished: false) } catch {
                if inTransaction { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
                return .failed(FakefsRowWriter.message(error))
            }
            return .paused(repaired: repaired, inserted: inserted, visited: visited, cursor: done ?? "")
        } catch {
            if inTransaction { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            return .failed(FakefsRowWriter.message(error))
        }
    }

    /// Subdirectories and regular files of `url`, sorted by name; symlinks
    /// and special files left out.
    static func entries(of url: URL, linux: String) -> (dirs: [(URL, String)], files: [String]) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let all = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? []
        var dirs: [(URL, String)] = [], files: [String] = []
        for entry in all.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            let child = linux + "/" + entry.lastPathComponent
            if values.isDirectory == true { dirs.append((entry, child)) } else if values.isRegularFile == true { files.append(child) }
        }
        return (dirs, files)
    }

    static func components(_ linux: String) -> [Substring] { linux.split(separator: "/") }

    static func isSameOrBelow(_ dir: [Substring], _ root: [Substring]) -> Bool {
        dir.count >= root.count && zip(dir, root).allSatisfy(==)
    }

    /// Whether everything under `dir` was done by the run that stopped at
    /// `cursor`: `dir` comes before the cursor in preorder and is not one of
    /// its ancestors (nor the cursor itself, whose children are not done).
    static func subtreeDone(_ dir: [Substring], cursor: [Substring]) -> Bool {
        for (a, b) in zip(dir, cursor) where a != b { return a < b }
        return false
    }
}

/// Prepared meta.db statements for registering paths: shared by
/// FakefsGhostDirRepair and FakefsTreeRegistrar. A row that is already there
/// keeps its stat unless it says the wrong kind (a directory row for what is
/// a file on the host, or the reverse), which gets the given stat.
final class FakefsRowWriter {
    enum Change { case inserted, corrected, kept }
    struct SQLiteError: Error { let message: String }

    static func message(_ error: Error) -> String { (error as? SQLiteError)?.message ?? "\(error)" }

    private static let typeMask: UInt32 = 0o170000
    private let db: OpaquePointer
    private var lookup: OpaquePointer?, insertStat: OpaquePointer?, insertPath: OpaquePointer?, update: OpaquePointer?

    init(db: OpaquePointer) throws {
        self.db = db
        guard sqlite3_prepare_v2(db, "SELECT paths.inode, stats.stat FROM paths LEFT JOIN stats ON stats.inode = paths.inode WHERE paths.path = ?", -1, &lookup, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStat, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPath, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO stats (inode, stat) VALUES (?, ?)", -1, &update, nil) == SQLITE_OK else {
            let error = SQLiteError(message: "prepare: \(String(cString: sqlite3_errmsg(db)))")
            finalize()
            throw error
        }
    }

    /// Finalizes the statements; call before closing the connection.
    func finalize() {
        sqlite3_finalize(lookup); sqlite3_finalize(insertStat); sqlite3_finalize(insertPath); sqlite3_finalize(update)
        lookup = nil; insertStat = nil; insertPath = nil; update = nil
    }

    private func fail(_ what: String) -> SQLiteError {
        SQLiteError(message: "\(what): \(String(cString: sqlite3_errmsg(db)))")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func statBlob(_ mode: UInt32) -> [UInt8] {
        var blob = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: mode.littleEndian) { for i in 0..<4 { blob[i] = $0[i] } }
        return blob
    }

    /// The row's inode and mode, nil when there is no row.
    private func find(_ path: [UInt8], _ linux: String) throws -> (inode: Int64, mode: UInt32?)? {
        sqlite3_reset(lookup)
        sqlite3_bind_blob(lookup, 1, path, Int32(path.count), Self.transient)
        switch sqlite3_step(lookup) {
        case SQLITE_ROW:
            var mode: UInt32?
            if sqlite3_column_bytes(lookup, 1) >= 4, let raw = sqlite3_column_blob(lookup, 1) {
                let b = raw.assumingMemoryBound(to: UInt8.self)
                mode = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            }
            return (sqlite3_column_int64(lookup, 0), mode)
        case SQLITE_DONE:
            return nil
        default:
            throw fail("lookup \(linux)")
        }
    }

    func exists(_ linux: String) throws -> Bool { try find(Array(linux.utf8), linux) != nil }

    @discardableResult
    func ensure(_ linux: String, mode: UInt32) throws -> Change {
        let path = Array(linux.utf8)
        let blob = Self.statBlob(mode)
        if let row = try find(path, linux) {
            if let existing = row.mode, existing & Self.typeMask == mode & Self.typeMask { return .kept }
            sqlite3_reset(update)
            sqlite3_bind_int64(update, 1, row.inode)
            sqlite3_bind_blob(update, 2, blob, Int32(blob.count), Self.transient)
            guard sqlite3_step(update) == SQLITE_DONE else { throw fail("update \(linux)") }
            return .corrected
        }
        sqlite3_reset(insertStat)
        sqlite3_bind_blob(insertStat, 1, blob, Int32(blob.count), Self.transient)
        guard sqlite3_step(insertStat) == SQLITE_DONE else { throw fail("insert stat \(linux)") }
        sqlite3_reset(insertPath)
        sqlite3_bind_blob(insertPath, 1, path, Int32(path.count), Self.transient)
        guard sqlite3_step(insertPath) == SQLITE_DONE else { throw fail("insert path \(linux)") }
        return .inserted
    }
}

// MARK: - [FIX-261027-08] Register a restored tree

/// Registers every directory and regular file under one guest path in
/// `meta.db`, for a tree that was copied into `data/` on the host
/// (`RootfsManager.restoreUserData` copies a `/root` backup back this way).
/// Without rows the restored tree is invisible to the guest - the same ghost
/// as FIX-261027-05, but for files too. A row that is already there keeps its
/// stat (the fresh rootfs's mode and owner), unless it says the wrong kind;
/// then it gets the default stat for what is on the host. New rows are
/// root-owned 0755 directories and 0644 files: the backup is a host copy, so
/// the guest modes it had are not known. Symlinks and other special files
/// are left out. Everything is one transaction; an SQLite error rolls it all
/// back.
///
/// Foundation + SQLite3 only, so the Standalone tests compile it as shipped.
struct FakefsTreeRegistrar {
    enum Outcome: Equatable {
        /// Rows inserted, rows whose kind was corrected, rows already right.
        case registered(inserted: Int, corrected: Int, kept: Int)
        case failed(String)
    }

    static let directoryMode: UInt32 = 0o040755
    static let fileMode: UInt32 = 0o100644

    let rootfs: URL
    var dataURL: URL { rootfs.appendingPathComponent("data") }
    var metaDBURL: URL { rootfs.appendingPathComponent("meta.db") }

    func register(linuxRoot: String) -> Outcome {
        let root = linuxRoot.hasSuffix("/") && linuxRoot.count > 1 ? String(linuxRoot.dropLast()) : linuxRoot
        guard root.hasPrefix("/"), root != "/" else { return .failed("not a guest subtree: \(linuxRoot)") }
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return .failed("cannot open meta.db")
        }
        defer { sqlite3_close(db) }
        // The kernel retries on SQLITE_BUSY for 5s; wait as long for it.
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return .failed("BEGIN: \(String(cString: sqlite3_errmsg(db)))")
        }
        do {
            let writer = try FakefsRowWriter(db: db)
            defer { writer.finalize() }
            let counts = try registerAll(writer: writer, root: root)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw FakefsRowWriter.SQLiteError(message: "COMMIT: \(String(cString: sqlite3_errmsg(db)))")
            }
            return counts
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return .failed(FakefsRowWriter.message(error))
        }
    }

    /// [FIX-261027-19] `base`, its ancestors, and each directory directly
    /// under it on the host get a directory row if they have none - nothing
    /// deeper, and no host symlink. Existing rows are left exactly as they
    /// are (no kind correction). One transaction.
    func registerMountPoints(under base: String) -> Outcome {
        guard base.hasPrefix("/"), base != "/" else { return .failed("not a guest directory: \(base)") }
        let host = dataURL.appendingPathComponent(String(base.dropFirst()))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: host.path, isDirectory: &isDir), isDir.boolValue else {
            return .registered(inserted: 0, corrected: 0, kept: 0)
        }
        var dirs: [String] = []
        var current = base
        while current != "/" && !current.isEmpty {
            dirs.insert(current, at: 0)
            current = (current as NSString).deletingLastPathComponent
        }
        dirs += FakefsGhostDirRepair.entries(of: host, linux: base).dirs.map { $0.1 }
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return .failed("cannot open meta.db")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return .failed("BEGIN: \(String(cString: sqlite3_errmsg(db)))")
        }
        do {
            let writer = try FakefsRowWriter(db: db)
            defer { writer.finalize() }
            var inserted = 0, kept = 0
            for dir in dirs {
                if try writer.exists(dir) { kept += 1; continue }
                try writer.ensure(dir, mode: Self.directoryMode)
                inserted += 1
            }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw FakefsRowWriter.SQLiteError(message: "COMMIT: \(String(cString: sqlite3_errmsg(db)))")
            }
            return .registered(inserted: inserted, corrected: 0, kept: kept)
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return .failed(FakefsRowWriter.message(error))
        }
    }

    private func registerAll(writer: FakefsRowWriter, root: String) throws -> Outcome {
        var inserted = 0, corrected = 0, kept = 0
        func ensure(_ linux: String, mode: UInt32) throws {
            switch try writer.ensure(linux, mode: mode) {
            case .inserted: inserted += 1
            case .corrected: corrected += 1
            case .kept: kept += 1
            }
        }
        // The root's ancestors and the root itself, parent first.
        var chain: [String] = []
        var current = root
        while current != "/" && !current.isEmpty {
            chain.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in chain.reversed() { try ensure(dir, mode: Self.directoryMode) }

        var stack: [(URL, String)] = [(dataURL.appendingPathComponent(String(root.dropFirst())), root)]
        while let (url, linux) = stack.popLast() {
            let listing = FakefsGhostDirRepair.entries(of: url, linux: linux)
            for file in listing.files { try ensure(file, mode: Self.fileMode) }
            for (dirURL, dir) in listing.dirs {
                try ensure(dir, mode: Self.directoryMode)
                stack.append((dirURL, dir))
            }
        }
        return .registered(inserted: inserted, corrected: corrected, kept: kept)
    }
}
