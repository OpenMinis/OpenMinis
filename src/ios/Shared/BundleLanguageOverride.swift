import Foundation
import ObjectiveC
import SwiftUI

// MARK: - Bundle Language Override

/// Overrides `Bundle.main.localizedString(forKey:value:table:)` so that
/// `String(localized:)` and UIKit strings respect the in-app language setting
/// without requiring an app restart.
extension Bundle {
    private static var overrideBundleKey: UInt8 = 0

    /// The language-specific `.lproj` bundle currently in use, or `nil` for system default.
    var languageBundle: Bundle? {
        get { objc_getAssociatedObject(self, &Self.overrideBundleKey) as? Bundle }
        set { objc_setAssociatedObject(self, &Self.overrideBundleKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Call once at launch to swizzle `localizedString(forKey:value:table:)`.
    static func enableLanguageOverride() {
        let original = class_getInstanceMethod(Bundle.self, #selector(localizedString(forKey:value:table:)))!
        let swizzled = class_getInstanceMethod(Bundle.self, #selector(overrideLocalizedString(forKey:value:table:)))!
        method_exchangeImplementations(original, swizzled)
    }

    @objc private func overrideLocalizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if self == Bundle.main, let bundle = languageBundle {
            return bundle.overrideLocalizedString(forKey: key, value: value, table: tableName)
        }
        return overrideLocalizedString(forKey: key, value: value, table: tableName) // calls original (swizzled)
    }

    /// Sets the override language. Pass `nil` or `""` to revert to system language.
    static func setLanguage(_ code: String?) {
        guard let code, !code.isEmpty,
              let path = Bundle.main.path(forResource: code, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            Bundle.main.languageBundle = nil
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            return
        }
        Bundle.main.languageBundle = bundle
        UserDefaults.standard.set([code], forKey: "AppleLanguages")
    }

    /// [T-fa-locale] True when the app launched in a right-to-left language
    /// (Persian, and Arabic since [T-ar-locale]; any RTL localization takes
    /// this path, nothing is keyed to a language code). iOS would then mirror the whole UI;
    /// the views were never designed for that, so we translate the text and
    /// keep the layout left-to-right. Read from the same launch-time
    /// localization UIKit uses to pick its direction, so the two always agree.
    static let forcesLeftToRightLayout: Bool = {
        let lang = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale.characterDirection(forLanguage: lang) == .rightToLeft
    }()
}

// MARK: - Minimal right-to-left layout (settings-type screens only)

/// [FEAT-261105-11] Arabic and Persian get a mirrored layout on an allow-list
/// of settings-type screens only. Everything else (chat, terminal, code,
/// file paths, rendered Markdown, floating panels, custom-drawn views)
/// keeps the left-to-right layout `forcesLeftToRightLayout` gives the whole
/// app. For every left-to-right language these helpers are no-ops, so the
/// other locales lay out exactly as before.
enum AppLayoutDirection {
    /// The language the UI text is in right now. The in-app choice wins
    /// (`Bundle.setLanguage` swaps the strings live). "System" (empty) means
    /// the launch localization: the strings stay in it until the next launch
    /// even after switching back to System mid-session, so the layout follows
    /// the text, never the other way round.
    static func effectiveLanguage(appLanguage: String) -> String {
        if !appLanguage.isEmpty { return appLanguage }
        return Bundle.main.preferredLocalizations.first ?? "en"
    }

    static func isRightToLeft(language code: String) -> Bool {
        Locale.characterDirection(forLanguage: code) == .rightToLeft
    }

    /// The direction an allow-listed settings screen uses, or `nil` to leave
    /// the inherited (left-to-right) environment untouched.
    /// Always `nil` on the Mac, whose layout this feature leaves alone.
    static func settingsDirection(appLanguage: String) -> LayoutDirection? {
        #if os(macOS)
        return nil
        #else
        return isRightToLeft(language: effectiveLanguage(appLanguage: appLanguage)) ? .rightToLeft : nil
        #endif
    }
}

private struct SettingsLayoutDirectionModifier: ViewModifier {
    // Read here, not passed in, so every allow-listed root follows a language
    // change; the root `.id(appLanguage)` rebuild re-evaluates it as well.
    @AppStorage("appLanguage") private var appLanguage: String = ""

    func body(content: Content) -> some View {
        if let direction = AppLayoutDirection.settingsDirection(appLanguage: appLanguage) {
            content.environment(\.layoutDirection, direction)
        } else {
            content
        }
    }
}

extension View {
    /// Mirror this settings-type screen (and everything pushed onto it) in a
    /// right-to-left language. Put it on the screen's root container only.
    func settingsLayoutDirection() -> some View {
        modifier(SettingsLayoutDirectionModifier())
    }

    /// Keep content that is left-to-right by nature (URLs, keys, paths,
    /// code, monospaced input) left-to-right inside a mirrored screen.
    /// A no-op on the Mac.
    func keepsLeftToRight() -> some View {
        modifier(KeepsLeftToRightModifier())
    }

    /// A monospaced input field (URL, key, header, model id) that stays
    /// left-to-right. In a right-to-left language the EMPTY field draws its
    /// placeholder in the proportional font: Arabic letters set in the
    /// monospaced font lose their joins and read as separate glyphs.
    /// Unchanged in every left-to-right language.
    func monospacedInput(_ text: String, style: Font.TextStyle = .body) -> some View {
        modifier(MonospacedInputModifier(isEmpty: text.isEmpty, style: style))
    }
}

private struct KeepsLeftToRightModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        content.environment(\.layoutDirection, .leftToRight)
        #endif
    }
}

private struct MonospacedInputModifier: ViewModifier {
    let isEmpty: Bool
    let style: Font.TextStyle
    @AppStorage("appLanguage") private var appLanguage: String = ""

    func body(content: Content) -> some View {
        let rightToLeft = AppLayoutDirection.settingsDirection(appLanguage: appLanguage) != nil
        content
            .font(isEmpty && rightToLeft ? .system(style) : .system(style, design: .monospaced))
            .keepsLeftToRight()
    }
}

// MARK: - Content direction (chat text follows its own script)

/// [FEAT-261105-13] The direction a piece of chat CONTENT reads in, decided
/// by its first strong directional character (Unicode bidi rules P2/P3, the
/// same rule as HTML `dir="auto"`). Spaces, punctuation, digits (Latin and
/// Arabic-Indic), symbols, emoji and combining marks are skipped. The chat
/// shell (bubble sides, buttons, gestures) never uses this - only the text
/// inside it does.
enum ContentDirection: Equatable {
    case leftToRight
    case rightToLeft

    /// `nil` when the text has no strong character yet (empty, digits only,
    /// a bullet still waiting for its words) - callers keep what they had.
    static func firstStrong<S: StringProtocol>(in text: S) -> ContentDirection? {
        for scalar in text.unicodeScalars {
            if let direction = strongDirection(of: scalar) { return direction }
        }
        return nil
    }

    /// Ranges (UTF-16, for NSString / NSAttributedString) of path- and
    /// URL-like tokens - `/usr/local/bin`, `./a/b`, `https://x.y/v1`,
    /// `C:\\Temp` - that must stay left-to-right inside a right-to-left line.
    /// Without that their leading slash and separators are reordered by the
    /// bidi algorithm (`/v1` shows as `v1/`). A trailing sentence period or
    /// comma is left out of the token.
    static func leftToRightTokenRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }
        return tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var r = m.range
            while r.length > 0, ".,:;".contains(ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1))) {
                r.length -= 1
            }
            return r.length > 1 ? r : nil
        }
    }

    private static let tokenRegex = try! NSRegularExpression(
        pattern: #"(?:[A-Za-z][A-Za-z0-9+.-]*://[^\s]+)|(?:[A-Za-z0-9_~.:-]*(?:[/\\][A-Za-z0-9_~.@%+=:-]*)+)"#
    )

    /// The strong direction of one scalar, or `nil` for a weak / neutral one.
    static func strongDirection(of scalar: Unicode.Scalar) -> ContentDirection? {
        let v = scalar.value
        switch v {
        case 0x200E: return .leftToRight                 // LRM
        case 0x200F, 0x061C: return .rightToLeft         // RLM, ALM
        default: break
        }
        if isRightToLeftLetter(v) { return .rightToLeft }
        let props = scalar.properties
        // Combining marks take their base's direction; they never decide it.
        if props.generalCategory == .nonspacingMark || props.generalCategory == .enclosingMark
            || props.generalCategory == .spacingMark { return nil }
        if props.isAlphabetic || props.generalCategory == .otherLetter { return .leftToRight }
        return nil
    }

    /// Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, Mandaic, Arabic
    /// Supplement / Extended and the RTL presentation forms - minus the
    /// digits, separators and marks inside those blocks, which are weak.
    private static func isRightToLeftLetter(_ v: UInt32) -> Bool {
        switch v {
        case 0x0660...0x066C, 0x06F0...0x06F9:            // Arabic-Indic digits and separators
            return false
        case 0x060C, 0x06DD, 0x06DE, 0x06E9, 0xFD3E, 0xFD3F: // comma, end of ayah, marks, ornate parentheses
            return false
        case 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED,
             0x0591...0x05BD, 0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7:  // combining marks
            return false
        case 0x0590...0x05FF,                             // Hebrew
             0x0600...0x06FF,                             // Arabic
             0x0700...0x074F,                             // Syriac
             0x0750...0x077F,                             // Arabic Supplement
             0x0780...0x07BF,                             // Thaana
             0x07C0...0x07FF,                             // NKo
             0x0800...0x085F,                             // Samaritan, Mandaic
             0x0860...0x08FF,                             // Syriac Supplement, Arabic Extended
             0xFB1D...0xFDFF,                             // Hebrew / Arabic presentation forms A
             0xFE70...0xFEFC,                             // Arabic presentation forms B (not the U+FEFF BOM)
             0x10800...0x10FFF,                           // historic RTL scripts
             0x1E800...0x1EFFF:                           // Mende Kikakui, Adlam, Arabic math
            return true
        default:
            return false
        }
    }
}

extension AppLayoutDirection {
    /// Whether the app's UI text is in a right-to-left language right now
    /// (ar / fa), read from the stored in-app choice. Used for things that
    /// show app text rather than content, e.g. the composer placeholder.
    static var appTextIsRightToLeft: Bool {
        #if os(macOS)
        return false
        #else
        let stored = UserDefaults.standard.string(forKey: "appLanguage") ?? ""
        return isRightToLeft(language: effectiveLanguage(appLanguage: stored))
        #endif
    }
}

private struct ContentTextDirectionModifier: ViewModifier {
    let rightToLeft: Bool

    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        if rightToLeft {
            // Leading is the right edge here, for both the lines and any
            // frame alignment the caller placed above this modifier.
            content
                .multilineTextAlignment(.leading)
                .environment(\.layoutDirection, .rightToLeft)
        } else {
            content
        }
        #endif
    }
}

extension View {
    /// [FEAT-261105-13] Lay out a piece of chat TEXT in its own direction: a
    /// right-to-left text (first strong character Arabic, Persian, Hebrew)
    /// reads and aligns right-to-left. Left-to-right and undecided text, and
    /// every view on macOS, are returned untouched. Apply it to the text, not
    /// to the bubble or row around it - the chat shell stays left-to-right.
    func contentTextDirection(_ text: String) -> some View {
        modifier(ContentTextDirectionModifier(rightToLeft: ContentDirection.firstStrong(in: text) == .rightToLeft))
    }
}
