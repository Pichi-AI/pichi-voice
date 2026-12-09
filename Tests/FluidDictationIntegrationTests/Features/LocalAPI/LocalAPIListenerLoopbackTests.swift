@testable import FluidVoice_Debug
import Foundation
import Network
import XCTest

/// The Local API listener binds only the loopback interface and still serves local clients.
final class LocalAPIListenerLoopbackTests: XCTestCase {
    func testListenerParametersRequireLoopbackInterface() {
        XCTAssertEqual(LocalAPIServer.listenerParameters().requiredInterfaceType, .loopback)
    }

    /// Ties the production start path to the loopback parameters, so a merge that builds the
    /// listener from plain TCP parameters again fails here.
    @MainActor
    func testStartedServerListensOnLoopbackOnly() async throws {
        let server = LocalAPIServer(router: LocalAPIRouter())
        server.start(configuration: .init(enabled: true, port: 0))
        let parameters = try XCTUnwrap(server.listenerParametersForTesting, "The enabled server did not create a listener")
        XCTAssertEqual(parameters.requiredInterfaceType, .loopback)
        await server.stop().value
        XCTAssertNil(server.listenerParametersForTesting)
    }

    func testLoopbackClientsStillConnectToARestrictedListener() throws {
        let queue = DispatchQueue(label: "local-api-loopback-test")
        let listener = try NWListener(using: LocalAPIServer.listenerParameters(), on: .any)
        defer { listener.cancel() }
        let ready = expectation(description: "listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let accepted = AcceptedCount()
        let connected = expectation(description: "loopback connections accepted")
        connected.expectedFulfillmentCount = 2
        listener.newConnectionHandler = { connection in
            accepted.increment()
            connection.cancel()
            connected.fulfill()
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 10)
        let port = try XCTUnwrap(listener.port)

        var clients: [NWConnection] = []
        for host in ["127.0.0.1", "::1"] {
            let client = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            client.start(queue: queue)
            clients.append(client)
        }
        defer { clients.forEach { $0.cancel() } }
        wait(for: [connected], timeout: 10)
        XCTAssertEqual(accepted.value, 2)
    }

    private final class AcceptedCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { self.lock.withLock { self.count } }
        func increment() { self.lock.withLock { self.count += 1 } }
    }
}
