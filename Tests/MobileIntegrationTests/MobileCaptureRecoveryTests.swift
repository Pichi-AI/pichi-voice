@preconcurrency import AVFoundation
import UIKit
import XCTest
@testable import PichiVoiceMobile

/// The pause and restart decisions, fed with the notifications iOS posts. No audio session,
/// engine or clock takes part.
final class MobileCaptureRecoveryTests: XCTestCase {
    private typealias Recovery = IOSMeetingCaptureRecovery

    func testSystemNotificationsMapToCaptureSignals() {
        XCTAssertEqual(signal(AVAudioSession.interruptionNotification, [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
        ]), .interruptionBegan)
        XCTAssertEqual(signal(AVAudioSession.interruptionNotification, [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
        ]), .interruptionEnded(shouldResume: true))
        XCTAssertEqual(signal(AVAudioSession.interruptionNotification, [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
        ]), .interruptionEnded(shouldResume: false))
        XCTAssertNil(signal(AVAudioSession.interruptionNotification, [:]))
        XCTAssertEqual(signal(AVAudioSession.routeChangeNotification), .routeChanged)
        XCTAssertEqual(signal(.AVAudioEngineConfigurationChange), .configurationChanged)
        XCTAssertEqual(signal(AVAudioSession.mediaServicesWereLostNotification), .mediaServicesLost)
        XCTAssertEqual(signal(AVAudioSession.mediaServicesWereResetNotification), .mediaServicesReset)
        XCTAssertEqual(signal(UIApplication.didBecomeActiveNotification), .applicationBecameActive)
        XCTAssertEqual(signal(UIApplication.didEnterBackgroundNotification), .applicationEnteredBackground)
        XCTAssertNil(signal(Notification.Name("unrelated")))
        XCTAssertEqual(IOSMeetingCaptureSignal.notificationNames.compactMap { name in
            signal(name, name == AVAudioSession.interruptionNotification
                ? [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue] : [:])
        }.count, IOSMeetingCaptureSignal.notificationNames.count)
    }

    func testInterruptionPausesAndItsEndRestartsAtOnce() {
        for shouldResume in [true, false] {
            var recovery = Recovery()
            XCTAssertEqual(receive(&recovery, .interruptionBegan), [.pause, .cancelRestart])
            XCTAssertTrue(recovery.isPaused)
            XCTAssertEqual(receive(&recovery, .interruptionEnded(shouldResume: shouldResume)), [.restart(after: .zero)],
                "A foreground app restarts with or without the system's invitation")
            recovery.restartSucceeded()
            XCTAssertFalse(recovery.isPaused)
        }
    }

    func testBackgroundAppWithoutShouldResumeWaitsUntilItIsOpened() {
        var recovery = Recovery()
        XCTAssertEqual(receive(&recovery, .applicationEnteredBackground), [])
        XCTAssertEqual(receive(&recovery, .interruptionBegan), [.pause, .cancelRestart])
        XCTAssertEqual(receive(&recovery, .interruptionEnded(shouldResume: false)), [])
        XCTAssertTrue(recovery.isPaused)
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [.restart(after: .zero)])

        var invited = Recovery()
        _ = receive(&invited, .applicationEnteredBackground)
        _ = receive(&invited, .interruptionBegan)
        XCTAssertEqual(receive(&invited, .interruptionEnded(shouldResume: true)), [.restart(after: .zero)])
    }

    func testMissingInterruptionEndNeverEndsTheRecordingWhileProbing() {
        var recovery = Recovery()
        _ = receive(&recovery, .interruptionBegan)
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [.restart(after: .zero)])
        // The call may still be running, so exhausting these probes only keeps the recording paused.
        XCTAssertEqual(failures(&recovery), Recovery.restartDelays.dropFirst().map { .restart(after: $0) })
        XCTAssertTrue(recovery.isPaused)
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [.restart(after: .zero)])
    }

    func testRepeatedRestartFailuresEndAForegroundRecording() {
        var recovery = Recovery()
        _ = receive(&recovery, .interruptionBegan)
        _ = receive(&recovery, .interruptionEnded(shouldResume: true))
        XCTAssertEqual(failures(&recovery),
            Recovery.restartDelays.dropFirst().map { .restart(after: $0) } + [.giveUp])
    }

    func testBackgroundRestartFailuresKeepWaitingForTheApp() {
        var recovery = Recovery()
        _ = receive(&recovery, .applicationEnteredBackground)
        _ = receive(&recovery, .interruptionBegan)
        _ = receive(&recovery, .interruptionEnded(shouldResume: true))
        XCTAssertFalse(failures(&recovery).contains(.giveUp))
        XCTAssertTrue(recovery.isPaused)
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [.restart(after: .zero)])
        XCTAssertEqual(failures(&recovery).last, .giveUp, "The opened app gets the full set of attempts again")
    }

    func testConfigurationAndRouteChangesRestartOnlyAnAffectedInput() {
        var recovery = Recovery()
        XCTAssertEqual(receive(&recovery, .configurationChanged, healthy: true), [])
        XCTAssertEqual(receive(&recovery, .routeChanged, healthy: true), [])
        XCTAssertEqual(receive(&recovery, .configurationChanged, healthy: false), [.pause, .restart(after: .zero)])
        XCTAssertEqual(receive(&recovery, .configurationChanged, healthy: false), [],
            "The restart under way already covers a further change")

        var routed = Recovery()
        XCTAssertEqual(receive(&routed, .routeChanged, healthy: false, microphone: false), [.pause, .restart(after: .zero)])
        XCTAssertEqual(receive(&routed, .routeChanged, healthy: false, microphone: false), [])
        XCTAssertEqual(receive(&routed, .routeChanged, healthy: false, microphone: true), [.restart(after: .zero)],
            "A microphone that returns is tried at once")
    }

    func testRepeatedRouteChangesDoNotPostponeGivingUp() {
        var recovery = Recovery()
        _ = receive(&recovery, .interruptionBegan)
        _ = receive(&recovery, .interruptionEnded(shouldResume: true))
        var actions: [Recovery.Action] = []
        for _ in Recovery.restartDelays {
            actions += recovery.restartFailed()
            // A failing start can post a route change of its own.
            actions += receive(&recovery, .routeChanged, healthy: false, microphone: true)
        }
        XCTAssertEqual(actions, Recovery.restartDelays.dropFirst().map { .restart(after: $0) } + [.giveUp])
    }

    func testChangesDuringAnInterruptionWaitForItsEnd() {
        var recovery = Recovery()
        _ = receive(&recovery, .interruptionBegan)
        XCTAssertEqual(receive(&recovery, .routeChanged, healthy: false, microphone: false), [])
        XCTAssertEqual(receive(&recovery, .configurationChanged, healthy: false), [])
    }

    func testMediaServicesResetRebuildsTheInput() {
        var recovery = Recovery()
        XCTAssertEqual(receive(&recovery, .mediaServicesLost), [.pause, .cancelRestart])
        XCTAssertEqual(receive(&recovery, .interruptionEnded(shouldResume: true)), [])
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [])
        XCTAssertEqual(receive(&recovery, .routeChanged, healthy: false), [])
        XCTAssertEqual(receive(&recovery, .mediaServicesReset), [.rebuildInput, .restart(after: .zero)])

        var unannounced = Recovery()
        XCTAssertEqual(receive(&unannounced, .mediaServicesReset), [.pause, .rebuildInput, .restart(after: .zero)])
    }

    func testSignalsWithoutAPauseDoNothing() {
        var recovery = Recovery()
        XCTAssertEqual(receive(&recovery, .interruptionEnded(shouldResume: true)), [])
        XCTAssertEqual(receive(&recovery, .applicationBecameActive), [])
        XCTAssertEqual(recovery.restartFailed(), [])
        XCTAssertFalse(recovery.isPaused)
    }

    private func signal(_ name: Notification.Name, _ info: [AnyHashable: Any] = [:]) -> IOSMeetingCaptureSignal? {
        IOSMeetingCaptureSignal(Notification(name: name, object: nil, userInfo: info))
    }

    private func receive(_ recovery: inout Recovery, _ signal: IOSMeetingCaptureSignal,
                         healthy: Bool = false, microphone: Bool = true) -> [Recovery.Action] {
        recovery.receive(signal, isInputHealthy: healthy, isMicrophoneAvailable: microphone)
    }

    /// Every action that follows while each scheduled restart keeps failing.
    private func failures(_ recovery: inout Recovery) -> [Recovery.Action] {
        var actions: [Recovery.Action] = []
        for _ in Recovery.restartDelays { actions += recovery.restartFailed() }
        return actions
    }
}
