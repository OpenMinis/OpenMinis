import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Share sheet

/// `UIActivityItemSource` for the package.
///
/// A bare `URL` is not enough: on iPad "Save to Files" resolves it through a
/// file-provider domain, which fails for an app-`tmp/` URL and saves an EMPTY
/// file — the failure mode already documented for skill export
/// ([T-ios-ipad-skill-export-file-empty-save]). Declaring the concrete UTI lets
/// the document picker copy the real bytes.
final class BackupActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        BackupDelivery.contentTypeIdentifier
    }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        fileURL.lastPathComponent
    }
}

/// Share sheet for a backup package.
struct BackupShareSheet: UIViewControllerRepresentable {
    let url: URL
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [BackupActivityItemSource(fileURL: url)],
            applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onDismiss?() }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// "Save to Files" — `UIDocumentPickerViewController` in export mode, the same
/// component the session export already uses.
struct BackupDocumentExportPicker: UIViewControllerRepresentable {
    let url: URL
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url])
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onDismiss: (() -> Void)?
        init(onDismiss: (() -> Void)?) { self.onDismiss = onDismiss }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            onDismiss?()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onDismiss?()
        }
    }
}

// MARK: - Folder picker

/// Folder picker for choosing a backup destination.
///
/// A thin wrapper over `UIDocumentPickerViewController(forOpeningContentTypes:
/// [.folder])` — the same control Settings ▸ Mount External Folders uses, which
/// is deliberately not shared from there because that copy is `private` to its
/// file and this needed no changes to it.
///
/// This IS the "pick a network drive, browse into a directory, save here" flow
/// the feature calls for: servers connected in the Files app (SMB, WebDAV) and
/// cloud accounts all appear in this picker as browsable locations, and iOS
/// handles their protocols and credentials. Writing our own server browser
/// would mean shipping SMB/WebDAV clients to duplicate that.
struct BackupFolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}
