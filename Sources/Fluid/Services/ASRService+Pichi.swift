import Foundation

/// The transcription that a program asked for through the Local API and that dictation may interrupt.
@MainActor
final class LocalAPITranscriptionRequests {
    private var running: [UUID: (cancel: () -> Void, join: () async -> Void)] = [:]
    private var interrupted: Set<UUID> = []

    var isRunning: Bool { !self.running.isEmpty }

    /// Stops the running request and returns once its inference has let the speech model go.
    func yield(while isNeeded: () -> Bool) async {
        while isNeeded(), !self.running.isEmpty {
            let requests = self.running
            self.interrupted.formUnion(requests.keys)
            for request in requests.values { request.cancel() }
            for request in requests.values { await request.join() }
        }
    }

    /// Nil: dictation interrupted the attempt, which has to start again.
    func attempt<T>(_ body: @escaping @MainActor () async throws -> T) async throws -> T? {
        let id = UUID()
        let task = Task { @MainActor in
            defer { self.running[id] = nil }
            return try await body()
        }
        self.running[id] = ({ task.cancel() }, { _ = await task.result })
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
    /// A model that is still loading, or an engine that takes a whole file at once, cannot be interrupted like that;
    /// dictation is refused as before.
    var yieldsToDictation: Bool {
        self.activeExclusiveActivity == .localAPI && self.isAsrReady && self.apiRequests.isRunning
            && self.engineStopsPromptly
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
