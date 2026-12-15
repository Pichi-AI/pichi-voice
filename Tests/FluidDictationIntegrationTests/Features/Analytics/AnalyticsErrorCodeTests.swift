@testable import FluidVoice_Debug
import Foundation
import XCTest

final class AnalyticsErrorCodeTests: XCTestCase {
    private enum UnreviewedError: Error {
        case rejected(String)
    }

    func testAppSwiftErrorsSendTypeAndCaseWithoutPayload() {
        XCTAssertEqual(
            AnalyticsErrorCode(MeetingCaptureError.applicationUnavailable("Alice's private call")),
            AnalyticsErrorCode(domain: "MeetingCaptureError", code: "applicationUnavailable")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(MeetingCaptureError.microphoneUnavailable),
            AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        )
    }

    func testApprovedDomainsKeepTheirNameAndNumber() {
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)),
            AnalyticsErrorCode(domain: NSURLErrorDomain, code: "-1009")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: "LLMClient", code: 3)),
            AnalyticsErrorCode(domain: "LLMClient", code: "3")
        )
    }

    func testUnreviewedDomainsAreReplacedButKeepTheCode() {
        XCTAssertEqual(
            AnalyticsErrorCode(NSError(domain: "com.example.Alice Smith's project", code: 7)),
            AnalyticsErrorCode(domain: "other", code: "7")
        )
        XCTAssertEqual(
            AnalyticsErrorCode(UnreviewedError.rejected("Alice's weekly sync")),
            AnalyticsErrorCode(domain: "other", code: "rejected")
        )
    }

    func testMeetingOperationsMapToTheirAreas() {
        let operations: [MeetingFailureOperation] = [
            .start, .startConfiguration, .stop, .retry, .processing, .save, .unexpectedStop, .microphoneToggle,
        ]
        XCTAssertEqual(operations.map { AnalyticsErrorArea($0).rawValue }, operations.map { "meeting_\($0.rawValue)" })
    }

    func testCancellationIsNotAnError() {
        XCTAssertNil(AnalyticsErrorCode(CancellationError()))
    }
}
