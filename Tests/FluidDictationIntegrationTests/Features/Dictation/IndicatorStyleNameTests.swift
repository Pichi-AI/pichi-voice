@testable import FluidVoice_Debug
import XCTest

/// Pichi: the button on the recording indicator names the text style in the interface language.
/// A style that a person named keeps its name.
final class IndicatorStyleNameTests: XCTestCase {
    private typealias Candidate = DictationOverlayPresentationInput.Candidate

    private let withoutModel = Candidate(name: "Smart", builtInLabel: "Smart", hasAppOverride: false, usesSelectedPrivateModel: true, modelID: "")
    private let standard = Candidate(name: "Default", builtInLabel: "Default", hasAppOverride: false, usesSelectedPrivateModel: false, modelID: "model")
    private let own = Candidate(name: "Default", builtInLabel: nil, hasAppOverride: false, usesSelectedPrivateModel: false, modelID: "model")

    func testTheButtonNamesTheStyleInTheInterfaceLanguage() {
        XCTAssertEqual(self.names(in: "ru"), ["Базовый", "По умолчанию", "Default"])
        XCTAssertEqual(self.names(in: "en"), ["Basic", "Default", "Default"])
    }

    private func names(in language: String) -> [String] {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language, 1)
        return [self.withoutModel, self.standard, self.own].map {
            $0.resolve(verifiedModelID: nil, modelName: { $0 }).selectorLabel(stoppedLabel: nil)
        }
    }
}
