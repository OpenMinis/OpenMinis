#!/usr/bin/env swift
// [FEAT-261018-12] minis-bonjour: argument parsing, service type checks
// against Info.plist NSBonjourServices, TXT records and the item lifecycle.
//
// Compiles the REAL `peer-bridge-rules` block of
// NativeOffloads/PeerBridge.swift (between its BEGIN/END markers) for the
// host, and reads the REAL NSBonjourServices from Info.plist. Checks:
//   [1] every declared type is well formed, none twice, the original five
//       and the 24 added for common LAN devices are there
//   [2] type checks: case, trailing dot, undeclared -> not_declared,
//       _udp refused where TCP is forwarded
//   [3] argument parsing for every command, and its errors
//   [4] TXT entries
//   [5] item states: only a failure while in the background comes back on
//       foreground; stop is final; nothing but starting/ready holds a port
//   [6] `types` data: the original shape plus restricted / entries, every
//       declared type named, an uncatalogued type kept as "other",
//       --category filtering
//
// Run: swift PeerBridgeRulesTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let bridge = source("NativeOffloads/PeerBridge.swift")
guard let a = bridge.range(of: "// BEGIN peer-bridge-rules"),
      let b = bridge.range(of: "// END peer-bridge-rules") else {
    print("❌ peer-bridge-rules markers not found"); exit(1)
}
let rules = "import Foundation\n" + String(bridge[a.lowerBound..<b.upperBound])

let plist = (try? PropertyListSerialization.propertyList(
    from: Data(contentsOf: iosRoot.appendingPathComponent("Info.plist")), format: nil)) as? [String: Any]
guard let declaredSource = plist?["NSBonjourServices"] as? [String] else {
    print("❌ Info.plist has no NSBonjourServices array"); exit(1)
}
let declaredRaw = declaredSource
let declaredLiteral = "[" + declaredRaw.map { "\"\($0)\"" }.joined(separator: ", ") + "]"

// [FEAT-261019-10] Source guards for the Local Discovery switch.
var guardFailures = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { guardFailures += 1 }
}
print("▶️  0. Local Discovery wiring")
guardCheck("the bridge refuses network commands while off",
           bridge.contains("if !NetworkSettings.load().bonjourEnabled && !PeerBridgeRules.allowedWhileDisabled(cmd) {"))
let settingsSrc = source("Agent/Network/NetworkSettings.swift")
guardCheck("on by default, and for settings saved before the switch existed",
           settingsSrc.contains("var bonjourEnabled = true")
           && settingsSrc.contains("bonjourEnabled = try c.decodeIfPresent(Bool.self, forKey: .bonjourEnabled) ?? true"))
let hubSrc = source("Agent/Network/NetworkHub.swift")
guardCheck("turning it off closes open advertisements and forwards",
           hubSrc.contains("PeerBridge.shared.closeAll(reason: \"local discovery turned off\")"))
guardCheck("the switch is in Settings › Network",
           source("Views/Settings/SettingsSheet.swift").contains("LocalDiscoveryToggle()"))
guardCheck("minis-config network.bonjourEnabled",
           source("Agent/Network/NetworkConfigFields.swift").contains("path: \"network.bonjourEnabled\""))

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias R = PeerBridgeRules
let raw: [String] = DECLARED
let declared = R.declaredTypes(raw)

func code<T>(_ r: Result<T, R.Failure>) -> String? {
    if case .failure(let f) = r { return f.code }
    return nil
}
func cmd(_ s: [String]) -> R.Command? { try? R.parse(s).get() }

print("▶️  1. Info.plist NSBonjourServices")
check("every declared entry is a valid type (\(raw.count))", declared.count == raw.count)
for t in ["_ictrl._tcp", "_remotepairing-pairable-host._tcp", "_remotepairing._tcp",
          "_remoted._tcp", "_airplay._tcp"] {
    check("declares \(t)", declared.contains(t))
}
// Common LAN devices (smart home, media, printing, file sharing, general).
let added = ["_hap._tcp", "_matter._tcp", "_matterc._udp", "_hue._tcp",
             "_googlecast._tcp", "_raop._tcp", "_spotify-connect._tcp", "_daap._tcp", "_dpap._tcp",
             "_companion-link._tcp",
             "_ipp._tcp", "_ipps._tcp", "_printer._tcp", "_uscan._tcp", "_scanner._tcp",
             "_smb._tcp", "_afpovertcp._tcp", "_nfs._tcp", "_webdav._tcp",
             "_http._tcp", "_https._tcp", "_ssh._tcp", "_sftp-ssh._tcp", "_workstation._tcp"]
check("24 added types listed", added.count == 24 && Set(added).count == 24)
for t in added {
    check("added \(t) is well formed and declared", R.normalizeType(t) == t && declared.contains(t))
}
check("no type declared twice", Set(declared).count == declared.count)
check("29 declared in all", declared.count == 29)

print("▶️  2. type checks")
check("declared type ok", (try? R.checkType("_ictrl._tcp", declared: declared, tcpOnly: true).get()) == "_ictrl._tcp")
check("case and trailing dot folded", (try? R.checkType("_ICTRL._tcp.", declared: declared, tcpOnly: true).get()) == "_ictrl._tcp")
// A made-up type nobody will ever declare (it was _ssh._tcp until that was).
let undeclared = "_notdeclared-zzz._tcp"
check("fake type is well formed but undeclared", R.normalizeType(undeclared) != nil && !declared.contains(undeclared))
check("undeclared -> not_declared", code(R.checkType(undeclared, declared: declared, tcpOnly: false)) == "not_declared")
if case .failure(let f) = R.checkType(undeclared, declared: declared, tcpOnly: false) {
    check("not_declared lists the declared types", f.message.contains("_ictrl._tcp") && f.exitCode == 4)
}
check("bad shape -> invalid_args", code(R.checkType("ictrl", declared: declared, tcpOnly: false)) == "invalid_args")
check("no leading underscore -> invalid_args", code(R.checkType("ictrl._tcp", declared: declared, tcpOnly: false)) == "invalid_args")
check("_sctp -> invalid_args", code(R.checkType("_x._sctp", declared: declared, tcpOnly: false)) == "invalid_args")
check("long Apple type is valid", R.normalizeType("_remotepairing-pairable-host._tcp") != nil)
check("hyphen at edge invalid", R.normalizeType("_-x._tcp") == nil)
check("_udp refused for forwarding",
      code(R.checkType("_x._udp", declared: ["_x._udp"], tcpOnly: true)) == "invalid_args")
check("_udp ok for browse", (try? R.checkType("_x._udp", declared: ["_x._udp"], tcpOnly: false).get()) == "_x._udp")
check("non-array plist value -> no types", R.declaredTypes("x").isEmpty && R.declaredTypes(nil).isEmpty)

print("▶️  3. parsing")
check("no args -> list", cmd([]) == .list)
check("--compact alone -> list", cmd(["--compact"]) == .list)
check("types", cmd(["types"]) == .types(category: nil))
check("types --category media", cmd(["types", "--category", "media"]) == .types(category: "media"))
check("types with an argument rejected", code(R.parse(["types", "media"])) == "invalid_args")
check("types --category without value rejected", code(R.parse(["types", "--category"])) == "invalid_args")
check("browse default timeout 3, local.",
      cmd(["browse", "_ictrl._tcp"]) == .browse(type: "_ictrl._tcp", domain: "local.", timeout: 3, p2pOnly: false))
check("browse --timeout 5 --p2p-only",
      cmd(["browse", "_ictrl._tcp", "--timeout", "5", "--p2p-only"]) == .browse(type: "_ictrl._tcp", domain: "local.", timeout: 5, p2pOnly: true))
check("browse --timeout 0 rejected", code(R.parse(["browse", "_x._tcp", "--timeout", "0"])) == "invalid_args")
check("browse --timeout 61 rejected", code(R.parse(["browse", "_x._tcp", "--timeout", "61"])) == "invalid_args")
check("browse without type rejected", code(R.parse(["browse"])) == "invalid_args")
check("advertise with TXT",
      cmd(["advertise", "_ictrl._tcp", "My Shell", "8080", "v=1", "flag"])
        == .advertise(type: "_ictrl._tcp", name: "My Shell", guestPort: 8080, txt: ["v": "1", "flag": ""]))
check("advertise --p2p-only rejected (always on every link)",
      code(R.parse(["advertise", "_x._tcp", "n", "80", "--p2p-only"])) == "invalid_args")
check("advertise port 0 rejected", code(R.parse(["advertise", "_x._tcp", "n", "0"])) == "invalid_args")
check("advertise port 70000 rejected", code(R.parse(["advertise", "_x._tcp", "n", "70000"])) == "invalid_args")
check("advertise missing port rejected", code(R.parse(["advertise", "_x._tcp", "n"])) == "invalid_args")
check("advertise 64-byte name rejected", code(R.parse(["advertise", "_x._tcp", String(repeating: "a", count: 64), "80"])) == "invalid_args")
check("advertise 63-byte name ok", cmd(["advertise", "_x._tcp", String(repeating: "a", count: 63), "80"]) != nil)
check("connect name", cmd(["connect", "iPad"]) == .connect(target: .service(name: "iPad", type: nil, domain: "local."), p2pOnly: false))
check("connect name --type",
      cmd(["connect", "iPad", "--type", "_ictrl._tcp"]) == .connect(target: .service(name: "iPad", type: "_ictrl._tcp", domain: "local."), p2pOnly: false))
check("connect --host/--port",
      cmd(["connect", "--host", "fe80::1%awdl0", "--port", "62078"]) == .connect(target: .address(host: "fe80::1%awdl0", port: 62078), p2pOnly: false))
check("connect --host without --port rejected", code(R.parse(["connect", "--host", "h"])) == "invalid_args")
check("connect name and --host rejected", code(R.parse(["connect", "n", "--host", "h", "--port", "1"])) == "invalid_args")
check("connect without target rejected", code(R.parse(["connect"])) == "invalid_args")
check("resolve default timeout 5",
      cmd(["resolve", "iPad", "--p2p-only"]) == .resolve(target: .service(name: "iPad", type: nil, domain: "local."), timeout: 5, p2pOnly: true))
check("stop id", cmd(["stop", "fwd-2"]) == .stop(id: "fwd-2"))
check("stop --all", cmd(["stop", "--all"]) == .stop(id: nil))
check("stop without id rejected", code(R.parse(["stop"])) == "invalid_args")
check("unknown command rejected", code(R.parse(["scan"])) == "invalid_args")
check("unknown option rejected", code(R.parse(["browse", "_x._tcp", "--wifi"])) == "invalid_args")
check("option missing its value rejected", code(R.parse(["browse", "_x._tcp", "--timeout"])) == "invalid_args")
check("-q and --compact pass", cmd(["list", "-q", "--compact"]) == .list)

print("▶️  4. TXT")
check("key=value and bare key", (try? R.parseTXT(["a=1", "b"]).get()) == ["a": "1", "b": ""])
check("value may contain '='", (try? R.parseTXT(["a=x=y"]).get()) == ["a": "x=y"])
check("empty key rejected", code(R.parseTXT(["=1"])) == "invalid_args")
check("duplicate key rejected", code(R.parseTXT(["a=1", "a=2"])) == "invalid_args")
check("non-ASCII key rejected", code(R.parseTXT(["名=1"])) == "invalid_args")
check("256-byte entry rejected", code(R.parseTXT(["k=" + String(repeating: "x", count: 254)])) == "invalid_args")
check("255-byte entry ok", (try? R.parseTXT(["k=" + String(repeating: "x", count: 253)]).get()) != nil)

print("▶️  5. item states")
let n = R.next
check("starting -> ready", n(.starting, .listenerReady, false) == .ready)
check("fail in foreground stays failed", n(.ready, .listenerFailed("x"), false) == .failed(reason: "x", revivable: false))
check("fail in background is revivable", n(.ready, .listenerFailed("x"), true) == .failed(reason: "x", revivable: true))
check("revivable restarts on foreground", n(.failed(reason: "x", revivable: true), .enteredForeground, false) == .starting)
check("foreground failure does not restart", n(.failed(reason: "x", revivable: false), .enteredForeground, false) == .failed(reason: "x", revivable: false))
check("ready unchanged by foreground", n(.ready, .enteredForeground, false) == .ready)
check("stop from any state", [R.ItemState.starting, .ready, .failed(reason: "x", revivable: true)].allSatisfy { n($0, .stop, false) == .stopped })
check("stopped is final", [R.ItemEvent.listenerReady, .listenerFailed("x"), .enteredForeground].allSatisfy { n(.stopped, $0, false) == .stopped })
check("late ready after failure ignored", n(.failed(reason: "x", revivable: false), .listenerReady, false) == .failed(reason: "x", revivable: false))
check("only starting/ready hold a port",
      R.ItemState.starting.holdsListener && R.ItemState.ready.holdsListener
      && !R.ItemState.failed(reason: "x", revivable: true).holdsListener && !R.ItemState.stopped.holdsListener)

print("▶️  6. failures right after resume")
let f = R.failureFromSuspension
check("in background -> from suspension", f(true, nil))
check("never foregrounded, in foreground -> not", !f(false, nil))
check("1 s after foreground -> from suspension", f(false, 1))
check("just under the grace -> from suspension", f(false, R.resumeGrace - 0.01))
check("at the grace -> not", !f(false, R.resumeGrace))
check("long after -> not", !f(false, 600))
check("clock went back -> not", !f(false, -1))
check("late failure then restart: failed(revivable) -> starting",
      n(n(.ready, .listenerFailed("DefunctConnection"), f(false, 1)), .enteredForeground, false) == .starting)

print("▶️  6. types data")
func data(_ d: [String], _ c: String? = nil) -> [String: Any]? { try? R.typesData(declared: d, category: c).get() }
func entries(_ x: [String: Any]?) -> [[String: Any]] { (x?["entries"] as? [[String: Any]]) ?? [] }
let all = data(declared)
check("keeps types and source", (all?["types"] as? [String]) == declared
      && (all?["source"] as? String) == "Info.plist NSBonjourServices")
check("restricted: true", (all?["restricted"] as? Bool) == true)
check("one entry per declared type, in order", entries(all).compactMap { $0["type"] as? String } == declared)
check("every entry declared: true", entries(all).allSatisfy { ($0["declared"] as? Bool) == true })
check("every declared type is in the catalog (none 'other')",
      entries(all).allSatisfy { ($0["category"] as? String) != "other" && !(($0["description"] as? String) ?? "").isEmpty })
check("catalog has no duplicate type", Set(R.typeCatalog.map { $0.type }).count == R.typeCatalog.count)
check("catalog types are well formed", R.typeCatalog.allSatisfy { R.normalizeType($0.type) == $0.type })
let hap = entries(all).first { ($0["type"] as? String) == "_hap._tcp" }
check("_hap._tcp: smart-home, HomeKit accessories",
      (hap?["category"] as? String) == "smart-home" && (hap?["description"] as? String) == "HomeKit accessories")
let extra = entries(data(["_ictrl._tcp", "_brand-new._tcp"]))
check("uncatalogued type kept as other with empty description",
      extra.count == 2 && (extra[1]["category"] as? String) == "other" && (extra[1]["description"] as? String) == "")
let media = data(declared, "Media")
check("--category filters both lists (case folded)",
      (media?["category"] as? String) == "media" && !entries(media).isEmpty
      && entries(media).allSatisfy { ($0["category"] as? String) == "media" }
      && (media?["types"] as? [String])?.contains("_googlecast._tcp") == true
      && (media?["types"] as? [String])?.contains("_ipp._tcp") == false)
check("--category other lists uncatalogued only",
      (data(["_ictrl._tcp", "_brand-new._tcp"], "other")?["types"] as? [String]) == ["_brand-new._tcp"])
check("unknown category -> invalid_args naming the categories",
      code(R.typesData(declared: declared, category: "toasters")) == "invalid_args")
check("categories end with other", R.typeCategories.last == "other" && R.typeCategories.contains("printing"))
check("empty declared list -> empty entries", entries(data([])).isEmpty)

print("▶️  7. Local Discovery off [FEAT-261019-10]")
for (args, allowed) in [(["types"], true), (["list"], true), (["stop", "--all"], true),
                        (["browse", "_ictrl._tcp"], false), (["advertise", "_ictrl._tcp", "N", "8080"], false),
                        (["connect", "--host", "10.0.0.2", "--port", "80"], false),
                        (["resolve", "N", "--type", "_ictrl._tcp"], false)] {
    if let c = cmd(args) {
        check("\(args[0]) \(allowed ? "still runs" : "is refused") while off", R.allowedWhileDisabled(c) == allowed)
    } else {
        check("\(args.joined(separator: " ")) parses", false)
    }
}
check("refusal is code disabled, exit 3, names the setting",
      R.disabled.code == "disabled" && R.disabled.exitCode == 3 && R.disabled.message.contains("Local Discovery"))

print(failures == 0 ? "\n✅ all passed" : "\n❌ \(failures) failed")
exit(failures == 0 ? 0 : 1)
"""#.replacingOccurrences(of: "DECLARED", with: declaredLiteral)

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("peer-bridge-rules-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
try! rules.write(to: dir.appendingPathComponent("rules.swift"), atomically: true, encoding: .utf8)
try! main.write(to: dir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let build = Process()
build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
build.arguments = ["swiftc", "-o", exe, dir.appendingPathComponent("rules.swift").path, dir.appendingPathComponent("main.swift").path]
try! build.run(); build.waitUntilExit()
guard build.terminationStatus == 0 else { print("❌ compile failed"); exit(1) }
let run = Process()
run.executableURL = URL(fileURLWithPath: exe)
try! run.run(); run.waitUntilExit()
try? FileManager.default.removeItem(at: dir)
exit(run.terminationStatus == 0 && guardFailures == 0 ? 0 : 1)
