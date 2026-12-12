@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Desktop and mobile share one recording action table. Retry is offered exactly where the
/// outbox store admits an explicit retry, checked here against the real store.
@MainActor
final class PichiCloudPublicationActionPolicyXCTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testSharedTableOffersRetryOnlyForResolvablePauses() {
        let retried: [PichiPublicationPauseReason] = [.userRequested, .profileTransition, .uncertainDelivery,
                                                      .retryBudgetExhausted, .transportUnavailable]
        let kept: [PichiPublicationPauseReason] = [.authenticationRequired, .accountReview, .permissionReview,
                                                   .receiptReview, .validationRejected, .sourceConflict,
                                                   .retryAfterBeyondBudget, .storageUnavailable]
        for reason in retried {
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .paused(reason)), .retry, "\(reason)")
        }
        for reason in kept {
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .paused(reason)), "\(reason)")
        }
        let receipt = PichiPublicationReceipt(schemaVersion: 1, importID: "synthetic-import",
            recordingID: "synthetic-recording", uploadState: .accepted, analysisState: .queued)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .queued), .send)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .retryScheduled(self.now)), .retry)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .accepted(receipt)), .reconcile)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .acceptedNeedsReview(receipt, .transportUnavailable)), .reconcile)
        for status: PichiCloudPublicationStatus in [.localOnly, .waitingForSource, .withheld(.emptyTranscript), .sending, .conflict] {
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: status), "\(status)")
        }
    }

    func testServerDelayOffersRetryOnlyInsideTheAutomaticWindow() {
        let window = PichiPublicationRetryPolicy.maximumAutomaticDelay
        let cases: [(Date?, PichiCloudPublicationRecordingAction?)] = [
            (nil, .retry), (self.now.addingTimeInterval(-1), .retry), (self.now.addingTimeInterval(window), .retry),
            (self.now.addingTimeInterval(window + 1), nil), (self.now.addingTimeInterval(7_200), nil),
        ]
        for (notBefore, expected) in cases {
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .serverRetryDelay(notBefore: notBefore), now: self.now),
                           expected, String(describing: notBefore))
        }
    }

    func testDesktopUsesTheSharedTableAndKeepsThePauseCopy() {
        let statuses: [PichiCloudPublicationStatus] = [.queued, .paused(.transportUnavailable), .paused(.retryAfterBeyondBudget),
                                                       .serverRetryDelay(notBefore: nil), .serverRetryDelay(notBefore: .distantFuture)]
        for status in statuses {
            XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: status), PichiCloudPublicationActionPolicy.action(for: status), "\(status)")
        }
        XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: .paused(.transportUnavailable)), .retry)
        XCTAssertNil(DesktopCloudPublicationPolicy.action(for: .paused(.retryAfterBeyondBudget)))
        XCTAssertEqual(DesktopCloudPublicationCopy.status(.serverRetryDelay(notBefore: self.now)),
                       DesktopCloudPublicationCopy.pause(.retryAfterBeyondBudget))
    }

    /// The status the service projects from a durable record, the button the shared table
    /// offers for it and the store's answer to that retry agree at every point in time.
    func testOfferedRetryMatchesOutboxStoreAdmission() async throws {
        let fixture = try PublicationPolicyStoreFixture(name: "ActionPolicy")
        defer { fixture.remove() }
        let window = PichiPublicationRetryPolicy.maximumAutomaticDelay

        let far = try await fixture.paused(retryAfter: .seconds(7_200), now: self.now)
        let farStatus = PichiCloudPublicationService.status(far)
        XCTAssertEqual(farStatus, .serverRetryDelay(notBefore: self.now.addingTimeInterval(7_200)))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: farStatus, now: self.now))
        try await fixture.assertRejected(far.sessionID, now: self.now)
        let opens = self.now.addingTimeInterval(7_200 - window)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: farStatus, now: opens), .retry)
        let admitted = try await fixture.store.explicitRetry(id: far.sessionID, now: opens)
        XCTAssertEqual(admitted.state, .retryScheduled)
        XCTAssertEqual(admitted.nextAttemptAt, self.now.addingTimeInterval(7_200), "The server deadline still binds the attempt")

        let review = try await fixture.paused(retryAfter: .beyondAutomaticWindow, now: self.now)
        let reviewStatus = PichiCloudPublicationService.status(review)
        XCTAssertEqual(reviewStatus, .paused(.retryAfterBeyondBudget))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: reviewStatus, now: .distantFuture))
        try await fixture.assertRejected(review.sessionID, now: self.now.addingTimeInterval(86_400))

        let unbounded = try await fixture.paused(decision: .retry(afterSeconds: .infinity), now: self.now)
        let unboundedStatus = PichiCloudPublicationService.status(unbounded)
        XCTAssertEqual(unboundedStatus, .serverRetryDelay(notBefore: nil))
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: unboundedStatus, now: self.now), .retry)
        let queued = try await fixture.store.explicitRetry(id: unbounded.sessionID, now: self.now)
        XCTAssertEqual(PichiCloudPublicationService.status(queued), .queued)
    }
}

/// A real outbox store over a synthetic signed-in profile in a private temporary root.
/// No account, network, keychain or shared preference is touched.
struct PublicationPolicyStoreFixture {
    let root: URL
    let store: PichiPublicationOutboxStore

    init(name: String) throws {
        let manager = FileManager.default
        self.root = manager.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let resolved = self.root.resolvingSymlinksInPath()
        let configuration = AccountConfiguration(issuer: URL(string: "https://identity.example/realms/pichi")!,
            apiBaseURL: URL(string: "https://api.example")!, clientID: "synthetic-native", apiAudience: "synthetic-api",
            bundleIdentifier: "ai.synthetic.voice")
        let identity = AccountIdentity(issuer: configuration.issuer.absoluteString, subject: "synthetic-A", internalUserID: "user-A")
        let profile = PrivateProfileSnapshot(id: "synthetic-profile", context: .init(identity: identity,
            organizationID: "organization-A", workspaceID: "workspace-A", generation: UUID()),
            generation: UUID(), rootDirectory: resolved, legacyRootDirectory: resolved, isReadable: true)
        self.store = PichiPublicationOutboxStore(profile: profile, configuration: configuration)
    }

    func remove() { try? FileManager.default.removeItem(at: self.root) }

    /// One failed attempt, then the given server answer, as the delivery worker records it.
    func paused(retryAfter: PichiPublicationRetryAfter? = nil, decision: PichiPublicationRetryDecision = .retry(afterSeconds: 5),
                now: Date) async throws -> PichiPublicationOutboxRecord {
        let source = try Self.source()
        _ = try await self.store.capture(id: source.sessionID, automaticConsent: true)
        _ = try await self.store.installSource(id: source.sessionID, source: source)
        _ = try await self.store.beginAttempt(id: source.sessionID, now: now)
        let record = try await self.store.scheduleRetry(id: source.sessionID, decision: decision, retryAfter: retryAfter, now: now)
        XCTAssertEqual(record.state, .paused)
        XCTAssertEqual(record.pauseReason, .retryAfterBeyondBudget)
        return record
    }

    func assertRejected(_ id: MeetingSessionID, now: Date, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await self.store.explicitRetry(id: id, now: now)
            XCTFail("The store admitted a retry the shared table hides", file: file, line: line)
        } catch let failure as PichiPublicationOutboxFailure {
            XCTAssertEqual(failure, .invalidTransition, file: file, line: line)
        }
        let unchanged = try await self.store.record(id: id)
        XCTAssertEqual(unchanged?.state, .paused, file: file, line: line)
    }

    private static func source() throws -> PichiProtectedPublicationSource {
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
        return try .prepare(for: session)
    }
}
