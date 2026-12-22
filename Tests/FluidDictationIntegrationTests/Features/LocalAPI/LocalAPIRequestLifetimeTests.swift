import AVFoundation
import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// What a profile change relies on when it awaits `LocalAPIServer.stop()` before it releases the
/// speech model: the stop returns only after a route that is already running has answered, and a
/// cancelled file request keeps the model's lease until its native inference returns, then starts
/// no further chunk. FluidVoice's server does not cancel a route when its client disconnects, so
/// nothing here covers that.
@MainActor
final class LocalAPIRequestLifetimeTests: XCTestCase {
    func testStopReturnsOnlyAfterARunningRouteHasAnswered() async throws {
        let port = try Self.availableLoopbackPort()
        let server = LocalAPIServer()
        self.addTeardownBlock { @MainActor in await server.stop().value }
        server.start(configuration: .init(enabled: true, port: port))
        try await Self.waitUntilAccepting(port: port)

        // Only the head arrives, so the route is admitted and keeps waiting for its body.
        let body = #"{"text":42}"#
        let client = try RawLoopbackConnection(port: port)
        try client.send(
            "POST /v1/postprocess HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
        )
        try await Task.sleep(for: .milliseconds(200))

        var stopped = false
        let drain = server.stop()
        let watcher = Task { @MainActor in
            await drain.value
            stopped = true
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(stopped, "stop() returned while a route was still running")

        // The body arrives inside the server's graceful window: the route answers, then the stop ends.
        try client.send(body)
        let response = try await Task.detached { try client.readToEnd() }.value
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 400 "), response)
        XCTAssertTrue(response.contains("Invalid JSON text payload."), response)
        XCTAssertTrue(response.lowercased().contains("\r\ncache-control: no-store\r\n"), response)
        try await Self.waitUntil { stopped }
        await watcher.value
    }

    func testLargeAnswerArrivesWholeWhenTheClientReadsSlowly() async throws {
        let settings = SettingsStore.shared
        let oldEntries = settings.customDictionaryEntries
        self.addTeardownBlock { @MainActor in settings.customDictionaryEntries = oldEntries }
        // Far more than a loopback connection buffers while nobody reads.
        let replacement = String(repeating: "a", count: 3_000_000)
        settings.customDictionaryEntries = [.init(triggers: ["synthetic"], replacement: replacement)]
        let port = try Self.availableLoopbackPort()
        let server = LocalAPIServer()
        self.addTeardownBlock { @MainActor in await server.stop().value }
        server.start(configuration: .init(enabled: true, port: port))
        try await Self.waitUntilAccepting(port: port)

        let client = try RawLoopbackConnection(port: port)
        try client.send("GET /v1/dictionary/replacements HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        try await Task.sleep(for: .milliseconds(500))
        let response = try await Task.detached { try client.readToEnd() }.value

        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 "), String(response.prefix(200)))
        let body = try XCTUnwrap(response.range(of: "\r\n\r\n")).upperBound
        let object = try JSONSerialization.jsonObject(with: Data(response[body...].utf8)) as? [String: Any]
        let items = try XCTUnwrap(object?["items"] as? [[String: Any]])
        XCTAssertEqual((items.first?["replacement"] as? String)?.count, replacement.count)
    }

    func testCancelledFileRequestKeepsTheModelLeaseUntilInferenceReturnsAndStartsNoFurtherChunk() async throws {
        let settings = SettingsStore.shared
        let oldModel = settings.selectedSpeechModel
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("APIFileCancellation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settings.selectedSpeechModel = .gigaam
        let file = directory.appendingPathComponent("synthetic.wav")
        let gate = InferenceGate()
        let provider = BlockingProvider(gate: gate)
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.modelProvidersForTesting[.gigaam] = provider
        asr.isAsrReady = true
        self.addTeardownBlock { @MainActor in
            gate.open()
            await asr.shutdownForTermination()
            settings.selectedSpeechModel = oldModel
            try? FileManager.default.removeItem(at: directory)
        }
        // Two chunks: twenty minutes, then a short tail.
        try Self.writeLongAudio(to: file)

        var returned = false
        let request = Task { @MainActor in
            defer { returned = true }
            _ = try await asr.transcribeFileForAPI(file)
        }
        try await Self.waitUntil { provider.entered }
        XCTAssertEqual(asr.activeExclusiveActivity, .localAPI)
        request.cancel()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(returned, "A cancelled request returns only after its native inference does")
        XCTAssertEqual(asr.activeExclusiveActivity, .localAPI, "The cancelled request still owns native inference")
        XCTAssertThrowsError(try asr.acquireExclusiveActivity(.dictation))

        gate.open()
        do {
            try await request.value
            XCTFail("A cancelled file request must not return a transcript")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(provider.callCount, 1, "A cancelled first chunk must not dispatch the remaining tail")
        XCTAssertTrue(provider.observedCancellation)
        XCTAssertNil(asr.activeExclusiveActivity)
    }

    private struct WaitTimedOut: Error {}

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw WaitTimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func waitUntilAccepting(port: UInt16) async throws {
        for _ in 0..<100 {
            if (try? RawLoopbackConnection(port: port)) != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw WaitTimedOut()
    }

    /// The kernel picks a free loopback port, released again before the server binds it.
    private static func availableLoopbackPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(descriptor, $0, length) == 0 else { return Int32(-1) }
                return getsockname(descriptor, $0, &length)
            }
        }
        guard status == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func writeLongAudio(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0.125, count: 16_000)
        var remaining = 20 * 60 * 16_000 + 4000
        while remaining > 0 {
            let count = min(16_000, remaining)
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            remaining -= count
        }
    }
}

@MainActor
private final class InferenceGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if self.isOpen { return }
        await withCheckedContinuation { self.waiters.append($0) }
    }

    func open() {
        self.isOpen = true
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

/// A synthetic provider whose inference ignores cancellation until the test opens its gate.
private final class BlockingProvider: TranscriptionProvider {
    let name = "Synthetic noncooperative API provider"
    let isAvailable = true
    let isReady = true
    let gate: InferenceGate
    var entered = false
    var observedCancellation = false
    var callCount = 0

    init(gate: InferenceGate) {
        self.gate = gate
    }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        self.callCount += 1
        self.entered = true
        await self.gate.wait()
        self.observedCancellation = Task.isCancelled
        return ASRTranscriptionResult(text: "late-result")
    }
}

/// A blocking IPv4 loopback client for one raw HTTP exchange. Reads run off the main actor,
/// because routes hop to the main actor before they answer.
private final class RawLoopbackConnection: @unchecked Sendable {
    private static let readSize = 4096
    private let descriptor: Int32

    init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else {
            close(descriptor)
            throw POSIXError(.ECONNREFUSED)
        }
        self.descriptor = descriptor
    }

    deinit { close(self.descriptor) }

    func send(_ text: String) throws {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(self.descriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { throw POSIXError(.EIO) }
            offset += written
        }
    }

    /// Everything the server sends until it closes the connection.
    func readToEnd() throws -> String {
        var received: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: Self.readSize)
        while true {
            let count = Darwin.read(self.descriptor, &chunk, Self.readSize)
            if count == 0 { break }
            guard count > 0 else { throw POSIXError(.ETIMEDOUT) }
            received.append(contentsOf: chunk[0..<count])
        }
        return String(bytes: received, encoding: .utf8) ?? ""
    }
}
