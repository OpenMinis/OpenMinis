//
//  FloatingImageContent.swift
//  MinisApp
//
//  [FEAT-261108-03] An image, or a set of images, in a floating window.
//
//  [G10] A tap on the icon opens the chat's own image gallery
//  (MessageImageGallery) at the image last shown; floating the gallery again
//  goes back to the same icon, at the page it was on. The long-press
//  preview shows that image, whole.
//

import SwiftUI
import UIKit

@MainActor
final class FloatingImageContent: FloatingContent {
    let items: [GalleryItem]
    let startIndex: Int
    let aspectRatio: CGFloat
    /// [G7] The image on screen (the gallery pages through a set).
    var currentIndex: Int {
        didSet { if currentIndex != oldValue { loadPreviewImage() } }
    }
    /// [G8] That image, decoded for the long-press preview (loaded ahead:
    /// the preview is asked for synchronously).
    private var previewImage: UIImage?

    var kind: FloatingContentKind { .image }
    var title: String {
        items.indices.contains(startIndex) ? items[startIndex].title : AppLocalized("Image")
    }

    /// `aspect`: of the image shown first (width / height), when known.
    init(items: [GalleryItem], startIndex: Int, aspect: CGFloat?) {
        self.items = items
        self.startIndex = max(0, min(startIndex, max(items.count - 1, 0)))
        self.currentIndex = self.startIndex
        let a = aspect ?? 4.0 / 3.0
        self.aspectRatio = min(max(a, 0.4), 2.5)
        loadPreviewImage()
    }

    /// One image file (minis-open --float, a minis:// image link).
    convenience init(fileURL: URL) {
        // Decoded for display, like every chat preview (2048 px cap).
        let image = (try? Data(contentsOf: fileURL)).flatMap { downsampleImageData($0, maxPixelSize: 2048) }
        let item = GalleryItem(id: fileURL.absoluteString, title: fileURL.lastPathComponent,
                               load: { image }, source: .file(fileURL))
        let aspect = image.map { $0.size.width / max($0.size.height, 1) }
        self.init(items: [item], startIndex: 0, aspect: aspect)
    }

    /// [G10] The gallery, full screen, at the image last shown.
    func makeOriginalPreview() -> FloatingOriginalPreview? {
        // [G11] The gallery reports its page, so a plain close keeps it too.
        FloatingOriginalPreview(view: AnyView(MessageImageGallery(items: items, startIndex: currentIndex) { [weak self] in
            self?.currentIndex = $0
        }), style: .fullScreen)
    }

    /// The same images (the gallery floats the set it was opened with).
    func isSameItem(as other: FloatingContent) -> Bool {
        guard let other = other as? FloatingImageContent else { return false }
        return other.items.map(\.id) == items.map(\.id)
    }

    /// The page the gallery was on when it floated back.
    func takeState(from other: FloatingContent) {
        guard let other = other as? FloatingImageContent, items.indices.contains(other.currentIndex) else { return }
        currentIndex = other.currentIndex
    }

    /// [G8] The preview is the image itself, whole (no snapshot needed).
    func makePreview(snapshot: UIImage?) -> UIViewController {
        FloatingPreviewController.make(image: previewImage, aspect: aspectRatio, symbol: bubbleSymbol, title: title)
    }

    private func loadPreviewImage() {
        guard items.indices.contains(currentIndex) else { return }
        let item = items[currentIndex], index = currentIndex
        Task { @MainActor [weak self] in
            let image = await item.load()
            if self?.currentIndex == index { self?.previewImage = image }
        }
    }
}
