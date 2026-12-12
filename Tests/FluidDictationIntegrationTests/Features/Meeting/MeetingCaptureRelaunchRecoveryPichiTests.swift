@testable import FluidVoice_Debug
import XCTest

/// Pichi keeps recovering a selected app after it relaunches. Several running copies stay
/// ambiguous until one remains, and an app that is gone for now is retried without a limit.
@MainActor
final class MeetingCaptureRelaunchRecoveryPichiTests: XCTestCase {
    func testAnAmbiguousRelaunchIsRetryable() {
        let ambiguous = MeetingCaptureError.applicationAmbiguous("Zoom")
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.shouldRetry(ambiguous))
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
            ambiguous, retiredStreamStopped: true, candidateRetired: true))
        XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
            ambiguous, retiredStreamStopped: false, candidateRetired: true),
                       "A producer that may still run is never replaced")
        XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.routeReplacementMayRebuild(
            ambiguous, retiredStreamStopped: true, candidateRetired: false),
                       "A replacement candidate that was not retired is never replaced")
    }

    func testAGoneAppIsStillRetriedAndAPermissionFailureIsNot() {
        XCTAssertTrue(MeetingScreenCaptureRecoveryPolicy.shouldRetry(MeetingCaptureError.applicationUnavailable("Zoom")))
        XCTAssertFalse(MeetingScreenCaptureRecoveryPolicy.shouldRetry(MeetingCaptureError.screenCapturePermissionDenied("denied")))
    }

    func testTheAmbiguityMessageNamesTheApp() throws {
        let message = try XCTUnwrap(MeetingCaptureError.applicationAmbiguous("Zoom").errorDescription)
        XCTAssertTrue(message.contains("Zoom"), message)
    }
}
