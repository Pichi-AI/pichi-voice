import SwiftUI

/// Opens the public bug form without preparing any dictation text or private data.
struct FeedbackBugReportLink: View {
    var destination: URL = AppBrand.issueReportURL

    var body: some View {
        Link("Open bug report form", destination: self.destination)
    }
}
