#if DEBUG
import Foundation

/// Debug-server methods for the embedded Tailscale node (debug.net.ts*).
/// DEBUG builds only, like the debug server that calls them (DebugRPCErr
/// does not exist in Release).
/// The Go calls block, so each one runs detached from the main actor.
enum DebugRPCTailscale {
    /// Carries a JSON-shaped value out of the detached task.
    private struct Box: @unchecked Sendable { let value: [String: Any] }

    private static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try body() }.value
    }

    private static func wrap(_ error: Error) -> DebugRPCErr {
        DebugRPCErr(-32000, error.localizedDescription)
    }

    static func start(params: [String: Any]) async throws -> Any {
        let authKey = params["authKey"] as? String
        let hostname = (params["hostname"] as? String) ?? "minis-ios"
        do {
            try await offMain { try TailscaleNode.shared.start(authKey: authKey, hostname: hostname) }
        } catch { throw wrap(error) }
        return try await status()
    }

    /// [FIX-261019-24] Picks the login page's presenter so both can be tried
    /// on a device (read by TailscaleLoginFlow in DEBUG builds only).
    static func loginPresenter(params: [String: Any]) throws -> Any {
        let key = TailscaleLoginFlow.presenterOverrideKey
        if let mode = params["mode"] as? String {
            switch mode {
            case "safari": UserDefaults.standard.set("safari", forKey: key)
            case "web-auth-session": UserDefaults.standard.removeObject(forKey: key)
            default: throw DebugRPCErr(-32602, "mode must be web-auth-session or safari")
            }
        }
        return ["mode": UserDefaults.standard.string(forKey: key) == "safari" ? "safari" : "web-auth-session"]
    }

    static func status() async throws -> Any {
        do {
            var st = try await offMain { Box(value: try TailscaleNode.shared.status()) }.value
            st["stateFileProtection"] = stateFileProtection()
            return st
        } catch { throw wrap(error) }
    }

    /// Protection class of each file in the state directory (verification of
    /// NSFileProtectionComplete on device).
    private static func stateFileProtection() -> [String: String] {
        let dir = TailscaleNode.stateDirectory
        var out: [String: String] = [:]
        let fm = FileManager.default
        for name in ["."] + ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []) {
            let path = name == "." ? dir.path : dir.appendingPathComponent(name).path
            let p = (try? fm.attributesOfItem(atPath: path))?[.protectionKey] as? FileProtectionType
            out[name] = p?.rawValue ?? "none"
        }
        return out
    }

    static func routes() async throws -> Any {
        do { return try await offMain { Box(value: try TailscaleNode.shared.routes()) }.value }
        catch { throw wrap(error) }
    }

    static func setAcceptRoutes(params: [String: Any]) async throws -> Any {
        guard let on = params["on"] as? Bool else { throw DebugRPCErr(-32602, "on (bool) is required") }
        await MainActor.run { NetworkHub.shared.update { $0.acceptRoutes = on } }
        try? await Task.sleep(nanoseconds: 1_500_000_000)   // apply runs detached
        return try await routes()
    }

    /// debug.net.settings: no params = read; `settings` (partial NetworkSettings
    /// JSON) = merge and apply; `proxyPassword` + `proxyId` = store a password.
    static func settings(params: [String: Any]) async throws -> Any {
        if let id = params["proxyId"] as? String, let pw = params["proxyPassword"] as? String {
            NetworkKeychain.setPassword(pw, for: id)
        }
        if let patch = params["settings"] as? [String: Any] {
            let current = await MainActor.run { NetworkHub.shared.settings }
            var merged = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(current))) as? [String: Any] ?? [:]
            for (k, v) in patch { merged[k] = v }
            let data = try JSONSerialization.data(withJSONObject: merged)
            guard let next = try? JSONDecoder().decode(NetworkSettings.self, from: data) else {
                throw DebugRPCErr(-32602, "settings did not decode as NetworkSettings")
            }
            await MainActor.run { NetworkHub.shared.update { $0 = next } }
            try? await Task.sleep(nanoseconds: 2_500_000_000)   // apply runs detached
        } else if params["proxyId"] != nil {
            await MainActor.run { NetworkHub.shared.apply() }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return await MainActor.run { () -> [String: Any] in
            let hub = NetworkHub.shared
            let s = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(hub.settings))) ?? [:]
            return ["settings": s, "entryPort": hub.entryPort as Any, "lastError": hub.lastError as Any,
                    "tailscale": hub.tailscale.backendState]
        }
    }

    /// debug.net.probe {tag, address}: route + dial through the entry's logic.
    static func probe(params: [String: Any]) async throws -> Any {
        guard let address = params["address"] as? String else { throw DebugRPCErr(-32602, "address is required") }
        let tag = (params["tag"] as? String) ?? "default"
        do { return try await offMain { Box(value: try TailscaleNode.shared.probe(tag: tag, address: address)) }.value }
        catch { throw wrap(error) }
    }

    /// debug.net.diagnose: the same report as Settings > Network > Diagnose.
    static func diagnose() async throws -> Any {
        let r = await NetworkDiagnostics.run()
        let items: [[String: Any]] = r.items.map { ["name": $0.name, "status": $0.status, "detail": NetworkDiagnostics.redact($0.detail), "ms": $0.ms] }
        return ["items": items, "runtime": r.runtime, "text": r.text]
    }

    /// debug.net.killSwitch {on}: on = routing OFF (emergency direct).
    static func killSwitch(params: [String: Any]) async throws -> Any {
        guard let on = params["on"] as? Bool else { throw DebugRPCErr(-32602, "on (bool) is required") }
        await MainActor.run { NetworkHub.shared.setRoutingEnabled(!on) }
        try? await Task.sleep(nanoseconds: 1_500_000_000)   // apply runs detached
        return await MainActor.run { () -> [String: Any] in
            let snap = NetworkRuntime.shared.snapshot
            return ["routingEnabled": NetworkHub.shared.settings.routingEnabled,
                    "entryPort": snap.port as Any, "generation": snap.generation,
                    "shellVariables": NetworkShellEnvironment.proxyVariables().keys.sorted()]
        }
    }

    /// debug.net.entryStop: fault injection - stops the local entry WITHOUT
    /// telling NetworkHub (as if iOS had reclaimed its socket), so the health
    /// check and fallback can be verified. `heal` = run the health check now.
    /// `http` = stop only the entry's HTTP front (FEAT-261020-04).
    static func entryStop(params: [String: Any]) async throws -> Any {
        let httpOnly = params["http"] as? Bool == true
        do {
            try await offMain { httpOnly ? try TailscaleNode.shared.stopHTTPFront() : try TailscaleNode.shared.stopEntry() }
        } catch { throw wrap(error) }
        if params["heal"] as? Bool == true {
            await MainActor.run { NetworkHub.shared.checkHealth(reason: "debug") }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        let h = (try? await offMain { Box(value: try TailscaleNode.shared.entryHealth()) }.value) ?? [:]
        return ["health": h, "runtimePort": NetworkRuntime.shared.snapshot.port as Any,
                "generation": NetworkRuntime.shared.snapshot.generation]
    }

    /// [FEAT-261020-07] debug.net.xparent {action}: the shell's transparent
    /// TCP forwarding. stats (default) = kernel counters and what the app
    /// last pushed; on / off = force the switch; auto = follow the entry
    /// again. Never returns the entry port or password.
    static func xparent(params: [String: Any]) async throws -> Any {
        let action = (params["action"] as? String) ?? "stats"
        switch action {
        case "on": ShellTransparentNet.shared.setOverride(true)
        case "off": ShellTransparentNet.shared.setOverride(false)
        case "auto": ShellTransparentNet.shared.setOverride(nil)
        case "stats": ShellTransparentNet.shared.sync(reason: "debug")
        default: throw DebugRPCErr(-32602, "action must be on, off, auto or stats")
        }
        let s = ShellTransparentNet.shared.current
        return ["action": action, "stats": ISHKernel.xnetStats(), "describe": ISHKernel.xnetDescribe(),
                "app": ["configured": s.configured, "enabled": s.enabled, "override": s.override as Any,
                        "generation": s.generation, "route": s.route, "tailnet": s.tailnet,
                        "everything": s.everything, "hook": s.hook, "exempt": s.exempt,
                        "self": s.selfAddrs, "localNetworks": s.localNetworks, "udpHook": s.udpHook,
                        "resolvers": s.resolvers, "dnsIntercept": s.dnsIntercept, "failClosed": s.failClosed,
                        "lastError": s.lastError as Any],
                "entryUDP": (try? TailscaleNode.shared.entryHealth()["udp"]) as Any]
    }

    static func stop() async throws -> Any {
        do { try await offMain { try TailscaleNode.shared.stop() } }
        catch { throw wrap(error) }
        return ["stopped": true]
    }

    static func logout() async throws -> Any {
        do { try await offMain { try TailscaleNode.shared.logout() } }
        catch { throw wrap(error) }
        return ["loggedOut": true]
    }

    static func dialTest(params: [String: Any]) async throws -> Any {
        guard let address = params["address"] as? String, !address.isEmpty else {
            throw DebugRPCErr(-32602, "address (host:port) is required")
        }
        let timeoutMs = Int32((params["timeoutMs"] as? Int) ?? 8000)
        do {
            let ms = try await offMain { try TailscaleNode.shared.dialTest(address: address, timeoutMs: timeoutMs) }
            return ["address": address, "ms": ms]
        } catch { throw wrap(error) }
    }
}
#endif
