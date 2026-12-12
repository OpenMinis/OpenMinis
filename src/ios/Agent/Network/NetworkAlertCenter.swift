import Foundation
import SwiftUI
import Combine
import Network

private let logger = AppLogger(category: "Network")

// BEGIN network-alert-event (Foundation only; compiled by MinisTests/Standalone/NetworkAlertTests.swift)
/// [FIX-261019-30] A "[Net][Alert]" / "[Net][Recovered]" line from the Go
/// entry (deps/rclone-mobile/nethub/exitalert.go): a proxy or the Tailscale
/// node failed several connections in a row, or works again.
struct NetworkAlertEvent: Equatable {
    enum Subject: Hashable {
        case proxy(id: String)
        case tailscale
    }

    var subject: Subject
    var recovered = false
    var failures = 0
    var stage = ""
    /// nethub failure class: timeout, dns, refused, unreachable, proxy-auth,
    /// proxy-rejected, tls, closed, other.
    var failureClass = ""
    /// The underlying error, one line (no secrets: host:port and status only).
    var detail = ""

    static func parse(_ line: String) -> NetworkAlertEvent? {
        let recovered: Bool
        let rest: Substring
        if let r = line.range(of: "[Net][Alert] ") {
            recovered = false
            rest = line[r.upperBound...]
        } else if let r = line.range(of: "[Net][Recovered] ") {
            recovered = true
            rest = line[r.upperBound...]
        } else {
            return nil
        }
        var fields: [String: String] = [:]
        var detail = ""
        var cursor = rest[...]
        while !cursor.isEmpty {
            if cursor.hasPrefix("err=") {
                detail = String(cursor.dropFirst(4))
                break
            }
            let token = cursor.prefix { $0 != " " }
            cursor = cursor.dropFirst(token.count).drop { $0 == " " }
            guard let eq = token.firstIndex(of: "=") else { continue }
            fields[String(token[..<eq])] = String(token[token.index(after: eq)...])
        }
        let subject: Subject
        switch fields["exit"] {
        case "proxy":
            guard let id = fields["id"], !id.isEmpty else { return nil }
            subject = .proxy(id: id)
        case "tailscale":
            subject = .tailscale
        default:
            return nil
        }
        return NetworkAlertEvent(subject: subject, recovered: recovered,
                                 failures: Int(fields["failures"] ?? "") ?? 0,
                                 stage: fields["stage"] ?? "", failureClass: fields["class"] ?? "",
                                 detail: detail)
    }
}
// END network-alert-event

/// Shows a banner when a proxy or Tailscale keeps failing, so the user can
/// decide whether to stop using it. Tapping the banner opens that setting.
///
/// No banner while the device itself is offline (the path is the problem,
/// not the proxy), for a proxy or node the settings no longer use, or for a
/// subject the user dismissed in the last 30 minutes. The latest failure
/// per subject stays in `failing` for the settings pages until it recovers.
@MainActor
final class NetworkAlertCenter: ObservableObject {
    static let shared = NetworkAlertCenter()

    @Published private(set) var banner: NetworkAlertEvent?
    @Published private(set) var failing: [NetworkAlertEvent.Subject: NetworkAlertEvent] = [:]

    static let snooze: TimeInterval = 30 * 60
    private var snoozedUntil: [NetworkAlertEvent.Subject: Date] = [:]
    private var online = true
    private let pathMonitor = NWPathMonitor()
    private var settingsSub: AnyCancellable?

    private init() {
        pathMonitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in NetworkAlertCenter.shared.online = ok }
        }
        pathMonitor.start(queue: DispatchQueue(label: "minis.network-alert.path"))
        settingsSub = NetworkHub.shared.$settings.sink { [weak self] s in
            Task { @MainActor in self?.prune(s) }
        }
    }

    /// Called from the Go log callback (any thread).
    nonisolated static func ingest(logLine: String) {
        guard logLine.contains("[Net][Alert]") || logLine.contains("[Net][Recovered]"),
              let e = NetworkAlertEvent.parse(logLine) else { return }
        Task { @MainActor in NetworkAlertCenter.shared.handle(e) }
    }

    func handle(_ e: NetworkAlertEvent) {
        if e.recovered {
            failing[e.subject] = nil
            if banner?.subject == e.subject { banner = nil }
            logger.info("[Net][Alert] \(Self.describe(e.subject)) works again - banner cleared")
            return
        }
        let s = NetworkHub.shared.settings
        guard Self.inUse(e.subject, s) else { return }
        failing[e.subject] = e
        if !online {
            logger.info("[Net][Alert] \(Self.describe(e.subject)) failed \(e.failures)x while the device is offline - no banner")
            return
        }
        if let until = snoozedUntil[e.subject], until > Date() {
            logger.info("[Net][Alert] \(Self.describe(e.subject)) failed \(e.failures)x - banner dismissed earlier, not shown again yet")
            return
        }
        logger.warning("[Net][Alert] \(Self.describe(e.subject)) failed \(e.failures)x in a row (stage=\(e.stage) class=\(e.failureClass)) - showing banner")
        banner = e
    }

    /// The close button: hide it, and keep it hidden for this subject a while.
    func dismissBanner() {
        guard let b = banner else { return }
        snoozedUntil[b.subject] = Date().addingTimeInterval(Self.snooze)
        banner = nil
    }

    /// Tap on the banner: open the setting where the user can stop using it.
    func openSettings() {
        guard let b = banner else { return }
        banner = nil
        switch b.subject {
        case .proxy(let id):
            DeepLinkCoordinator.shared.pendingSettingsTarget = .proxyDetail(proxyId: id)
        case .tailscale:
            DeepLinkCoordinator.shared.pendingSettingsTarget = .tailscale
        }
    }

    private func prune(_ s: NetworkSettings) {
        for subject in failing.keys where !Self.inUse(subject, s) { failing[subject] = nil }
        if let b = banner, !Self.inUse(b.subject, s) { banner = nil }
    }

    private static func inUse(_ subject: NetworkAlertEvent.Subject, _ s: NetworkSettings) -> Bool {
        switch subject {
        case .proxy(let id): return s.routingEnabled && s.proxies.contains { $0.id == id }
        case .tailscale: return s.wantsNode
        }
    }

    private static func describe(_ subject: NetworkAlertEvent.Subject) -> String {
        switch subject {
        case .proxy(let id): return "proxy \(id.prefix(8))"
        case .tailscale: return "tailscale"
        }
    }

    /// Short, user-facing reason for a nethub failure class.
    static func reason(_ failureClass: String) -> String {
        switch failureClass {
        case "timeout": return String(localized: "timed out")
        case "dns": return String(localized: "server name not found")
        case "refused": return String(localized: "connection refused")
        case "unreachable": return String(localized: "server unreachable")
        case "proxy-auth": return String(localized: "username or password rejected")
        case "tls": return String(localized: "secure connection failed")
        case "closed": return String(localized: "connection closed")
        default: return String(localized: "connection failed")
        }
    }
}

/// The floating banner at the top of the app (ContentView).
struct NetworkAlertBanner: View {
    @ObservedObject private var center = NetworkAlertCenter.shared
    @ObservedObject private var hub = NetworkHub.shared

    var body: some View {
        Group {
            if let e = center.banner {
                content(e)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: center.banner)
    }

    private func title(_ e: NetworkAlertEvent) -> String {
        switch e.subject {
        case .proxy(let id):
            let name = hub.settings.proxies.first { $0.id == id }?.displayName ?? id
            return String(localized: "Proxy “\(name)” keeps failing")
        case .tailscale:
            return String(localized: "Tailscale keeps failing")
        }
    }

    private func content(_ e: NetworkAlertEvent) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                center.openSettings()
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(e))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(e.failures) connections in a row failed (\(NetworkAlertCenter.reason(e.failureClass))). Tap to choose whether to keep using it.")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                center.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.orange.opacity(0.95))
        )
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .frame(maxWidth: 480)
        .padding(.top, 8)
    }
}

/// Shown on the Tailscale page and in a proxy's editor while it keeps failing.
struct NetworkFailureNote: View {
    let event: NetworkAlertEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text("\(event.failures) connections in a row failed (\(NetworkAlertCenter.reason(event.failureClass))).")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.subheadline.weight(.medium))
            if !event.detail.isEmpty {
                Text(verbatim: event.detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
    }
}
