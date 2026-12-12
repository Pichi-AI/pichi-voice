import Combine
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi rules on top of the parent's on-device summary admission (#1407): the private-profile
/// admission the audio lease used to check, the grounded summary on a loopback server that keeps
/// the meeting audio lease, and Pichi's own model owners and idle preparation during a summary.
@MainActor
final class MeetingOnDeviceSummaryPichiTests: XCTestCase {
    func testClosedProfileAdmissionRefusesBothSummaryPathsAndKeepsNoAdmission() async throws {
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        let gate = MeetingSummaryActivityCoordinator(isMeetingActive: { false })
        let audio = LeaseRecorder()
        var started = 0
        PrivateProfileStorage.closeAdmission()
        do {
            try await gate.withSummary { started += 1 }
            XCTFail("A closed profile admission refuses an on-device summary")
        } catch {
            XCTAssertTrue(Self.isClosedAdmission(error), "Unexpected error \(error)")
        }
        do {
            try await gate.withSummary(activity: audio) { started += 1 }
            XCTFail("A closed profile admission refuses a grounded summary")
        } catch {
            XCTAssertTrue(Self.isClosedAdmission(error), "Unexpected error \(error)")
        }
        XCTAssertEqual(started, 0)
        XCTAssertFalse(gate.isSummarizing)
        XCTAssertEqual(audio.acquisitions, 0, "The grounded path asks for no audio before admission")
        let processing = try XCTUnwrap(gate.beginProcessing(), "A refused summary leaves ordinary work admitted")
        gate.endProcessing(processing)

        // The refusals kept no summary token: once a profile admits work again, a summary runs.
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
        try await gate.withSummary { started += 1 }
        XCTAssertEqual(started, 1)
    }

    func testGroundedLoopbackSummaryHoldsTheMeetingLeaseAndBlocksANewMeeting() async throws {
        let gate = MeetingSummaryActivityCoordinator(isMeetingActive: { false })
        let audio = LeaseRecorder()
        let arbiter = AudioActivityArbiter(asrServiceProvider: { audio }, isSummaryRunning: { gate.isSummarizing })
        try await gate.withSummary(activity: audio) { () async throws -> Void in
            XCTAssertTrue(gate.isSummarizing)
            XCTAssertEqual(audio.active?.activity, .meeting, "The grounded summary keeps Pichi's meeting audio lease")
            XCTAssertEqual(audio.handoffs, 1)
            XCTAssertNil(gate.beginProcessing(), "Local LLM work waits for the grounded summary")
            do {
                _ = try await arbiter.acquireMeetingCapture()
                XCTFail("A new meeting must wait for the running summary")
            } catch {
                guard case MeetingCoordinatorError.summaryInProgress = error else {
                    return XCTFail("Unexpected error \(error)")
                }
            }
            XCTAssertEqual(audio.acquisitions, 1, "The refused meeting never asked for the audio lease")
        }
        XCTAssertFalse(gate.isSummarizing)
        XCTAssertNil(audio.active)
        XCTAssertEqual(audio.handbacks, 1)

        let lease = try await arbiter.acquireMeetingCapture()
        XCTAssertEqual(audio.active?.activity, .meeting, "After the summary the same arbiter admits a meeting")
        await arbiter.release(lease)
        XCTAssertNil(audio.active)
        XCTAssertEqual(audio.handbacks, 2)
    }

    /// Only the parent's exempt owners keep admission during a summary attempt. Pichi's other model
    /// owners stay refused, and a parked idle preparation is retired before admission closes.
    func testSummaryResidencyKeepsDictationButRefusesPichiOwnersAndIdlePreparation() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let retired = Counter()
        let parked = MeetingIdlePreparationToken(id: UUID())
        try owner.beginIdlePreparation(token: parked, identity: "synthetic-idle", adopt: { nil }, retire: { retired.value += 1 })
        let events = Counter()
        let observation = owner.ordinaryOperationEvents.sink { events.value += 1 }
        defer { observation.cancel() }
        try await owner.withExclusive(attemptID: UUID(), participants: [], exemptOwners: ["speech", "dictionary-vad"]) {
            XCTAssertEqual(retired.value, 1, "A parked idle preparation is retired before the summary closes admission")
            let speech = try owner.beginOperation(owner: "speech", modelID: "dictation")
            owner.endOperation(speech)
            XCTAssertEqual(events.value, 2, "Dictation work still wakes foreground readiness")
            for pichiOwner in ["local-text", "speech-activity-resources", "speaker-resources", "voice-enrollment"] {
                XCTAssertThrowsError(try owner.beginOperation(owner: pichiOwner, modelID: "synthetic"), pichiOwner)
                XCTAssertNil(owner.warmupGeneration(for: pichiOwner), pichiOwner)
            }
            XCTAssertThrowsError(
                try owner.beginIdlePreparation(token: .init(id: UUID()), identity: "synthetic-idle", adopt: { nil }, retire: {}),
                "No idle preparation starts during a summary, even while dictation keeps its admission"
            )
        }
        XCTAssertFalse(owner.isExclusive)
        let next = MeetingIdlePreparationToken(id: UUID())
        try owner.beginIdlePreparation(token: next, identity: "synthetic-idle", adopt: { nil }, retire: {})
        owner.endIdlePreparation(next)
    }

    func testPreparedResourceAttemptForwardsExemptOwners() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let claim = MeetingIdlePreparedResourceClaim(
            identity: "synthetic-idle", task: Task<(any MeetingIdlePreparedResource)?, Error> { nil }
        )
        let parked = MeetingIdlePreparationToken(id: UUID())
        try owner.beginIdlePreparation(token: parked, identity: "synthetic-idle", adopt: { claim },
                                       retire: { XCTFail("An adopted preparation is never retired") })
        let adopted = try await owner.withExclusive(
            attemptID: UUID(), participants: [], exemptOwners: ["speech"], idleResourceIdentity: "synthetic-idle"
        ) { (prepared: MeetingIdlePreparedResourceClaim?) async throws -> Bool in
            let speech = try owner.beginOperation(owner: "speech", modelID: "dictation")
            owner.endOperation(speech)
            XCTAssertThrowsError(try owner.beginOperation(owner: "local-text", modelID: "synthetic"))
            return prepared === claim
        }
        XCTAssertTrue(adopted, "The attempt adopts the parked resource and keeps the exempt owner admitted")
        XCTAssertFalse(owner.isExclusive)
    }

    private static func isClosedAdmission(_ error: Error) -> Bool {
        if case ASRActivityError.settingsRestoreUnavailable = error { return true }
        return false
    }
}

@MainActor
private final class Counter {
    var value = 0
}

/// Records the meeting audio lease the grounded summary and the arbiter take.
@MainActor
private final class LeaseRecorder: ASRActivityLeasing {
    private(set) var active: ASRActivityLease?
    private(set) var acquisitions = 0
    private(set) var handoffs = 0
    private(set) var handbacks = 0

    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease {
        if let active { throw ASRActivityError.activityInProgress(active.activity) }
        self.acquisitions += 1
        let lease = ASRActivityLease(id: UUID(), activity: activity)
        self.active = lease
        return lease
    }

    func releaseExclusiveActivity(_ lease: ASRActivityLease) {
        if self.active == lease { self.active = nil }
    }

    func prepareMeetingAudioHandoff(_: ASRActivityLease) async throws {
        self.handoffs += 1
    }

    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {
        self.handbacks += 1
        self.releaseExclusiveActivity(lease)
    }
}
