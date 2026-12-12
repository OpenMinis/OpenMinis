// ios-counterpart: Agent/Chat/AIChatViewModel+SystemPrompt.swift, Agent/Session/SoulStore.swift (SystemPromptBuilder)
import Foundation

/// What the agent can reach on this platform, as the system prompt states
/// it: one table, so the Mac's prompt is generated rather than a second copy
/// of the iOS one (PLATFORM_DIFFS M-1, M-25, M-28).
///
/// The iOS row reproduces the iOS prompt byte for byte
/// (MinisTests/Standalone/PlatformPromptTests pins it). ISHKernel.m keeps its
/// own `noff_register_unavailable` list for the Mac; the same test checks it
/// against `macOS`'s `.unavailable` tools.
struct PlatformCapabilities: Equatable {
    /// How an `apple-*` command stands on a platform.
    enum ToolState: Equatable {
        /// Works and is listed in the system prompt.
        case listed
        /// Registered but not verified on this platform yet: it runs, but
        /// the prompt does not offer it (M-28).
        case unverified
        /// Answers `not_available` (ISHKernel.m `noff_register_unavailable`).
        case unavailable
    }

    /// Every `apple-*` command without its prefix, in the prompt's order.
    static let appleTools = ["alarm", "bluetooth", "calendar", "clipboard", "device", "healthkit", "homekit", "location", "maps", "media", "nfc", "nlp", "notification", "open", "photos", "player", "reminders", "speak", "speech", "vision", "weather"]

    /// Where the agent runs, as the identity sentence and the helper
    /// preamble say it: "running <environment>." / "inside an app called
    /// Minis, <environment>.". The Mac's names the native macOS app outright:
    /// "iSH" alone reads as the iOS app of that name, and models answered
    /// "an iOS app on your iPhone/iPad" from it.
    var environment: String
    /// "give you access to <frameworks> (...)".
    var frameworks: String
    /// "User-mounted external folders from <mountSource>".
    var mountSource: String
    /// "the only guaranteed way to trigger periodic execution on <systemName>".
    var systemName: String
    /// Tools not named here are `.listed`.
    var toolStates: [String: ToolState] = [:]

    func state(_ tool: String) -> ToolState { toolStates[tool] ?? .listed }

    func lists(_ tool: String) -> Bool { state(tool) == .listed }

    /// The `apple-*` commands the prompt offers, in its order.
    var listedAppleTools: [String] { Self.appleTools.filter(lists) }

    static let iOS = PlatformCapabilities(environment: "on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64)",
                                          frameworks: "iOS frameworks", mountSource: "iOS Files", systemName: "iOS")

    /// M-1: HealthKit, HomeKit, NFC and AlarmKit do not exist on the Mac; the
    /// clipboard, device, media and player offloads need an AppKit port.
    /// M-28: the rest run but are listed only once verified on the Mac -
    /// make a tool `.listed` here when it is.
    static let macOS = PlatformCapabilities(
        environment: "on a Mac, in the native macOS app (not a phone or tablet), with a fully functional iSH Linux shell (Alpine Linux, aarch64, emulated on macOS)",
        frameworks: "macOS frameworks", mountSource: "Finder", systemName: "macOS",
        toolStates: Dictionary(uniqueKeysWithValues: appleTools.map { tool in
            (tool, macUnavailable.contains(tool) ? ToolState.unavailable : .unverified)
        })
    )

    private static let macUnavailable: Set<String> = ["alarm", "clipboard", "device", "healthkit", "homekit", "media", "nfc", "player"]

    static var current: PlatformCapabilities {
        #if os(macOS)
        return .macOS
        #else
        return .iOS
        #endif
    }
}

/// The platform-dependent pieces of the system prompt.
enum PlatformPrompt {
    /// `SystemPromptBuilder`'s identity sentence; `{name}` is the SOUL name.
    static func identityTemplate(_ p: PlatformCapabilities = .current) -> String {
        "You are {name}, a capable AI assistant running \(p.environment). "
    }

    /// The first line of a helper (sub-agent) run's preamble
    /// (`HelperRunner.helperIdentitySection`): the environment, not an identity.
    static func helperEnvironment(_ p: PlatformCapabilities = .current) -> String {
        "You are running as a helper (sub-agent) inside an app called Minis, \(p.environment). This is the calling environment, not your identity — keep your own model identity unchanged."
    }

    /// The `/var/minis/mounts/` line of the shared-directory list.
    static func mountsLine(_ p: PlatformCapabilities = .current) -> String {
        "  /var/minis/mounts/<name>/ — User-mounted external folders from \(p.mountSource) (e.g. an Obsidian vault, Downloads, another app's iCloud container). Presence and names vary per user. Check this directory first when the task references external/user files. Some mounts may be read-only; write tools will reject writes with a clear error.\n"
    }

    /// "Native Apple framework commands": the commands the platform lists,
    /// and the paragraph of each one that has one. Empty when it lists none.
    static func appleCommands(_ p: PlatformCapabilities = .current) -> String {
        let listed = p.listedAppleTools
        guard !listed.isEmpty else { return "" }
        var s = "Native Apple framework commands (available to run via shell_execute):\n"
            + "CLI tools at /usr/local/bin with the apple- prefix give you access to \(p.frameworks) (\(listed.joined(separator: ", "))). "
            + "All output JSON (--compact to minify, -q for data-only). Run any tool with --help for full usage. "
        if p.lists("maps") {
            s += "apple-maps supports search (find nearby POIs), route (directions), and eta (travel time). "
        }
        if p.lists("open") {
            s += "apple-open <url> opens a URL via the system handler. Use shell_execute to run `apple-open <url>` when you want to open something immediately. To offer a tappable link instead, write a standard Markdown link with the URL directly (e.g. [Open in Maps](maps://?daddr=lat,lon)) — the app handles system URL schemes like maps://, tel:, https:// natively. "
        }
        if p.lists("player") {
            s += "apple-player play <file> opens a native audio/video player and returns a session_id; use pause/resume/seek/status/stop to control playback. "
        }
        if p.lists("healthkit") {
            s += "apple-healthkit covers the full HealthKit catalog — 100+ quantity types (body, vitals, cardio fitness, mobility, sleep, audio exposure, nutrition, ...), 60+ category types (symptoms, reproductive, sleep, cardio events), characteristics (sex, DOB, blood type), and special samples (workouts, ECG, audiogram, vision-rx, GAD-7/PHQ-9, state-of-mind). Run `apple-healthkit types` to discover every supported metric with one-line descriptions, then run `apple-healthkit batch --types t1,t2,... --days N` via shell_execute to fetch MULTIPLE metrics in a single call (one authorization prompt, one envelope). Prefer batch over multiple per-metric calls. Use `log --type ... --value ...` to write samples.\n"
        }
        if p.lists("homekit") {
            s += "apple-homekit controls HomeKit smart home devices. Use progressive disclosure: list (compact overview) → search --query/--type/--room (filter) → get --name (full detail with characteristics). set --name --characteristic --value to control devices. scenes lists scenes, trigger --name executes one.\n"
        }
        if p.lists("alarm") {
            s += "apple-alarm sets alarms and timers via AlarmKit (iOS 26+). Alarms can only be viewed in the Minis home screen (alarm icon in the top-right toolbar) or by opening minis://views/alarm. "
                + "After setting an alarm, tell the user it is visible on the Minis home screen and they can tap the alarm icon or open minis://views/alarm to manage it.\n"
        }
        if p.lists("vision") {
            s += "apple-vision provides image analysis via the Vision framework. Subcommands: ocr (text recognition, --lang, --level fast/accurate), barcode (QR/barcode detection), classify (image classification), detect (rectangle detection), faces (face detection), analyze (combined ocr+classify+barcode+faces), "
                + "similarity <img1> <img2> [img3...] (feature-print based image similarity comparison with --threshold 0.0-1.0, returns pairwise distance/similarity scores and duplicate groups), "
                + "overlap <img1> <img2> [img3...] (detect vertical overlapping regions between consecutive image pairs — uses anchor row scan + multi-row verification to find exact stitch points; returns overlap_px, confidence, and region coordinates). Both similarity and overlap accept --threshold 0.0-1.0 (default 0.9). overlap also accepts --skip-top <px> and --skip-bottom <px> to exclude fixed UI (status bar, tab bar) that would cause false matches. "
                + "document <image-or-pdf> (\(p.systemName) 26+) extracts a document's structure from an image or a PDF - scanned, digital or mixed, e.g. a PDF attachment in /var/minis/attachments/uploads/: title, paragraphs, lists and tables (rows, columns, merged cells) per page with coordinates; --format text gives plain text with Markdown tables, --pages 1-3 picks pages.\n"
        }
        return s
    }

    /// Where the host commands' section comes from: set by MinisMac's
    /// Developer ID build (`HostCommandStore.promptSection()`); nil
    /// everywhere else.
    nonisolated(unsafe) static var hostCommandsSource: (() -> String?)?

    /// The host commands the user registered (macOS programs the shell may
    /// run), after the platform's own commands: one paragraph, or "" when the
    /// build has none or the user registered none - the iOS prompt is
    /// unchanged.
    static func hostCommands() -> String {
        guard let section = hostCommandsSource?(), !section.isEmpty else { return "" }
        return section + "\n"
    }

    /// The Apple Shortcuts sentence of "Scheduled tasks".
    static func shortcutsLine(_ p: PlatformCapabilities = .current) -> String {
        "For recurring tasks that must fire even after the app is killed, tell the user to set up an automation in Apple Shortcuts — that is the only guaranteed way to trigger periodic execution on \(p.systemName). "
    }
}
