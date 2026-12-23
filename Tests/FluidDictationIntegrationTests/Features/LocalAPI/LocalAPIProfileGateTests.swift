@testable import FluidVoice_Debug
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOEmbedded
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
            let response = try await router.route(LocalAPI.Request(method: method, path: path, query: [:], headers: [:], body: Data()))
            XCTAssertEqual(response.status, 503, path)
            XCTAssertEqual(response.headers["Retry-After"], "1", path)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any], path)
            XCTAssertEqual(body["error"] as? String, "The local API is unavailable while the profile changes. Retry shortly.", path)
        }

        PrivateProfileStorage.select(previous)
        let health = try await router.route(LocalAPI.Request(method: "GET", path: "/v1/health", query: [:], headers: [:], body: Data()))
        XCTAssertEqual(health.status, 200, "Health answers again once the profile change ends")
        XCTAssertNil(health.headers["Retry-After"])
    }
}

/// A copy of FluidVoice's private helper in MeetingAPIControllerTests.swift: one request through
/// the router's Hummingbird responder, without a socket.
private extension LocalAPIRouter {
    func route(_ request: LocalAPI.Request) async throws -> LocalAPI.Response {
        var target = URLComponents()
        target.path = request.path
        if !request.query.isEmpty {
            target.queryItems = request.query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        let head = HTTPRequest(
            method: try XCTUnwrap(HTTPRequest.Method(request.method)),
            scheme: "http",
            authority: "127.0.0.1:\(LocalAPI.defaultPort)",
            path: target.string
        )
        let input = Request(head: head, body: .init(buffer: ByteBuffer(bytes: request.body)))
        let channel = NIOAsyncTestingChannel()
        let context = BasicRequestContext(source: .init(channel: channel, logger: Logger(label: "LocalAPIRouterTests")))
        let response = try await self.respond(to: input, context: context)
        var body = Data()
        try await response.body.write(TestResponseWriter { body.append(contentsOf: $0.readableBytesView) })
        return LocalAPI.Response(
            status: response.status.code,
            headers: Dictionary(uniqueKeysWithValues: response.headers.map { ($0.name.rawName, $0.value) }),
            body: body
        )
    }
}

private struct TestResponseWriter: ResponseBodyWriter {
    let append: (ByteBuffer) -> Void

    func write(_ buffer: ByteBuffer) async throws {
        self.append(buffer)
    }

    func finish(_ trailingHeaders: HTTPFields?) async throws {}
}
