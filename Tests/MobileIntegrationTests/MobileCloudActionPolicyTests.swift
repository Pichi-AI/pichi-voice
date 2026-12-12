import Foundation
import XCTest
@testable import PichiVoiceMobile

/// The iOS app compiles the same recording action table as the Mac. Retry is offered
/// exactly where the shared outbox store admits an explicit retry.
@MainActor
final class MobileCloudActionPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testMobileOffersTheSharedRetryTable() {
        for reason: PichiPublicationPauseReason in [.userRequested, .profileTransition, .uncertainDelivery,
                                                    .retryBudgetExhausted, .transportUnavailable] {
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .paused(reason)), .retry, "\(reason)")
        }
        for reason: PichiPublicationPauseReason in [.authenticationRequired, .accountReview, .permissionReview, .receiptReview,
                                                    .validationRejected, .sourceConflict, .retryAfterBeyondBudget, .storageUnavailable] {
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .paused(reason)), "\(reason)")
        }
        let window = PichiPublicationRetryPolicy.maximumAutomaticDelay
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .serverRetryDelay(notBefore: nil), now: self.now), .retry)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .serverRetryDelay(notBefore: self.now.addingTimeInterval(window)),
                                                                now: self.now), .retry)
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .serverRetryDelay(notBefore: self.now.addingTimeInterval(window + 1)),
                                                              now: self.now))
    }

    func testServerDelayKeepsItsPauseCopy() {
        XCTAssertEqual(MobileCloudCopy.lines(.serverRetryDelay(notBefore: self.now)), [MobileCloudCopy.pause(.retryAfterBeyondBudget)])
        XCTAssertEqual(MobileCloudCopy.lines(.serverRetryDelay(notBefore: nil)), MobileCloudCopy.lines(.paused(.retryAfterBeyondBudget)))
        XCTAssertFalse(MobileCloudCopy.pause(.retryAfterBeyondBudget).isEmpty)
    }

    /// A server delay beyond the automatic window hides Retry while the store rejects it,
    /// and offers it once the store admits it.
    func testOfferedRetryMatchesOutboxStoreAdmission() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("MobileCloudActionPolicy-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        let resolved = root.resolvingSymlinksInPath()
        let configuration = AccountConfiguration(issuer: URL(string: "https://identity.example/realms/pichi")!,
            apiBaseURL: URL(string: "https://api.example")!, clientID: "synthetic-native", apiAudience: "synthetic-api",
            bundleIdentifier: "ai.synthetic.voice")
        let identity = AccountIdentity(issuer: configuration.issuer.absoluteString, subject: "synthetic-A", internalUserID: "user-A")
        let profile = PrivateProfileSnapshot(id: "synthetic-profile", context: .init(identity: identity,
            organizationID: "organization-A", workspaceID: "workspace-A", generation: UUID()),
            generation: UUID(), rootDirectory: resolved, legacyRootDirectory: resolved, isReadable: true)
        let store = PichiPublicationOutboxStore(profile: profile, configuration: configuration)
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(id: UUID(), configuration: .init(mode: .inRoom, title: "Synthetic retry policy",
            languageCode: "en", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), timebase: timebase)
        session.state = .completed; session.endedAt = session.startedAt.addingTimeInterval(5)
        session.piiRedactionEnabled = true; session.transcriptIsComplete = true
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1),
            end: .init(value: 5, timescale: 1), sourceTrackID: UUID(), speakerID: nil, text: "Synthetic protected text.",
            revision: 0, status: .final, overlap: .none, completeness: .complete, attributionState: .unassigned)]
        let source = try PichiProtectedPublicationSource.prepare(for: session)
        _ = try await store.capture(id: source.sessionID, automaticConsent: true)
        _ = try await store.installSource(id: source.sessionID, source: source)
        _ = try await store.beginAttempt(id: source.sessionID, now: self.now)
        let paused = try await store.scheduleRetry(id: source.sessionID, decision: .retry(afterSeconds: 5),
                                                   retryAfter: .seconds(7_200), now: self.now)

        let status = PichiCloudPublicationService.status(paused)
        XCTAssertEqual(status, .serverRetryDelay(notBefore: self.now.addingTimeInterval(7_200)))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: status, now: self.now))
        do {
            _ = try await store.explicitRetry(id: source.sessionID, now: self.now)
            XCTFail("The store admitted a retry the shared table hides")
        } catch let failure as PichiPublicationOutboxFailure {
            XCTAssertEqual(failure, .invalidTransition)
        }
        let opens = self.now.addingTimeInterval(7_200 - PichiPublicationRetryPolicy.maximumAutomaticDelay)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: status, now: opens), .retry)
        let admitted = try await store.explicitRetry(id: source.sessionID, now: opens)
        XCTAssertEqual(PichiCloudPublicationService.status(admitted), .retryScheduled(self.now.addingTimeInterval(7_200)))
    }
}
