@testable import FluidVoice_Debug
import Foundation
import Network
import XCTest

/// URLSession retains its delegate until the session is invalidated. The account client
/// must not be that delegate, or every discarded composition keeps its client and session.
final class AccountHTTPClientLifetimeTests: XCTestCase {
    private static let configuration = AccountConfiguration(
        issuer: URL(string: "https://identity.example/realms/pichi")!,
        apiBaseURL: URL(string: "https://api.example")!, clientID: "synthetic-native",
        apiAudience: "synthetic-api", bundleIdentifier: "ai.synthetic.voice")

    func testDiscardedClientIsReleasedWithoutShutdown() {
        for attempt in 0..<8 {
            weak var released: AccountHTTPClient?
            autoreleasepool {
                let client = AccountHTTPClient()
                released = client
            }
            XCTAssertNil(released, "An unused account client must not stay alive through its own session, attempt \(attempt)")
        }
    }

    func testRepeatedShutdownIsSafeAndReleasesTheClient() async {
        var client: AccountHTTPClient? = AccountHTTPClient()
        weak let released = client
        await client?.shutdown()
        await client?.shutdown()
        client = nil
        XCTAssertNil(released, "A shut down account client is released with its owner")
    }

    func testTransportOwnsItsClientOnlyForItsLifetime() {
        var client: AccountHTTPClient? = AccountHTTPClient()
        weak let releasedClient = client
        var transport: AccountHTTPTransport? = AccountHTTPTransport(configuration: Self.configuration, http: client!)
        weak let releasedTransport = transport
        client = nil
        XCTAssertNotNil(releasedClient, "The transport owns its client while the transport is alive")
        transport = nil
        XCTAssertNil(releasedTransport)
        XCTAssertNil(releasedClient, "A discarded account transport must not leave its client retained")
    }

    func testSeparateRedirectPolicyStillRefusesRedirects() async throws {
        let server = try RedirectingServer()
        defer { server.stop() }
        let client = AccountHTTPClient()
        do {
            _ = try await client.request(URLRequest(url: server.url(path: "/start")))
            XCTFail("An account request must not follow a redirect")
        } catch {
            XCTAssertEqual(error as? AccountError, .networkUnavailable)
        }
        await client.shutdown()
        XCTAssertEqual(server.requestedPaths, ["/start"], "The redirect target must never be requested")
    }
}

/// A loopback HTTP server that redirects "/start" to "/target" and records requested paths.
private final class RedirectingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "AccountHTTPClientLifetimeTests.server")
    private let lock = NSLock()
    private var paths: [String] = []
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    var requestedPaths: [String] { self.lock.withLock { self.paths } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: parameters)
        self.listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let ready = DispatchSemaphore(value: 0)
        self.listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        self.listener.start(queue: self.queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = self.listener.port?.rawValue else {
            throw URLError(.cannotConnectToHost)
        }
        self.port = port
    }

    func url(path: String) -> URL { URL(string: "http://127.0.0.1:\(self.port)\(path)")! }

    func stop() {
        self.listener.cancel()
        self.lock.withLock { self.connections }.forEach { $0.cancel() }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                let requestLine = String(bytes: buffer.prefix { $0 != 0x0D }, encoding: .utf8) ?? ""
                let path = requestLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                self.lock.withLock { self.paths.append(path) }
                self.respond(to: path, on: connection)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func respond(to path: String, on connection: NWConnection) {
        let response = path == "/start"
            ? "HTTP/1.1 302 Found\r\nLocation: \(self.url(path: "/target").absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            : "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
