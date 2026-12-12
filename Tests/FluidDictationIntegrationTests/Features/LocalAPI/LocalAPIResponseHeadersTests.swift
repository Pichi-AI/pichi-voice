@testable import FluidVoice_Debug
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOEmbedded
import XCTest

/// Every answer of the private Local API stays out of HTTP caches and ends its connection:
/// successes, rejections before routing, route errors and the profile gate alike.
@MainActor
final class LocalAPIResponseHeadersTests: XCTestCase {
    func testEveryRouterAnswerIsNotCacheableAndClosesTheConnection() async throws {
        let sessionID = UUID()
        var snapshot = MeetingLiveTranscriptSnapshot.empty.settingAvailability(.available)
        snapshot.revision = 5
        let router = LocalAPIRouter(
            meetingStore: MeetingSessionStore(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            liveTranscript: FixedLiveReading(reading: MeetingLiveTranscriptReading(sessionID: sessionID, snapshot: snapshot))
        )

        try await self.assertPrivate(router.answer(.get, "/v1/health"), status: 200)
        try await self.assertPrivate(router.answer(.get, "/v1/meetings/live?since=5&session=\(sessionID.uuidString)"), status: 304)
        try await self.assertPrivate(
            router.answer(.post, "/v1/postprocess", headers: [.contentType: "application/json"], body: #"{"text":42}"#),
            status: 400
        )
        try await self.assertPrivate(router.answer(.get, "/v1/health", headers: [.origin: "https://example.com"]), status: 403)
        try await self.assertPrivate(router.answer(.get, "/v1/health", authority: "example.com:\(LocalAPI.defaultPort)"), status: 403)
        try await self.assertPrivate(router.answer(.get, "/v1/not-a-route"), status: 404)
        try await self.assertPrivate(router.answer(.post, "/v1/health"), status: 405)
        try await self.assertPrivate(
            router.answer(.post, "/v1/transcribe", headers: [.contentLength: "\(LocalAPI.maxRequestBytes + 1)"]),
            status: 413
        )

        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        PrivateProfileStorage.closeAdmission()
        try await self.assertPrivate(router.answer(.get, "/v1/health"), status: 503)
    }

    private func assertPrivate(_ answer: RouterAnswer, status: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(answer.status, status, String(bytes: answer.body, encoding: .utf8) ?? "", file: file, line: line)
        XCTAssertEqual(answer.headers[.cacheControl], "no-store", "status \(status)", file: file, line: line)
        XCTAssertEqual(answer.headers[.connection], "close", "status \(status)", file: file, line: line)
    }
}

private struct RouterAnswer {
    let status: Int
    let headers: HTTPFields
    let body: Data
}

private struct FixedLiveReading: MeetingLiveTranscriptProviding {
    let reading: MeetingLiveTranscriptReading

    func currentLiveTranscript() async -> MeetingLiveTranscriptReading {
        self.reading
    }
}

private extension LocalAPIRouter {
    /// One request through the router's Hummingbird responder, without a socket. Unlike the
    /// FluidVoice test helper it carries header fields and a chosen Host authority.
    func answer(
        _ method: HTTPRequest.Method,
        _ path: String,
        authority: String = "127.0.0.1:\(LocalAPI.defaultPort)",
        headers: HTTPFields = [:],
        body: String = ""
    ) async throws -> RouterAnswer {
        let head = HTTPRequest(method: method, scheme: "http", authority: authority, path: path, headerFields: headers)
        let input = Request(head: head, body: .init(buffer: ByteBuffer(string: body)))
        let context = BasicRequestContext(
            source: .init(channel: NIOAsyncTestingChannel(), logger: Logger(label: "LocalAPIResponseHeadersTests"))
        )
        let response = try await self.respond(to: input, context: context)
        var received = Data()
        try await response.body.write(BodyCollector { received.append(contentsOf: $0.readableBytesView) })
        return RouterAnswer(status: response.status.code, headers: response.headers, body: received)
    }
}

private struct BodyCollector: ResponseBodyWriter {
    let append: (ByteBuffer) -> Void

    func write(_ buffer: ByteBuffer) async throws {
        self.append(buffer)
    }

    func finish(_ trailingHeaders: HTTPFields?) async throws {}
}
