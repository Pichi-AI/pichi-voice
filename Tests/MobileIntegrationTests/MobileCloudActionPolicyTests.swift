import Foundation
import XCTest
@testable import PichiVoiceMobile

/// The iOS app compiles the same recording action table as the Mac. Retry is offered
/// exactly where the shared outbox store admits an explicit retry.
@MainActor
final class MobileCloudActionPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testMobileOffersTheSharedRetryTable() {
        let retried: Set<PichiPublicationPauseReason> = [.userRequested, .profileTransition, .uncertainDelivery,
                                                         .retryBudgetExhausted, .retryAfterBeyondBudget, .transportUnavailable]
        for reason in PichiPublicationPauseReason.allCases {
            XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .paused(reason)), retried.contains(reason) ? .retry : nil, "\(reason)")
            XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .paused(reason, retry: .never)), "\(reason)")
        }
        let opening = PichiPublicationExplicitRetryGate(opensAt: self.now)
        XCTAssertEqual(PichiCloudPublicationActionPolicy.action(for: .paused(.retryAfterBeyondBudget, retry: opening), now: self.now), .retry)
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .paused(.retryAfterBeyondBudget, retry: opening),
                                                              now: self.now.addingTimeInterval(-1)))
        XCTAssertNil(PichiCloudPublicationActionPolicy.action(for: .retryScheduled(self.now, retry: opening),
                                                              now: self.now.addingTimeInterval(-1)))
    }

    /// iOS takes the action of every status from the shared table and adds only presentation.
    func testMobileTakesEveryStatusActionFromTheSharedTable() {
        for status in Self.everyStatus(now: self.now) {
            for legacySend in [false, true] {
                let control = MobileCloudRecordingControl.control(for: status, legacySend: legacySend, now: self.now)
                XCTAssertEqual(control?.action, PichiCloudPublicationActionPolicy.action(for: status, now: self.now), "\(status)")
                switch control {
                case let .send(legacySheet): XCTAssertEqual(legacySheet, legacySend)
                case let .retry(waitsUntil):
                    if case let .retryScheduled(date, _) = status, date > self.now { XCTAssertEqual(waitsUntil, date) }
                    else { XCTAssertNil(waitsUntil, "\(status)") }
                case let .refresh(assessment):
                    let state = assessment?.analysisState
                    XCTAssertTrue(state == nil || state == .needsParticipant || state == .needsCriteria, "\(status)")
                    if case let .accepted(receipt) = status, [.needsParticipant, .needsCriteria].contains(receipt.analysisState) {
                        XCTAssertEqual(assessment, receipt)
                    }
                case nil: break
                }
            }
        }
    }

    /// A saved free draft has no server analysis to refresh or assess: drafts-only mode leaves an
    /// accepted recording without a control and keeps the shared action of every other status.
    func testDraftsOnlyModeOffersNoControlForAcceptedRecordings() {
        for status in Self.everyStatus(now: self.now) {
            let control = MobileCloudRecordingControl.control(for: status, legacySend: false, draftsOnly: true, now: self.now)
            switch status {
            case .accepted, .acceptedNeedsReview: XCTAssertNil(control, "\(status)")
            default:
                XCTAssertEqual(control, MobileCloudRecordingControl.control(for: status, legacySend: false, now: self.now), "\(status)")
            }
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

    /// A shown row evaluates its actions again when the Retry window opens and when a shown
    /// scheduled Retry becomes enabled.
    func testActionsAreEvaluatedAgainWhenTheyChangeWithTime() {
        let opens = self.now.addingTimeInterval(60), due = self.now.addingTimeInterval(3_600)
        let opening = PichiPublicationExplicitRetryGate(opensAt: opens)
        XCTAssertEqual(MobileCloudRecordingControl.nextChange(for: .paused(.retryAfterBeyondBudget, retry: opening), after: self.now), opens)
        XCTAssertNil(MobileCloudRecordingControl.nextChange(for: .paused(.retryAfterBeyondBudget, retry: opening), after: opens))
        XCTAssertEqual(MobileCloudRecordingControl.nextChange(for: .retryScheduled(due, retry: opening), after: self.now), opens)
        XCTAssertEqual(MobileCloudRecordingControl.nextChange(for: .retryScheduled(due, retry: opening), after: opens), due)
        XCTAssertNil(MobileCloudRecordingControl.nextChange(for: .retryScheduled(due, retry: opening), after: due))
        XCTAssertNil(MobileCloudRecordingControl.nextChange(for: .paused(.receiptReview, retry: opening), after: self.now))
        for status in Self.everyStatus(now: self.now) {
            guard let wake = MobileCloudRecordingControl.nextChange(for: status, after: self.now) else { continue }
            XCTAssertNotEqual(MobileCloudRecordingControl.control(for: status, legacySend: false, now: self.now),
                              MobileCloudRecordingControl.control(for: status, legacySend: false, now: wake), "\(status)")
        }
    }

    func testServerDelayKeepsItsPauseCopy() {
        XCTAssertEqual(MobileCloudCopy.lines(.paused(.retryAfterBeyondBudget, retry: .init(opensAt: self.now))),
                       [MobileCloudCopy.pause(.retryAfterBeyondBudget)])
        XCTAssertFalse(MobileCloudCopy.pause(.retryAfterBeyondBudget).isEmpty)
    }

    /// A server delay beyond the automatic window hides Retry while the store rejects it,
    /// and offers it once the store admits it.
    func testOfferedRetryMatchesOutboxStoreAdmission() async throws {
        let fixture = try MobilePolicyStore()
        defer { fixture.remove() }
        let paused = try await fixture.failed(retryAfter: .seconds(7_200), now: self.now)
        let opens = self.now.addingTimeInterval(7_200 - PichiPublicationRetryPolicy.maximumAutomaticDelay)
        let status = PichiCloudPublicationService.status(paused)
        XCTAssertEqual(status, .paused(.retryAfterBeyondBudget, retry: .init(opensAt: opens)))
        try await fixture.assertAgreement(paused.sessionID, at: self.now, admitted: false)
        try await fixture.assertAgreement(paused.sessionID, at: opens, admitted: true)
        let admitted = try await fixture.store.record(id: paused.sessionID)
        XCTAssertEqual(admitted.map(PichiCloudPublicationService.status),
                       .retryScheduled(self.now.addingTimeInterval(7_200), retry: .init(opensAt: opens)))
    }

    /// A spent attempt budget with a server deadline and a scheduled retry after the clock
    /// stepped back hide Retry exactly while the store rejects it.
    func testOfferedRetryMatchesStoreForSpentBudgetAndClockStepBack() async throws {
        let fixture = try MobilePolicyStore()
        defer { fixture.remove() }
        let (fifth, failedAt) = try await fixture.failedFiveTimes(lastRetryAfter: 7_200, startingAt: self.now)
        XCTAssertEqual(fifth.pauseReason, .retryBudgetExhausted)
        let deadline = failedAt.addingTimeInterval(7_200)
        try await fixture.assertAgreement(fifth.sessionID, at: failedAt, admitted: false)
        try await fixture.assertAgreement(fifth.sessionID, at: deadline.addingTimeInterval(-1), admitted: false)
        try await fixture.assertAgreement(fifth.sessionID, at: deadline, admitted: true)

        let scheduled = try await fixture.failed(retryAfter: .seconds(PichiPublicationRetryPolicy.maximumAutomaticDelay), now: self.now)
        XCTAssertEqual(scheduled.state, .retryScheduled)
        try await fixture.assertAgreement(scheduled.sessionID, at: self.now.addingTimeInterval(-10), admitted: false)
        try await fixture.assertAgreement(scheduled.sessionID, at: self.now, admitted: true)
    }
}

/// A real outbox store over a synthetic signed-in profile in a private temporary root.
private struct MobilePolicyStore {
    let root: URL
    let store: PichiPublicationOutboxStore

    init() throws {
        let manager = FileManager.default
        self.root = manager.temporaryDirectory.appendingPathComponent("MobileCloudActionPolicy-" + UUID().uuidString, isDirectory: true)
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

    private func admitted() async throws -> MeetingSessionID {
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
        _ = try await self.store.capture(id: source.sessionID, automaticConsent: true)
        _ = try await self.store.installSource(id: source.sessionID, source: source)
        return source.sessionID
    }

    /// One failed attempt answered with the given Retry-After, as the delivery worker records it.
    func failed(retryAfter: PichiPublicationRetryAfter, now: Date) async throws -> PichiPublicationOutboxRecord {
        let id = try await self.admitted()
        _ = try await self.store.beginAttempt(id: id, now: now)
        return try await self.store.scheduleRetry(id: id,
            decision: PichiPublicationRetryPolicy.decision(afterAttempt: 1, retryAfter: retryAfter), retryAfter: retryAfter, now: now)
    }

    /// Five failed attempts of an ordinary record; the fifth answer carries Retry-After.
    func failedFiveTimes(lastRetryAfter delay: TimeInterval,
                         startingAt start: Date) async throws -> (PichiPublicationOutboxRecord, Date) {
        let id = try await self.admitted()
        var record: PichiPublicationOutboxRecord?
        var time = start
        for attempt in 1...PichiPublicationRetryPolicy.maximumAutomaticAttempts {
            time = start.addingTimeInterval(Double(attempt * 100))
            _ = try await self.store.beginAttempt(id: id, now: time)
            let answer: PichiPublicationRetryAfter = .seconds(attempt == PichiPublicationRetryPolicy.maximumAutomaticAttempts ? delay : 1)
            record = try await self.store.scheduleRetry(id: id,
                decision: PichiPublicationRetryPolicy.decision(afterAttempt: attempt, retryAfter: answer), retryAfter: answer, now: time)
        }
        return (try XCTUnwrap(record), time)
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
}
