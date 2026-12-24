import Combine
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the microphone hears what the Mac plays, so an old recording must not get into a new one. What the pages do
/// about it is tested with their sound: `MeetingWordPlaybackTests`, `PichiHistoryPageTests`, `CorrectableTranscriptTextTests`.
@MainActor
final class MicrophoneUseTests: XCTestCase {
    private var profile: PichiMeetingGuestProfile?

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile()
    }

    override func tearDown() async throws {
        self.profile?.restore()
        try await super.tearDown()
    }

    func testEveryBeginningIsToldOnceAndTheLastEndCounts() {
        let use = MicrophoneUse(), dictation = PassthroughSubject<Bool, Never>(), meeting = PassthroughSubject<Bool, Never>()
        var told = 0
        let begins = use.begins.sink {
            told += 1
            XCTAssertTrue(use.isActive, "Whoever is told can ask already")
        }
        defer { begins.cancel() }
        use.follow(.dictation, dictation)
        use.follow(.meeting, meeting)
        XCTAssertFalse(use.isActive)
        dictation.send(true)
        dictation.send(true)
        XCTAssertEqual(told, 1)
        meeting.send(true)
        XCTAssertEqual(told, 2)
        dictation.send(false)
        XCTAssertTrue(use.isActive, "The meeting goes on")
        meeting.send(false)
        XCTAssertFalse(use.isActive)
        XCTAssertEqual(told, 2)
    }

    func testADictationCountsFromItsStartToItsEnd() async {
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator()), use = MicrophoneUse()
        use.follow(asr)
        XCTAssertFalse(use.isActive)
        asr.configureDictationModeSwitchForTesting(ownedLease: nil, starting: true)
        XCTAssertTrue(use.isActive, "The microphone opens in a moment")
        asr.configureDictationModeSwitchForTesting(ownedLease: nil)
        XCTAssertFalse(use.isActive)

        asr.configureAudioRouteRecoveryForTesting(controller: DirectCoreAudioLifecycleController(
            packetHandler: asr.recoveryPacketHandlerForTesting,
            inputFactory: { _, _ in throw CocoaError(.fileReadUnknown) },
            fingerprintReader: { _ in throw CocoaError(.fileReadUnknown) },
            installsHardwareListeners: false,
            deviceSnapshotReader: { _ in throw CocoaError(.fileReadUnknown) },
            deviceLivenessReader: { _ in nil },
            deviceResolver: { _ in throw CocoaError(.fileReadUnknown) },
            onFormatInvalidated: { _ in }
        ), devices: [], initialSamples: [])
        XCTAssertTrue(asr.isRunning)
        XCTAssertTrue(use.isActive)
        await asr.finishAudioRouteRecoveryTest()
        XCTAssertFalse(use.isActive)
    }

    func testAMeetingCountsFromBeforeItsMicrophoneOpensUntilItIsStopped() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MicrophoneUseTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let capture = PichiMeetingUIStubCapture(), processing = PichiMeetingUIStubProcessing()
        let track = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [track], stoppedAt: Date())
        let coordinator = try PichiMeetingUICoordinators.make(
            store: MeetingSessionStore(rootDirectory: directory), capture: capture, processing: processing)
        let use = MicrophoneUse()
        use.follow(coordinator)
        XCTAssertFalse(use.isActive)
        var wasTold = false
        capture.onStart = { wasTold = use.isActive }
        processing.isHeld = true
        _ = try await coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "New meeting", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        XCTAssertTrue(wasTold, "An old recording has to be silent when the microphone opens")
        XCTAssertTrue(use.isActive)

        let result = Task { try await coordinator.stopAndTranscribe() }
        for _ in 0..<500 where !coordinator.isProcessing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(coordinator.isProcessing)
        XCTAssertFalse(use.isActive, "The transcription can take minutes and listens to nothing")
        processing.finish()
        _ = try await result.value
        XCTAssertFalse(use.isActive)
    }

    /// It is offered in the settings of an open meeting, which can be playing.
    func testTheSampleOfTheOwnersVoiceCountsFromBeforeItsMicrophoneOpens() async throws {
        let use = MicrophoneUse.shared
        var told = 0, listenedWhenOpened: Bool?
        let begins = use.begins.sink { told += 1 }
        defer { begins.cancel() }
        let sample = MeetingOwnerVoiceEnrollmentModel(
            audioArbiter: PichiMeetingUIStubArbiter(), modelResidency: MeetingModelResidencyCoordinator(), makeCapture: {
                listenedWhenOpened = use.listens[.voiceSample]
                throw CancellationError()
            })
        XCTAssertNotEqual(use.listens[.voiceSample], true)
        sample.start(microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic"))
        XCTAssertEqual(told, 1)
        XCTAssertTrue(use.isActive)
        for _ in 0..<500 where sample.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(listenedWhenOpened, true)
        XCTAssertEqual(use.listens[.voiceSample], false)
        XCTAssertEqual(told, 1)
    }

    func testTheAppFollowsItsServices() {
        _ = (AppServices.shared.asr, AppServices.shared.meetingSessionCoordinator)
        XCTAssertTrue(Set(MicrophoneUse.shared.listens.keys).isSuperset(of: [.dictation, .meeting]))
    }
}
