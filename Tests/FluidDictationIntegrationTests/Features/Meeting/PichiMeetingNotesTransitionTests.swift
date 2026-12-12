@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the meeting notes editor takes part in a profile switch only through its save step.
/// Preparing for the switch must not write the pending edit; saving before the switch writes it once.
@MainActor
final class PichiMeetingNotesTransitionTests: XCTestCase {
    private func meeting() -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                               firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Synthetic notes meeting",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: Date(timeIntervalSinceNow: -3600),
            timebase: timebase
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        return session
    }

    func testPreparingForAProfileSwitchWritesNothingAndTheSaveStepWritesTheEditOnce() async throws {
        let shown = self.meeting()
        var saved: [String] = []
        let notes = MeetingNotesModel(debounce: .seconds(10)) { _, text in
            saved.append(text)
            var updated = shown
            updated.notes = MeetingSession.normalizedNotes(text)
            return updated
        }
        notes.show(shown)
        notes.text = "Agenda typed a moment before the switch"
        let participant: any PrivateProfileTransitionSaving = notes

        try await participant.prepareForPrivateProfileTransition()
        XCTAssertEqual(saved, [], "Preparing leaves the pending edit to the save step")
        XCTAssertEqual(notes.text, "Agenda typed a moment before the switch", "Preparing keeps the edit on screen")

        await participant.saveBeforePrivateProfileTransition()
        XCTAssertEqual(saved, ["Agenda typed a moment before the switch"], "The outgoing profile receives the edit once")
        XCTAssertNil(notes.saveError)
    }
}
