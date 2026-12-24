import XCTest

// The parent leaves the text of a paste that nobody read as an ordinary clipboard item, and one of its tests checks that.
// In Pichi such text stays the temporary private item, which clipboard managers and other devices do not store, until the
// next delivery or the recovery action (`Tests/PrivatePasteRecoveryTests.swift`). The parent's file stays as it is; the
// skip registry lists the test.

extension PasteReadReceiptTests {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(self.name.contains("testTimeoutRetainsTextAndReleasesQueue"), "Pichi keeps an unread dictation as a temporary private pasteboard item")
    }
}
