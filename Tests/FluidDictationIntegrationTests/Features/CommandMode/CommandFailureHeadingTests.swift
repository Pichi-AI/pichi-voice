@testable import FluidVoice_Debug
import XCTest

/// Pichi: a failure is stored in the chat in the language the app was used in, and its heading must name the same
/// cause in every language.
@MainActor
final class CommandFailureHeadingTests: XCTestCase {
    private static let unreachable = "Couldn\u{2019}t reach the model provider"

    /// As Command Mode writes it into the chat.
    private func stored(_ error: LLMError) -> String { "Error: \(error.localizedDescription)" }

    func testAFailedConnectionHasItsOwnHeadingInEveryLanguage() {
        let causes: [Error] = [URLError(.notConnectedToInternet), URLError(.timedOut), URLError(.cannotFindHost),
                               URLError(.cannotConnectToHost), URLError(.networkConnectionLost), URLError(.secureConnectionFailed),
                               URLError(.badServerResponse), CocoaError(.fileReadUnknown)]
        for language in [PichiInterfaceLanguage.english, .russian] {
            PichiInterfaceLanguageOverride.run(language) {
                for cause in causes {
                    let message = self.stored(.networkError(cause))
                    XCTAssertEqual(CommandFailurePresentation.interfaceSummary(for: message), Self.unreachable, message)
                }
            }
        }
    }

    /// The chat stays as it was written when the interface language changes.
    func testAnOldChatKeepsItsHeadingAfterALanguageChange() {
        let russian = PichiInterfaceLanguageOverride.run(.russian) { self.stored(.networkError(URLError(.timedOut))) }
        PichiInterfaceLanguageOverride.run(.english) {
            XCTAssertEqual(CommandFailurePresentation.interfaceSummary(for: russian), Self.unreachable, russian)
        }
        PichiInterfaceLanguageOverride.run(.russian) {
            XCTAssertEqual(CommandFailurePresentation.interfaceSummary(for: "Error: Network error: request timed out."), Self.unreachable)
            XCTAssertEqual(CommandFailurePresentation.interfaceSummary(for: "Error: HTTP 500: overloaded"),
                           "The model provider returned an error")
            XCTAssertEqual(CommandFailurePresentation.interfaceSummary(for: "Error: something else"),
                           "Couldn\u{2019}t complete this step")
            XCTAssertNil(CommandFailurePresentation.interfaceSummary(for: "Cancelled"), "A short message is shown as written")
        }
    }

    /// Only the opening of a failure decides. The same words inside a longer answer are not a failed connection.
    func testWordsAboutTheNetworkInsideAnAnswerAreNoFailure() {
        PichiInterfaceLanguageOverride.run(.russian) {
            let answer = "В журнале есть строка \u{ab}\(AppLocalization.format("Network error: %@", "host"))\u{bb}"
            XCTAssertNil(CommandFailurePresentation.interfaceSummary(for: answer))
        }
    }
}
