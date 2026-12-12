import Foundation

private let netShellLogger = AppLogger(category: "Network")

/// Proxy environment for programs run in the iSH shell (ISHShellExecutor.m),
/// following the "iSH Shell" scope in Settings > Network.
///
/// Empty when the scope's route is direct or the local entry is not
/// listening, so the shell environment is exactly as before. Otherwise
/// ALL_PROXY points at the local SOCKS5 entry with remote DNS (socks5h, so
/// MagicDNS names resolve through the route) for curl, git and Go, and
/// HTTP(S)_PROXY at the entry's HTTP proxy front for the tools that cannot
/// use SOCKS: BusyBox wget, Alpine apk and Python urllib / pip / requests.
/// no_proxy keeps loopback local.
@objc(MinisNetworkShellEnvironment)
final class NetworkShellEnvironment: NSObject {
    @objc static func proxyVariables() -> [String: String] {
        let snapshot = NetworkRuntime.shared.snapshot
        let tag = NetworkScope.shell.tag
        let endpoint = snapshot.endpoint(for: tag)
        let route = snapshot.route(for: tag)
        var vars = ShellProxyVariables.make(
            socksURL: endpoint?.url,
            httpURL: endpoint?.httpURL,
            routeIsDirect: route == .direct
        )
        // [FEAT-261021-14 G3] minis-mcp-cli's own route (the "MCP" scope),
        // whatever the shell's: the entry decides per the mcp tag.
        let mcp = ShellProxyVariables.mcp(port: snapshot.port, httpPort: snapshot.httpPort, password: snapshot.password)
        vars.merge(mcp) { _, new in new }
        // [T-net-hardening] Variable names and ports only - never a URL (it
        // carries the entry password). Logged when it changes, not per exec.
        let state: String
        if vars.isEmpty {
            state = "none injected (route=\(route.raw); shell connects directly)"
        } else if let httpPort = endpoint?.httpPort {
            state = "ALL_PROXY → socks5h://shell:<password>@127.0.0.1:\(snapshot.port ?? 0), HTTP_PROXY HTTPS_PROXY → http://shell:<password>@127.0.0.1:\(httpPort), NO_PROXY (+ lowercase) route=\(route.raw)"
        } else {
            state = "ALL_PROXY → socks5h://shell:<password>@127.0.0.1:\(snapshot.port ?? 0), NO_PROXY (+ lowercase); HTTP_PROXY HTTPS_PROXY NOT set - the http front is not listening, so wget / apk / pip connect directly route=\(route.raw)"
        }
        let mcpState = mcp.isEmpty
            ? "MINIS_MCP_PROXY none (entry off: minis-mcp-cli as before)"
            : "MINIS_MCP_PROXY → http://mcp:<password>@127.0.0.1:\(snapshot.httpPort ?? 0) route=\(snapshot.route(for: NetworkScope.mcp.tag).raw)"
        logChange(state + "; " + mcpState)
        return vars
    }

    private static let lock = NSLock()
    private static var lastLogged = ""

    private static func logChange(_ state: String) {
        lock.lock()
        let changed = state != lastLogged
        if changed { lastLogged = state }
        lock.unlock()
        if changed { netShellLogger.info("[Net][Shell] env: \(state)") }
    }
}

// BEGIN shell-proxy-variables
/// [T-net-shell-direct-no-proxy] Which proxy variables the shell gets.
///
/// Only when the user routed the shell somewhere (Tailscale or a proxy). With
/// Tailscale on, the entry also exists for a DIRECT route - so URLSession can
/// split tailnet hosts off - but exporting it to the shell then broke the
/// common tools for every Tailscale user, so a direct shell gets nothing; a
/// tailnet host is still reachable on purpose with `curl --proxy` or by
/// routing the shell scope.
///
/// [FEAT-261020-04] HTTP(S)_PROXY name the entry's HTTP front (http://), not
/// the SOCKS entry: BusyBox wget, Alpine apk (libfetch) and Python urllib /
/// pip / requests cannot use a socks5h:// HTTP(S)_PROXY, and wget's error
/// then printed the URL, entry password included, into the agent's
/// transcript. Without the front they are left unset (those tools connect
/// directly) rather than pointed at SOCKS again.
enum ShellProxyVariables {
    static let noProxy = "localhost,127.0.0.1,::1"

    static func make(socksURL: String?, httpURL: String?, routeIsDirect: Bool) -> [String: String] {
        guard !routeIsDirect, let socks = socksURL, !socks.isEmpty else { return [:] }
        var vars = [
            "ALL_PROXY": socks, "all_proxy": socks,
            "NO_PROXY": noProxy, "no_proxy": noProxy,
        ]
        if let http = httpURL, !http.isEmpty {
            for key in ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy"] { vars[key] = http }
        }
        return vars
    }

    /// [FEAT-261021-14 G3] The variable only minis-mcp-cli reads: the local
    /// entry's HTTP front with the `mcp` tag, set whenever the front listens
    /// - also for a direct MCP route, so the entry (not the shell's proxy
    /// variables or its transparent forwarding) applies the MCP scope.
    /// Nothing while the entry is off: the cli behaves as before.
    static let mcpProxyKey = "MINIS_MCP_PROXY"

    static func mcp(port: Int?, httpPort: Int?, password: String) -> [String: String] {
        guard let port, let httpPort, !password.isEmpty,
              let url = SocksEndpoint(port: port, tag: "mcp", password: password, httpPort: httpPort).httpURL
        else { return [:] }
        return [mcpProxyKey: url]
    }
}
// END shell-proxy-variables
