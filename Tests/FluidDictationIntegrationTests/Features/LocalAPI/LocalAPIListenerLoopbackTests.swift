import Darwin
@testable import FluidVoice_Debug
import Foundation
import os
import XCTest

/// The Local API binds only the loopback addresses, so the port is neither reachable nor visible
/// from the network. FluidVoice's server takes 127.0.0.1 and ::1 from a literal list inside its run
/// loop, so this pins the binding by behaviour: both loopback addresses accept, the same port on
/// every other address of this Mac does not, and the joined stop closes the port.
@MainActor
final class LocalAPIListenerLoopbackTests: XCTestCase {
    func testStartedServerAcceptsConnectionsOnLoopbackOnly() async throws {
        let external = Self.nonLoopbackEndpoints()
        try XCTSkipIf(external.isEmpty, "This Mac has no non-loopback address to probe")
        let loopback = Self.loopbackEndpoints()
        let port = try Self.availableLoopbackPort()
        let server = LocalAPIServer()
        self.addTeardownBlock { @MainActor in await server.stop().value }
        server.start(configuration: .init(enabled: true, port: port))

        for endpoint in loopback {
            try await Self.waitUntilAccepting(endpoint, port: port)
        }
        for (endpoint, accepted) in zip(external, Self.acceptsSideBySide(external, port: port)) {
            XCTAssertFalse(accepted, "The Local API accepted a connection on \(endpoint.name)")
        }

        await server.stop().value
        for endpoint in loopback {
            XCTAssertFalse(Self.accepts(endpoint, port: port), "\(endpoint.name) still accepts after the joined stop")
        }
    }

    private nonisolated struct Endpoint: Sendable {
        let name: String
        let address: sockaddr_storage
    }

    private struct NeverAccepted: Error {
        let name: String
    }

    private static func waitUntilAccepting(_ endpoint: Endpoint, port: UInt16) async throws {
        for _ in 0..<100 {
            if self.accepts(endpoint, port: port) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NeverAccepted(name: endpoint.name)
    }

    private static func loopbackEndpoints() -> [Endpoint] {
        var ipv4 = sockaddr_in()
        ipv4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        ipv4.sin_family = sa_family_t(AF_INET)
        ipv4.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        var ipv6 = sockaddr_in6()
        ipv6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        ipv6.sin6_family = sa_family_t(AF_INET6)
        ipv6.sin6_addr = in6addr_loopback
        return [Self.endpoint(copying: &ipv4, name: "127.0.0.1"), Self.endpoint(copying: &ipv6, name: "[::1]")]
    }

    /// IPv4 and routable IPv6 addresses of interfaces that are up. Link-local IPv6 needs an
    /// interface scope to connect, and a wildcard binding is already caught through the others.
    private static func nonLoopbackEndpoints() -> [Endpoint] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var endpoints: [Endpoint] = []
        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = interface.pointee.ifa_flags
            guard let address = interface.pointee.ifa_addr,
                  flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let family = Int32(address.pointee.sa_family)
            if family == AF_INET6 {
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
                }
                if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { continue }
            } else if family != AF_INET {
                continue
            }
            var storage = sockaddr_storage()
            memcpy(&storage, address, Int(address.pointee.sa_len))
            endpoints.append(Endpoint(name: Self.numericHost(address), address: storage))
        }
        return endpoints
    }

    /// An address that drops packets costs the whole connect deadline, and a Mac has many addresses, so
    /// they are probed side by side. An address that was somehow not probed counts as accepting.
    private nonisolated static func acceptsSideBySide(_ endpoints: [Endpoint], port: UInt16) -> [Bool] {
        let answers = OSAllocatedUnfairLock(initialState: [Bool](repeating: true, count: endpoints.count))
        DispatchQueue.concurrentPerform(iterations: endpoints.count) { index in
            let accepted = Self.accepts(endpoints[index], port: port)
            answers.withLock { $0[index] = accepted }
        }
        return answers.withLock { $0 }
    }

    /// A non-blocking connect with a short deadline, so an address that drops packets cannot hang the test.
    private nonisolated static func accepts(_ endpoint: Endpoint, port: UInt16) -> Bool {
        var address = endpoint.address
        let family = Int32(address.ss_family)
        withUnsafeMutablePointer(to: &address) { pointer in
            if family == AF_INET6 {
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = port.bigEndian }
            } else {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = port.bigEndian }
            }
        }
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
        let length = socklen_t(address.ss_len)
        let started = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, length) }
        }
        if started == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&request, 1, 1000) == 1 else { return false }
        var failure: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &size) == 0 else { return false }
        return failure == 0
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

    private static func endpoint<Address>(copying address: inout Address, name: String) -> Endpoint {
        var storage = sockaddr_storage()
        withUnsafeBytes(of: &address) { source in
            withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: source) }
        }
        return Endpoint(name: name, address: storage)
    }

    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        else { return "an address of this Mac" }
        return host.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } } ?? "an address of this Mac"
    }
}
