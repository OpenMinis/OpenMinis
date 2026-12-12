#!/usr/bin/env swift
// [FEAT-261020-10] Source contract checks for:
//   [1] Settings > Network > Network Routing lists every provider's route,
//       through the same NetworkHub calls as the provider's detail page.
//   [2] The sidebar title (name + network pills) is centred on the bar, not
//       on the gap between asymmetric leading / trailing buttons, without a
//       layout feedback loop.
//
// Run: swift NetworkProvidersAndTitleCentreTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

print("[1] providers section")
let net = source("Agent/Network/NetworkSettingsView.swift")
check("routing page shows providersSection after scopesSection",
      net.contains("scopesSection\n                    providersSection"))
check("reads the route as the detail page does", net.contains("get: { hub.providerRoute(instance.id) }"))
check("writes the route as the detail page does", net.contains("set: { hub.setProviderRoute($0, for: instance.id) }"))
check("detail page still uses the same calls",
      net.contains("get: { hub.providerRoute(instanceId) }") && net.contains("set: { hub.setProviderRoute($0, for: instanceId) }"))
// [FEAT-261021-12] Only providers with an override are listed; the rest
// are added in bulk from a multi-select sheet.
check("lists only routed providers", net.contains("let routed = instances.filter { hub.settings.providerRoutes[$0.id] != nil }") && net.contains("ForEach(routed)"))
check("swipe removes the override", net.contains("s.providerRoutes.removeValue(forKey: $0)"))
check("Add Providers shown while some are unrouted", net.contains("if routed.count < instances.count"))
check("add sheet offers only unrouted providers", net.contains("providers.instances.filter { hub.settings.providerRoutes[$0.id] == nil }"))
check("add sheet multi-selects", net.contains("@State private var selected: Set<String> = []"))
check("add sheet applies one route to all in one update", net.contains("hub.update { s in ids.forEach { s.providerRoutes[$0] = raw } }"))
check("add sheet route has no Follow Default", net.contains("RouteOptions(includeFollowDefault: false, proxies: hub.settings.proxies)\n                } label: {\n                    NetworkRowLabel(\"Route\""))
check("same options as the scope rows", net.components(separatedBy: "RouteOptions(includeFollowDefault: true, proxies: hub.settings.proxies)").count - 1 >= 3)
check("Add sheet presented", net.contains("NavigationStack { AddProviderRoutesView() }"))
let catalog = source("Localizable.xcstrings")
for key in ["Providers not listed here follow the Default Route, which is Direct unless you change it. A provider's route can also be set on its page in Settings > Providers.",
            "Add Providers", "Route"] {
    check("in the catalog: \(key.prefix(40))", catalog.contains("\"\(key)\" : {"))
}

print("[2] title centring")
let toolbar = source("Views/ContentView/ContentView+SidebarToolbar.swift")
let centre = source("Views/ContentView/Support/NavBarCenteredTitle.swift")
check("principal content wrapped in NavBarCenteredTitle", toolbar.contains("NavBarCenteredTitle {"))
check("pills inside the centred block", {
    guard let r = toolbar.range(of: "NavBarCenteredTitle {") else { return false }
    return toolbar[r.upperBound...].prefix(1200).contains("NetworkStatusBadges()")
}())
check("sync indicator no longer a zero-width overlay", !toolbar.contains(".offset(x: -27)"))
check("sync indicator laid out beside the name",
      toolbar.contains("titleSyncIndicator(for: migrationSubtitle)\n                                    titleLabel"))
check("centring is a Layout", centre.contains("private struct BarCentreLayout: Layout"))
// The size must not depend on the measured offset, or the bar never settles.
if let a = centre.range(of: "func sizeThatFits("), let b = centre.range(of: "func placeSubviews(", range: a.upperBound..<centre.endIndex) {
    check("sizeThatFits ignores barOffset", !centre[a.upperBound..<b.lowerBound].contains("barOffset"))
} else {
    check("sizeThatFits / placeSubviews found", false)
}
check("probe measures against UINavigationBar", centre.contains("!(v is UINavigationBar)"))
check("probe state written off the layout pass", centre.contains("DispatchQueue.main.async { [weak self] in self?.onChange?(delta) }"))
check("falls back to a capped shift when centred content does not fit",
      centre.contains("fitted <= centred + 0.5") && centre.contains("shift = min(max(barOffset, -slack), slack)"))
check("no temporary verification code left",
      !centre.contains("TEMPVERIFY") && !toolbar.contains("TEMP-VERIFY"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
