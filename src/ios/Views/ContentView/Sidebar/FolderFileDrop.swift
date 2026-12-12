import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let logger = AppLogger(category: "FolderDrop")

// BEGIN DroppedFileClassifier
/// [FEAT-261030-04] Whether a dragged item is a file (vs. inline text such as a
/// session id). One rule for the chat's drop handler and the sidebar folder
/// cards: a file URL, an image, a movie, a PDF, other data that is not plain
/// text, or a suggested name with an extension.
enum DroppedFileClassifier {
    static func hasFileType(_ typeIdentifiers: [String]) -> Bool {
        typeIdentifiers.contains { id in
            guard let ut = UTType(id) else { return false }
            return ut.conforms(to: .fileURL) || ut.conforms(to: .image)
                || ut.conforms(to: .movie) || ut.conforms(to: .pdf)
                || (ut.conforms(to: .data) && !ut.conforms(to: .plainText))
        }
    }

    static func hasFileName(_ suggestedName: String?) -> Bool {
        suggestedName.map { !($0 as NSString).pathExtension.isEmpty } ?? false
    }

    static func isFile(_ provider: NSItemProvider) -> Bool {
        hasFileType(provider.registeredTypeIdentifiers) || hasFileName(provider.suggestedName)
    }
}
// END DroppedFileClassifier

/// [FEAT-261030-04] [FIX-261103-07] [FIX-261103-10] Where a session (or a
/// file) dropped on the home list lands.
///
/// Row-level SwiftUI drop modifiers on the session List are inert: SwiftUI
/// lifts them to the List's collection view and never routes the drop back to
/// the row (#174; b2983d39b's device evidence). So drops go through UIKit
/// UIDropInteractions on views inside the cells (`FolderDropZone`).
///
/// [FIX-261103-10] A zone does not decide on its own any more. Every folder
/// card, date-bucket header and session row carries one, and they all ask
/// `FolderDropRouter` which target the finger is on, by window position:
/// - a folder: its card plus, when it is expanded, its member rows, grown by
///   `tolerance` on every side;
/// - a date-bucket header (out of any folder): the whole header row, grown
///   the same way;
/// - where two grown areas overlap (the gap between two cards, a card next
///   to a header), the one whose edge is nearer wins, then the nearer centre.
/// Before, only the card's own cell took a drop - 4pt of slack above the card,
/// none below an expanded one, its member rows not at all, a header only as
/// tall as its text - and a drop just off those edges did nothing. The same
/// answer drives the highlight and the drop, so what lights up is what takes
/// the drop.
///
/// Payloads, as before: a session (a drag from this app carrying plain text
/// and nothing file-like - the local check keeps a .txt from Files out) is
/// moved; files (folder targets only) are imported into the shared container
/// like the Share Extension does. Anything else is refused.
struct FolderDropZone: UIViewRepresentable {
    let role: FolderDropRole

    /// A section header's zone grows past its text into the header's own
    /// insets (plain List: about 8pt above and below, 20pt at the sides), so
    /// the header row has no dead band that SwiftUI's own list interaction
    /// would take.
    static let headerBleed = EdgeInsets(top: -10, leading: -20, bottom: -10, trailing: -20)

    func makeUIView(context: Context) -> DropView {
        let view = DropView()
        view.backgroundColor = .clear
        view.role = role
        view.addInteraction(UIDropInteraction(delegate: FolderDropRouter.shared))
        FolderDropRouter.shared.register(view)
        return view
    }

    func updateUIView(_ uiView: DropView, context: Context) {
        uiView.role = role
    }

    /// Its own class so the view tree names it.
    final class DropView: UIView {
        var role: FolderDropRole = .catcher

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // The cells' zones leave gaps (a section header's insets, the
            // space between sections). One catcher on the list itself lets
            // a drop there reach the router too, so the tolerance around a
            // card or header works wherever the finger is.
            var v: UIView? = superview
            while let cur = v, !(cur is UICollectionView) { v = cur.superview }
            guard let list = v as? UICollectionView,
                  !list.interactions.contains(where: { ($0 as? UIDropInteraction)?.delegate === FolderDropRouter.shared })
            else { return }
            list.addInteraction(UIDropInteraction(delegate: FolderDropRouter.shared))
            logger.info("[FolderDrop] list catcher installed on \(type(of: list))")
        }
    }
}

/// What a `FolderDropZone` stands for.
enum FolderDropRole: Equatable {
    /// A folder card. `inset` takes the cell's outer gutters off, so the
    /// area is the card as drawn.
    case folder(id: String, inset: UIEdgeInsets)
    /// A row inside an expanded folder: part of that folder's card.
    case member(folderId: String)
    /// A date-bucket header: drops here leave their folder. `key` is the
    /// highlight key (`ContentView.dateHeaderDropKey`).
    case dateHeader(key: String)
    /// Any other row: takes the drop for whatever target is near.
    case catcher
}

/// The single delegate of every `FolderDropZone` interaction; see
/// `FolderDropZone`. Main thread only (UIKit calls drop delegates there).
final class FolderDropRouter: NSObject, UIDropInteractionDelegate {
    static let shared = FolderDropRouter()

    /// How far outside a card or header a drop still counts, in points.
    static let tolerance: CGFloat = 10

    struct Target: Equatable {
        /// The highlight key: a folder id, or a date header's key.
        let key: String
        /// nil for a date header (move out of any folder).
        let folderId: String?
    }

    /// Set by ContentView: the highlighted key (nil = none), sessions dropped
    /// on a target (folder id, or nil = out of any folder), files dropped on
    /// a folder.
    var onHover: (String?) -> Void = { _ in }
    var onSessions: (String?, [String]) -> Void = { _, _ in }
    var onFiles: (String, [String]) -> Void = { _, _ in }

    private let zones = NSHashTable<FolderDropZone.DropView>.weakObjects()
    private var hovered: Target?
    private var exitGeneration = 0

    func register(_ view: FolderDropZone.DropView) { zones.add(view) }

    // MARK: resolution

    /// The target under `point` (window coordinates), or nil.
    func target(at point: CGPoint, in window: UIWindow) -> Target? {
        var rects: [String: (target: Target, rects: [CGRect])] = [:]
        for view in zones.allObjects where view.window === window && !view.isHidden {
            let frame = view.convert(view.bounds, to: window)
            switch view.role {
            case .folder(let id, let inset):
                rects[id, default: (Target(key: id, folderId: id), [])].rects.append(frame.inset(by: inset))
            case .member(let id):
                // FolderMemberRowBackground: the card runs 6pt in from the row's sides.
                rects[id, default: (Target(key: id, folderId: id), [])].rects
                    .append(frame.inset(by: UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)))
            case .dateHeader(let key):
                rects[key, default: (Target(key: key, folderId: nil), [])].rects.append(frame)
            case .catcher:
                continue
            }
        }
        return Self.nearest(to: point, among: rects.values.map { ($0.target, $0.rects) })
    }

    // BEGIN FolderDropNearest (FolderDropHitAreaTests compiles this block)
    /// Nearest area within `tolerance`: smallest distance to its edge (0 when
    /// inside), ties broken by distance to its centre. Pure; tested.
    static func nearest(to p: CGPoint, among areas: [(Target, [CGRect])]) -> Target? {
        var best: (target: Target, edge: CGFloat, centre: CGFloat)?
        for (target, rects) in areas where !rects.isEmpty {
            let edge = rects.map { distance(from: p, to: $0) }.min() ?? .infinity
            guard edge <= tolerance else { continue }
            let union = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
            let centre = hypot(p.x - union.midX, p.y - union.midY)
            if let b = best, edge > b.edge + 0.5 || (abs(edge - b.edge) <= 0.5 && centre >= b.centre) { continue }
            best = (target, edge, centre)
        }
        return best?.target
    }

    static func distance(from p: CGPoint, to r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }
    // END FolderDropNearest

    // MARK: payload

    enum Payload { case sessions, files }

    static func payload(of session: UIDropSession) -> Payload? {
        let providers = session.items.map(\.itemProvider)
        if providers.contains(where: DroppedFileClassifier.isFile) { return .files }
        if session.localDragSession != nil,
           providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            return .sessions
        }
        return nil
    }

    /// The target a drop at the session's location would go to, or nil when
    /// it would be refused there (no target, or files on a date header).
    private func accepted(_ session: UIDropSession, _ interaction: UIDropInteraction) -> (Target, Payload)? {
        guard let window = interaction.view?.window, let payload = Self.payload(of: session),
              let target = target(at: session.location(in: window), in: window) else { return nil }
        if payload == .files && target.folderId == nil { return nil }
        return (target, payload)
    }

    private func setHovered(_ target: Target?) {
        guard target != hovered else { return }
        hovered = target
        if let target { logger.info("[FolderDrop] enter \(target.key)") }
        onHover(target?.key)
    }

    // MARK: UIDropInteractionDelegate

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        Self.payload(of: session) != nil
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        exitGeneration &+= 1
        let hit = accepted(session, interaction)
        setHovered(hit?.0)
        switch hit?.1 {
        case .sessions: return UIDropProposal(operation: .move)
        case .files: return UIDropProposal(operation: .copy)
        case nil: return UIDropProposal(operation: .cancel)
        }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
        // Leaving one zone usually means entering the next one; clear the
        // highlight only if no zone reports the drag on the next turn.
        exitGeneration &+= 1
        let generation = exitGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.exitGeneration == generation else { return }
            self.setHovered(nil)
        }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        setHovered(nil)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        defer { setHovered(nil) }
        guard let (target, payload) = accepted(session, interaction) else { return }
        switch payload {
        case .sessions:
            logger.info("[FolderDrop] session drop target=\(target.key) items=\(session.items.count)")
            let onSessions = onSessions
            _ = session.loadObjects(ofClass: String.self) { strings in
                let ids = strings.compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                DispatchQueue.main.async { onSessions(target.folderId, ids) }
            }
        case .files:
            guard let folderId = target.folderId else { return }
            let providers = session.items.map(\.itemProvider).filter(DroppedFileClassifier.isFile)
            logger.info("[FolderDrop] drop folder=\(folderId) items=\(session.items.count) files=\(providers.count)")
            let onFiles = onFiles
            Task.detached(priority: .userInitiated) {
                var names: [String] = []
                for (index, provider) in providers.enumerated() {
                    if let name = await FolderFileImport.store(provider, index: index) { names.append(name) }
                }
                logger.info("[FolderDrop] received \(names.count) of \(providers.count) file(s) for folder=\(folderId)")
                await MainActor.run { onFiles(folderId, names) }
            }
        }
    }
}

/// [FEAT-261030-04] Copies dropped / given files into the shared container,
/// named the way the Share Extension names them, so the share injection chain
/// (PendingShare `.attachment` items) can pick them up.
enum FolderFileImport {
    /// One provider, by the chat drop handler's three routes: a file URL (as
    /// Data or as a URL object - external apps hand over either), an image,
    /// else any data representation. The stored file name, or nil (logged).
    static func store(_ provider: NSItemProvider, index: Int) async -> String? {
        let types = provider.registeredTypeIdentifiers
        logger.info("[FolderDrop] provider[\(index)] types=\(types) suggestedName=\(provider.suggestedName ?? "nil")")
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                let url: URL? = (item as? URL)
                    ?? (item as? NSURL).map { $0 as URL }
                    ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                guard let url else {
                    logger.error("[FolderDrop] provider[\(index)] file URL unreadable, item type \(type(of: item))")
                    return nil
                }
                return copyFile(url, index: index)
            } catch {
                logger.error("[FolderDrop] provider[\(index)] loadItem fileURL failed: \(error.localizedDescription)")
                return nil
            }
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
            let image: UIImage? = await withCheckedContinuation { cont in
                provider.loadObject(ofClass: UIImage.self) { item, error in
                    if let error { logger.error("[FolderDrop] provider[\(index)] loadObject UIImage failed: \(error.localizedDescription)") }
                    cont.resume(returning: item as? UIImage)
                }
            }
            guard let image else { return nil }
            return storeImage(image, index: index)
        }
        guard let contentType = types.first(where: { UTType($0)?.conforms(to: .data) ?? false }) else {
            logger.error("[FolderDrop] provider[\(index)] no data representation")
            return nil
        }
        return await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: contentType) { url, error in
                // The URL is valid only inside this callback: copy now.
                if let error { logger.error("[FolderDrop] provider[\(index)] loadFileRepresentation failed: \(error.localizedDescription)") }
                cont.resume(returning: url.flatMap { copyFile($0, index: index) })
            }
        }
    }

    /// Copies a local file in (security-scoped when it is one).
    static func copyFile(_ url: URL, index: Int) -> String? {
        guard let dir = SharedContainerStore.sharedFileDirectory else {
            logger.error("[FolderDrop] provider[\(index)] no shared container")
            return nil
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let name = "shared-\(UUID().uuidString.prefix(8))_\(url.lastPathComponent)"
        do {
            try FileManager.default.copyItem(at: url, to: dir.appendingPathComponent(name))
            logger.info("[FolderDrop] provider[\(index)] stored \(name)")
            return name
        } catch {
            logger.error("[FolderDrop] provider[\(index)] copy failed: \(error.localizedDescription)")
            return nil
        }
    }

    private static func storeImage(_ image: UIImage, index: Int) -> String? {
        guard let dir = SharedContainerStore.sharedFileDirectory, let jpeg = image.jpegData(compressionQuality: 0.85) else {
            logger.error("[FolderDrop] provider[\(index)] image not stored (no container or JPEG)")
            return nil
        }
        let name = "shared-image-\(UUID().uuidString.prefix(8)).jpg"
        do {
            try jpeg.write(to: dir.appendingPathComponent(name))
            logger.info("[FolderDrop] provider[\(index)] stored \(name)")
            return name
        } catch {
            logger.error("[FolderDrop] provider[\(index)] image write failed: \(error.localizedDescription)")
            return nil
        }
    }
}

extension Notification.Name {
    /// [FEAT-261030-04] debug.folders.importFiles -> ContentView.importFilesIntoFolder.
    /// userInfo: "folderId" (String), "fileNames" ([String], in the shared container).
    static let folderImportFiles = Notification.Name("FolderImportFiles")
}
