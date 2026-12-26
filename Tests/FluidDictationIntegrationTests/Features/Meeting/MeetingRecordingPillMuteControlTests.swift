@testable import FluidVoice_Debug
import XCTest

/// The pill's microphone area keeps its own clicks only while it shows the meeting mute control.
/// Otherwise it shows level bars, and clicks and drags reach the pill's surface.
@MainActor
final class MeetingRecordingPillMuteControlTests: XCTestCase {
    func testMuteIndicatorTakesClicksOnlyWhileMuteIsMonitored() {
        let monitored: [MeetingMicrophoneMuteState: Bool] = [
            .notApplicable: false, .unmuted: true, .muted: true, .manuallyMuted: true,
        ]
        for (state, expected) in monitored {
            let presentation = MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: true, muteState: state)
            XCTAssertEqual(presentation.isMonitored, expected, "Computer-audio recording in state \(state)")
        }
    }

    func testGlobalPauseHidesTheMicrophoneActionUntilResume() {
        for state in [MeetingMicrophoneMuteState.unmuted, .muted, .manuallyMuted] {
            let paused = MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: true, muteState: state, isPaused: true)
            XCTAssertFalse(paused.isMonitored)
            let resumed = MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: true, muteState: state, isPaused: false)
            XCTAssertEqual(resumed.state, state)
        }
    }

    func testInRoomRecordingsShowLevelBarsWhateverTheMuteState() {
        for state in [MeetingMicrophoneMuteState.notApplicable, .unmuted, .muted, .manuallyMuted] {
            let presentation = MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: false, muteState: state)
            XCTAssertFalse(presentation.isMonitored, "In-room recording in state \(state)")
            XCTAssertFalse(presentation.blocksMicrophone, "In-room levels are never shown as muted (\(state))")
        }
    }
}
