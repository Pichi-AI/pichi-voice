import Foundation

extension FileTranscriptionOrigin {
    /// The label the history shows, and the words a person would use for it.
    var title: String {
        switch self {
        case .agent: AppLocalization.text("AI agent")
        case .cli: AppLocalization.text("Command line")
        case .api: AppLocalization.text("Local API")
        }
    }

    var symbol: String {
        switch self {
        case .agent: "sparkles"
        case .cli: "terminal"
        case .api: "arrow.left.arrow.right"
        }
    }
}
