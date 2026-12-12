@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The private-profile gate covers every Local API route. While a profile change closes admission,
/// each route answers one neutral, retryable 503 instead of a meeting-specific error.
@MainActor
final class LocalAPIProfileGateTests: XCTestCase {
    func testClosedProfileAdmissionAnswersEveryRouteWithNeutralRetryableError() async throws {
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        let router = LocalAPIRouter()
        PrivateProfileStorage.closeAdmission()

        for (method, path) in [("GET", "/v1/health"), ("GET", "/v1/dictionary/custom-words"), ("POST", "/v1/transcribe"), ("GET", "/v1/meetings")] {
            let response = await router.route(LocalAPI.Request(method: method, path: path, query: [:], headers: [:], body: Data()))
            XCTAssertEqual(response.status, 503, path)
            XCTAssertEqual(response.headers["Retry-After"], "1", path)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any], path)
            XCTAssertEqual(body["error"] as? String, "The local API is unavailable while the profile changes. Retry shortly.", path)
        }

        PrivateProfileStorage.select(previous)
        let health = await router.route(LocalAPI.Request(method: "GET", path: "/v1/health", query: [:], headers: [:], body: Data()))
        XCTAssertEqual(health.status, 200, "Health answers again once the profile change ends")
        XCTAssertNil(health.headers["Retry-After"])
    }
}
