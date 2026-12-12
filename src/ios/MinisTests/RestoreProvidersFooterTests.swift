import XCTest
@testable import Minis

/// [T-b01-xplat-decode] The restore page's Providers footer. When the package's
/// provider_config.json could not be read, nothing was restored, and the page
/// used to say "restored providers have no credentials — enter each API key",
/// which sends the user looking for providers that never arrived.
final class RestoreProvidersFooterTests: XCTestCase {

    private func report(imported: Int = 0, updated: Int = 0, skipped: Int = 0, unreadable: Int = 0,
                        credentialsRestored: Int = 0, credentialsKept: Int = 0) -> BackupImporter.CategoryReport {
        var c = BackupImporter.CategoryReport(category: BackupCategory.providers.rawValue)
        c.imported = imported
        c.updated = updated
        c.skipped = skipped
        c.unreadable = unreadable
        c.credentialsRestored = credentialsRestored
        c.credentialsKept = credentialsKept
        return c
    }

    func testOnlyUnreadableSaysNothingWasRestored() {
        XCTAssertEqual(RestoreProvidersFooter(report(unreadable: 1)), .unreadable)
    }

    func testRestoredWithoutKeysStillAsksForKeys() {
        XCTAssertEqual(RestoreProvidersFooter(report(imported: 2)), .noCredentialsInBackup)
        XCTAssertEqual(RestoreProvidersFooter(report(updated: 1)), .noCredentialsInBackup)
        XCTAssertEqual(RestoreProvidersFooter(report(skipped: 3)), .noCredentialsInBackup)
    }

    func testCredentialOutcomesAreUnchanged() {
        XCTAssertEqual(RestoreProvidersFooter(report(imported: 1, credentialsRestored: 1)), .credentialsRestored(1))
        XCTAssertEqual(RestoreProvidersFooter(report(skipped: 2, credentialsKept: 2)), .credentialsKept)
    }

    /// Something restored and something else unreadable: the providers that
    /// did arrive still need their keys, so the key advice stays.
    func testPartlyUnreadableKeepsTheKeyAdvice() {
        XCTAssertEqual(RestoreProvidersFooter(report(imported: 1, unreadable: 1)), .noCredentialsInBackup)
    }
}
