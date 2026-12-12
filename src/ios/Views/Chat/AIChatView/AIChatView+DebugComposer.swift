//
//  AIChatView+DebugComposer.swift
//  Minis
//
//  [FIX-261018-07] debug.composer: read or stage a session's unsent draft
//  (composer text, staged attachments, edit-in-progress) so a background turn
//  can be checked for leaving the draft alone without a finger on the device.
//

#if DEBUG
import UIKit

enum DebugComposerRPC {

    /// params: sessionId (required), action "state" (default) | "stage".
    /// stage: text (sets the composer), image (bool, adds a generated PNG as a
    /// staged attachment), editLastUser (bool, enters edit mode on the last
    /// user message, as the bubble's Edit action does).
    @MainActor
    static func handle(params: [String: Any]) async throws -> [String: Any] {
        guard let sid = params["sessionId"] as? String, !sid.isEmpty else {
            throw DebugRPCErr(-32602, "sessionId is required")
        }
        guard let vm = ViewModelCache.shared.get(for: sid) else {
            throw DebugRPCErr(-32602, "No live view model for \(sid); open the session first (debug.openSession).")
        }
        if (params["action"] as? String) == "stage" {
            if (params["editLastUser"] as? Bool) == true,
               let last = vm.messages.last(where: { $0.role == .user }) {
                vm.editMessage(last.id)
            }
            if let text = params["text"] as? String { vm.inputText = text }
            if (params["image"] as? Bool) == true { vm.addDataAttachment(data: samplePNG(), fileName: "debug-composer.png") }
        }
        return state(of: vm)
    }

    @MainActor
    static func state(of vm: AIChatViewModel) -> [String: Any] {
        [
            "inputText": vm.inputText,
            "attachments": vm.attachments.map { ["name": $0.fileName, "ready": $0.loadState == .ready] },
            "editingMessageIndex": vm.editingMessageIndex.map { $0 as Any } ?? NSNull(),
            "isProcessing": vm.isProcessing,
            "messageCount": vm.messages.count,
            "queued": vm.promptQueue.count,
        ]
    }

    private static func samplePNG() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }
}
#endif
