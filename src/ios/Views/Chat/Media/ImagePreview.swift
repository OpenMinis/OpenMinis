//
//  ImagePreview.swift
//  MinisApp
//
//  In-bubble zoomable image + fullscreen image preview with pinch/zoom/
//  drag/save/share. Extracted from AIChatView.swift.
//

import Photos
import SwiftUI
import UIKit

// MARK: - Zoomable Image View (inline bubble)

/// Displays an image fitted to the container width with pinch-to-zoom and drag support.
struct ZoomableImageView: View {
    let image: UIImage
    var cornerRadius: CGFloat = 10

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let aspect = image.size.height / max(image.size.width, 1)
            let fittedHeight = geo.size.width * aspect

            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: geo.size.width)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .contextMenu {
                    Button { UIPasteboard.general.image = image } label: {
                        Label("Copy Image", systemImage: "doc.on.doc")
                    }
                }
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = max(1.0, lastScale * value)
                        }
                        .onEnded { value in
                            lastScale = scale
                            if scale < 1.0 {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1.0 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .onEnded {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                if scale > 1.0 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 3.0
                                    lastScale = 3.0
                                }
                            }
                        }
                )
                .frame(width: geo.size.width, height: max(fittedHeight * scale, geo.size.height))
                .clipped()
        }
    }
}


// MARK: - Fullscreen Image Preview Content (no chrome)

/// Zoomable / pannable / pull-to-dismiss image surface. Composable into
/// both the single-image `ImagePreviewView` and the paged
/// `MessageImageGallery`. Backed by a UIKit `UIScrollView` so gesture
/// arbitration (1-finger pan vs. 2-finger pinch vs. tap vs. double-tap
/// vs. parent UIPageViewController page-swipe) is handled by UIKit's
/// recognizer system. SwiftUI's composite gestures, when hosted inside
/// TabView's UIPageViewController bridge, were deferring all state
/// updates until the finger lifted and treating 2-finger touches as
/// drags.
///
/// Behavior:
///   · 1 finger drag at scale 1  → pull-to-dismiss (follows finger 1:1).
///     Release past `dismissThreshold` fires `onDismiss`. Release short
///     of threshold springs back.
///   · 1 finger drag at scale > 1 → pan inside zoomed image, clamped
///     to edges. Not a dismiss.
///   · 2 finger pinch            → zoom around the pinch midpoint
///     (native UIScrollView behavior).
///   · double tap                → toggle between 1x and max zoom,
///     anchored at the tap location.
///   · single tap                → host callback (`onSingleTap`) for
///     chrome toggle.
///
/// `horizontalDragLocked` (true inside a gallery) only engages the
/// dismiss drag when initial motion is vertical-dominant at scale 1,
/// so TabView still gets horizontal page swipes. At scale > 1, the
/// scrollView's own pan recognizer takes over and TabView page swipes
/// are naturally blocked until the user pans back to an edge.
struct ImagePreviewContent: UIViewRepresentable {
    let image: UIImage
    let onDismiss: () -> Void
    var horizontalDragLocked: Bool = false
    var onSingleTap: (() -> Void)? = nil
    /// Downward-pull distance (in pt) past which release triggers dismiss.
    var dismissThreshold: CGFloat = 80
    /// Maximum zoom scale for pinch / double-tap.
    var maximumScale: CGFloat = 3.0
    /// [FEAT-261108-03] Set when the preview can shrink into a floating
    /// window: a long pull-down calls it instead of `onDismiss`
    /// (FloatingPullRules). nil keeps the old pull-to-dismiss.
    var onFloat: (() -> Void)? = nil

    func makeUIView(context: Context) -> ImagePreviewContentView {
        let view = ImagePreviewContentView(image: image)
        view.onDismiss = onDismiss
        view.onSingleTap = onSingleTap
        view.horizontalDragLocked = horizontalDragLocked
        view.dismissThreshold = dismissThreshold
        view.maximumScale = maximumScale
        view.onFloat = onFloat
        return view
    }

    func updateUIView(_ view: ImagePreviewContentView, context: Context) {
        view.onDismiss = onDismiss
        view.onSingleTap = onSingleTap
        view.horizontalDragLocked = horizontalDragLocked
        view.dismissThreshold = dismissThreshold
        view.maximumScale = maximumScale
        view.onFloat = onFloat
    }
}

/// UIKit implementation backing `ImagePreviewContent`.
final class ImagePreviewContentView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onDismiss: (() -> Void)?
    var onSingleTap: (() -> Void)?
    /// [FEAT-261108-03] See ImagePreviewContent.onFloat.
    var onFloat: (() -> Void)?
    var horizontalDragLocked: Bool = false
    var dismissThreshold: CGFloat = 80
    var maximumScale: CGFloat = 3.0 {
        didSet { scrollView.maximumZoomScale = maximumScale }
    }

    private let scrollView = UIScrollView()
    private let imageView: UIImageView
    private let backdrop = UIView()

    /// Translation applied to the scrollView during an in-progress
    /// dismiss drag. Lives on `scrollView.transform` (not
    /// contentOffset) so the scrollView's own clamping doesn't fight
    /// us.
    private var dismissTranslation: CGPoint = .zero
    /// Lateral drift factor so horizontal motion during dismiss still
    /// produces sideways movement (matches Photos.app feel).
    private let lateralDriftFactor: CGFloat = 0.5

    private var singleFingerDismissPan: UIPanGestureRecognizer!
    /// [FEAT-261108-03] "Keep pulling / Release for a floating window",
    /// drawn here in UIKit: a gallery page must not push state up through
    /// its TabView mid-drag (that resets the drag).
    private let floatHint = FloatingPullHintPill()
    private var doubleTap: UITapGestureRecognizer!
    private var singleTap: UITapGestureRecognizer!

    init(image: UIImage) {
        self.imageView = UIImageView(image: image)
        super.init(frame: .zero)

        backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = maximumScale
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.bouncesZoom = true
        scrollView.decelerationRate = .fast
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        // NOTE: imageView uses manual frame layout (not autolayout) so
        // we can size it to the aspect-fitted rect within the scroll
        // view's bounds every time layoutSubviews runs. Pinning it to
        // the contentLayoutGuide instead would leave a tall image
        // running off-screen and appear to the user as "already zoomed".
        imageView.contentMode = .scaleToFill  // we compute the exact aspect-fit frame ourselves
        imageView.isUserInteractionEnabled = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // Single-finger dismiss pan. `maximumNumberOfTouches = 1` so
        // two-finger touches bypass this recognizer and reach the
        // scrollView's pinch recognizer instead.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        singleFingerDismissPan = pan
        addGestureRecognizer(pan)

        floatHint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(floatHint)
        NSLayoutConstraint.activate([
            floatHint.centerXAnchor.constraint(equalTo: centerXAnchor),
            floatHint.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 64),
        ])

        let double = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        double.numberOfTapsRequired = 2
        double.numberOfTouchesRequired = 1
        addGestureRecognizer(double)
        doubleTap = double

        let single = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        single.numberOfTapsRequired = 1
        single.numberOfTouchesRequired = 1
        single.require(toFail: double)
        addGestureRecognizer(single)
        singleTap = single
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        sizeAndCenterImageView()
    }

    /// Compute the aspect-fitted rect for the image within the
    /// scrollView's bounds and set the imageView's frame to it at
    /// zoom 1.  Also drives `contentSize` so the scrollView knows
    /// the true natural page size. When zoomed in, the imageView's
    /// frame is grown by `zoomScale` via `scrollView.zoom(...)`'s
    /// internal transform — we only re-center on layout changes.
    private func sizeAndCenterImageView() {
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        let imgSize = imageView.image?.size ?? .zero
        guard imgSize.width > 0, imgSize.height > 0 else { return }

        // Only recompute the base (zoomScale == 1) frame when the
        // scroll view is at its resting zoom. When zoomed in, the
        // content size and imageView frame are already managed by the
        // scroll view itself, and we just re-center via insets.
        if abs(scrollView.zoomScale - 1.0) < 0.01 {
            let ratio = min(boundsSize.width / imgSize.width,
                            boundsSize.height / imgSize.height)
            let fitted = CGSize(width: imgSize.width * ratio,
                                height: imgSize.height * ratio)
            imageView.frame = CGRect(origin: .zero, size: fitted)
            scrollView.contentSize = fitted
        }

        // Re-center content so it sits in the middle of the viewport
        // when the content is smaller than the viewport (both at
        // zoom 1 and while zooming out).
        let xInset = max((boundsSize.width - scrollView.contentSize.width) / 2, 0)
        let yInset = max((boundsSize.height - scrollView.contentSize.height) / 2, 0)
        scrollView.contentInset = UIEdgeInsets(top: yInset, left: xInset, bottom: yInset, right: xInset)
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        // Re-center via contentInset as the content grows/shrinks
        // relative to the viewport.
        let boundsSize = scrollView.bounds.size
        let xInset = max((boundsSize.width - scrollView.contentSize.width) / 2, 0)
        let yInset = max((boundsSize.height - scrollView.contentSize.height) / 2, 0)
        scrollView.contentInset = UIEdgeInsets(top: yInset, left: xInset, bottom: yInset, right: xInset)
    }

    // MARK: Dismiss pan

    @objc private func handleDismissPan(_ gr: UIPanGestureRecognizer) {
        guard scrollView.zoomScale <= 1.01 else { return }

        switch gr.state {
        case .began, .changed:
            let t = gr.translation(in: self)
            dismissTranslation = CGPoint(x: t.x * lateralDriftFactor, y: t.y)
            applyDismissTransform()
            floatHint.show(FloatingPullRules.hint(pulled: t.y, dismissThreshold: dismissThreshold,
                                                  containerHeight: bounds.height, floatAllowed: onFloat != nil))
        case .ended, .cancelled, .failed:
            let pulled = dismissTranslation.y
            floatHint.show(.none)
            // [FEAT-261108-03] A cancelled pull never floats or closes.
            let outcome: FloatingPullRules.Outcome = gr.state == .ended
                ? FloatingPullRules.outcome(pulled: pulled, dismissThreshold: dismissThreshold,
                                            containerHeight: bounds.height, floatAllowed: onFloat != nil)
                : (pulled >= dismissThreshold ? .dismiss : .stay)
            switch outcome {
            case .float:
                onFloat?()
                return
            case .dismiss:
                onDismiss?()
                return
            case .stay:
                break
            }
            UIView.animate(
                withDuration: 0.3,
                delay: 0,
                usingSpringWithDamping: 0.8,
                initialSpringVelocity: 0,
                options: [.curveEaseOut, .allowUserInteraction],
                animations: {
                    self.dismissTranslation = .zero
                    self.applyDismissTransform()
                }
            )
        default:
            break
        }
    }

    private func applyDismissTransform() {
        scrollView.transform = CGAffineTransform(translationX: dismissTranslation.x,
                                                  y: dismissTranslation.y)
        let progress = min(max(dismissTranslation.y, 0), dismissThreshold) / dismissThreshold
        backdrop.alpha = 1.0 - progress * 0.6
    }

    // MARK: Taps

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let location = gr.location(in: imageView)
            let targetScale = maximumScale
            let size = scrollView.bounds.size
            let w = size.width / targetScale
            let h = size.height / targetScale
            let rect = CGRect(x: location.x - w / 2,
                              y: location.y - h / 2,
                              width: w,
                              height: h)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        onSingleTap?()
    }

    // MARK: UIGestureRecognizerDelegate

    // `UIView` has its own `gestureRecognizerShouldBegin(_:)` so this
    // needs `override` even though the signature originates on the
    // `UIGestureRecognizerDelegate` protocol.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === singleFingerDismissPan else { return true }
        guard scrollView.zoomScale <= 1.01 else { return false }
        if horizontalDragLocked {
            let v = singleFingerDismissPan.velocity(in: self)
            if abs(v.x) > abs(v.y) { return false }
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return false
    }
}

// MARK: - Fullscreen Image Preview (single image + chrome)

struct ImagePreviewView: View {
    /// Decoded for DISPLAY (callers downsample). Exported only when `source`
    /// is nil or its file cannot be read.
    let image: UIImage
    /// [T-image-save-original] Where the original file is, for Save / Copy /
    /// Share / Print.
    var source: ImageExport.Source? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var saveStatus: SaveStatus = .idle
    @State private var copyDone = false
    @State private var showShareSheet = false
    @State private var shareURL: URL?

    private enum SaveStatus {
        case idle, saving, saved, failed
    }

    var body: some View {
        ZStack {
            // [T-image-preview-lightmode-bands] Full-bleed black backdrop.
            // ImagePreviewContent draws its own black backdrop, but as a
            // UIViewRepresentable it is laid out INSIDE the safe area — in
            // light mode the fullScreenCover's white background showed through
            // the top/bottom safe-area bands (invisible in dark mode, which is
            // why it went unnoticed). Paint the whole cover black and let the
            // zoom canvas extend edge-to-edge; the chrome VStack below stays
            // safe-area-bound so buttons don't slide under the notch.
            Color.black.ignoresSafeArea()
            ImagePreviewContent(
                image: image,
                onDismiss: { dismiss() },
                onFloat: FloatingWindowStore.shared.canFloatInActiveChat ? { floatImage() } : nil
            )
            .ignoresSafeArea()

            // Top bar overlay — inside ZStack to match MinisVideoFullscreenPlayer
            // zIndex ensures buttons sit above gesture layers on iPad
            VStack {
                HStack {
                    // Close button (left)
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ChatColors.primaryText)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer()

                    // [FEAT-261108-03] Shrink into a floating window.
                    if FloatingWindowStore.shared.canFloatInActiveChat {
                        Button {
                            floatImage()
                        } label: {
                            Image(systemName: "pip.enter")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(ChatColors.primaryText)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .accessibilityLabel(AppLocalized("Floating Window"))
                    }

                    // Copy button
                    Button {
                        copyDone = true
                        Task {
                            await ImageExport.copy(source: source, displayed: image)
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copyDone = false
                        }
                    } label: {
                        Image(systemName: copyDone ? "checkmark" : "doc.on.doc")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(copyDone ? .green : ChatColors.primaryText)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .disabled(copyDone)

                    // Save button
                    Button {
                        saveImageToPhotos()
                    } label: {
                        Group {
                            switch saveStatus {
                            case .idle:
                                Image(systemName: "square.and.arrow.down")
                                    .offset(y: -1)
                            case .saving:
                                ProgressView()
                                    .tint(ChatColors.primaryText)
                            case .saved:
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.green)
                            case .failed:
                                Image(systemName: "exclamationmark.triangle")
                            }
                        }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ChatColors.primaryText)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .background(.ultraThinMaterial, in: Circle())
                    }
                    .disabled(saveStatus == .saving || saveStatus == .saved)

                    // Print button
                    Button {
                        Task {
                            guard let printable = await ImageExport.printableImage(source: source, displayed: image) else { return }
                            PrintHelper.printImage(printable, jobName: AppLocalized("Image"))
                        }
                    } label: {
                        Image(systemName: "printer")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ChatColors.primaryText)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    // Share button
                    Button {
                        Task {
                            shareURL = await ImageExport.shareFile(source: source, displayed: image)
                            showShareSheet = shareURL != nil
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .offset(y: -1)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(ChatColors.primaryText)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.horizontal)
                .padding(.top, 7)
                Spacer()
            }
            .zIndex(10)
        }
        .sheet(isPresented: $showShareSheet) {
            if let shareURL {
                MinisShareSheet(url: shareURL)
            }
        }
        .statusBar(hidden: true)
    }

    private func floatImage() {
        let shown = image
        let title: String = {
            switch source {
            case .file(let url): return url.lastPathComponent
            case .remote(let url): return url.lastPathComponent
            case .markdown(let s): return (s as NSString).lastPathComponent
            case nil: return AppLocalized("Image")
            }
        }()
        let item = GalleryItem(id: UUID().uuidString, title: title, load: { shown }, source: source)
        let content = FloatingImageContent(items: [item], startIndex: 0,
                                           aspect: shown.size.width / max(shown.size.height, 1))
        if FloatingWindowStore.shared.openInActiveChat(content, after: 0.3) { dismiss() }
    }

    private func saveImageToPhotos() {
        saveStatus = .saving
        // [T-image-save-original] The original file, not the display bitmap.
        ImageExport.saveToPhotos(source: source, displayed: image) { success in
            saveStatus = success ? .saved : .failed
            if success {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    saveStatus = .idle
                }
            }
        }
    }
}

// MARK: - Async Image Preview (loads from URL)

struct AsyncImagePreviewView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?

    var body: some View {
        if let image = loadedImage {
            ImagePreviewView(image: image, source: .remote(url))
        } else {
            ZStack {
                Color.black.ignoresSafeArea()
                ProgressView()
                    .tint(.white)
            }
            .overlay(alignment: .topLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ChatColors.primaryText)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(.horizontal)
                .padding(.top, 2)
            }
            .task {
                if let (data, _) = try? await NetworkSessionFactory.plain().data(from: url),
                   let img = UIImage(data: data) {
                    loadedImage = img
                }
            }
        }
    }
}

