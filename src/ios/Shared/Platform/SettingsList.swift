import SwiftUI

/// A settings page's list: iOS's List, a grouped Form on the Mac, where a
/// List row cuts a section footer to one line whatever its text asks for
/// (SETTINGS_PARITY #24). Section, Toggle, NavigationLink and Button rows
/// look the same in both.
struct SettingsList<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        #if os(macOS)
        Form { content }.formStyle(.grouped)
        #else
        List { content }
        #endif
    }
}

extension View {
    /// A Button used as a whole list row (a choice in a list, with a
    /// checkmark). iOS: unchanged (List draws it as a plain, tappable row).
    /// Mac: a grouped Form draws every Button as a bordered push button, so a
    /// list of choices turned into a stack of grey buttons; plain, with the
    /// whole row clickable.
    func settingsRowButton() -> some View {
        #if os(macOS)
        return buttonStyle(.plain).contentShape(Rectangle())
        #else
        return self
        #endif
    }
}

extension View {
    /// A multi-line text box in a settings form. iOS: unchanged (the form row
    /// is the box). Mac: a grouped form draws a TextEditor with no edge or
    /// background of its own, so an empty one is invisible, in dark mode
    /// especially (SETTINGS_PARITY #11a); give it the text field's look.
    func settingsTextEditorBox() -> some View {
        #if os(macOS)
        return scrollContentBackground(.hidden)
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
        #else
        return self
        #endif
    }
}

extension View {
    /// A settings sheet's form: unchanged on iOS. On the Mac the sheet does
    /// not inherit the settings window's grouped style, so its form falls back
    /// to columns (field titles drawn as leading labels, footers cut to one
    /// line), and a grouped form scrolls, leaving the sheet only as tall as its
    /// first rows - so grouped, with a size of its own.
    func settingsSheetForm() -> some View {
        #if os(macOS)
        return formStyle(.grouped)
            .frame(minWidth: 480, idealWidth: 520, minHeight: 400, idealHeight: 560)
        #else
        return self
        #endif
    }
}

extension View {
    /// A form field's VoiceOver name on the Mac, where a grouped form draws
    /// the title as a separate label that the field itself does not carry.
    /// iOS: unchanged (the field reads its own title).
    func settingsFieldAccessibilityLabel(_ titleKey: LocalizedStringKey) -> some View {
        #if os(macOS)
        return accessibilityLabel(Text(titleKey))
        #else
        return self
        #endif
    }

    /// The same, with a title that is already localized.
    @_disfavoredOverload
    func settingsFieldAccessibilityLabel<S: StringProtocol>(_ title: S) -> some View {
        #if os(macOS)
        return accessibilityLabel(Text(title))
        #else
        return self
        #endif
    }

    /// A field whose title only repeats its section header: no leading label
    /// beside it in a Mac form. iOS: unchanged.
    func settingsFieldLabelHidden() -> some View {
        #if os(macOS)
        return labelsHidden()
        #else
        return self
        #endif
    }
}

extension ToolbarItemPlacement {
    /// A sheet's Cancel button: the bar's leading corner on iOS. On the Mac
    /// that corner (`.navigation`) does not show in a sheet; the cancel
    /// placement does.
    static var sheetCancel: ToolbarItemPlacement {
        #if os(macOS)
        return .cancellationAction
        #else
        return .topBarLeading
        #endif
    }

    /// A sheet's confirm button (Import, Save): the bar's trailing corner on
    /// iOS, the sheet's default button on the Mac.
    static var sheetConfirm: ToolbarItemPlacement {
        #if os(macOS)
        return .confirmationAction
        #else
        return .topBarTrailing
        #endif
    }
}

/// A form text field whose title is its placeholder, as iOS draws it. iOS:
/// exactly the TextField initializer the page would call. A Mac
/// form draws the title as a label beside an empty field, and hiding the label
/// does not bring it back as a placeholder, so there the title is the field's
/// prompt and the label is hidden. The hidden label is what VoiceOver reads:
/// `name` when the placeholder is an example rather than a name ("npx",
/// "Default 60"), else the placeholder. No extra accessibilityLabel - on the
/// Mac it is read in addition to the label ("Client ID, Client ID").
struct SettingsFormField: View {
    private enum Title {
        case key(LocalizedStringKey)
        case verbatim(String)
    }

    private let title: Title
    @Binding private var text: String
    private let axis: Axis?
    private let name: Text?

    /// A string literal title is looked up in the string catalog, as with TextField.
    init(_ titleKey: LocalizedStringKey, text: Binding<String>, axis: Axis? = nil, name: Text? = nil) {
        self.title = .key(titleKey)
        self._text = text
        self.axis = axis
        self.name = name
    }

    /// A string value title is shown as is, as with TextField.
    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, text: Binding<String>, axis: Axis? = nil, name: Text? = nil) {
        self.title = .verbatim(String(title))
        self._text = text
        self.axis = axis
        self.name = name
    }

    var body: some View {
        #if os(macOS)
        Group {
            if let axis {
                TextField(text: $text, prompt: label, axis: axis) { name ?? label }
            } else {
                TextField(text: $text, prompt: label) { name ?? label }
            }
        }
        .labelsHidden()
        #else
        switch title {
        case .key(let key):
            if let axis {
                TextField(key, text: $text, axis: axis)
            } else {
                TextField(key, text: $text)
            }
        case .verbatim(let string):
            if let axis {
                TextField(string, text: $text, axis: axis)
            } else {
                TextField(string, text: $text)
            }
        }
        #endif
    }

    private var label: Text {
        switch title {
        case .key(let key): return Text(key)
        case .verbatim(let string): return Text(verbatim: string)
        }
    }
}
