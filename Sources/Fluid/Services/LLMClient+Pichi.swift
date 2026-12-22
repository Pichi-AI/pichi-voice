import Foundation

/// Joins the owned session's invalidation notification. Callers separately join
/// their request tasks before cleanup: invalidateAndCancel can notify the delegate
/// immediately and does not guarantee URLProtocol.stopLoading has already run.
/// Each owned session needs its own completion rather than the redirect singleton
/// shared by unrelated transports.
final nonisolated class LLMClientSessionLifetime: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var invalidationRequested = false
    private var invalidated = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var hasInvalidated: Bool { self.lock.withLock { self.invalidated } }

    func invalidateAndWait(for session: URLSession) async {
        // Cleanup deliberately survives caller cancellation and is always joined.
        await withCheckedContinuation { continuation in
            let shouldInvalidate: Bool? = self.lock.withLock {
                if self.invalidated { return nil }
                self.waiters.append(continuation)
                if self.invalidationRequested { return false }
                self.invalidationRequested = true
                return true
            }
            if let shouldInvalidate {
                if shouldInvalidate { session.invalidateAndCancel() }
            } else { continuation.resume() }
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let pending = self.lock.withLock {
            self.invalidated = true
            let pending = self.waiters
            self.waiters.removeAll()
            return pending
        }
        for continuation in pending { continuation.resume() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        CloudTextProviderTransport.redirectPolicy.urlSession(session, task: task,
            willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }
}
