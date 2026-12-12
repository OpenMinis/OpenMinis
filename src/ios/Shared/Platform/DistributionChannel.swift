import Foundation

/// [FIX-261106-07] Where this copy of Minis came from, for Settings > About
/// and bug reports (MinisTests/Standalone/DistributionChannelTests.swift).
///
/// The usual test: a TestFlight build carries an App Store receipt named
/// `sandboxReceipt`, an App Store build one named `receipt`; a build
/// installed any other way (Xcode, an ad-hoc / dev-ipa install, Developer ID
/// on the Mac) has no receipt file at all. A Debug build is named as such
/// whatever it was installed with.
enum DistributionChannel: String, Equatable {
    case debug, testFlight, appStore, direct

    static func detect(isDebugBuild: Bool, receiptURL: URL?, receiptExists: Bool) -> DistributionChannel {
        if isDebugBuild { return .debug }
        guard let receiptURL, receiptExists else { return .direct }
        return receiptURL.lastPathComponent == "sandboxReceipt" ? .testFlight : .appStore
    }

    static var current: DistributionChannel {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let url = Bundle.main.appStoreReceiptURL
        return detect(isDebugBuild: debug, receiptURL: url,
                      receiptExists: url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
    }

    /// The About line, localized.
    var label: String {
        switch self {
        case .debug: return AppLocalized("Debug build", comment: "About: distribution channel")
        case .testFlight: return AppLocalized("TestFlight", comment: "About: distribution channel")
        case .appStore: return AppLocalized("App Store", comment: "About: distribution channel")
        case .direct: return AppLocalized("Direct install", comment: "About: distribution channel (not from TestFlight or the App Store)")
        }
    }
}
