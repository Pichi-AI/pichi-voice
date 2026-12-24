@testable import FluidVoice_Debug
import Foundation
import ScreenCaptureKit
import XCTest

/// The microphone route handoff and the rebuild that follows a failed one. Moved from
/// MeetingVoiceProcessingCaptureTests.swift, a parent file; the tests use production types only.
final class MeetingRouteHandoffRebuildTests: XCTestCase {
    func testRouteHandoffFailureAfterTheOldStreamStoppedJoinsTheRebuildFlight() {
        // A Bluetooth handoff changes the default microphone mid-call. When the replacement stream
        // fails transiently, the stopped stream is rebuilt instead of the recording ending.
        for error: Error in [
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStartMicrophoneCapture.rawValue),
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.systemStoppedStream.rawValue),
            MeetingCaptureError.microphoneUnavailable,
        ] {
            XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
                error, retiredStreamStopped: true, candidateRetired: true))
            XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
                error, retiredStreamStopped: false, candidateRetired: true),
                "A producer that may still run cannot be replaced by the rebuild flight")
        }
        for error: Error in [
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue),
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError), // era metadata could not be saved
            MeetingCaptureError.captureStartFailed("The replacement capture stream stopped before commit."),
        ] {
            XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
                error, retiredStreamStopped: true, candidateRetired: true),
                "Non-transient handoff failures still end the recording")
        }
    }

    func testRouteHandoffFailureClaimsTheRebuildOnlyWhenNothingElseOwnsTheStream() {
        let retryable = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStartMicrophoneCapture.rawValue)
        let permanent = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        func disposition(_ error: Error, stopped: Bool = true, retired: Bool = true, stopping: Bool = false,
                         rebuilding: Bool = false) -> MeetingCaptureOwnershipGate.RouteReplacementFailure {
            MeetingCaptureOwnershipGate.routeReplacementFailure(
                mayRebuild: MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
                    error, retiredStreamStopped: stopped, candidateRetired: retired),
                stopping: stopping, rebuilding: rebuilding)
        }
        // The new default microphone fails to start transiently: source lost, then the rebuild flight.
        XCTAssertEqual(disposition(retryable), .claimRebuild)
        // A non-transient error, or an old producer that may still run, still ends the recording.
        XCTAssertEqual(disposition(permanent), .terminal)
        XCTAssertEqual(disposition(permanent, stopping: true, rebuilding: true), .terminal)
        XCTAssertEqual(disposition(retryable, stopped: false), .terminal)
        // The replacement that failed to start may itself still run. Without its stop or didStop,
        // a rebuild would allocate a second producer beside it, so the recording ends instead.
        XCTAssertEqual(disposition(retryable, retired: false), .terminal)
        XCTAssertEqual(disposition(retryable, retired: false, stopping: true, rebuilding: true), .terminal)
        XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopSucceeded: false, didStopReceived: false))
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopSucceeded: true, didStopReceived: false))
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopSucceeded: false, didStopReceived: true))
        // Stop during the handoff, or a rebuild that already owns the stopped stream, joins that owner:
        // a second claim would enter the rebuild group twice.
        XCTAssertEqual(disposition(retryable, stopping: true), .alreadyOwned)
        XCTAssertEqual(disposition(retryable, rebuilding: true), .alreadyOwned)
        XCTAssertEqual(disposition(retryable, stopping: true, rebuilding: true), .alreadyOwned)
    }

    func testReplacementThatNeverStartedIsRetiredWhenItsStopReportsItIsNotRunning() {
        // A handoff's new stream fails to start transiently. Its stop is then refused because the
        // stream is not running, and a stream that never ran sends no didStop. That refusal is the
        // framework's own proof that no producer runs, so the rebuild flight still takes over
        // instead of the recording ending.
        let notRunning = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.attemptToStopStreamState.rawValue)
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopError: notRunning, didStopReceived: false))
        let retryable = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStartMicrophoneCapture.rawValue)
        XCTAssertEqual(MeetingCaptureOwnershipGate.routeReplacementFailure(
            mayRebuild: MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
                retryable, retiredStreamStopped: true,
                candidateRetired: MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(
                    stopError: notRunning, didStopReceived: false)),
            stopping: false, rebuilding: false), .claimRebuild)
        // Any other stop failure leaves a producer that may still run: no rebuild beside it.
        for stopError in [
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStopAudioCapture.rawValue),
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.internalError.rawValue),
            NSError(domain: NSCocoaErrorDomain, code: SCStreamError.Code.attemptToStopStreamState.rawValue),
        ] {
            XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopError: stopError, didStopReceived: false))
            XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.mayReplaceRetiredCandidate(stopError: stopError, didStopReceived: true),
                          "Its didStop still retires it")
        }
    }

    func testRebuildAfterAFailedHandoffReplacesTheCandidateEraWithTheCommittedInput() throws {
        // The handoff wrote the headset era at its splice, then the headset dropped out and the
        // rebuild committed the built-in microphone. No PCM followed the candidate era, so the
        // committed input replaces its identity at the same edge instead of inheriting it.
        var track = MeetingAudioTrack(
            id: UUID(), kind: .microphone, sourceIdentifier: "built-in", sourceDisplayName: "Built-in",
            format: nil,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting, chunks: []
        )
        track.captureEras = [
            MeetingCaptureEra(method: .screenCaptureKit, deviceUID: "built-in", deviceName: "Built-in",
                              roleAtElection: .unknown, echoProtection: .unprotected, startSeconds: 0),
            MeetingCaptureEra(method: .screenCaptureKit, deviceUID: "headset", deviceName: "Headset",
                              roleAtElection: .unknown, echoProtection: .unprotected, startSeconds: 12),
        ]
        let builtIn = MeetingMicrophoneIdentity(
            captureDeviceID: "built-in", coreAudioUID: "built-in", displayName: "Built-in", role: .shared
        )
        MeetingScreenCaptureRecoveryPolicy.applyRecoveredMicrophoneEra(to: &track, microphone: builtIn, startSeconds: nil)
        let eras = try XCTUnwrap(track.captureEras)
        XCTAssertEqual(eras.map(\.deviceUID), ["built-in", "built-in"])
        XCTAssertEqual(eras.last?.startSeconds, 12, "Audio after the failed handoff belongs to the committed input")
    }

    func testRecoveredMicrophoneKeepsTheSpeechThatTheMuteGateReleasedAfterTheSplice() throws {
        // The old stream stopped at 12 s. The gate still held its last second and stored it from 12.02 s on.
        let headset = MeetingMicrophoneIdentity(
            captureDeviceID: "headset", coreAudioUID: "headset", displayName: "Headset", role: .shared
        )
        func recovered(_ last: MeetingMicrophoneEchoProtection, lastStart: Double, splice: Double?) throws -> [MeetingCaptureEra] {
            var track = MeetingAudioTrack(
                id: UUID(), kind: .microphone, sourceIdentifier: "built-in", sourceDisplayName: "Built-in",
                format: nil,
                timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
                health: .waiting, chunks: []
            )
            track.captureEras = [(0, MeetingMicrophoneEchoProtection.softwareEchoCancelled), (lastStart, last)].map {
                MeetingCaptureEra(method: .screenCaptureKit, deviceUID: "built-in", deviceName: "Built-in",
                                  roleAtElection: .unknown, echoProtection: $0.1, startSeconds: $0.0)
            }
            MeetingScreenCaptureRecoveryPolicy.applyRecoveredMicrophoneEra(to: &track, microphone: headset, startSeconds: splice)
            return try XCTUnwrap(track.captureEras)
        }
        for splice in [12, nil] as [Double?] {
            let eras = try recovered(.unfiltered, lastStart: 12.02, splice: splice)
            XCTAssertEqual(eras.map(\.startSeconds), [0, 12.02], "Eras stay in the order of time")
            XCTAssertEqual(eras.map(\.echoProtection), [.softwareEchoCancelled, .unfiltered])
            XCTAssertEqual(eras.last?.deviceUID, "headset")
        }
        // Without such speech the new input starts at the splice and proves its protection first.
        let eras = try recovered(.unfiltered, lastStart: 5, splice: 12)
        XCTAssertEqual(eras.map(\.startSeconds), [0, 5, 12])
        XCTAssertEqual(eras.last?.echoProtection, .unprotected)
    }
}
