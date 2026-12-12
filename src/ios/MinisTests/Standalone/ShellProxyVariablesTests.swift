#!/usr/bin/env swift
// [T-net-shell-direct-no-proxy] The iSH shell gets proxy variables only when
// the user routed the shell scope (Tailscale or a proxy) - never for a direct
// route, even though the local entry exists whenever Tailscale is on.
// The block is cut from NetworkShellEnvironment.swift and compiled as-is.
//
// Run: swift ShellProxyVariablesTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Network/NetworkShellEnvironment.swift"), encoding: .utf8)) ?? ""
guard let a = src.range(of: "// BEGIN shell-proxy-variables"),
      let b = src.range(of: "// END shell-proxy-variables", range: a.upperBound..<src.endIndex) else {
    print("❌ shell-proxy-variables block not found"); exit(1)
}
let block = String(src[a.upperBound..<b.lowerBound])
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
let url = "socks5h://shell:secret@127.0.0.1:41234"
let http = "http://shell:secret@127.0.0.1:41235"
CHECK("direct route + entry up (Tailscale on): no variables", ShellProxyVariables.make(socksURL: url, httpURL: http, routeIsDirect: true).isEmpty)
CHECK("routed but entry down: no variables", ShellProxyVariables.make(socksURL: nil, httpURL: nil, routeIsDirect: false).isEmpty)
CHECK("routed, empty url: no variables", ShellProxyVariables.make(socksURL: "", httpURL: http, routeIsDirect: false).isEmpty)
let v = ShellProxyVariables.make(socksURL: url, httpURL: http, routeIsDirect: false)
CHECK("routed: ALL_PROXY is the SOCKS entry (curl, git)", v["ALL_PROXY"] == url && v["all_proxy"] == url)
CHECK("routed: HTTP(S)_PROXY are the http front (wget, apk, pip)",
      ["HTTP_PROXY","http_proxy","HTTPS_PROXY","https_proxy"].allSatisfy { v[$0] == http })
CHECK("routed: no HTTP(S)_PROXY is socks5h", !["HTTP_PROXY","http_proxy","HTTPS_PROXY","https_proxy"].contains { v[$0]?.hasPrefix("socks") == true })
CHECK("routed: loopback stays local", v["NO_PROXY"] == "localhost,127.0.0.1,::1" && v["no_proxy"] == v["NO_PROXY"])
let noFront = ShellProxyVariables.make(socksURL: url, httpURL: nil, routeIsDirect: false)
CHECK("http front down: ALL_PROXY + NO_PROXY only, HTTP(S)_PROXY unset (not socks5h)",
      noFront.count == 4 && noFront["ALL_PROXY"] == url && noFront["HTTP_PROXY"] == nil && noFront["https_proxy"] == nil)
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("shellproxy-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", main.path, "-o", bin])
check("block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (st, out) = run(bin, []); print(out, terminator: "")
    check("checks pass", st == 0 && !out.contains("❌"))
}
check("the app passes the shell scope's real route",
      src.contains("routeIsDirect: route == .direct") && src.contains("let route = snapshot.route(for: tag)"))
check("the app passes the http front's URL", src.contains("httpURL: endpoint?.httpURL"))
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
