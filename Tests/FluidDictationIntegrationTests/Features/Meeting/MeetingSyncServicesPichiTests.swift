@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: small meeting service contracts that the upstream sync touched. The summary controller yields to a
/// private profile change, the coordinator names its busy summary in plain words, and the macOS speech service
/// accepts a prepared provider for meeting processing.
@MainActor
final class MeetingSyncServicesPichiTests: XCTestCase {
    /// A profile change must leave no summary or progress of the outgoing profile on screen.
    func testProfileTransitionClearsTheShownSummaryAndTheCheckingState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingSyncServicesPichiTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingSessionStore(rootDirectory: root)
        let session = Self.session()
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let saved = MeetingSavedSummary(transcriptHash: "synthetic-hash", modelID: "synthetic-model", text: "Saved summary of the outgoing profile",
                                        providerID: "synthetic-provider")
        try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("manual-summary-executive.json"))

        let controller = MeetingSummaryController(store: store)
        XCTAssertTrue(controller.checking, "A new controller starts by checking the stored summary")
        await controller.refresh(session: session, kind: .executive)
        XCTAssertEqual(controller.output, "Saved summary of the outgoing profile")
        XCTAssertFalse(controller.checking)

        try await controller.prepareForPrivateProfileTransition()
        XCTAssertEqual(controller.output, "", "The next profile never sees the outgoing profile's summary")
        XCTAssertEqual(controller.outputProvenance, "")
        XCTAssertEqual(controller.outputNotice, "")
        XCTAssertFalse(controller.outputIsOutdated)
        XCTAssertNil(controller.error)
        XCTAssertFalse(controller.checking)
        XCTAssertFalse(controller.busy)
    }

    func testABusySummaryIsReportedInWordsAndDiffersFromEveryOtherRefusal() {
        let message = MeetingCoordinatorError.summaryInProgress.errorDescription
        XCTAssertEqual(message, AppLocalization.text("Wait for the meeting summary to finish, then try again."))
        XCTAssertEqual(MeetingCoordinatorError.summaryInProgress.localizedDescription, message)
        let others: [MeetingCoordinatorError] = [
            .featureDisabled, .recordingAlreadyActive, .noActiveMeeting, .noRecoverableAudio, .activityInProgress,
            .dictationActive, .noCorrectionToUndo, .maintenanceInProgress, .unsupportedRetranscriptionLanguage,
            .retainedTranscriptionDeferred,
        ]
        for other in others {
            XCTAssertNotNil(other.errorDescription)
            XCTAssertNotEqual(other.errorDescription, message)
        }
    }

    func testTheMacSpeechServiceAdoptsAPreparedProviderForMeetings() {
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        XCTAssertTrue(service.supportsPreparedProviderAdoption)
        let contract: any MeetingASRServicing = service
        XCTAssertTrue(contract.supportsPreparedProviderAdoption, "The pipeline reads the capability through the contract")
    }

    private static func session() -> MeetingSession {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "fixture", displayName: "Mic")
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: "Synthetic meeting", languageCode: "en", microphone: microphone),
            timebase: .init(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                            firstPresentationTime: .init(value: 0, timescale: 1000))
        )
        let trackID = UUID()
        session.audioTracks = [.init(id: trackID, kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Mic",
                                     format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
        session.state = .completed
        return session
    }
}
