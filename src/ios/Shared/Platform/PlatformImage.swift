import Foundation
import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit

/// The platform image type: `UIImage` on iOS, `NSImage` on macOS.
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
import UniformTypeIdentifiers

/// The platform image type: `UIImage` on iOS, `NSImage` on macOS.
typealias PlatformImage = NSImage

/// The UIImage API shared code relies on, on top of NSImage. Pixel-based
/// methods work on the best bitmap representation, so `scale` is the ratio of
/// pixels to points (2 for a Retina capture), as on iOS.
extension NSImage {
    convenience init(cgImage: CGImage) {
        self.init(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    convenience init?(contentsOfFile path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        self.init(contentsOf: URL(fileURLWithPath: path))
    }

    /// Like `UIImage(systemName:)`: an SF Symbol, or nil when the name is unknown.
    convenience init?(systemName: String) {
        guard let symbol = NSImage(systemSymbolName: systemName, accessibilityDescription: nil),
              let cg = symbol.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        self.init(cgImage: cg, size: symbol.size)
    }

    var cgImage: CGImage? {
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    var scale: CGFloat {
        guard let cg = cgImage, size.width > 0 else { return 1 }
        return CGFloat(cg.width) / size.width
    }

    func pngData() -> Data? {
        encoded(as: .png, properties: [:])
    }

    func jpegData(compressionQuality: CGFloat) -> Data? {
        encoded(as: .jpeg, properties: [.compressionFactor: compressionQuality])
    }

    private func encoded(as type: NSBitmapImageRep.FileType,
                         properties: [NSBitmapImageRep.PropertyKey: Any]) -> Data? {
        guard let cg = cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = size
        return rep.representation(using: type, properties: properties)
    }
}
#endif

extension PlatformImage {
    /// The image drawn into a new bitmap of `size` points at scale 1, so the
    /// result is `size` pixels (what the providers' upload limits count).
    func redrawn(to size: CGSize) -> PlatformImage {
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in draw(in: CGRect(origin: .zero, size: size)) }
        #else
        let width = max(1, Int(size.width.rounded())), height = max(1, Int(size.height.rounded()))
        guard let cg = cgImage,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return self }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let out = ctx.makeImage() else { return self }
        return NSImage(cgImage: out)
        #endif
    }
}

extension Image {
    /// `Image(uiImage:)` on iOS, `Image(nsImage:)` on macOS.
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}
