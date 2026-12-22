@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Desktop and mobile share one recording action table. Retry is offered exactly where the
/// outbox store admits an explicit retry, checked here against the real store.
@MainActor
final class PichiCloudPublicationActionPolicyXCTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testSharedTableOffersRetryOnlyForResolvablePauses() {
        for reason in PichiPublicationPauseReason.allCases {
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .paused(reason)),
                           Self.retriesByDecision(reason) ? .retry : nil, "\(reason)")
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .paused(reason, retry: .never)), "\(reason)")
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

    /// The decision recorded for every pause reason. No default: a new reason fails to compile
    /// here as in the table until it is decided.
    private static func retriesByDecision(_ reason: PichiPublicationPauseReason) -> Bool {
        switch reason {
        case .userRequested, .profileTransition, .uncertainDelivery,
             .retryBudgetExhausted, .retryAfterBeyondBudget, .transportUnavailable: true
        case .authenticationRequired, .accountReview, .permissionReview, .receiptReview,
             .validationRejected, .sourceConflict, .storageUnavailable, .previousDelivery: false
        }
    }

    func testRetryFollowsTheStoreGateOfPausesAndScheduledRetries() {
        let cases: [(PichiPublicationExplicitRetryGate, PichiCloudPublicationRecordingAction?)] = [
            (.never, nil), (.open, .retry), (.init(opensAt: self.now.addingTimeInterval(-1)), .retry),
            (.init(opensAt: self.now), .retry), (.init(opensAt: self.now.addingTimeInterval(1)), nil),
        ]
        for (gate, expected) in cases {
            for status: PichiCloudPublicationStatus in [.paused(.retryAfterBeyondBudget, retry: gate),
                                                        .paused(.retryBudgetExhausted, retry: gate),
                                                        .retryScheduled(self.now, retry: gate)] {
                XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: status, now: self.now), expected, "\(status)")
            }
        }
        XCTAssertFalse(PichiPublicationExplicitRetryGate.open.admits(now: Date(timeIntervalSince1970: .nan)))
    }

    func testDesktopTakesEveryStatusActionFromTheSharedTable() {
        for status in Self.everyStatus(now: self.now) {
            XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: status, now: self.now),
                           PichiCloudPublicationActionPolicy.action(for: status, now: self.now), "\(status)")
        }
    }

    /// One status of every case, every pause and withholding reason and every kind of gate.
    /// The switch has no default, so a new status case fails to compile here until it is listed.
    static func everyStatus(now: Date) -> [PichiCloudPublicationStatus] {
        let gates: [PichiPublicationExplicitRetryGate] = [.open, .never, .init(opensAt: now.addingTimeInterval(60))]
        var statuses: [PichiCloudPublicationStatus] = [.localOnly, .waitingForSource, .queued, .sending, .conflict]
        statuses += PichiPublicationWithholdingReason.allCases.map { .withheld($0) }
        for gate in gates {
            statuses += [.retryScheduled(now.addingTimeInterval(-1), retry: gate), .retryScheduled(now.addingTimeInterval(60), retry: gate)]
            statuses += PichiPublicationPauseReason.allCases.map { .paused($0, retry: gate) }
        }
        for analysis in PichiPublicationAnalysisState.allCases {
            let receipt = PichiPublicationReceipt(schemaVersion: 1, importID: "synthetic-import",
                recordingID: "synthetic-recording", uploadState: .accepted, analysisState: analysis)
            statuses += [.accepted(receipt), .acceptedNeedsReview(receipt, .receiptReview)]
        }
        for status in statuses {
            switch status {
            case .localOnly, .waitingForSource, .withheld, .queued, .sending, .retryScheduled, .paused,
                 .accepted, .acceptedNeedsReview, .conflict: break
            }
        }
        return statuses
    }

    /// A shown status evaluates its actions again exactly when its Retry window opens.
    func testActionsAreEvaluatedAgainWhenTheRetryWindowOpens() async throws {
        let later = self.now.addingTimeInterval(60)
        let opening = PichiPublicationExplicitRetryGate(opensAt: later)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.nextChange(for: .paused(.retryAfterBeyondBudget, retry: opening), after: self.now), later)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.nextChange(for: .retryScheduled(self.now.addingTimeInterval(3_600), retry: opening),
                                                                    after: self.now), later)
        XCTAssertNil(PichiCloudPublicationActionPolicy.nextChange(for: .paused(.retryAfterBeyondBudget, retry: opening), after: later),
                     "An open window needs no further wake")
        XCTAssertNil(PichiCloudPublicationActionPolicy.nextChange(for: .paused(.receiptReview, retry: opening), after: self.now),
                     "A pause that never offers Retry needs no wake")
        for status in Self.everyStatus(now: self.now) {
            guard let wake = PichiCloudPublicationActionPolicy.nextChange(for: status, after: self.now) else { continue }
            XCTAssertGreaterThan(wake, self.now, "\(status)")
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: status, now: self.now), "\(status)")
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: status, now: wake), .retry, "\(status)")
        }

        let fixture = try PublicationPolicyStoreFixture(name: "ActionPolicyWake")
        defer { fixture.remove() }
        let far = try await fixture.paused(retryAfter: .seconds(7_200), now: self.now)
        let wake = try XCTUnwrap(PichiCloudPublicationActionPolicy.nextChange(for: PichiCloudPublicationService.status(far), after: self.now))
        XCTAssertEqual(wake, self.now.addingTimeInterval(7_200 - PichiPublicationRetryPolicy.maximumAutomaticDelay))
        try await fixture.assertAgreement(far.sessionID, at: wake.addingTimeInterval(-1), admitted: false)
        try await fixture.assertAgreement(far.sessionID, at: wake, admitted: true)
        let (fifth, failedAt) = try await fixture.failedFiveTimes(lastRetryAfter: 7_200, startingAt: self.now)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.nextChange(for: PichiCloudPublicationService.status(fifth), after: failedAt),
                       failedAt.addingTimeInterval(7_200), "A spent budget waits for the server deadline itself")
    }

    func testDesktopUsesTheSharedTableAndKeepsThePauseCopy() {
        let statuses: [PichiCloudPublicationStatus] = [.queued, .paused(.transportUnavailable),
                                                       .paused(.retryAfterBeyondBudget, retry: .never),
                                                       .paused(.retryAfterBeyondBudget, retry: .init(opensAt: .distantFuture))]
        for status in statuses {
            XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: status), PichiCloudPublicationActionPolicy.action(for: status), "\(status)")
        }
        XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: .paused(.transportUnavailable)), .retry)
        XCTAssertNil(DesktopCloudPublicationPolicy.action(for: .paused(.retryAfterBeyondBudget, retry: .never)))
        XCTAssertEqual(DesktopCloudPublicationCopy.status(.paused(.retryAfterBeyondBudget, retry: .init(opensAt: self.now))),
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
        XCTAssertEqual(farStatus, .paused(.retryAfterBeyondBudget, retry: .init(opensAt: self.now.addingTimeInterval(7_200 - window))))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: farStatus, now: self.now))
        try await fixture.assertRejected(far.sessionID, now: self.now)
        let opens = self.now.addingTimeInterval(7_200 - window)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: farStatus, now: opens), .retry)
        let admitted = try await fixture.store.explicitRetry(id: far.sessionID, now: opens)
        XCTAssertEqual(admitted.state, .retryScheduled)
        XCTAssertEqual(admitted.nextAttemptAt, self.now.addingTimeInterval(7_200), "The server deadline still binds the attempt")

        let review = try await fixture.paused(retryAfter: .beyondAutomaticWindow, now: self.now)
        let reviewStatus = PichiCloudPublicationService.status(review)
        XCTAssertEqual(reviewStatus, .paused(.retryAfterBeyondBudget, retry: .never))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: reviewStatus, now: .distantFuture))
        try await fixture.assertRejected(review.sessionID, now: self.now.addingTimeInterval(86_400))

        let unbounded = try await fixture.paused(decision: .retry(afterSeconds: .infinity), now: self.now)
        let unboundedStatus = PichiCloudPublicationService.status(unbounded)
        XCTAssertEqual(unboundedStatus, .paused(.retryAfterBeyondBudget, retry: .open))
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: unboundedStatus, now: self.now), .retry)
        let queued = try await fixture.store.explicitRetry(id: unbounded.sessionID, now: self.now)
        XCTAssertEqual(PichiCloudPublicationService.status(queued), .queued)
    }

    /// The table and the store answer from one predicate for every retry-bearing record: a
    /// spent attempt budget with a server deadline, and a scheduled retry after the clock
    /// stepped back, hide Retry exactly while the store rejects it.
    func testOfferedRetryMatchesStoreForSpentBudgetAndClockStepBack() async throws {
        let fixture = try PublicationPolicyStoreFixture(name: "ActionPolicyBudget")
        defer { fixture.remove() }
        for delay: TimeInterval in [30, 7_200] {
            let (fifth, failedAt) = try await fixture.failedFiveTimes(lastRetryAfter: delay, startingAt: self.now)
            XCTAssertEqual(fifth.pauseReason, .retryBudgetExhausted)
            let deadline = failedAt.addingTimeInterval(delay)
            XCTAssertEqual(fifth.retryNotBefore, deadline)
            for instant in [failedAt, failedAt.addingTimeInterval(delay / 2), deadline.addingTimeInterval(-1)] {
                try await fixture.assertAgreement(fifth.sessionID, at: instant, admitted: false)
            }
            try await fixture.assertAgreement(fifth.sessionID, at: deadline, admitted: true)
        }

        let window = PichiPublicationRetryPolicy.maximumAutomaticDelay
        let scheduled = try await fixture.scheduled(retryAfter: window, now: self.now)
        XCTAssertEqual(scheduled.state, .retryScheduled)
        try await fixture.assertAgreement(scheduled.sessionID, at: self.now.addingTimeInterval(-10), admitted: false)
        try await fixture.assertAgreement(scheduled.sessionID, at: self.now, admitted: true)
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

    /// Five failed attempts of an ordinary record; the fifth answer carries Retry-After.
    func failedFiveTimes(lastRetryAfter delay: TimeInterval,
                         startingAt start: Date) async throws -> (PichiPublicationOutboxRecord, Date) {
        let source = try Self.source()
        _ = try await self.store.capture(id: source.sessionID, automaticConsent: true)
        _ = try await self.store.installSource(id: source.sessionID, source: source)
        var record: PichiPublicationOutboxRecord?
        var time = start
        for attempt in 1...PichiPublicationRetryPolicy.maximumAutomaticAttempts {
            time = start.addingTimeInterval(Double(attempt * 100))
            _ = try await self.store.beginAttempt(id: source.sessionID, now: time)
            let answer: PichiPublicationRetryAfter = .seconds(attempt == PichiPublicationRetryPolicy.maximumAutomaticAttempts ? delay : 1)
            record = try await self.store.scheduleRetry(id: source.sessionID,
                decision: PichiPublicationRetryPolicy.decision(afterAttempt: attempt, retryAfter: answer),
                retryAfter: answer, now: time)
        }
        let failed = try XCTUnwrap(record)
        XCTAssertEqual(failed.state, .paused)
        return (failed, time)
    }

    /// One failed attempt answered with a Retry-After the worker waits for itself.
    func scheduled(retryAfter delay: TimeInterval, now: Date) async throws -> PichiPublicationOutboxRecord {
        let source = try Self.source()
        _ = try await self.store.capture(id: source.sessionID, automaticConsent: true)
        _ = try await self.store.installSource(id: source.sessionID, source: source)
        _ = try await self.store.beginAttempt(id: source.sessionID, now: now)
        return try await self.store.scheduleRetry(id: source.sessionID,
            decision: PichiPublicationRetryPolicy.decision(afterAttempt: 1, retryAfter: .seconds(delay)),
            retryAfter: .seconds(delay), now: now)
    }

    /// The projected status offers Retry at `instant` exactly when the store admits it then.
    @MainActor func assertAgreement(_ id: MeetingSessionID, at instant: Date, admitted expected: Bool,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        let stored = try await self.store.record(id: id)
        let record = try XCTUnwrap(stored, file: file, line: line)
        let offered = PichiCloudPublicationActionPolicy.action(for: PichiCloudPublicationService.status(record), now: instant) == .retry
        let admitted: Bool
        do { _ = try await self.store.explicitRetry(id: id, now: instant); admitted = true }
        catch PichiPublicationOutboxFailure.invalidTransition { admitted = false }
        XCTAssertEqual(admitted, expected, "Store admission at \(instant)", file: file, line: line)
        XCTAssertEqual(offered, admitted, "Retry offered at \(instant) where the store answers \(admitted)", file: file, line: line)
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
