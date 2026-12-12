import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The general pasteboard on iOS (`UIPasteboard.general`) and macOS
/// (`NSPasteboard.general`). Setting a value replaces what the pasteboard held.
enum Pasteboard {
    static var string: String? {
        get {
            #if os(iOS)
            UIPasteboard.general.string
            #else
            NSPasteboard.general.string(forType: .string)
            #endif
        }
        set {
            #if os(iOS)
            UIPasteboard.general.string = newValue
            #else
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
            #endif
        }
    }

    static var image: PlatformImage? {
        get {
            #if os(iOS)
            UIPasteboard.general.image
            #else
            NSPasteboard.general.readObjects(forClasses: [NSImage.self])?.first as? NSImage
            #endif
        }
        set {
            #if os(iOS)
            UIPasteboard.general.image = newValue
            #else
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.writeObjects([newValue]) }
            #endif
        }
    }

    static var images: [PlatformImage] {
        #if os(iOS)
        UIPasteboard.general.images ?? []
        #else
        NSPasteboard.general.readObjects(forClasses: [NSImage.self]) as? [NSImage] ?? []
        #endif
    }

    /// File URLs on the pasteboard (files copied in Finder / the Files app).
    static var fileURLs: [URL] {
        get {
            #if os(iOS)
            UIPasteboard.general.urls?.filter(\.isFileURL) ?? []
            #else
            NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            #endif
        }
        set {
            #if os(iOS)
            UIPasteboard.general.urls = newValue
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(newValue as [NSURL])
            #endif
        }
    }

    static var hasStrings: Bool {
        #if os(iOS)
        UIPasteboard.general.hasStrings
        #else
        NSPasteboard.general.availableType(from: [.string]) != nil
        #endif
    }

    static var hasImages: Bool {
        #if os(iOS)
        UIPasteboard.general.hasImages
        #else
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
        #endif
    }

    /// Puts raw data on the pasteboard under a uniform type identifier
    /// (e.g. `UTType.png.identifier`).
    static func setData(_ data: Data, forType typeIdentifier: String) {
        #if os(iOS)
        UIPasteboard.general.setData(data, forPasteboardType: typeIdentifier)
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: NSPasteboard.PasteboardType(typeIdentifier))
        #endif
    }
}
