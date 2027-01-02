import Darwin
import Foundation
import NIOCore
import NIOPosix

/// Feeds `fluidvoice meet live` over a Unix socket only this user can open. Independent of the local
/// API, so the command works with that server off. Live text stays in memory and is never written to disk.
@MainActor
final class MeetingLiveSocketServer {
    static let shared = MeetingLiveSocketServer()

    private var task: Task<Void, Never>?

    func start(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        socketPath: String? = nil,
        onListening: @escaping @Sendable () -> Void = {}
    ) {
        guard self.task == nil else { return }
        guard let bundleIdentifier else { return }
        let path = socketPath ?? FluidServeLive.socketURL(bundleIdentifier: bundleIdentifier).path
        // Checked for the whole stream, so turning sharing off also stops a stream already running.
        let stream = MeetingLiveEventStream(
            provider: MeetingCoordinatorLiveTranscriptProvider(),
            isAllowed: {
                PrivateProfileStorage.current.isGuest && PrivateProfileStorage.acceptsNewWork
                    && FluidServeMeetings.isAccessEnabled(bundleIdentifier: bundleIdentifier) == true
            }
        )
        self.task = Task {
            do {
                try await Self.run(path: path, stream: stream, onListening: onListening)
            } catch is CancellationError {
            } catch {
                DebugLogger.shared.error("Live transcript socket failed: \(error)", source: "MeetingLiveSocketServer")
            }
        }
    }

    /// The socket file stays behind: a newer instance may already own that path, and the command
    /// treats a socket nobody answers as "not running".
    @discardableResult
    func stop() -> Task<Void, Never>? {
        let running = self.task
        running?.cancel()
        self.task = nil
        return running
    }

    nonisolated static func run(
        path: String,
        stream: MeetingLiveEventStream,
        onListening: @Sendable () -> Void = {}
    ) async throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(self.bindPrivateSocket(at: path)) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        try await server.executeThenClose { clients in
            onListening()
            try await withThrowingDiscardingTaskGroup { group in
                for try await client in clients {
                    // One client going away must not stop the others.
                    group.addTask { try? await self.serve(client, stream: stream) }
                }
            }
        }
    }

    /// Does not listen yet, so nobody can connect until the file is private.
    nonisolated static func bindPrivateSocket(at path: String) throws -> Int32 {
        let files = FileManager.default
        let existing = try? files.attributesOfItem(atPath: path)
        if let existing {
            guard existing[.type] as? FileAttributeType == .typeSocket,
                  (existing[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid()
            else { throw POSIXError(.EADDRINUSE) }
            switch FluidServeLive.openSocket(at: path, Darwin.connect) {
            case let .success(active):
                close(active)
                throw POSIXError(.EADDRINUSE)
            case let .failure(error):
                guard error.code == .ECONNREFUSED else { throw error }
                // Only remove a stale socket. Never recursively remove a directory at this path.
                guard Darwin.unlink(path) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        let descriptor = try FluidServeLive.openSocket(at: path, Darwin.bind).get()
        do {
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            close(descriptor)
            throw error
        }
        return descriptor
    }

    private nonisolated static func serve(
        _ client: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        stream: MeetingLiveEventStream
    ) async throws {
        try await client.executeThenClose { inbound, outbound in
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Clients send nothing; this ends when the client disconnects.
                group.addTask { for try await _ in inbound {} }
                group.addTask {
                    let outcome = try await stream.run { events in
                        guard !events.isEmpty else { return }
                        var buffer = ByteBuffer()
                        for event in events {
                            try buffer.writeBytes(LocalAPI.encoder.encode(event))
                            buffer.writeString("\n")
                        }
                        try await outbound.write(buffer)
                    }
                    let refusal: FluidServeLive.Refusal? = switch outcome {
                    case .ended: nil
                    case .noMeeting: .noMeeting
                    case .notAllowed: .notShared
                    }
                    if let refusal { try await outbound.write(ByteBuffer(string: refusal.line + "\n")) }
                }
                defer { group.cancelAll() }
                try await group.next()
            }
        }
    }
}
