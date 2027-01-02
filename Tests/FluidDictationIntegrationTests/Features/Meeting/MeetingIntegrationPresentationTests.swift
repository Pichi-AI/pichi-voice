import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingIntegrationPresentationTests: XCTestCase {
    func testObsidianOptInFolderChangesAndRevocationInBothLanguages() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for language in [PichiInterfaceLanguage.english, .russian] {
            try await PichiInterfaceLanguageOverride.run(language) {
                try await self.exerciseSettings(language)
            }
        }
    }

    private func exerciseSettings(_ language: PichiInterfaceLanguage) async throws {
        let suite = "ExportControls-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let vault = root.appendingPathComponent("First", isDirectory: true)
        let replacement = root.appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        let store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        let destination = ObsidianMeetingExportDestination(readPreferences: { settings.meetingExportPreferences["obsidian"] ?? .init() })
        let exporter = MeetingExporter(store: store, destinations: [destination])
        var picks: [URL?] = [nil, vault, nil, replacement]
        let section = MeetingObsidianSettings(settings: settings, exporter: exporter) { panel in
            XCTAssertTrue(panel.canChooseDirectories && panel.canCreateDirectories)
            XCTAssertFalse(panel.canChooseFiles)
            XCTAssertEqual(panel.prompt, AppLocalization.text("Choose"))
            XCTAssertEqual(panel.message, AppLocalization.text("Choose a folder in your Obsidian vault for meeting notes."))
            if picks.count <= 2 {
                XCTAssertEqual(panel.directoryURL?.resolvingSymlinksInPath().path, vault.resolvingSymlinksInPath().path)
            }
            guard !picks.isEmpty else { XCTFail("Unexpected folder request"); return nil }
            return picks.removeFirst()
        }
        let host = PichiMeetingUIHost(VStack { section; Spacer() }, size: NSSize(width: 660, height: 720), dark: language == .russian)
        defer { host.close() }
        func state() -> MeetingExportPreferences { settings.meetingExportPreferences["obsidian"] ?? .init() }
        func press(_ label: String) throws {
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.controls(naming: label, under: host.view).first, "\(label) \(AccessibilityTree.texts(under: host.view))"))
        }
        func switchTranscript() throws {
            let switches = AccessibilityTree.switches(under: host.view)
            XCTAssertEqual(switches.count, 3)
            AccessibilityTree.press(try XCTUnwrap(switches.first))
        }
        func displays(_ label: String) -> Bool {
            AccessibilityTree.texts(under: host.view).contains { $0.contains(label) }
        }
        await host.settle { displays(AppLocalization.text("Off")) }
        XCTAssertTrue(displays(AppLocalization.text("Off")))
        XCTAssertTrue(host.click(NSPoint(x: 35, y: 690)))
        _ = await host.settle(timeout: 3) { AccessibilityTree.switches(under: host.view).count == 3 }
        XCTAssertTrue(displays(AppLocalization.text("Choose folder")))
        try switchTranscript()
        await host.settle { picks.count == 3 }
        XCTAssertEqual(picks.count, 3)
        XCTAssertEqual(state(), .init())
        try switchTranscript()
        await host.settle { displays(AppLocalization.text("Change folder")) }
        XCTAssertEqual(state(), .init(enabledItems: [.transcript], target: vault.path))
        let change = AppLocalization.text("Change folder")
        if language == .russian { XCTAssertNotEqual(change, "Change folder") }
        try press(change)
        await host.settle { picks.count == 1 }
        XCTAssertEqual(state().target, vault.path)
        try press(change)
        await host.settle { displays(replacement.lastPathComponent) }
        XCTAssertEqual(state(), .init(enabledItems: [.transcript], target: replacement.path))
        try FileManager.default.removeItem(at: replacement)
        // A new render must report a vault that disappeared since selection.
        try switchTranscript()
        await host.settle { displays(AppLocalization.text("Off")) }
        XCTAssertTrue(state().enabledItems.isEmpty)
        try switchTranscript()
        await host.settle { displays(AppLocalization.text("Needs attention")) }
        XCTAssertTrue(displays(AppLocalization.text("Needs attention")))
        XCTAssertTrue(displays(AppLocalization.text("This folder can’t be found. Choose another to keep exporting.")))
        var base = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Planning", state: .completed))
        base.audioTracks[0].chunks = []
        let session = PichiMeetingUIFixtures.withTranscript(base, texts: ["Plan"])
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        exporter.meetingFinished(session, in: directory)
        await exporter.finishPending()
        let reason = AppLocalization.format("The folder “%@” could not be found.", replacement.lastPathComponent)
        let failure = AppLocalization.format("The last export failed. %@", reason)
        await host.settle { displays(failure) }
        XCTAssertTrue(displays(failure))
        if language == .russian { XCTAssertTrue(failure.contains("экспорт")) }
        try switchTranscript()
        await host.settle { displays(AppLocalization.text("Off")) }
        XCTAssertFalse(displays(AppLocalization.text("Needs attention")))
        XCTAssertTrue(displays(AppLocalization.text("Off")))
        XCTAssertTrue(picks.isEmpty)
        let reopened = SettingsStore(defaults: defaults, initializeDesktop: false)
        XCTAssertEqual(reopened.meetingExportPreferences["obsidian"], .init(enabledItems: [], target: replacement.path))
    }

    func testProcessingAnnouncesProgressAndAllStepStatesInBothLanguages() async throws {
        let session = PichiMeetingUIFixtures.session("Planning", state: .processing)
        PichiHostedAccessibility.turnOn(for: self)
        for language in [PichiInterfaceLanguage.english, .russian] {
            await PichiInterfaceLanguageOverride.run(language) {
                let canvas = MeetingProcessingCanvas(session: session, stage: .transcribing,
                    notes: MeetingNotesModel { _, _ in throw CancellationError() })
                let host = PichiMeetingUIHost(canvas, size: NSSize(width: 680, height: 870), dark: language == .russian)
                defer { host.close() }
                let step = AppLocalization.format("Step %lld of %lld", 3, 4)
                let title = AppLocalization.text("Transcribing speech")
                await host.settle { AccessibilityTree.texts(under: host.view).contains { $0.contains(step) } }
                let labels = AccessibilityTree.texts(under: host.view)
                if language == .russian { XCTAssertNotEqual(title, "Transcribing speech") }
                XCTAssertTrue(labels.contains { $0.contains(title) && $0.contains(step) }, "\(labels)")
                for (name, status) in [("Saving", "complete"), ("Identifying speakers", "complete"),
                                       ("Transcribing", "in progress"), ("Finalizing", "waiting")] {
                    let label = "\(AppLocalization.text(name)), \(AppLocalization.text(status))"
                    XCTAssertTrue(labels.contains(label), label)
                }
            }
        }
    }
}
