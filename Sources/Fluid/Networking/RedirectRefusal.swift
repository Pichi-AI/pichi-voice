import Foundation

/// Refuses every redirect, including one to the same origin, so a request body, token or private
/// text never follows it. A session keeps its delegate until invalidation: do not make the
/// session's owner that delegate.
final nonisolated class RedirectRefusal: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
