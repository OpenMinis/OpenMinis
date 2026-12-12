import Foundation
import UIKit

/// [T-share-buffer-merge] Minimal key-window toast for share-pipeline user
/// feedback. The app has no global toast infrastructure; this is deliberately
/// tiny and UIKit-level so it works regardless of which SwiftUI screen is
/// frontmost when a share is discarded.
@MainActor
enum ShareFeedbackToast {
    static func show(_ message: String, duration: TimeInterval = 3.0) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
            .first else { return }

        let label = UILabel()
        label.text = message
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center

        let container = UIView()
        container.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        container.layer.cornerRadius = 12
        container.alpha = 0
        container.addSubview(label)
        window.addSubview(container)

        label.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            container.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            container.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -80),
            container.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, constant: -48),
        ])

        UIView.animate(withDuration: 0.25) { container.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            UIView.animate(withDuration: 0.25, animations: { container.alpha = 0 }) { _ in
                container.removeFromSuperview()
            }
        }
    }
}
