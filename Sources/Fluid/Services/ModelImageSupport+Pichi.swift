import Foundation

/// Pichi: a provider turned down an image. A registered cloud provider's reply never reaches a public
/// error or log, so Command Mode cannot read the rejection in it. `LLMClient` recognizes it in the raw
/// reply before hiding that reply and throws this instead, which presents as the hidden HTTP error.
nonisolated struct ModelImageRejection: LocalizedError {
    let status: Int
    let outwardError: any Error

    var errorDescription: String? {
        (self.outwardError as? LocalizedError)?.errorDescription ?? self.outwardError.localizedDescription
    }

    /// A request error that reads as an image rejection, by the same text rule Command Mode applies to
    /// a provider reply it can read. Server and rate-limit failures never teach that a model is text-only.
    static func isRejection(status: Int, rawReply: String) -> Bool {
        [400, 415, 422].contains(status) && ModelImageSupport.isImageRejection(rawReply)
    }

    /// Only a request that sent an image can learn from an image rejection.
    static func sendsImage(_ messages: [[String: Any]]?) -> Bool {
        (messages ?? []).contains { message in
            (message["content"] as? [[String: Any]])?.contains { $0["type"] as? String == "image_url" } == true
        }
    }
}
