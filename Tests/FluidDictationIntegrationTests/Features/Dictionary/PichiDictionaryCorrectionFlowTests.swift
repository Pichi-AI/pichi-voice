import AppKit
@testable import FluidVoice_Debug
import XCTest

#if DEBUG
@MainActor
final class CorrectionTestClock {
    var now = Duration.zero
    private var jobs: [(Duration, Task<Void, Never>, @MainActor () -> Void)] = []

    func schedule(_ delay: Duration, _ block: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let token = Task<Void, Never> { }
        self.jobs.append((self.now + delay, token, block))
        return token
    }

    func advance(_ delta: Duration) {
        let end = self.now + delta
        while let index = self.jobs.indices.min(by: { self.jobs[$0].0 < self.jobs[$1].0 }), self.jobs[index].0 <= end {
            let (instant, token, action) = self.jobs.remove(at: index)
            self.now = instant
            if !token.isCancelled { action() }
        }
        self.now = end
    }
}

@MainActor
final class CorrectionTestField: DictionaryCorrectionEditor {
    var value = ""
    var selection: NSRange?
    var focused = true
    var secure = false
    var writable = true
    var writes = 0
    func snapshot() -> DictionaryCorrectionSnapshot {
        .init(value: self.secure ? nil : self.value, selection: self.selection, focused: self.focused, secure: self.secure)
    }

    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool {
        guard self.writable, self.focused, !self.secure, self.value == plan.sourceText else { return false }
        self.writes += 1
        self.value = plan.text
        self.selection = selection
        return true
    }
}

@MainActor
final class PichiDictionaryCorrectionFlowTests: XCTestCase {
    let field = CorrectionTestField()
    let clock = CorrectionTestClock()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    lazy var learning = DictionaryAudioLearningService(store: PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("test.json")), canProcess: { false })
    lazy var panel = DictionaryCorrectionOverlayController(audioLearning: self.learning, presentsPanel: false)
    lazy var tracker = AutomaticDictionaryCorrectionTracker(editor: self.field, learning: self.learning, overlay: self.panel, schedule: self.clock.schedule)
    var shown = 0
    var entries: [SettingsStore.CustomDictionaryEntry] { SettingsStore.shared.customDictionaryEntries }

    override func setUp() async throws {
        try await super.setUp()
        let profile = PrivateProfileStorage.current, admitting = PrivateProfileStorage.acceptsNewWork
        PrivateProfileStorage.select(profile)
        let settings = SettingsStore.shared
        let entries = settings.customDictionaryEntries, enabled = settings.automaticDictionaryLearningEnabled
        let delay = settings.automaticDictionaryPromptDelay, completed = settings.onboardingCompleted
        settings.customDictionaryEntries = []
        settings.automaticDictionaryLearningEnabled = true
        settings.automaticDictionaryPromptDelay = .three
        settings.onboardingCompleted = true
        self.panel.onPresentation = { [weak self] _ in self?.shown += 1 }
        self.addTeardownBlock { @MainActor [self] in
            await self.tracker.prepareForPrivateProfileTransition()
            self.panel.concealPrivatePresentation()
            await self.learning.prepareForPrivateProfileTransition()
            PrivateProfileStorage.select(profile)
            settings.customDictionaryEntries = entries
            settings.automaticDictionaryLearningEnabled = enabled
            settings.automaticDictionaryPromptDelay = delay
            settings.onboardingCompleted = completed
            ASRService.invalidateDictionaryCache()
            if !admitting { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: self.directory)
        }
    }

    func insert(_ text: String, prefix: String = "", suffix: String = "") {
        self.field.value = prefix + text + suffix
        self.field.selection = NSRange(location: (prefix + text).utf16.count, length: 0)
        self.tracker.beginObservingInsertion(text, targetPID: nil)
    }

    func edit(_ value: String, caret: Int? = nil) {
        self.field.value = value
        self.field.selection = NSRange(location: caret ?? value.utf16.count, length: 0)
        self.tracker.observe(self.field.snapshot())
    }

    func finish(_ delay: Duration = .seconds(3)) async {
        self.clock.advance(delay)
        await self.tracker.settleCorrections()
    }

    func assertSaved(_ expected: String = "Pichi", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(self.entries.map(\.replacement), [expected], file: file, line: line)
        XCTAssertEqual(self.shown, 1, file: file, line: line)
        XCTAssertEqual(self.panel.presentedSessions.count, 1, file: file, line: line)
    }

    func testSendDuringDebounce() async {
        self.insert("пиччи")
        self.edit("Pichi")
        self.edit("")
        await self.finish()
        self.assertSaved()
    }

    func testSendAfterPopup() async {
        self.insert("пиччи")
        self.edit("Pichi")
        await self.finish()
        self.assertSaved()
        self.edit("")
        await self.finish()
        self.assertSaved()
    }

    func testNextDictation() async {
        self.insert("пиччи")
        self.edit("Pichi")
        self.insert("another")
        await self.finish()
        self.assertSaved()
    }

    func testRestoredOriginal() async {
        self.insert("пиччи")
        self.edit("Pichi")
        await self.finish()
        self.edit("пиччи")
        await self.finish()
        XCTAssertEqual(self.shown, 1)
        XCTAssertTrue(self.panel.presentedSessions.isEmpty)
        XCTAssertTrue(self.entries.isEmpty)
    }

    func testNoCursorNotifications() async {
        self.insert("пиччи")
        self.field.value = "Pichi"
        self.field.selection = nil
        self.tracker.observe(self.field.snapshot())
        await self.finish(.milliseconds(2999))
        XCTAssertEqual(self.shown, 0)
        await self.finish(.milliseconds(1))
        self.assertSaved()
        XCTAssertEqual(self.entries.first?.triggers, ["пиччи"])
    }

    func testMainThreadSample() async {
        let prefix = String(repeating: "word ", count: 1999)
        self.insert(prefix + "пиччи")
        var samples: [Double] = []
        for index in 0..<41 {
            let next = prefix + (index.isMultiple(of: 2) ? "Pichi" : "пиччи")
            let start = DispatchTime.now().uptimeNanoseconds
            self.edit(next)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        self.edit(prefix + "Pichi ")
        await self.finish(.zero)
        let immediate = self.shown
        await self.finish()
        print("CORRECTION_METRIC length=10000 p50_ms=\(samples.sorted()[20]) p95_ms=\(samples.sorted()[38]) immediate=\(immediate) cpu_to_notice_ms=\(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)")
        self.assertSaved()
        XCTAssertEqual(immediate, 1)
    }
}
#endif
