#!/usr/bin/env swift
// [T-netmount-p2] Network mounts, app side.
//
//   [1] entry decoding: minimal / old records decode with defaults; round trip
//   [2] secrets never reach network-mounts.json; backend params match backup's
//       working shape (SMB share-less + explicit guest user, blank pass)
//   [3] routing guest paths to a mount: pure prefix match, no look-alikes
//   [4] names are unique across local and network mounts
//   [5] display source never carries a user name or password
//   [6] error summaries (design §9-3)
//   [7] system prompt: unchanged with no network disk; names + guidance with
//   [8] shell hint: which disk failed, from the command's error lines
//   [9] source guards: storage, Keychain, boot hook, names, every reader routed
//
// Run: swift NetworkMountTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let storeSrc = source("Views/Settings/NetworkMountStore.swift")
guard let pure = between(storeSrc, "// BEGIN NetworkMountPure", "// END NetworkMountPure") else {
    print("❌ NetworkMountPure block not found"); exit(1)
}

let harness = """
import Foundation
\(pure)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }
let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601

print("[1] decoding")
let minimal = #"[{"id":"A","name":"nas","remoteType":"smb"}]"#
if let list = try? dec.decode([NetworkMountEntry].self, from: Data(minimal.utf8)), let e = list.first {
    CHECK("a record with only id/name/type decodes", e.name == "nas" && e.remoteType == "smb")
    CHECK("defaults: read-only, 512 MB cache, no pinned cert, revision 0",
          e.readOnly && e.cacheLimitMB == 512 && e.trustedCertSHA256 == nil && e.revision == 0 && e.remotePath == "")
} else { CHECK("a record with only id/name/type decodes", false) }
let future = #"[{"id":"B","name":"docs","remoteType":"webdav","remoteParams":{"url":"https://h/dav"},"newField":42}]"#
CHECK("unknown future keys are ignored", ((try? dec.decode([NetworkMountEntry].self, from: Data(future.utf8)))?.count ?? 0) == 1)
var e = NetworkMountEntry(name: "docs", remoteType: "webdav", remoteParams: ["url": "https://h/dav", "user": "me"],
                          remotePath: "team", trustedCertSHA256: "ab12", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
e.revision = 3
let back = try! dec.decode([NetworkMountEntry].self, from: try! enc.encode([e]))
CHECK("round trip keeps every field", back == [e])
CHECK("guest path + Keychain account", e.guestPath == "/var/minis/mounts/docs" && e.keychainAccount == "mount:\\(e.id)")

print("[2] parameters")
let pub = NetworkMountParams.publicParams(["url": "https://h", "user": "me", "pass": "secret", "secret_access_key": "k", "empty": " "])
CHECK("stored params drop pass / secret_access_key", pub["pass"] == nil && pub["secret_access_key"] == nil)
CHECK("…and blank values, but keep user (blank user = guest)", pub["empty"] == nil && pub["user"] == "me")
let stored = String(decoding: try! enc.encode([NetworkMountEntry(name: "n", remoteType: "webdav", remoteParams: pub, remotePath: "")]), as: UTF8.self)
CHECK("network-mounts.json never contains the password", !stored.contains("secret"))
let smb = NetworkMountParams.backendParams(type: "smb", params: ["host": "nas", "share": "old"], secret: nil)
CHECK("SMB connects share-less (share is the first path level)", smb["share"] == nil && smb["host"] == "nas")
CHECK("SMB with no user is an explicit guest login", smb["user"] == "")
CHECK("password backends always carry pass, blank when anonymous", smb["pass"] == "")
let ftp = NetworkMountParams.backendParams(type: "ftp", params: ["host": "f"], secret: "pw")
CHECK("the secret goes to pass for ftp/smb/sftp/webdav", ftp["pass"] == "pw")
let s3 = NetworkMountParams.backendParams(type: "s3", params: ["endpoint": "e", "access_key_id": "id"], secret: "sk")
CHECK("S3's secret goes to secret_access_key, no pass", s3["secret_access_key"] == "sk" && s3["pass"] == nil)
let s3anon = NetworkMountParams.backendParams(type: "s3", params: ["endpoint": "e"], secret: nil)
CHECK("anonymous S3 gets no key at all", s3anon["secret_access_key"] == nil)

print("[3] routing")
let nas = NetworkMountEntry(name: "nas", remoteType: "smb", remoteParams: [:], remotePath: "")
let list = [nas, e]
func r(_ p: String) -> NetworkMountRoute { NetworkMountRoute.route(forGuestPath: p, in: list) }
CHECK("mount root", r("/var/minis/mounts/nas") == .remote(nas, path: "/"))
CHECK("mount root with trailing slash", r("/var/minis/mounts/nas/") == .remote(nas, path: "/"))
CHECK("nested file", r("/var/minis/mounts/nas/a/b.txt") == .remote(nas, path: "/a/b.txt"))
CHECK("dot segments are normalised", r("/var/minis/mounts/nas/a/../b.txt") == .remote(nas, path: "/b.txt"))
CHECK("a look-alike name is not the mount", r("/var/minis/mounts/nas2/x") == .notRemote)
CHECK("climbing out of the mount is not the mount", r("/var/minis/mounts/nas/../other/x") == .notRemote)
CHECK("the mounts directory itself is local", r("/var/minis/mounts") == .notRemote && r("/var/minis/mounts/") == .notRemote)
CHECK("an unknown (local) mount is local", r("/var/minis/mounts/photos/a.jpg") == .notRemote)
CHECK("everything else is local", r("/var/minis/workspace/nas/a") == .notRemote && r("relative/var/minis/mounts/nas") == .notRemote)
CHECK("host placeholder path is recognised for scanners",
      NetworkMountRoute.isRemote(hostPath: "/root/data/var/minis/mounts/nas/x", dataRoot: "/root/data", in: list)
      && !NetworkMountRoute.isRemote(hostPath: "/root/data/var/minis/mounts/local/x", dataRoot: "/root/data", in: list))

print("[4] names")
CHECK("free name", NetworkMountParams.isNameAvailable("new", network: list, excludingId: nil, localNames: ["photos"]))
CHECK("taken by a local mount", !NetworkMountParams.isNameAvailable("photos", network: list, excludingId: nil, localNames: ["photos"]))
CHECK("taken by a network mount", !NetworkMountParams.isNameAvailable("nas", network: list, excludingId: nil, localNames: []))
CHECK("a mount keeps its own name on edit", NetworkMountParams.isNameAvailable("nas", network: list, excludingId: nas.id, localNames: []))

print("[5] display source")
let withUser = NetworkMountEntry(name: "d", remoteType: "webdav", remoteParams: ["url": "https://me:pw@dav.example.com:8443/remote.php/dav", "user": "me"], remotePath: "files")
CHECK("URL userinfo is dropped", withUser.displaySource == "webdav://dav.example.com:8443/remote.php/dav/files")
let sftpE = NetworkMountEntry(name: "s", remoteType: "sftp", remoteParams: ["host": "box.lan", "port": "2222", "user": "root"], remotePath: "/srv")
CHECK("host + port + absolute path", sftpE.displaySource == "sftp://box.lan:2222/srv")
CHECK("no user name anywhere", !withUser.displaySource.contains("me") && !sftpE.displaySource.contains("root"))
CHECK("server label", withUser.serverLabel == "dav.example.com" && sftpE.serverLabel == "box.lan")

print("[6] error summaries")
let now = Date(timeIntervalSince1970: 1_800_000_000)
let offline = NetworkMountStatus(name: "nas", type: "smb", server: "nas", state: "offline", since: 0, lastCause: "connect",
                                 lastError: "dial tcp 192.168.1.10:445: i/o timeout", retryAt: 1_800_000_042,
                                 consecutiveFailures: 3, cacheBytes: 0)
let off = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 113, cause: "connect", message: "mount is offline"),
                                           status: offline, now: now)
CHECK("offline: names the mount and the real error", off.contains("Network mount \\"nas\\" (smb") && off.contains("is offline: dial tcp 192.168.1.10:445: i/o timeout"))
CHECK("offline: says when the next retry is", off.contains("Next retry in 42s (at 2027-01-15T08:00:42Z)"))
CHECK("offline: tells the model not to hammer it", off.contains("do not retry right away"))
var authSt = offline; authSt.state = "auth-failed"; authSt.lastError = "401 Unauthorized"
let auth = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 13, cause: "auth", message: ""), status: authSt, now: now)
CHECK("auth: login rejected, retrying will not help", auth.contains("rejected the login: 401 Unauthorized") && auth.contains("retrying will not help") && !auth.contains("Next retry"))
let cert = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 13, cause: "certificate", message: "x509: unknown authority"), status: nil, now: now)
CHECK("certificate: says so and points at Settings", cert.contains("certificate that is not trusted") && cert.contains("Settings › Mounted Folders"))
// [T-netmount-403-per-path] A 403 on one path: the disk is online, the login is fine.
var onlineSt = offline; onlineSt.state = "online"; onlineSt.lastError = ""
let forb = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 13, cause: "forbidden", message: "403 Forbidden"), status: onlineSt, now: now)
CHECK("forbidden: this path only, not the login, not unreachable",
      forb.contains("refused access to this path: 403 Forbidden") && forb.contains("the rest of the disk still works")
      && !forb.contains("rejected the login") && !forb.contains("unreachable"))
let ro = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 30, cause: "none", message: ""), status: nil, now: now)
CHECK("read-only: says to copy into the workspace", ro.contains("is read-only") && ro.contains("/var/minis/workspace/"))
let nc = NetworkMountSummary.errorSummary(entry: nas, failure: .notConnected, status: nil, now: now)
CHECK("not connected", nc.contains("is not connected"))
var online = offline; online.state = "online"; online.lastError = ""
let slow = NetworkMountSummary.errorSummary(entry: nas, failure: NetworkMountFailure(errno: 110, cause: "timeout", message: "context deadline exceeded"), status: online, now: now)
CHECK("timeout while online: no retry time", slow.contains("did not answer in time: context deadline exceeded") && !slow.contains("Next retry"))

print("[7] system prompt")
CHECK("no network disk: nothing added", NetworkMountPrompt.section([]) == "")
let sec = NetworkMountPrompt.section([nas, e])
CHECK("lists names and types, sorted", sec.contains("docs [webdav], nas [smb]"))
CHECK("says remote and read-only", sec.contains("Network mounts (remote, read-only)"))
CHECK("points at /proc/fs/netfs and dmesg once, not retrying", sec.contains("cat /proc/fs/netfs/<name>") && sec.contains("dmesg | grep netfs") && sec.contains("instead of retrying"))
CHECK("discourages recursive scans", sec.contains("find, grep -r, du, ls -R"))
CHECK("every line is indented under the mounts entry", sec.split(separator: "\\n").allSatisfy { $0.hasPrefix("  ") })
CHECK("state is not in the prompt (cache stays warm)", !sec.contains("offline") || sec.contains("be offline"))

print("[8] shell hint")
let outLines = "ls: /var/minis/mounts/nas/docs: Host is unreachable\\ncat: can't open '/var/minis/mounts/nas2/a': Host is unreachable\\nok"
let hits = NetworkMountShellHint.failures(in: outLines, entries: list)
CHECK("finds the failing disk", hits.count == 1 && hits.first?.entry.name == "nas" && hits.first?.text == "Host is unreachable")
CHECK("a look-alike name (nas2) is not nas", !NetworkMountShellHint.failures(in: "x /var/minis/mounts/nas2/a: Host is unreachable", entries: list).contains { $0.entry.name == "nas" })
CHECK("busybox's quoted form matches", NetworkMountShellHint.failures(in: "cat: can't open '/var/minis/mounts/nas/a.txt': Operation timed out", entries: list).count == 1)
CHECK("no error text, no hint", NetworkMountShellHint.failures(in: "/var/minis/mounts/nas/a.txt", entries: list).isEmpty)
CHECK("an error on another path, no hint", NetworkMountShellHint.failures(in: "cat: /tmp/x: I/O error", entries: list).isEmpty)
let hOff = NetworkMountShellHint.hint(entry: nas, errnoText: "Host is unreachable", status: offline, now: now)
CHECK("offline disk: the full summary with retry time", hOff?.contains("is offline: dial tcp") == true && hOff?.contains("Next retry in 42s") == true)
let hBudget = NetworkMountShellHint.hint(entry: nas, errnoText: "Operation timed out", status: online, now: now)
CHECK("timeout while online: names the per-command budget", hBudget?.contains("network budget (2000 requests or 60 s per command)") == true)
CHECK("permission denied while online (exec, no x bit): no misleading hint",
      NetworkMountShellHint.hint(entry: nas, errnoText: "Permission denied", status: online, now: now) == nil)
CHECK("login rejected: says so", NetworkMountShellHint.hint(entry: nas, errnoText: "Permission denied", status: authSt, now: now)?.contains("rejected the login") == true)
exit(fails == 0 ? 0 : 1)
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("netmount-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("pure block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("pure checks all pass", status == 0 && !out.contains("❌"))
}

print("[9] source guards")
check("stored in MinisConfig/network-mounts.json, apart from mounted-folders.json",
      storeSrc.contains("AIChatViewModel.minisConfigRoot.appendingPathComponent(\"network-mounts.json\")"))
check("Keychain: backup's service, account mount:<id>",
      storeSrc.contains("static let keychainService = \"com.openminis.app.rclone\"") && storeSrc.contains("\"mount:\\(id)\""))
// [T-netmount-keychain-after-first-unlock] Readable in the background after the
// first unlock (agents read disks with the phone locked), still this-device-only;
// an old WhenUnlocked item is moved over the first time it is read.
check("Keychain item is this-device-only, readable after first unlock",
      storeSrc.contains("static let secretAccessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly")
      && storeSrc.contains("query[kSecAttrAccessible as String] = secretAccessibility")
      && !storeSrc.contains("kSecAttrAccessibleWhenUnlockedThisDeviceOnly"))
check("an old-class Keychain item is upgraded on read",
      storeSrc.contains("[kSecAttrAccessible as String: secretAccessibility] as CFDictionary"))
check("locked since boot: configure waits for unlock instead of sending an empty password",
      storeSrc.contains("if status == errSecInteractionNotAllowed { return nil }")
      && storeSrc.contains("forName: AppLifecycle.protectedDataDidBecomeAvailable"))
// [T-netmount-configure-once] Opening another chat must not rebuild every Go mount.
check("activate builds the Go mount only for a new or changed entry",
      storeSrc.contains("if !isConfigured(e) { configure(e) }")
      && storeSrc.contains("return configuredRevision[e.id] == e.revision")
      && storeSrc.contains("if rc == 0 { configuredRevision[e.id] = e.revision }"))
check("reconfigure (an edit) always rebuilds", storeSrc.contains("static func reconfigure(_ e: NetworkMountEntry) {\n        configure(e)"))
check("deactivate forgets the configured revision", storeSrc.contains("configuredRevision.removeValue(forKey: e.id)\n        lock.unlock()"))
check("limit 10", storeSrc.contains("static let maxCount = 10") && storeSrc.contains("guard list.count < Self.maxCount"))
check("delete removes the credential and the cache",
      storeSrc.contains("Self.deleteSecret(account: entry.keychainAccount)")
      && storeSrc.contains("try? FileManager.default.removeItem(at: NetworkMountStore.cacheURL(id: e.id))"))
check("placeholder removal is rmdir, never recursive", storeSrc.contains("_ = rmdir(host.path)"))
check("both boot paths attach network mounts",
      source("Agent/Chat/AIChatViewModel+Misc.swift").contains("RootfsManager.shared.applyDefaultMountOverlay()\n                // [T-netmount-p2]")
      && source("Agent/Chat/AIChatViewModel+Misc.swift").contains("NetworkMountActivator.activateAll()")
      && source("Views/Rootfs/ISHTerminalView.swift").contains("NetworkMountActivator.activateAll()"))
check("local mounts refuse a network mount's name",
      source("Views/Settings/MountedFoldersManager.swift").contains("&& !NetworkMountStore.shared.snapshot.contains { $0.name == name }"))
let localEntry = between(source("Views/Settings/MountedFoldersManager.swift"), "struct MountedFolderEntry", "\n}\n") ?? ""
check("MountedFolderEntry itself is untouched by network mounts (design §4)", !localEntry.isEmpty && !localEntry.contains("remote"))

let fileTools = source("Agent/Chat/AIChatViewModel+FileTools.swift")
let readBody = between(fileTools, "func executeFileRead(from json: String)", "func executeFileWrite(") ?? ""
if let route = readBody.range(of: "Self.networkRoute(forToolPath: path)"), let local = readBody.range(of: "await resolvePathForDirectRead(path)") {
    check("file_read asks the network route before resolving a local path", route.lowerBound < local.lowerBound)
} else { check("file_read asks the network route before resolving a local path", false) }
check("file_write and file_edit refuse network disks",
      fileTools.components(separatedBy: "if let refusal = Self.networkMountWriteRefusal(path: path) { return refusal }").count - 1 == 2)
let tools = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
check("read_image fetches a network file into a local copy",
      tools.contains("let copy = await Self.localCopyOfNetworkFile(entry, path: inner, toolPath: pathArg)"))
check("shell results get the network hint after redaction",
      tools.contains("toolOutput = redactedOut\n            // [T-netmount-p2]") && tools.contains("Self.networkMountShellHint(toolOutput)"))
let prompt = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
// The mounts line itself is PlatformPrompt.mountsLine() (Shared/Platform/
// PlatformCapabilities.swift, per platform since the Mac prompt).
let platformPrompt = source("Shared/Platform/PlatformCapabilities.swift")
check("system prompt: section sits between the mounts line and its blank line",
      platformPrompt.contains("write tools will reject writes with a clear error.\\n\"\n")
          && prompt.contains("+ PlatformPrompt.mountsLine()\n            // [T-netmount-p2]")
          && prompt.contains("+ NetworkMountPrompt.section(NetworkMountStore.shared.snapshot)\n            + \"\\n\""))
let browser = source("Views/Rootfs/FileBrowserView.swift")
check("Browse Files lists a network disk through its mount object",
      browser.contains("if let loc = networkLocation {\n            loadNetworkItems(loc)\n            return\n        }"))
check("Browse Files opens a network file via a local copy", browser.contains("viewModel.fetchRemote(item) { previewingFile = $0 }"))
check("Browse Files hides import, copy/move/export/delete on network disks",
      browser.contains("if viewModel.networkLocation == nil {  // [T-netmount-p2] read-only") && browser.contains("if !item.isRemote {"))
let media = source("Views/Chat/MinisMediaViews.swift")
check("chat media: network files never fetched on the main thread",
      media.contains("if Thread.isMainThread {\n                return fm.fileExists(atPath: copy.path) ? copy : nil\n            }"))
check("local copies have stable names (not hashValue)", storeSrc.contains("for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }") && !fileTools.contains("hashValue"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
