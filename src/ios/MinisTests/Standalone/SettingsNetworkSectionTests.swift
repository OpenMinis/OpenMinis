// [T-ios-network-section] Settings has its own Network section below Storage -
// Network Routing, Proxies, Tailscale, Shell Container DNS - instead of one
// "Network" row in Agent Runtime, and each has its own minis://settings link.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift SettingsNetworkSectionTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func index(_ s: String, _ needle: String) -> Int {
    guard let r = s.range(of: needle) else { return -1 }
    return s.distance(from: s.startIndex, to: r.lowerBound)
}

let sheet = src("Views/Settings/SettingsSheet.swift")
let network = src("Agent/Network/NetworkSettingsView.swift")
let rootfs = src("Views/Rootfs/RootfsManagementView.swift")
let dnsPage = src("Views/Rootfs/ContainerDnsSettingsView.swift")
let router = src("Shared/DeepLinkRouter.swift")
let coord = src("Shared/DeepLinkCoordinator.swift")
let prompt = src("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
check("sources found", ![sheet, network, rootfs, router, coord, prompt].contains { $0.isEmpty })

print("Settings layout")
let storage = index(sheet, "Section(\"Storage\")")
let net = index(sheet, "Section(\"Network\")")
let perms = index(sheet, "Section(\"Permissions\")")
check("Network section sits between Storage and Permissions", storage >= 0 && storage < net && net < perms)
let netBody = net >= 0 && perms > net
    ? String(sheet[sheet.index(sheet.startIndex, offsetBy: net)..<sheet.index(sheet.startIndex, offsetBy: perms)]) : ""
let rows = ["SettingsDestination.network", "SettingsDestination.proxies",
            "SettingsDestination.tailscale", "SettingsDestination.containerDns"]
check("rows in order: Network Routing, Proxies, Tailscale, Shell Container DNS",
      rows.map { index(netBody, $0) }.allSatisfy { $0 >= 0 }
      && rows.map { index(netBody, $0) } == rows.map { index(netBody, $0) }.sorted())
let runtime = index(sheet, "Section(\"Agent Runtime\")")
let runtimeBody = runtime >= 0 && storage > runtime
    ? String(sheet[sheet.index(sheet.startIndex, offsetBy: runtime)..<sheet.index(sheet.startIndex, offsetBy: storage)]) : ""
check("Agent Runtime no longer has a Network row", !runtimeBody.contains("NetworkSettingsView"))
for (dest, view) in [("case .network:", "NetworkSettingsView(page: .routing)"),
                     ("case .tailscale:", "NetworkSettingsView(page: .tailscale)"),
                     ("case .proxies:", "NetworkSettingsView(page: .proxies)"),
                     ("case .containerDns:", "ContainerDnsSettingsView()")] {
    check("\(dest) opens \(view)", sheet.contains("\(dest)\n                    \(view)"))
}

print("Pages")
check("routing page keeps master switch, default route and Used By",
      network.contains("case .routing:\n                    defaultRouteSection\n                    scopesSection"))
check("Tailscale and proxies pages show their own section",
      network.contains("case .tailscale:\n                    tailscaleSection")
      && network.contains("case .proxies:\n                    proxiesSection"))
check("a sub-page shows the master switch while routing is off",
      network.contains("if page == .routing || !hub.settings.routingEnabled {"))
check("DNS page reuses the Rootfs page's section (one copy of the logic)",
      dnsPage.contains("struct ContainerDnsSettingsView") && dnsPage.contains("ContainerNetworkSection()")
      && rootfs.contains("ContainerNetworkSection()"))

print("Deep links")
/// Port of the router's settings switch for these paths.
func target(_ path: String) -> String? {
    switch path {
    case "network": return "network"
    case "tailscale": return "tailscale"
    case "proxy", "proxies": return "proxies"
    case "dns", "container-dns", "container_dns": return "containerDns"
    default: return nil
    }
}
for (path, want) in [("network", "network"), ("tailscale", "tailscale"), ("proxy", "proxies"),
                     ("proxies", "proxies"), ("dns", "containerDns"), ("container-dns", "containerDns")] {
    check("minis://settings/\(path) → .\(want)", target(path) == want
          && router.contains("coord.pendingSettingsTarget = .\(want)"))
}
check("router maps the paths as the port does",
      router.contains("case \"proxy\", \"proxies\":") && router.contains("case \"dns\", \"container-dns\", \"container_dns\":")
      && router.contains("case \"tailscale\":") && router.contains("case \"network\":"))
check("rootfs link unchanged", router.contains("coord.pendingRootfsManagement = true"))
check("targets exist", coord.contains("case tailscale") && coord.contains("case proxies") && coord.contains("case containerDns"))
check("router doc lists the new links", router.contains("minis://settings/dns") && router.contains("minis://settings/tailscale"))
check("system prompt lists the new paths", prompt.contains("tailscale, proxy (upstream proxies), dns (Shell Container DNS)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
