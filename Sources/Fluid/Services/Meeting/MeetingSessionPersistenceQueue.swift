import Foundation

/// Serializes background saves while retaining only the latest pending snapshot per session.
/// Separate session slots preserve recovery updates when a new recording starts before a save
/// finishes. Intermediate snapshots are superseded, but their events remain in the latest one.
@MainActor
final class MeetingSessionPersistenceQueue {
    private let store: any MeetingSessionStoring
    private let failureLogger: @MainActor (String) -> Void
    private let failureReporter: @MainActor (MeetingFailureOperation, Error) -> Void
    private var pending: [MeetingSessionID: MeetingSession] = [:]
    private var order: [MeetingSessionID] = []
    private var completions: [MeetingSessionID: [(Result<Void, Error>) -> Void]] = [:]
    private var task: Task<Void, Never>?
    private let liveTextPause: @Sendable () async -> Void
    private var liveTextPauseTask: Task<Void, Never>?
    private var heldLiveText: MeetingSession?

    init(
        store: any MeetingSessionStoring,
        liveTextPause: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(5)) },
        failureLogger: @escaping @MainActor (String) -> Void = { DebugLogger.shared.warning($0, source: "MeetingSessionPersistence") },
        failureReporter: @escaping @MainActor (MeetingFailureOperation, Error) -> Void = { _, _ in }
    ) {
        self.store = store
        self.liveTextPause = liveTextPause
        self.failureLogger = failureLogger
        self.failureReporter = failureReporter
    }

    func enqueue(_ session: MeetingSession) {
        self.enqueue(session, completion: nil)
    }

    /// A save rewrites the whole meeting, so words recognized during a recording share one write
    /// per pause. Every other update, title edit and flush writes the newest words at once.
    func enqueueLiveText(_ session: MeetingSession) {
        guard self.liveTextPauseTask == nil else {
            self.heldLiveText = session
            return
        }
        self.enqueue(session)
        self.liveTextPauseTask = Task { [weak self, liveTextPause] in
            await liveTextPause()
            guard !Task.isCancelled, let self else { return }
            self.liveTextPauseTask = nil
            if let held = self.heldLiveText { self.enqueueLiveText(held) }
        }
    }

    /// Title edits await the same serialized writer as capture updates, without holding capture.
    func save(_ session: MeetingSession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.enqueue(session) { continuation.resume(with: $0) }
        }
    }

    private func enqueue(_ session: MeetingSession, completion: ((Result<Void, Error>) -> Void)?) {
        // The coordinator derives every update from its latest session, held words included.
        if self.heldLiveText?.id == session.id { self.heldLiveText = nil }
        if let completion { self.completions[session.id, default: []].append(completion) }
        if self.pending[session.id] == nil {
            self.order.append(session.id)
        }
        self.pending[session.id] = session
        guard self.task == nil else { return }
        self.task = Task {
            while !self.order.isEmpty {
                let id = self.order.removeFirst()
                guard let snapshot = self.pending.removeValue(forKey: id) else { continue }
                let completions = self.completions.removeValue(forKey: id) ?? []
                let result: Result<Void, Error>
                do {
                    try await self.store.save(snapshot)
                    result = .success(())
                } catch {
                    result = .failure(error)
                    if completions.isEmpty {
                        self.failureLogger("Meeting save outcome=failed context=queued session=\(id) errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))")
                        self.failureReporter(.save, error)
                    }
                }
                // A failed save must still release waiters and let newer snapshots be written.
                for completion in completions {
                    completion(result)
                }
            }
            self.task = nil
        }
    }

    /// Includes updates enqueued during a save and any replacement worker started before this
    /// waiter resumes. Callers can then persist terminal state without an older queued overwrite.
    func flush() async {
        self.liveTextPauseTask?.cancel()
        self.liveTextPauseTask = nil
        if let held = self.heldLiveText { self.enqueue(held) }
        while let task = self.task {
            await task.value
        }
    }
}

/// Lossless admission for protected checkpoints, with one owned delivery worker.
/// Its bound applies to finished text batches, independently of the PCM window budget.
final nonisolated class MeetingProtectedPCMDelivery: Sendable {
    enum Event: Sendable {
        case checkpoint(MeetingPCMTranscriptBatch)
        case preview(MeetingAudioTrackKind, MeetingLivePartial?)
    }

    enum Failure: Error, Equatable { case saturated }

    private let buffer: Buffer
    private let worker: Task<Void, Never>

    init(capacity: Int = 256,
         consume: @escaping @MainActor @Sendable (Event) async throws -> Void,
         failed: @escaping @MainActor @Sendable (Error) -> Void) {
        let (wakeup, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let buffer = Buffer(capacity: max(1, capacity), signal: signal)
        self.buffer = buffer
        self.worker = Task.detached(priority: .userInitiated) {
            do {
                for await _ in wakeup {
                    while let event = buffer.take() { try await consume(event) }
                }
            } catch {
                buffer.close(discard: true)
                await failed(error)
            }
        }
    }

    func checkpoint(_ batch: MeetingPCMTranscriptBatch) throws {
        try self.buffer.offer(.checkpoint(batch))
    }

    func preview(_ kind: MeetingAudioTrackKind, _ partial: MeetingLivePartial?) throws {
        try self.buffer.offer(.preview(kind, partial))
    }

    func finish() async {
        self.buffer.close()
        await self.worker.value
    }

    deinit { self.buffer.close() }

    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private let capacity: Int
        private let signal: AsyncStream<Void>.Continuation
        private var events: [Event] = []
        private var closed = false

        init(capacity: Int, signal: AsyncStream<Void>.Continuation) {
            self.capacity = capacity
            self.signal = signal
        }

        func offer(_ event: Event) throws {
            try self.lock.withLock {
                guard !self.closed else { throw CancellationError() }
                switch event {
                case .checkpoint:
                    guard self.events.count < self.capacity else {
                        self.closed = true
                        self.signal.finish()
                        throw Failure.saturated
                    }
                case .preview(let kind, var partial):
                    // A preview cannot replace an update across a canonical checkpoint.
                    for index in self.events.indices.reversed() {
                        guard case let .preview(previous, replaced) = self.events[index] else { break }
                        if previous == kind {
                            // The newest words win, but the end of the recording is said only once.
                            if let replaced, replaced.endsRecording {
                                partial = partial ?? .init(id: replaced.id, text: "", start: 0)
                                partial?.endsRecording = true
                            }
                            self.events[index] = .preview(kind, partial)
                            return
                        }
                    }
                    guard self.events.count < self.capacity / 2 else { return }
                }
                self.events.append(event)
                self.signal.yield()
            }
        }

        func take() -> Event? {
            self.lock.withLock { self.events.isEmpty ? nil : self.events.removeFirst() }
        }

        func close(discard: Bool = false) {
            self.lock.withLock {
                self.closed = true
                if discard { self.events.removeAll() }
                self.signal.finish()
            }
        }
    }
}
