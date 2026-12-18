import Foundation
import Speech

// MARK: - Legacy recognition ownership

/// The system does not retain a recognition delegate. Keep it, the input request and
/// the task alive until a finish or cancellation callback, including startup races.
final nonisolated class AppleSpeechRecognitionOperation: NSObject, SFSpeechRecognitionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var cancelled = false
    private var terminal = false
    private var handleInstalled = false
    private var joined = false
    private var text = ""
    private var continuation: CheckedContinuation<Result<ASRTranscriptionResult, Error>, Never>?
    private var joinWaiters: [CheckedContinuation<Void, Never>] = []

    init(request: SFSpeechAudioBufferRecognitionRequest) {
        self.request = request
    }

    func recognize(using recognizer: SFSpeechRecognizer) async -> Result<ASRTranscriptionResult, Error> {
        await withCheckedContinuation { continuation in
            self.lock.withLock { self.continuation = continuation }
            // Always install the handle, even if cancellation raced the synchronous SDK call.
            // swiftlint:disable:next force_unwrapping
            let request = self.lock.withLock { self.request! }
            let task = recognizer.recognitionTask(with: request, delegate: self)
            let cancelled = self.lock.withLock {
                self.task = task
                self.handleInstalled = true
                return self.cancelled
            }
            if cancelled { task.cancel() }
            self.deliverTerminalIfReady()
        }
    }

    func checkCancellation() throws {
        if self.lock.withLock({ self.cancelled }) { throw CancellationError() }
    }

    func cancel() {
        let resources = self.lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            self.cancelled = true
            return (self.request, self.task)
        }
        resources.0?.endAudio()
        resources.1?.cancel()
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishRecognition result: SFSpeechRecognitionResult) {
        self.lock.withLock {
            guard !self.cancelled, !self.terminal else { return }
            self.text = result.bestTranscription.formattedString
        }
    }

    func speechRecognitionTask(_ task: SFSpeechRecognitionTask, didFinishSuccessfully successfully: Bool) {
        self.lock.withLock { self.terminal = true }
        self.deliverTerminalIfReady()
    }

    func speechRecognitionTaskWasCancelled(_ task: SFSpeechRecognitionTask) {
        self.lock.withLock {
            self.cancelled = true
            self.terminal = true
        }
        self.deliverTerminalIfReady()
    }

    private func deliverTerminalIfReady() {
        let delivery = self.lock.withLock { () -> (CheckedContinuation<Result<ASRTranscriptionResult, Error>, Never>, Result<ASRTranscriptionResult, Error>)? in
            guard self.terminal, self.handleInstalled, let continuation = self.continuation else { return nil }
            self.continuation = nil
            let result: Result<ASRTranscriptionResult, Error> = self.cancelled
                ? .failure(CancellationError())
                : .success(ASRTranscriptionResult(text: self.text, confidence: self.text.isEmpty ? 0 : 1))
            self.request = nil
            self.task = nil
            return (continuation, result)
        }
        if let delivery { delivery.0.resume(returning: delivery.1) }
    }

    /// Separate terminal system completion from return of the provider's Swift work.
    func finishJoining() {
        let waiters = self.lock.withLock {
            self.joined = true
            let waiters = self.joinWaiters
            self.joinWaiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilFinished() async {
        await withCheckedContinuation { continuation in
            let ready = self.lock.withLock {
                guard !self.joined else { return true }
                self.joinWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}
