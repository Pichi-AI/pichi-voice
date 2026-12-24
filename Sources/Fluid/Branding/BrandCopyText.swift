import SwiftUI

/// Words that a shared control owns, such as a row title: translated and branded where they are drawn, so
/// screens can pass the parent's plain literals. Reading the locale redraws them when the language changes.
/// What a person typed, said or named goes through `userData`, which shows it exactly as it is.
struct BrandCopyText: View {
    @Environment(\.locale) private var locale
    private let source: String
    private let isUserData: Bool

    init(_ source: String) {
        self.source = source
        self.isUserData = false
    }

    init(userData: String) {
        self.source = userData
        self.isUserData = true
    }

    init(_ source: String, isUserData: Bool) {
        self.source = source
        self.isUserData = isUserData
    }

    var body: Text {
        Text(verbatim: self.isUserData ? self.source : AppBrand.text(self.source, locale: self.locale))
    }
}
