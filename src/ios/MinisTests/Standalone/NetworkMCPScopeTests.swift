#!/usr/bin/env swift
// [FEAT-261021-14 G3] The "MCP" scope of Settings > Network reaches
// minis-mcp-cli (the shell program that talks to HTTP MCP servers), not
// only the app's own MCP OAuth requests.
//
//   [1] Swift (REAL ShellProxyVariables block + NetworkSettings.swift):
//       entry off -> no MINIS_MCP_PROXY (the cli is exactly as before);
//       entry on -> the HTTP front with the `mcp` tag, also for a direct
//       MCP route; never without a password or an HTTP front
//   [2] Python (REAL transport/http.py of the iOS default mount):
//       unset -> no httpx arguments (as before); set -> proxy + trust_env
//       off (the shell's variables no longer decide); loopback servers are
//       never proxied; old httpx gets `proxies=`
//   [3] contracts: both httpx.post calls pass proxy_kwargs; the shell
//       environment merges the variable; logs carry no password
//
// Run: swift NetworkMCPScopeTests.swift   (needs swiftc and python3)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

print("[1] Swift: MINIS_MCP_PROXY")
let shellSrc = source("Agent/Network/NetworkShellEnvironment.swift")
guard let a = shellSrc.range(of: "// BEGIN shell-proxy-variables"),
      let b = shellSrc.range(of: "// END shell-proxy-variables") else {
    print("❌ shell-proxy-variables markers not found"); exit(1)
}
let block = String(shellSrc[a.lowerBound..<b.upperBound])
let main = #"""
import Foundation
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { fails += 1 } }
CHECK("entry off (no port) -> nothing", ShellProxyVariables.mcp(port: nil, httpPort: nil, password: "").isEmpty)
CHECK("SOCKS only, no HTTP front -> nothing", ShellProxyVariables.mcp(port: 5000, httpPort: nil, password: "pw").isEmpty)
CHECK("no password -> nothing", ShellProxyVariables.mcp(port: 5000, httpPort: 5001, password: "").isEmpty)
let v = ShellProxyVariables.mcp(port: 5000, httpPort: 5001, password: "pw")
CHECK("entry on -> http://mcp:pw@127.0.0.1:5001", v == ["MINIS_MCP_PROXY": "http://mcp:pw@127.0.0.1:5001"])
CHECK("shell variables unchanged for a direct shell", ShellProxyVariables.make(socksURL: "socks5h://shell:pw@127.0.0.1:5000", httpURL: nil, routeIsDirect: true).isEmpty)
exit(fails == 0 ? 0 : 1)
"""#
let stub = "import Foundation\nstruct AppLogger { init(category: String) {}; func info(_ s: String) {}; func warning(_ s: String) {}; func error(_ s: String) {} }\n"
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("net-mcp-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
for (n, c) in [("Stub.swift", stub), ("Block.swift", "import Foundation\n" + block), ("main.swift", main)] {
    try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8)
}
let bin = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin,
    iosRoot.appendingPathComponent("Agent/Network/NetworkSettings.swift").path,
    iosRoot.appendingPathComponent("Agent/Network/NetworkSessionFactory.swift").path] +
    ["Stub.swift", "Block.swift", "main.swift"].map { dir.appendingPathComponent($0).path })
check("Swift harness compiles", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (st, out) = run(bin, []); print(out, terminator: "")
    check("Swift checks pass", st == 0)
}

print("\n[2] Python: proxy_kwargs (transport/http.py)")
let cli = iosRoot.appendingPathComponent("default_mount/usr/local/lib/minis-mcp-cli").path
let py = #"""
import sys, types
sys.path.insert(0, sys.argv[1])
fake = types.ModuleType("httpx"); fake.__version__ = "0.28.1"
sys.modules["httpx"] = fake
from transport import http as h
fails = 0
def CHECK(l, ok):
    global fails
    print(("  ✅ " if ok else "  ❌ ") + l)
    fails += 0 if ok else 1
CHECK("unset -> no arguments (as before)", h.proxy_kwargs("https://mcp.example.com/mcp", env={}) == {})
CHECK("empty -> no arguments", h.proxy_kwargs("https://mcp.example.com/mcp", env={"MINIS_MCP_PROXY": " "}) == {})
P = "http://mcp:pw@127.0.0.1:5001"
CHECK("set -> proxy, shell variables ignored", h.proxy_kwargs("https://mcp.example.com/mcp", env={"MINIS_MCP_PROXY": P}) == {"proxy": P, "trust_env": False})
for u in ["http://127.0.0.1:8080/mcp", "http://localhost:3000", "http://[::1]:9/x"]:
    CHECK("loopback %s never proxied" % u, h.proxy_kwargs(u, env={"MINIS_MCP_PROXY": P}) == {"trust_env": False})
fake.__version__ = "0.25.2"
CHECK("httpx < 0.26 -> proxies=", h.proxy_kwargs("https://x/", env={"MINIS_MCP_PROXY": P}) == {"proxies": P, "trust_env": False})
sys.exit(1 if fails else 0)
"""#
let pyFile = dir.appendingPathComponent("t.py")
try! py.write(to: pyFile, atomically: true, encoding: .utf8)
let (pst, pout) = run("/usr/bin/env", ["python3", pyFile.path, cli])
print(pout, terminator: "")
check("Python checks pass", pst == 0)

print("\n[3] contracts")
let http = source("default_mount/usr/local/lib/minis-mcp-cli/transport/http.py")
check("token refresh uses proxy_kwargs", http.contains("**proxy_kwargs(token_endpoint)"))
check("MCP requests use proxy_kwargs", http.contains("**proxy_kwargs(self.url)"))
check("no other httpx request bypasses it", http.components(separatedBy: "httpx.post(").count - 1 == 2)
check("shell environment merges MINIS_MCP_PROXY", shellSrc.contains("let mcp = ShellProxyVariables.mcp(port: snapshot.port, httpPort: snapshot.httpPort, password: snapshot.password)") && shellSrc.contains("vars.merge(mcp)"))
check("log names the variable, never the URL", shellSrc.contains("MINIS_MCP_PROXY → http://mcp:<password>@127.0.0.1:"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
