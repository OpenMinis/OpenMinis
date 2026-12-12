import XCTest
@testable import Minis

/// `minis-config` for Settings › Network [FEAT-261019-01]: the fields and the
/// `proxies` collection registered in Agent/Network/NetworkConfigFields.swift.
///
/// Runs the same steps the CLI bridge does for a `set` (normalize → validate →
/// write → read back) against the live NetworkHub of the test host, whose
/// UserDefaults and Keychain belong to the test host only. Nothing here turns
/// Tailscale on, so no node is started.
@MainActor
final class NetworkConfigFieldsTests: XCTestCase {

    private var saved = NetworkSettings()

    override func setUp() async throws {
        ConfigRegistry.shared.registerBuiltinsIfNeeded()
        saved = NetworkHub.shared.settings
        NetworkHub.shared.update { $0 = NetworkSettings() }
    }

    override func tearDown() async throws {
        for p in NetworkHub.shared.settings.proxies { NetworkHub.shared.deleteProxy(p.id) }
        NetworkHub.shared.update { $0 = saved }
    }

    private func field(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws -> ConfigField {
        try XCTUnwrap(ConfigRegistry.shared.resolveField(path: path), "no field at \(path)", file: file, line: line)
    }

    /// What the bridge does for `minis-config set <path> <raw>`.
    @discardableResult
    private func set(_ path: String, _ raw: String) throws -> ConfigValue {
        let f = try field(path)
        let parsed = try XCTUnwrap(ConfigValue.decode(cliValue: raw, for: f.valueSchema), "unparseable \(raw)")
        let value = try f.normalizeForWrite(parsed)
        try f.validateForWrite(value)
        try f.write(value)
        return try f.read()
    }

    private func addProxy(_ json: String) throws -> String {
        let coll = try XCTUnwrap(ConfigRegistry.shared.collection(basePath: "proxies"))
        return try coll.add(try XCTUnwrap(ConfigValue.decode(json: json)))
    }

    // MARK: - Registration

    func testEverySettingOnTheNetworkPagesHasAPath() throws {
        for path in ["network.routingEnabled", "network.bonjourEnabled", "network.defaultRoute", "network.status",
                     "network.routes.shell", "network.routes.browser", "network.routes.mcp", "network.routes.backup",
                     "network.tailscale.enabled", "network.tailscale.hostname", "network.tailscale.acceptRoutes",
                     "network.tailscale.exitNode", "network.tailscale.exitNodeDNS", "network.tailscale.exitNodeFailClosed",
                     "network.tailscale.loggedIn", "network.tailscale.authKey",
                     "network.tailscale.signOutAndClear", "network.tailscale.status",
                     "network.dnsMode", "network.dnsCustomServers"] {
            _ = try field(path)
        }
        XCTAssertTrue(ConfigRegistry.shared.topics().contains("proxies"))
    }

    // MARK: - Proxies collection

    func testAddEditAndRemoveAProxy() throws {
        let id = try addProxy(#"{"type":"http","host":" 10.0.0.2 ","name":"Office","bypass":"a.com, *.b.com"}"#)
        let p = try XCTUnwrap(NetworkHub.shared.settings.proxies.first { $0.id == id })
        XCTAssertEqual(p.kind, .http)
        XCTAssertEqual(p.host, "10.0.0.2")
        XCTAssertEqual(p.port, 8080, "the usual port for the type when none is given")
        XCTAssertEqual(p.bypass, ["a.com", "*.b.com"])
        XCTAssertEqual(ConfigRegistry.shared.collection(basePath: "proxies")?.childIds(), [id])

        XCTAssertEqual(try set("proxies.\(id).port", "3128"), .int(3128))
        XCTAssertEqual(try set("proxies.\(id).type", "socks5"), .string("socks5"))
        XCTAssertEqual(try set("proxies.\(id).bypass", "x.com\n10.0.0.0/8,,"),
                       .array([.string("x.com"), .string("10.0.0.0/8")]))
        XCTAssertThrowsError(try set("proxies.\(id).port", "70000"))
        XCTAssertThrowsError(try set("proxies.\(id).host", #""""#), "the server cannot be emptied")

        try field("proxies.\(id).password").write(.string("s3cret"))   // write-only: no read-back
        XCTAssertEqual(NetworkKeychain.password(for: id), "s3cret")
        XCTAssertThrowsError(try field("proxies.\(id).password").read(), "write-only")

        try ConfigRegistry.shared.collection(basePath: "proxies")?.remove(id: id)
        XCTAssertTrue(NetworkHub.shared.settings.proxies.isEmpty)
        XCTAssertEqual(NetworkKeychain.password(for: id), "")
    }

    func testAddRejectsAMissingHostOrBadValues() throws {
        XCTAssertThrowsError(try addProxy(#"{"type":"http"}"#))
        XCTAssertThrowsError(try addProxy(#"{"type":"ftp","host":"h"}"#))
        XCTAssertThrowsError(try addProxy(#"{"host":"h","port":0}"#))
        XCTAssertTrue(NetworkHub.shared.settings.proxies.isEmpty)
    }

    func testProxyPasswordIsMaskedInTheConfirmSheetAndAudit() {
        let payload = ConfigValue.object(["host": .string("h"), "password": .string("s3cret")])
        guard case .object(let masked) = RedactedConfigValue(payload: payload).value else { return XCTFail() }
        XCTAssertNotEqual(masked["password"], .string("s3cret"))
        XCTAssertNotEqual(RedactedConfigValue(fieldLeaf: "authKey", value: .string("tskey-auth-x")).value,
                          .string("tskey-auth-x"))
    }

    // MARK: - Routes

    func testRoutesAcceptAProxyByNameAndStoreItsId() throws {
        let id = try addProxy(#"{"type":"socks5","host":"10.0.0.3","name":"Lab"}"#)
        XCTAssertEqual(try set("network.defaultRoute", "Lab"), .string("proxy:\(id)"))
        XCTAssertEqual(try set("network.routes.shell", "PROXY:lab"), .string("proxy:\(id)"))
        XCTAssertEqual(try set("network.routes.browser", "Direct"), .string("direct"))
        XCTAssertEqual(try set("network.routes.mcp", "follow"), .string("default"))
        XCTAssertEqual(NetworkHub.shared.settings.route(for: .shell), .proxy(id))
        if case .text(let name) = NetworkConfigRoute.phrase(.string("proxy:\(id)")) {
            XCTAssertEqual(name, "Lab", "the confirm sheet names the proxy, not its uuid")
        } else { XCTFail("expected the proxy's name") }

        // Removing the proxy sends the routes that used it back (NetworkHub.deleteProxy).
        try ConfigRegistry.shared.collection(basePath: "proxies")?.remove(id: id)
        XCTAssertEqual(NetworkHub.shared.settings.defaultRoute, "direct")
        XCTAssertEqual(NetworkHub.shared.settings.route(for: .shell), .followDefault)
    }

    func testRoutesRejectUnknownValuesBeforeTheConfirmSheet() throws {
        XCTAssertThrowsError(try set("network.defaultRoute", "default"), "the default route cannot follow itself")
        XCTAssertThrowsError(try set("network.routes.backup", "proxy:nope"))
        XCTAssertThrowsError(try set("network.routes.backup", "vpn")) { error in
            XCTAssertTrue(String(describing: error).contains("direct"), "the error lists the valid routes")
        }
        XCTAssertEqual(NetworkHub.shared.settings.route(for: .backup), .followDefault, "nothing was written")
    }

    func testMasterSwitch() throws {
        XCTAssertEqual(try set("network.routingEnabled", "false"), .bool(false))
        XCTAssertFalse(NetworkHub.shared.settings.routingEnabled)
        XCTAssertEqual(try set("network.routingEnabled", "true"), .bool(true))
        guard case .object(let status) = try field("network.status").read() else { return XCTFail() }
        XCTAssertEqual(status["routingEnabled"], .bool(true))
    }

    func testLocalDiscoverySwitch() throws {
        XCTAssertTrue(NetworkSettings().bonjourEnabled, "on by default")
        XCTAssertEqual(try set("network.bonjourEnabled", "false"), .bool(false))
        XCTAssertFalse(NetworkHub.shared.settings.bonjourEnabled)
        XCTAssertTrue(NetworkHub.shared.settings.routingEnabled, "independent of the master switch")
        XCTAssertEqual(try set("network.bonjourEnabled", "true"), .bool(true))
    }

    // MARK: - Tailscale (never started here)

    func testTailscaleSettingsAndGuards() throws {
        XCTAssertEqual(try set("network.tailscale.hostname", " my-ipad "), .string("my-ipad"))
        XCTAssertThrowsError(try set("network.tailscale.hostname", "my ipad"))
        XCTAssertEqual(try set("network.tailscale.acceptRoutes", "true"), .bool(true))
        XCTAssertEqual(try set("network.tailscale.exitNode", "none"), .string(""))
        XCTAssertThrowsError(try set("network.tailscale.exitNode", "100.64.0.9"), "not connected, so no exit node can be chosen")
        XCTAssertThrowsError(try set("network.tailscale.loggedIn", "true"), "logging in needs an auth key or the browser")
        XCTAssertThrowsError(try field("network.tailscale.authKey").write(.string("not-a-key")))
        XCTAssertFalse(NetworkHub.shared.settings.tailscaleEnabled, "a rejected auth key does not turn Tailscale on")
        XCTAssertThrowsError(try field("network.tailscale.authKey").read())
        guard case .object(let status) = try field("network.tailscale.status").read() else { return XCTFail() }
        XCTAssertEqual(status["state"], .string("off"))
    }

    // MARK: - Provider route

    func testProviderNetworkRoute() throws {
        guard let id = ProviderConfigStore.shared.config.instances.first?.id else {
            throw XCTSkip("no provider instance in the test host")
        }
        let before = NetworkHub.shared.providerRoute(id)
        defer { NetworkHub.shared.setProviderRoute(before, for: id) }
        XCTAssertEqual(try set("providers.\(id).networkRoute", "tailscale"), .string("tailscale"))
        XCTAssertEqual(NetworkHub.shared.providerRoute(id), .tailscale)
        XCTAssertEqual(try set("providers.\(id).networkRoute", "default"), .string("default"))
        XCTAssertThrowsError(try set("providers.\(id).networkRoute", "proxy:nope"))
    }
}
