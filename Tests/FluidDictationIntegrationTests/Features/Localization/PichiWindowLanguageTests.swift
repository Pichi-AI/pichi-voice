@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: a window over a page starts in the language the app was started in. After a change of the interface language it
/// has to follow the app like the page below it. Each window is opened in both languages, because the language this test
/// process was started in tells nothing.
@MainActor
final class PichiWindowLanguageTests: XCTestCase {
    private struct FastMode: View {
        @State private var offer: CohereFastModeOffer?

        var body: some View {
            Button("Connect") { self.offer = CohereFastModeOffer(model: .cohereV2Nano, selection: .gigaam, saved: nil, bytes: nil) }
                .cohereFastModeConfirmation(self.$offer, cancel: {}, activate: { _ in })
        }
    }

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
    }

    /// Opens the window behind the page's Connect button and waits for its words.
    private func check(_ page: some View, says words: [PichiInterfaceLanguage: String], line: UInt = #line) async throws {
        for (language, word) in words {
            try await PichiInterfaceLanguageOverride.run(language) {
                let host = PichiMeetingUIHost(page, size: NSSize(width: 900, height: 700))
                defer { host.close() }
                await host.press(AppLocalization.text("Connect"), line: line)
                let opened = await host.openedWindow()
                let window = try XCTUnwrap(opened?.contentView, "No window in \(language.rawValue)", line: line)
                await host.settle(timeout: 5) { AccessibilityTree.texts(under: window).contains(word) }
                let texts = AccessibilityTree.texts(under: window)
                XCTAssertTrue(texts.contains(word), "In \(language.rawValue): \(texts.sorted())", line: line)
            }
        }
    }

    func testTheFastModeQuestionSpeaksTheInterfaceLanguage() async throws {
        try await self.check(FastMode(), says: [.english: "Battery use", .russian: "Расход заряда"])
    }

    func testTheListOfCalendarsSpeaksTheInterfaceLanguage() async throws {
        let settings = PichiKeptSettings(\.meetingCalendarEnabled, \.meetingCalendarPromptDismissed)
        defer { settings.restore() }
        SettingsStore.shared.meetingCalendarEnabled = false
        SettingsStore.shared.meetingCalendarPromptDismissed = false
        let calendar = PichiMeetingUIFakeCalendar(access: .notDetermined)
        let connection = MeetingCalendarConnection(provider: calendar)
        await connection.refresh()
        try await self.check(MeetingCalendarConnectBanner(connection: connection),
                             says: [.english: "Connect a calendar", .russian: "Подключите календарь"])
        XCTAssertEqual(calendar.accessRequests, 0, "The list alone asks for nothing")
    }
}
