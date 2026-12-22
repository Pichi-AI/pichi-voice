@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the parent's dictionary list keeps each word's saved spellings, recordings and voice actions.
@MainActor
final class PichiDictionaryHomeRowTests: XCTestCase {
    private final class Recorder {
        var frames: [String: CGRect] = [:]
        var tested: [UUID] = []
        var recorded: [UUID] = []
        var opened: [UUID] = []
        var edited: [UUID] = []
    }

    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private static let learned = SettingsStore.CustomDictionaryEntry(triggers: ["пичи вой", "pitchy voice"], replacement: "Pichi Voice")
    private static let plain = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Ёжик")
    private static let long = SettingsStore.CustomDictionaryEntry(triggers: ["гит хаб", "гитхаб", "джит хаб"], replacement: "GitHub")
    private var eventNumber = 0

    private func actions(_ recorder: Recorder, testDisabled: Bool = false, canRecord: Bool = true) -> PichiDictionaryRowActions {
        let learnedID = Self.learned.id
        var actions = PichiDictionaryRowActions(
            audioSummary: { entry in
                entry.id == learnedID ? DictionarySavedAudioSummary(count: 2, heardVariants: ["пичи войс"]) : nil
            },
            isTestDisabled: testDisabled,
            canRecordPronunciation: canRecord,
            test: { recorder.tested.append($0.id) },
            recordPronunciation: { recorder.recorded.append($0.id) },
            openRecordings: { recorder.opened.append($0.id) }
        )
        actions.onLayout = { part, entry, frame in recorder.frames["\(part)/\(entry?.uuidString ?? "page")"] = frame }
        return actions
    }

    private func key(_ part: PichiDictionaryRowActions.Part, _ entry: SettingsStore.CustomDictionaryEntry?) -> String {
        "\(part)/\(entry?.id.uuidString ?? "page")"
    }

    /// The parent's list in an ordered-in, off-screen window: synthesized clicks reach SwiftUI buttons only there.
    private func host(_ pichi: PichiDictionaryRowActions?, recorder: Recorder) -> (NSWindow, NSView) {
        let list = DictionaryHomeList(
            entries: [Self.learned, Self.plain, Self.long], notice: nil,
            actions: DictionaryHomeActions(
                addWord: {}, edit: { recorder.edited.append($0.id) }, delete: { _ in },
                importDictionary: {}, exportDictionary: {}, openCustomWords: {}, pichi: pichi
            ),
            isCustomWordsPresented: .constant(false)
        ) { EmptyView() }
        let size = NSSize(width: 760, height: 900)
        let host = ClickHostingView(rootView: AnyView(list
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: PichiDictionaryRowActions.layoutSpace)
                .appTheme(.light)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return (window, host)
    }

    private func settle(_ view: NSView, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func click(_ frame: CGRect?, in window: NSWindow, host: NSView) throws {
        let frame = try XCTUnwrap(frame)
        let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (offset, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            self.eventNumber += 1
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: self.eventNumber, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
            // Let SwiftUI's gesture recognizer observe the press before the release.
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    private func withLanguage(_ language: PichiInterfaceLanguage, _ body: () async throws -> Void) async rethrows {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try await body()
    }

    func testAudioSummaryExcludesFeatureOnlyReferences() {
        let legacy = PronunciationEnrollmentCapture(values: [1], sourceFrameCount: 1, modelKey: "fixture")
        var inspection = legacy
        inspection.inspectionID = UUID()
        var original = legacy
        original.originalAudioID = UUID()
        XCTAssertEqual(DictionarySavedAudioSummary.from([legacy, inspection, original]).count, 2)
        XCTAssertEqual(DictionarySavedAudioSummary.from([legacy]).count, 0)
    }

    func testRowsShowSpellingsRecordingsAndTestWordAndRunTheirActions() async throws {
        for language in [PichiInterfaceLanguage.english, .russian] {
            try await self.withLanguage(language) {
                let recorder = Recorder()
                let (window, host) = self.host(self.actions(recorder), recorder: recorder)
                defer { window.contentView = nil; window.close() }
                let required = [self.key(.privacyNote, nil), self.key(.spellings, Self.learned), self.key(.recordings, Self.learned),
                                self.key(.test, Self.learned), self.key(.test, Self.plain)]
                try await self.settle(host) { required.allSatisfy { recorder.frames[$0] != nil } }
                for key in required {
                    let frame = try XCTUnwrap(recorder.frames[key], "\(language.rawValue): \(key)")
                    XCTAssertGreaterThan(frame.width, 0, "\(language.rawValue): \(key)")
                    XCTAssertLessThanOrEqual(frame.maxX, host.bounds.width + 0.5, "\(language.rawValue): \(key) leaves the page")
                }
                XCTAssertNil(recorder.frames[self.key(.recordings, Self.plain)], "A word without saved recordings shows no count")
                // The row above names both spellings of the first word, but only two of the three of the last one.
                let details = PichiDictionaryRowDetails.self
                XCTAssertEqual([Self.learned, Self.plain, Self.long].map { details.showsTriggers(of: $0) }, [false, false, true])
                let wide = SettingsStore.CustomDictionaryEntry(triggers: ["жмымшщюфжмюш"], replacement: "Слово")
                XCTAssertTrue(details.showsTriggers(of: wide), "The row above cuts twelve wide letters")
                XCTAssertEqual(try [Self.learned, Self.plain, Self.long].map {
                    try XCTUnwrap(recorder.frames[self.key(.spellings, $0)]).height > 5
                }, [true, false, true], "\(language.rawValue): recognized spellings, nothing, and the full list of replaced ones")
                XCTAssertLessThan(try XCTUnwrap(recorder.frames[self.key(.spellings, Self.learned)]).height, 20, "One line repeats nothing")

                try self.click(recorder.frames[self.key(.test, Self.learned)], in: window, host: host)
                XCTAssertEqual(recorder.tested, [Self.learned.id], "\(language.rawValue): Test word tests its own word")
                try self.click(recorder.frames[self.key(.recordings, Self.learned)], in: window, host: host)
                XCTAssertEqual(recorder.opened, [Self.learned.id], "\(language.rawValue): the count opens the saved recordings")
                XCTAssertEqual(recorder.edited, [], "Row details must not open the word editor")
            }
        }
    }

    func testDisabledTestWordDoesNotRun() async throws {
        let recorder = Recorder()
        let (window, host) = self.host(self.actions(recorder, testDisabled: true), recorder: recorder)
        defer { window.contentView = nil; window.close() }
        try await self.settle(host) { recorder.frames[self.key(.test, Self.learned)] != nil }
        try self.click(recorder.frames[self.key(.test, Self.learned)], in: window, host: host)
        XCTAssertEqual(recorder.tested, [], "Test word waits while dictation or training holds the microphone")
        XCTAssertEqual(recorder.edited, [])
    }

    func testWithoutActionsTheParentRowIsUnchanged() async throws {
        let recorder = Recorder()
        func height(_ view: some View) -> CGFloat {
            NSHostingController(rootView: view.appTheme(.light)).sizeThatFits(in: NSSize(width: 600, height: 1000)).height
        }
        let parent = height(Text(verbatim: "Row"))
        XCTAssertEqual(height(Text(verbatim: "Row").pichiDictionaryRowDetails(nil, entry: Self.learned)), parent, accuracy: 0.5,
                       "A concealed profile passes no actions and keeps the parent's row")
        XCTAssertGreaterThan(height(Text(verbatim: "Row").pichiDictionaryRowDetails(self.actions(recorder), entry: Self.learned)),
                             parent + 20, "A readable profile adds the saved details")

        let (window, host) = self.host(nil, recorder: recorder)
        defer { window.contentView = nil; window.close() }
        try await self.settle(host) { false }
        XCTAssertEqual(recorder.frames, [:], "Without actions the list shows none of the Pichi parts")
    }

    func testContextMenuOffersSavedRecordingsOnlyWhenTheWordHasThem() async throws {
        let recorder = Recorder()
        let actions = self.actions(recorder, canRecord: false)
        let commands = actions.commands(for: Self.learned)
        XCTAssertEqual(commands.map(\.id), ["record", "recordings"])
        XCTAssertEqual(commands.map(\.isEnabled), [false, true], "Recording waits for pronunciation matching and an idle microphone")
        XCTAssertEqual(actions.commands(for: Self.plain).map(\.id), ["record"])
        XCTAssertEqual(self.actions(recorder).commands(for: Self.plain).map(\.isEnabled), [true])
        commands.forEach { $0.perform() }
        XCTAssertEqual(recorder.recorded, [Self.learned.id])
        XCTAssertEqual(recorder.opened, [Self.learned.id])
        try await self.withLanguage(.russian) {
            let titles = actions.commands(for: Self.learned).map(\.title)
            XCTAssertEqual(titles, ["Record pronunciation", "Saved recordings"].map {
                AppLocalization.text($0, language: .russian, bundle: .main)
            })
            XCTAssertFalse(titles.contains("Record pronunciation"), "Menu titles follow the interface language")
        }
    }
}
