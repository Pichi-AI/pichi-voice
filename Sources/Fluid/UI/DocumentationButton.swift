import SwiftUI

/// Uses the active visual brand and the language of the containing app scene.
struct DocumentationButton: View {
    var topic: DocumentationTopic?
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL

    private var title: String {
        switch self.topic {
        case .meetingAudio: "Meeting audio guide"
        case .dictation: "Dictation guide"
        case nil: "Documentation"
        }
    }

    var body: some View {
        Button {
            if let url = AppBrand.package.documentationURL(for: self.locale, topic: self.topic) {
                self.openURL(url)
            }
        } label: {
            Label(AppLocalization.text(self.title), systemImage: "book")
        }
    }
}
