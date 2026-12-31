import Foundation

/// The transcription that a program asked for through the Local API and that dictation may interrupt.
@MainActor
final class LocalAPITranscriptionRequests {
    private var running: (id: UUID, cancel: () -> Void, join: () async -> Void)?
    private var interrupted: Set<UUID> = []

    var isRunning: Bool { self.running != nil }

    /// Stops the running request and returns once its inference has let the speech model go.
    func yield(while isNeeded: () -> Bool) async {
        while isNeeded(), let request = self.running {
            self.interrupted.insert(request.id)
            request.cancel()
            await request.join()
        }
    }

    /// Nil: dictation interrupted the attempt, which has to start again.
    fileprivate func attempt<T>(_ body: @escaping @MainActor () async throws -> T) async throws -> T? {
        let id = UUID()
        let task = Task { @MainActor in
            defer { if self.running?.id == id { self.running = nil } }
            return try await body()
        }
        // A second request is refused by the first one's lease and must not hide it from dictation.
        if self.running == nil { self.running = (id, { task.cancel() }, { _ = await task.result }) }
        defer { self.interrupted.remove(id) }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            guard self.interrupted.contains(id), !Task.isCancelled else { throw error }
            return nil
        }
    }
}

extension ASRService {
    /// The engines look for a cancellation between short pieces of sound, so the microphone opens almost at once.
    /// A model that is still loading cannot be interrupted like that; dictation is refused as before.
    var yieldsToDictation: Bool {
        self.activeExclusiveActivity == .localAPI && self.isAsrReady && self.apiRequests.isRunning
    }

    /// The person at the microphone goes first. The caller of the API only waits longer: its file is read again
    /// from the beginning when the dictation has ended.
    func yieldingToDictation<T>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        var interrupted = false
        while true {
            do {
                if let result = try await self.apiRequests.attempt(body) { return result }
                interrupted = true
            } catch ASRActivityError.activityInProgress where interrupted {
                // Another request took the pause between two dictations.
            }
            repeat {
                try await Task.sleep(for: .milliseconds(200))
            } while self.isRunningOrStarting || self.activeExclusiveActivity != nil
        }
    }
}
