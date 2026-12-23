@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the parent's model picker knows downloads only. Pichi's own engine can also come from a folder and says
/// what it runs on, so the picker has to show both.
@MainActor
final class SpeechModelPickerPichiTests: XCTestCase {
    private var guest: PichiMeetingGuestProfile?
    private var host: PichiMeetingUIHost?
    private var selected: SettingsStore.SpeechModel?

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.guest = try PichiMeetingGuestProfile(composingAccount: true)
        self.selected = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .gigaam
    }

    override func tearDown() async throws {
        self.host?.close()
        if let selected { SettingsStore.shared.selectedSpeechModel = selected }
        self.guest?.restore()
    }

    private static let memoryBytes: UInt64 = 16 * 1024 * 1024 * 1024

    private func openPicker(_ speech: VoiceEngineSettingsViewModel, width: CGFloat = 1000) -> PichiMeetingUIHost {
        let host = PichiMeetingUIHost(
            SpeechModelPicker(viewModel: speech, settings: .shared, memoryBytes: Self.memoryBytes) { EmptyView() }
                .environmentObject(AppServices.shared)
                .environment(\.locale, PichiInterfaceLanguage.russian.locale),
            size: NSSize(width: width, height: 900)
        )
        self.host = host
        return host
    }

    private func shows(_ text: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains { $0.contains(text) }
    }

    func testPichisEngineTellsItsHardwareAndTheSourceOfItsFiles() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared))
            for fact in ["Процессор", "Память", "Источник модели"] {
                let isShown = await host.settle(timeout: 3) { self.shows(fact, in: host) }
                XCTAssertTrue(isShown, "The picker does not tell: \(fact)")
            }
            XCTAssertEqual(AccessibilityTree.elements(labelled: "Другие варианты модели", under: host.view).count, 1,
                           "The folder import is one menu away from the source")
        }
    }

    /// On the page of a window at its default size, 716 points, the Russian title and filters have just enough room
    /// for one line. An even split of that room cut the captions to "Этот…" and "Пор…".
    func testTheHeadLineShowsItsWordsWhole() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let captions = [AppLocalization.format("This Mac: %@ ·", ModelPickerFormat.memory(Self.memoryBytes) ?? ""), "Порядок:"]
            let menus = ["Провайдер", "Порядок"]
            var whole: [String: CGFloat] = [:]
            // The first page has room to spare, so its words are whole. The last two put the filters on a second line.
            for width in [1400, 1000, 716, 690, 600] as [CGFloat] {
                let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared), width: width)
                let isShown = await host.settle(timeout: 3) {
                    captions.allSatisfy { !AccessibilityTree.plainTexts($0, under: host.view).isEmpty }
                        && menus.allSatisfy { !AccessibilityTree.elements(labelled: $0, under: host.view).isEmpty }
                }
                XCTAssertTrue(isShown, "Not all words of the head line are shown at \(width)")
                for words in captions + menus {
                    let found = captions.contains(words) ? AccessibilityTree.plainTexts(words, under: host.view)
                        : AccessibilityTree.elements(labelled: words, under: host.view)
                    guard let element = found.first else { continue }
                    let room = AccessibilityTree.frame(of: element).width
                    XCTAssertGreaterThan(room, 20, "\(words) has no place at \(width)")
                    XCTAssertEqual(room, whole[words, default: room], accuracy: 0.5, "\(words) is cut at \(width)")
                    if whole[words] == nil { whole[words] = room }
                }
                host.close()
            }
        }
    }

    func testAFolderImportTakesTheFooterAndStopsOnCancel() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let speech = VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared)
            let host = self.openPicker(speech)
            var wasCancelled = false
            speech.performModelSourceOperation(.gigaam, restoringDefault: false) {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    wasCancelled = true
                    throw error
                }
            }
            let isShown = await host.settle(timeout: 3) { self.shows("Импортируем…", in: host) }
            XCTAssertTrue(isShown, "The footer tells about the import")
            XCTAssertFalse(self.shows("Сейчас занята другая модель", in: host), "This model is the busy one")
            XCTAssertTrue(speech.areSpeechModelActionsBlocked, "Nothing else may change the files meanwhile")

            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: "Отмена", under: host.view).first))
            let isOver = await host.settle(timeout: 3) { !speech.isImportingModel && !self.shows("Импортируем…", in: host) }
            XCTAssertTrue(isOver, "Cancel ends the import and gives the footer back")
            XCTAssertTrue(wasCancelled, "The copying itself stops")
        }
    }
}
