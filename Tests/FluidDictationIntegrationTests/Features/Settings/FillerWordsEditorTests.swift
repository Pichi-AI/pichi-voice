@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the list of filler words in the settings, used as a person does: a word is typed and added, taken out by
/// its cross, and the list goes back to the one of the app. Each step is saved at once, for the next dictation.
@MainActor
final class FillerWordsEditorTests: XCTestCase {
    private var settings: PichiKeptSettings!
    private var host: PichiMeetingUIHost!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.settings = PichiKeptSettings(\.fillerWords)
        SettingsStore.shared.fillerWords = ["um", "like"]
        self.host = PichiMeetingUIHost(FillerWordsEditor(), size: NSSize(width: 520, height: 260))
    }

    override func tearDown() async throws {
        self.host.close()
        self.settings.restore()
    }

    private var words: [String] {
        SettingsStore.shared.fillerWords
    }

    private func add(_ word: String) async throws {
        await self.host.settle(timeout: 5) { self.host.descendants(NSTextField.self).contains(where: \.isEditable) }
        let field = try XCTUnwrap(self.host.descendants(NSTextField.self).first(where: \.isEditable))
        try self.host.type(word, into: field)
        await self.host.press("Add")
        await self.host.settle(timeout: 1) { self.words.contains(word.trimmingCharacters(in: .whitespaces).lowercased()) }
    }

    func testAWordIsAddedOnceInLowercaseAndTakenOut() async throws {
        try await self.add(" Basically ")
        XCTAssertEqual(self.words, ["um", "like", "basically"], "A word is matched without its case")
        try await self.add("UM")
        XCTAssertEqual(self.words, ["um", "like", "basically"], "A word stands in the list once")

        await self.host.press("Remove like")
        XCTAssertEqual(self.words, ["um", "basically"])
        await self.host.settle(timeout: 2) { AccessibilityTree.elements(labelled: "Remove like", under: self.host.view).isEmpty }
        XCTAssertTrue(AccessibilityTree.elements(labelled: "Remove like", under: self.host.view).isEmpty, "The word leaves the page too")
    }

    func testResetBringsBackTheListOfTheApp() async throws {
        await self.host.press("Reset")
        XCTAssertEqual(self.words, SettingsStore.defaultFillerWords)
        let first = try XCTUnwrap(SettingsStore.defaultFillerWords.first)
        await self.host.settle(timeout: 2) { !AccessibilityTree.elements(labelled: "Remove \(first)", under: self.host.view).isEmpty }
        XCTAssertFalse(AccessibilityTree.elements(labelled: "Remove \(first)", under: self.host.view).isEmpty)
    }
}
