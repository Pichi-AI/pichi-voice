import AppKit
import Combine
@testable import FluidVoice_Debug
import XCTest

#if DEBUG
@MainActor
final class CorrectionTestClock {
    var now = Duration.zero
    private var jobs: [(Duration, Task<Void, Never>, @MainActor () -> Void)] = []

    func schedule(_ delay: Duration, _ block: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let token = Task<Void, Never> { }
        self.jobs.removeAll { $0.1.isCancelled }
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

/// Settings that never reach the disk of the Mac running the tests.
final class CorrectionMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { self.lock.withLock { self.values[key] } }
    override func data(forKey key: String) -> Data? { self.object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { self.object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { self.object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { self.object(forKey: key) as? Int ?? 0 }
    override func double(forKey key: String) -> Double { self.object(forKey: key) as? Double ?? 0 }
    override func array(forKey key: String) -> [Any]? { self.object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { self.object(forKey: key) as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { self.lock.withLock { self.values[key] = value } }
    override func set(_ value: Bool, forKey key: String) { self.set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { self.set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { self.set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { self.set(nil as Any?, forKey: key) }
}

@MainActor
final class CorrectionTestField: DictionaryCorrectionEditor {
    var value = ""
    var selection: NSRange?
    var secondsSinceLastInput = TimeInterval.infinity
    var keysPressed: Int?
    var endsWithModifier = false
    var focused = true
    var secure = false
    var answers = true
    /// A formatted editor in place of the plain text above.
    var rich: RichEditor?
    var canType: () -> Bool = { true }
    enum Response: CaseIterable { case applied, rejected, falseSuccess, falseFailure, normalized, missingEvent }
    var response = Response.applied
    var nextSnapshotSelection: NSRange?
    var writable = true
    var writes = 0
    func snapshot() -> DictionaryCorrectionSnapshot {
        if let rich = self.rich { return rich.snapshot() }
        defer { self.nextSnapshotSelection = nil }
        guard self.answers else { return .init(value: nil, selection: nil, focused: false, isAnswered: false, keys: self.keysPressed) }
        return .init(value: self.secure ? nil : self.value,
            selection: self.nextSnapshotSelection ?? self.selection,
            focused: self.focused,
            secure: self.secure,
            keys: self.keysPressed)
    }

    func type(_ plan: DictionaryCorrectionReplacementPlan, before: NSRange) -> DictionaryCorrectionWrite? {
        guard let rich = self.rich else { return nil }
        self.writes += 1
        return plan.typeOnce(before: before, field: rich.field(canWrite: self.canType))
    }

    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool {
        guard self.writable, self.focused, !self.secure, self.value == plan.sourceText else { return false }
        self.writes += 1
        if self.response == .rejected { return false }
        if self.response == .falseSuccess { return true }
        self.value = plan.text + (self.response == .normalized ? "!" : "")
        self.selection = selection
        return self.response != .falseFailure
    }
}

@MainActor
final class PichiDictionaryCorrectionFlowTests: XCTestCase {
    let field = CorrectionTestField()
    let clock = CorrectionTestClock()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let databases = PichiHistoryWordCorrectionTests.HistoryDatabases()
    lazy var learning = DictionaryAudioLearningService(store: PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("test.json")), canProcess: { false })
    lazy var panel = DictionaryCorrectionOverlayController(audioLearning: self.learning, presentsPanel: false)
    lazy var tracker = AutomaticDictionaryCorrectionTracker(editor: self.field, learning: self.learning, overlay: self.panel, schedule: self.clock.schedule)
    private var mayExtract = false
    private var confirmationDate = Date()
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
            defer {
                PrivateProfileStorage.select(profile)
                settings.customDictionaryEntries = entries
                settings.automaticDictionaryLearningEnabled = enabled
                settings.automaticDictionaryPromptDelay = delay
                settings.onboardingCompleted = completed
                ASRService.invalidateDictionaryCache()
                if !admitting { PrivateProfileStorage.closeAdmission() }
            }
            try await self.databases.removeDirectory(self.directory)
        }
    }

    func makeHistory(in folder: URL) async throws -> TranscriptionHistoryStore {
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let writer = self.databases.makeWriter(defaults: defaults, url: folder.appendingPathComponent("history.sqlite3"))
        let history = self.databases.makeStore(writer: writer, audioStore: DictationAudioHistoryStore(rootDirectory: folder))
        try await history.waitUntilLoaded()
        return history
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
        self.edit(prefix + "Pichi,")
        await self.finish(.zero)
        let immediate = self.shown
        if immediate == 0 { await self.finish() }
        print("CORRECTION_METRIC length=10000 p50_ms=\(samples.sorted()[20]) p95_ms=\(samples.sorted()[38]) immediate=\(immediate) cpu_to_notice_ms=\(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)")
        self.assertSaved()
        XCTAssertEqual(immediate, 1)
    }

    func testAllDelaysAndDuplicateEvents() async {
        for delay in SettingsStore.AutomaticDictionaryPromptDelay.allCases {
            SettingsStore.shared.automaticDictionaryPromptDelay = delay
            self.insert("пиччи")
            self.edit("Pichi")
            let before = self.shown
            await self.finish(.milliseconds(delay.rawValue - 1))
            for _ in 0..<100 { self.tracker.observe(self.field.snapshot()) }
            XCTAssertEqual(self.shown, before)
            await self.finish(.milliseconds(1))
            XCTAssertEqual(self.shown, before + 1)
        }
        XCTAssertEqual(self.entries.count, 1)
        XCTAssertEqual(self.entries.first?.triggers, ["пиччи"])
    }

    func testRealMovesAndTypingRestartOnlyTheActiveDeadline() async {
        for delay in SettingsStore.AutomaticDictionaryPromptDelay.allCases {
            SettingsStore.shared.automaticDictionaryPromptDelay = delay
            let before = self.shown
            self.insert("для пиччи")
            self.edit("для пиччи", caret: 5)
            self.edit("для Pich", caret: 5)
            await self.finish(.milliseconds(delay.rawValue - 1))
            self.edit("для Pich", caret: 6)
            await self.finish(.milliseconds(delay.rawValue - 1))
            XCTAssertEqual(self.shown, before)
            self.edit("для Pichi", caret: 6)
            self.tracker.observe(.init(value: self.field.value, selection: nil))
            await self.finish(.milliseconds(delay.rawValue - 1))
            XCTAssertEqual(self.shown, before)
            self.edit("для Pichi", caret: 0)
            await self.finish(.zero)
            XCTAssertEqual(self.shown, before + 1)
            self.tracker.cancel()
            self.edit("для Pichii")
            await self.finish(.seconds(4))
            XCTAssertEqual(self.shown, before + 1)
        }
    }

    func testTakenBackEditFollowsTextTypedBeforeDictation() async {
        self.insert("claud", prefix: "claud: ")
        self.edit("claud: clau")
        self.edit("claud: claud")
        self.edit("my claud: claud", caret: 3)
        await self.finish()
        XCTAssertEqual(self.shown, 0)
        self.edit("my claud: Claude")
        await self.finish()
        self.assertSaved("Claude")
        XCTAssertEqual(self.field.value, "my claud: Claude")
        XCTAssertEqual(self.field.writes, 0)
    }

    func testCaretInsideAnotherOccurrenceWaitsForNextEdit() async {
        self.insert("пиччи, пиччи и чятжпт")
        self.edit("Pichi, пиччи и чятжпт", caret: 8)
        await self.finish()
        XCTAssertEqual(self.field.writes, 0)
        self.edit("Pichi, пиччи и ChatGPT")
        await self.finish()
        XCTAssertEqual(self.field.value, "Pichi, Pichi и ChatGPT")
        XCTAssertEqual(self.field.writes, 1)
        XCTAssertEqual(self.shown, 2)
    }

    func testTypedPhraseEndsWithPauseOrCaretDeparture() async throws {
        let history = try await self.makeHistory(in: self.directory)
        for pause in [60, 2_950] {
            for (heard, typed, learned, suffix) in [
                ("Orbidesk", "Orbit Desk", true, " now."), ("Desk", "Orbit Desk", false, " now."),
                ("Voice", "Pichi Voice", false, " now."), ("Orbidesk", "Orbit Desk", true, ""),
                ("Desk", "Orbit Desk", false, ""), ("Deskor", "Orbit", true, "")
            ] {
                self.tracker.cancel()
                SettingsStore.shared.customDictionaryEntries = []
                let id = UUID(), before = "Open \(heard) then \(heard)" + suffix
                let count = self.shown, writes = self.field.writes
                history.addEntry(id: id, rawText: before, processedText: before, appName: "Fixture", windowTitle: "Fixture")
                let row = try XCTUnwrap(DictationHistoryCorrectionSession(history: history,
                    entryID: id,
                    deliveredText: before,
                    profile: PrivateProfileStorage.current))
                self.field.value = before
                self.field.selection = NSRange(location: before.utf16.count, length: 0)
                self.tracker.beginObservingInsertion(before, targetPID: nil, historyCorrection: row)
                let prefix = "Open \(heard) then "
                var partial = prefix
                for character in typed {
                    partial.append(character)
                    self.edit(partial + suffix, caret: partial.utf16.count)
                    await self.finish(.milliseconds(character == " " ? pause : 60))
                    XCTAssertEqual(self.field.writes, writes, partial)
                    XCTAssertEqual(self.shown, count, partial)
                    XCTAssertEqual(history.entries.first { $0.id == id }?.processedText, before, partial)
                    XCTAssertTrue(self.entries.isEmpty, partial)
                }
                let expected = "Open \(learned ? typed : heard) then \(typed)" + suffix
                if typed == "Orbit" {
                    self.edit(self.field.value + ".")
                    await self.finish(.milliseconds(pause))
                    self.edit(self.field.value + " Next sentence.")
                } else if pause == 60 {
                    self.edit(self.field.value, caret: 0)
                    await self.finish(.zero)
                    XCTAssertEqual(self.shown, count + (learned ? 1 : 0))
                }
                await self.finish()
                XCTAssertEqual(self.field.value, expected + (typed == "Orbit" ? ". Next sentence." : ""))
                XCTAssertEqual(self.field.writes, writes + (learned ? 1 : 0))
                XCTAssertEqual(history.entries.first { $0.id == id }?.processedText, expected)
                XCTAssertEqual(self.entries.map(\.replacement), learned ? [typed] : [])
                XCTAssertEqual(self.shown, count + (learned ? 1 : 0))
            }
        }
        await history.finishPendingWrites()
    }

    func testSpaceWaitsForTheSecondWordEvenWithoutSelectionEvents() async {
        self.insert("Orbidesk now.")
        self.field.selection = nil
        for partial in ["Orbit", "Orbit ", "Orbit D", "Orbit Desk"] {
            self.field.value = partial + " now."
            self.tracker.observe(self.field.snapshot())
            await self.finish(.milliseconds(2_999))
            XCTAssertEqual(self.shown, 0)
        }
        self.edit("")
        await self.finish(.zero)
        self.assertSaved("Orbit Desk")
    }

    func testDoNotOverwriteAWordFormedByRemovingAHyphen() async {
        self.insert("Open Orbit and the Or-bit.")
        self.edit("Open Orbit and the Orbit.", caret: 21)
        await self.finish()
        self.edit("Open Orbis and the Orbit.", caret: 10)
        await self.finish()
        XCTAssertEqual(self.field.value, "Open Orbis and the Orbit.")
        XCTAssertEqual(self.field.writes, 0)
        self.assertSaved("Orbis")
    }

    func testPastingOverAnotherOccurrenceProtectsEvenAnUnchangedPrefix() async {
        for (pasted, event, expected) in [("Orbit", true, "Orbis and Orbit."), ("Orbit Desk", true, "Orbis and Orbit Desk."),
                                          ("Orbit", false, "Orbis and Orbis.")] {
            self.tracker.cancel()
            self.insert("Orbit and Orbit.")
            self.field.selection = NSRange(location: 10, length: 5)
            self.tracker.observe(self.field.snapshot())
            self.field.value = "Orbit and " + pasted + "."
            self.field.selection = NSRange(location: 10 + pasted.utf16.count, length: 0)
            self.tracker.observe(self.field.snapshot(), valueChanged: event)
            await self.finish()
            self.edit("Orbis and " + pasted + ".", caret: 5)
            await self.finish()
            XCTAssertEqual(self.field.value, expected)
        }
    }

    func testLateSelectionDoesNotExposeThePrefixOfAPastedName() async {
        self.insert("Orbit clouds cl Or-bit Orbit Desk.")
        self.edit("Orbit Desk clouds cl Or-bit Orbit Desk.", caret: 27)
        await self.finish()
        self.edit("Orbit Desk clouds cl Or-bit Orbis Desk.", caret: 33)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit Desk clouds cl Or-bit Orbis Desk.")
        XCTAssertEqual(self.field.writes, 0)
    }

    func testSameValuePasteWithoutSelectionNotificationsProtectsTheWord() async {
        self.insert("Orbit and Orbit.")
        self.field.selection = .init(location: 15, length: 0)
        self.tracker.observe(self.field.snapshot(), valueChanged: true)
        self.edit("Orbis and Orbit.", caret: 5)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbis and Orbit.")
        XCTAssertEqual(self.field.writes, 0)
        self.assertSaved("Orbis")
    }

    func testHistoryEditorKeepsAnExtendedLabelLocalWithoutRejectingTheRule() async throws {
        let history = try await self.makeHistory(in: self.directory)
        let hit = DictionaryHistoryReplacement(id: UUID(),
            entryID: UUID(),
            label: "Orbit",
            heard: "Orbeat",
            location: 5,
            length: 5,
            kind: .textRule)
        let text = "Open Orbit and Orbit.", id = UUID()
        history.addEntry(id: id, rawText: text, processedText: text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: [hit])
        let entry = try XCTUnwrap(history.entries.first)
        XCTAssertEqual(entry.rejectedDictionaryReplacement(at: hit.range, replacement: "Orbis")?.id, hit.id)
        let rejection = entry.rejectedDictionaryReplacement(at: hit.range, replacement: "Orbit Go")
        XCTAssertNil(rejection)
        XCTAssertTrue(history.applyWordCorrection(entryID: id,
            expectedText: text,
            range: hit.range,
            replacement: "Orbit Go",
            profile: PrivateProfileStorage.current,
            isOriginal: true,
            replacesAllOccurrences: rejection == nil))
        XCTAssertEqual(history.entries.first?.processedText, "Open Orbit Go and Orbit.")
        XCTAssertEqual(history.entries.first?.rejectionRemainsValid(hit.id), false)
        await history.finishPendingWrites()
    }

    func testCompletionSignals() async {
        // A dot may go on as "pichi.ai", and a look into another program does not end the word.
        for (signal, delay) in [(",", 0), ("!", 0), ("?", 0), ("\n", 0), ("cursor", 0), ("recording", 0), ("closed", 0), (".", 600), ("focus", 3_000)] {
            let count = self.shown
            self.tracker.cancel()
            self.field.focused = true
            self.insert("Для пиччи")
            self.edit("Для Pichi")
            switch signal {
            case "cursor": self.edit("Для Pichi", caret: 0)
            case "recording": self.tracker.finishForDictation()
            case "closed": self.tracker.observe(.init(value: nil, selection: nil))
            case "focus":
                self.field.focused = false
                self.tracker.observe(self.field.snapshot())
            default: self.edit("Для Pichi" + signal)
            }
            if delay > 0 {
                await self.finish(.milliseconds(delay - 1))
                XCTAssertEqual(self.shown, count, signal)
            }
            await self.finish(.milliseconds(min(delay, 1)))
            XCTAssertEqual(self.shown, count + 1, signal)
            await self.finish(.seconds(5))
            XCTAssertEqual(self.shown, count + 1, signal)
        }
    }

    func testLateEditAndEarlierDictation() async {
        self.insert("пиччи ")
        self.tracker.finishForDictation()
        self.insert("чат джи пи ти", prefix: "пиччи ")
        await self.finish(.seconds(60))
        self.edit("Pichi чат джи пи ти", caret: 5)
        await self.finish()
        self.assertSaved()
        await self.finish(.seconds(237))
        self.edit("Pichi ChatGPT")
        await self.finish()
        XCTAssertEqual(self.entries.map(\.replacement), ["Pichi", "ChatGPT"])
        XCTAssertEqual(self.shown, 2)
    }

    func testNewDictationOverSelectionIsNotAnEdit() async {
        self.insert("пиччи сегодня")
        self.field.selection = .init(location: 0, length: 5)
        self.tracker.observe(self.field.snapshot())
        self.tracker.finishForDictation()
        self.insert("рассказ", suffix: " сегодня")
        await self.finish()
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.shown, 0)
    }

    func testTwoCorrectionsAndRevisedSpelling() async {
        self.insert("пиччи и чятжпт")
        self.edit("Pichii и чятжпт", caret: 6)
        self.edit("Pichi и чятжпт", caret: 5)
        self.edit("Pichi и ChatGPT")
        await self.finish()
        XCTAssertEqual(self.entries.map(\.replacement), ["Pichi", "ChatGPT"])
        XCTAssertEqual(self.entries.map(\.triggers), [["пиччи"], ["чятжпт"]])
        XCTAssertEqual(self.shown, 2)
        self.edit("PichiPro и ChatGPT", caret: 8)
        await self.finish()
        XCTAssertEqual(Set(self.entries.map(\.replacement)), ["PichiPro", "ChatGPT"])
        XCTAssertEqual(self.entries.first { $0.replacement == "PichiPro" }?.triggers, ["пиччи"])
        XCTAssertEqual(self.panel.presentedSessions.count, 2)
    }

    func testExistingVariantsAndSpecificUndo() async throws {
        let original = SettingsStore.CustomDictionaryEntry(triggers: ["пичьи"], replacement: "Pichi")
        SettingsStore.shared.customDictionaryEntries = [original]
        for word in ["пиччи", "пи чи", "ПИ ЧИ"] {
            self.insert(word)
            self.edit("Pichi")
            await self.finish()
        }
        XCTAssertEqual(self.entries.map(\.id), [original.id])
        XCTAssertEqual(self.entries.first?.triggers, ["пичьи", "пиччи", "пи чи"])
        let rows = self.panel.presentedSessions
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.last?.savedCorrection?.wasAlreadyPresent, true)
        XCTAssertEqual(rows.last?.savedCorrection?.noticeStatus, "Already in Dictionary")
        let first = try XCTUnwrap(rows.first?.savedCorrection)
        let second = try XCTUnwrap(rows.dropFirst().first?.savedCorrection)
        _ = try await self.learning.undoSavedCorrection(first)
        XCTAssertEqual(self.entries.first?.triggers, ["пичьи", "пи чи"])
        _ = try await self.learning.undoSavedCorrection(second)
        XCTAssertEqual(self.entries, [original])
    }

    func testDelayedVoiceForKnownSpellingGetsItsOwnUndoDeadline() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи"], replacement: "Pichi")
        SettingsStore.shared.customDictionaryEntries = [entry]
        let store = PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("late-audio.json"))
        let worker = DictionaryAudioLearningService(store: store,
            ownershipNow: { [unowned self] in self.confirmationDate },
            extract: { .init(values: [1, 0], sourceFrameCount: 4, modelKey: $0.modelKey) },
            canProcess: { [unowned self] in self.mayExtract })
        let panel = DictionaryCorrectionOverlayController(audioLearning: worker, presentsPanel: false)
        let tracker = AutomaticDictionaryCorrectionTracker(editor: self.field, learning: worker, overlay: panel, schedule: self.clock.schedule)
        self.addTeardownBlock { @MainActor in
            await tracker.prepareForPrivateProfileTransition()
            panel.concealPrivatePresentation()
            await worker.prepareForPrivateProfileTransition()
        }
        let audio = try XCTUnwrap(DictionaryLearningRecording(
            alignment: .init(modelKey: "synthetic", words: [.init(text: "пиччи", start: 0.2, end: 0.8)]),
            samples: Array(repeating: 0.25, count: 16_000)))
        self.field.value = "пиччи"
        self.field.selection = NSRange(location: self.field.value.utf16.count, length: 0)
        tracker.beginObservingInsertion(self.field.value, targetPID: nil, learningRecording: audio)
        self.field.value = "Pichi"
        self.field.selection = NSRange(location: self.field.value.utf16.count, length: 0)
        tracker.observe(self.field.snapshot())
        self.clock.advance(.seconds(3))
        await tracker.settleCorrections()
        let row = try XCTUnwrap(panel.presentedSessions.first)
        let receipt = try XCTUnwrap(row.savedCorrection)
        XCTAssertTrue(receipt.wasAlreadyPresent)
        XCTAssertEqual(worker.pendingCount, 1)
        panel.setArchiveWarning("Fixture warning", receiptID: receipt.id)
        self.confirmationDate.addTimeInterval(90)
        self.mayExtract = true
        worker.activityDidEnd()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while row.savedCorrection?.audioWasSaved != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = await store.allProfiles()
        XCTAssertEqual(before.flatMap(\.enrollments).compactMap(\.originalAudioID), [receipt.id])
        XCTAssertEqual(row.savedCorrection?.audioWasSaved, true)
        self.confirmationDate.addTimeInterval(520)
        row.undoSavedCorrection()
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < end { await Task.yield() }
        XCTAssertTrue(row.didUndoSavedCorrection)
        XCTAssertFalse(row.isUndoExpired)
        let after = await store.allProfiles()
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(self.entries, [entry])
    }

    func testRepeatsAndOneUndo() async throws {
        self.insert("пи чи, ПИ ЧИ и пи чи. Хпи чи", prefix: "пи чи: ", suffix: " (пи чи)")
        let edited = "пи чи: Pichi, ПИ ЧИ и пи чи. Хпи чи (пи чи)"
        self.edit(edited, caret: 12)
        await self.finish()
        self.assertSaved()
        XCTAssertEqual(self.field.writes, 1)
        XCTAssertEqual(self.field.value, "пи чи: Pichi, Pichi и Pichi. Хпи чи (пи чи)")
        XCTAssertEqual(self.field.selection, .init(location: 12, length: 0))
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        row.undoSavedCorrection()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < limit { await Task.yield() }
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.field.value, edited)
        XCTAssertEqual(self.field.writes, 2)
        XCTAssertEqual(self.shown, 1)
    }

    func testUndoClickWaitsForIdleAndKeepsANewerEdit() async throws {
        for changed in [false, true] {
            self.tracker.cancel()
            self.panel.dismiss()
            self.field.secondsSinceLastInput = .infinity
            self.insert("Orbis and Orbis.")
            self.edit("Orbit and Orbis.", caret: 5)
            await self.finish()
            XCTAssertEqual(self.field.value, "Orbit and Orbit.")
            let row = try XCTUnwrap(self.panel.presentedSessions.first)
            self.field.secondsSinceLastInput = 0
            row.undoSavedCorrection()
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while !self.entries.isEmpty, ContinuousClock.now < limit { await Task.yield() }
            for _ in 0..<20 { await Task.yield() }
            await self.finish(.milliseconds(349))
            XCTAssertEqual(self.field.value, "Orbit and Orbit.")
            if changed { self.edit("Orbit and Orbit. New") }
            self.field.secondsSinceLastInput = 0.4
            await self.finish(.milliseconds(1))
            XCTAssertEqual(self.field.value, changed ? "Orbit and Orbis. New" : "Orbit and Orbis.")
        }
    }

    func testManualRestoreAlsoRollsBackRepeats() async {
        self.insert("пиччи, ПИЧЧИ.")
        self.edit("Pichi, ПИЧЧИ.", caret: 5)
        await self.finish()
        XCTAssertEqual(self.field.value, "Pichi, Pichi.")
        self.edit("пиччи, Pichi.", caret: 5)
        await self.finish()
        XCTAssertEqual(self.field.value, "пиччи, ПИЧЧИ.")
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.shown, 1)
    }

    func testSecureDisabledAndProfileChange() async {
        self.field.secure = true
        self.insert("пиччи")
        self.edit("Pichi")
        await self.finish()
        self.field.secure = false
        SettingsStore.shared.automaticDictionaryLearningEnabled = false
        self.insert("пиччи")
        self.edit("Pichi")
        await self.finish()
        SettingsStore.shared.automaticDictionaryLearningEnabled = true
        self.insert("пиччи")
        self.edit("Pichi")
        await self.tracker.prepareForPrivateProfileTransition()
        await self.finish()
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.shown, 0)
    }

    func testCommonWordDoesNotBecomeRule() async {
        self.insert("пить")
        self.edit("Pichi")
        await self.finish()
        self.assertSaved()
        XCTAssertEqual(self.entries.first?.triggers, [])
        XCTAssertEqual(self.panel.presentedSessions.first?.savedCorrection?.protectedSpelling, true)
        XCTAssertEqual(ASRService.applyCustomDictionary("Время пить воду"), "Время пить воду")
    }

    func testASelectionNotificationBeforeTheValueDoesNotOverwriteTheNextEdit() async {
        self.insert("Orbis and Orbis.")
        self.edit("Orbit and Orbis.", caret: 5)
        self.edit("Orbit and Orbis.", caret: 0)
        await self.finish(.milliseconds(299))
        XCTAssertEqual(self.field.writes, 0)
        self.edit("Orbit and Orbits.", caret: 15)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit and Orbits.")
        XCTAssertEqual(self.field.writes, 0)
    }

    func testBothValueAndCaretCanBeStaleAfterTheNextKeystroke() async {
        self.insert("Orbis and Orbis.")
        self.edit("Orbit and Orbis.", caret: 5)
        self.field.secondsSinceLastInput = 0.02
        await self.finish()
        XCTAssertEqual(self.field.writes, 0)
        self.edit("Orbit and Orbits.", caret: 15)
        self.field.secondsSinceLastInput = 1
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit and Orbits.")
        XCTAssertEqual(self.field.writes, 0)
    }

    func testDelayedConfirmationIsConsumedOnceAndLaterEditsStillWork() async {
        self.insert("Orbis and Orbis.")
        self.field.response = .falseSuccess
        self.edit("Orbit and Orbis.", caret: 5)
        await self.finish()
        await self.finish(.milliseconds(300))
        self.edit("Orbit and Orbit.", caret: 5)
        await self.finish(.milliseconds(400))
        self.field.response = .applied
        self.edit("Orbita and Orbit.", caret: 6)
        await self.finish()
        XCTAssertEqual(self.field.writes, 2)
        XCTAssertEqual(self.field.value, "Orbita and Orbita.")
        XCTAssertEqual(self.entries.map(\.replacement), ["Orbita"])
    }

    func testImmediateEditorReactionCannotCreateARepeatLoop() async {
        self.insert("Orbis and Orbis.")
        self.edit("Orbit and Orbis.", caret: 5)
        await self.finish()
        await self.finish(.milliseconds(40))
        self.field.secondsSinceLastInput = 0.4
        self.edit("Orbitx and Orbit.", caret: 6)
        self.field.secondsSinceLastInput = 1
        await self.finish()
        XCTAssertEqual(self.field.writes, 1)
        XCTAssertEqual(self.field.value, "Orbitx and Orbit.")
        self.assertSaved("Orbit")
        self.edit("Orbitax and Orbit.", caret: 6)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbitax and Orbitax.")
        XCTAssertEqual(self.field.writes, 2)
        XCTAssertEqual(self.entries.map(\.replacement), ["Orbitax"])
    }

    func testUnavailableEditorAndStaleAcknowledgement() async {
        for response in CorrectionTestField.Response.allCases {
            self.field.response = response
            let writes = self.field.writes, notices = self.shown
            self.insert("пиччи пиччи")
            self.edit("Pichi пиччи", caret: 5)
            await self.finish()
            for _ in 0..<20 where response != .missingEvent { self.tracker.observe(self.field.snapshot()) }
            await self.finish()
            XCTAssertEqual(self.field.writes, writes + 1, "\(response)")
            XCTAssertEqual(self.shown, notices + 1, "\(response)")
            XCTAssertEqual(self.panel.presentedSessions.last?.repeatFailed, [.falseSuccess, .rejected, .normalized].contains(response))
        }
    }

    func testAutocorrectPasteAndOutsideText() async {
        self.insert("пиччи", prefix: "до ", suffix: " после")
        self.edit("снаружи пиччи после", caret: 7)
        await self.finish()
        XCTAssertEqual(self.shown, 0)
        self.edit("снаружи Pichi после", caret: 13)
        await self.finish()
        self.assertSaved()
        self.insert("пи чи")
        self.edit("Pichi")
        await self.finish()
        XCTAssertEqual(self.entries.first?.triggers, ["пиччи", "пи чи"])
        self.insert("пиччи")
        self.edit("вот совершенно другой текст из буфера")
        await self.finish()
        XCTAssertEqual(self.shown, 2)
    }

    func testRejectedEditsNeverOpenAPanel() async {
        for (from, to) in [("привет", "привет всем"), ("привет", "привет!"), ("привет", ""),
                           ("слово", "слова"), ("26", "27"), ("мы будем дома", "теперь надо уходить"),
                           ("Orbit", "Orbit Desk"), ("Orbit Desk", "Orbit"), ("Orbit", "Orbit\n")] {
            self.insert(from)
            self.edit(to)
            await self.finish()
            XCTAssertEqual(self.shown, 0, "\(from) -> \(to)")
            XCTAssertTrue(self.entries.isEmpty)
            XCTAssertEqual(self.field.writes, 0)
        }
    }

    func testOverlayAndTextImportUpdateSpellingWithoutChangingBoostTerms() throws {
        let center = NotificationCenter.default
        var changes: [Notification.Name] = []
        let subscription = center.publisher(for: .dictionaryReplacementsDidChange)
            .merge(with: center.publisher(for: .parakeetVocabularyDidChange))
            .sink { changes.append($0.name) }
        defer { subscription.cancel() }
        let heard = "ёжиктест"
        XCTAssertEqual(ASRService.applyCustomDictionary(heard), heard)
        let row = AutomaticDictionaryTrainingSession(candidate: .init(heardText: heard, correctedText: "Ёжик"),
            asr: AppServices.shared.asr, audioLearning: self.learning)
        defer { row.cancel() }
        row.addOnlyCorrection()
        XCTAssertEqual(row.screen, .success)
        XCTAssertEqual(ASRService.applyCustomDictionary(heard), "Ёжик")
        XCTAssertEqual(changes, [.dictionaryReplacementsDidChange])

        let document = DictionaryTransferDocument(replacements: [.init(from: ["ёжикдва"], to: "Ёжик 2")], customWords: [])
        try DictionaryTransferService.shared.restore(document, mode: .merge)
        XCTAssertEqual(ASRService.applyCustomDictionary("ёжиктест ёжикдва"), "Ёжик Ёжик 2")
        XCTAssertEqual(changes, [.dictionaryReplacementsDidChange, .dictionaryReplacementsDidChange])
    }

    func testExplicitOverlaySaveRestoresOnlyTheRejectedPair() throws {
        let prefs = PrivateProfileDefaults.shared
        let key = "DictionaryRejectedSpellingsV1", comparison = "DictionaryNegativeComparisonEnabled"
        let old = prefs.data(forKey: key), enabled = prefs.object(forKey: comparison)
        defer {
            prefs.set(old, forKey: key)
            prefs.set(enabled, forKey: comparison)
            ASRService.invalidateDictionaryCache()
        }
        prefs.set(true, forKey: comparison)
        let word = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи", "пичии"], replacement: "Pichi")
        SettingsStore.shared.customDictionaryEntries = [word]
        ASRService.invalidateDictionaryCache()
        let store = DictionaryTextRejectionStore.shared
        for heard in word.triggers {
            XCTAssertTrue(store.remember(entryID: word.id, label: word.replacement, heard: heard))
        }
        XCTAssertEqual(ASRService.applyCustomDictionary("пиччи пичии"), "пиччи пичии")
        let row = AutomaticDictionaryTrainingSession(candidate: .init(heardText: "ПИЧЧИ", correctedText: "Pichi"),
            asr: AppServices.shared.asr,
            audioLearning: self.learning)
        defer { row.cancel() }
        row.addOnlyCorrection()
        XCTAssertFalse(row.hasError)
        XCTAssertEqual(self.entries, [word])
        let reloaded = DictionaryTextRejectionStore(defaults: prefs)
        XCTAssertFalse(reloaded.rejects(entryID: word.id, label: word.replacement, heard: "пиччи"))
        XCTAssertTrue(reloaded.rejects(entryID: word.id, label: word.replacement, heard: "пичии"))
        XCTAssertEqual(ASRService.applyCustomDictionary("пиччи пичии", rejections: reloaded), "Pichi пичии")
    }

    func testUnsentRepeatReturnsToWaitingUntilTheNextEdit() async {
        self.insert("Orbis and Orbis.")
        self.edit("Orbit and Orbis.", caret: 5)
        await self.finish(.seconds(2))
        self.field.nextSnapshotSelection = .init(location: 12, length: 0)
        await self.finish(.seconds(1))
        XCTAssertEqual(self.field.writes, 0)
        self.edit("Orbit and Orbis. More")
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit and Orbit. More")
        XCTAssertEqual(self.field.writes, 1)
        self.assertSaved("Orbit")
    }

    func testUndoCancelsDeferredRepetition() async throws {
        self.insert("пиччи, пиччи")
        self.edit("Pichi, пиччи", caret: 8)
        await self.finish()
        self.assertSaved()
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        row.undoSavedCorrection()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < limit { await Task.yield() }
        self.edit("Pichi, пиччи")
        await self.finish()
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.field.writes, 0)
        XCTAssertEqual(self.field.value, "Pichi, пиччи")
    }

    func testRestoringAfterTwoAcceptedEditsKeepsOriginalSpelling() async {
        self.insert("Orbis, ORBIS.")
        self.edit("Orbt, ORBIS.", caret: 4)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbt, Orbt.")
        // A person types this. Without a key it would be the answer of the program to our own write.
        self.field.secondsSinceLastInput = 0.1
        self.edit("Orbit, Orbt.", caret: 5)
        self.field.secondsSinceLastInput = 1
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit, Orbit.")
        self.field.secondsSinceLastInput = 0.1
        self.edit("Orbis, Orbit.", caret: 5)
        self.field.secondsSinceLastInput = 1
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbis, ORBIS.")
        XCTAssertEqual(self.field.writes, 3)
        XCTAssertTrue(self.entries.isEmpty)
    }

    func testRestoringByDeletingOneLetterAlsoRestoresRepeats() async {
        self.insert("Pich Pich")
        self.edit("Pichi Pich", caret: 5)
        await self.finish()
        XCTAssertEqual(self.field.value, "Pichi Pichi")
        self.edit("Pich Pichi", caret: 4)
        await self.finish()
        XCTAssertEqual(self.field.value, "Pich Pich")
        XCTAssertTrue(self.entries.isEmpty)
    }

    func testExplicitEditorAndTrainingOnlyConfirmTheSavedSpellings() async throws {
        let word = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи", "пичии", "пиччч"], replacement: "Pichi")
        let other = SettingsStore.CustomDictionaryEntry(triggers: ["ране"], replacement: "Zynoro")
        let root = self.directory
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let store = DictionaryTextRejectionStore(defaults: defaults)
        let service = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("negative.plist"), collectionEnabled: { true }),
            profiles: { [] },
            entries: { [word, other] },
            textRejections: store,
            enabled: { true })
        for entry in [word, other] {
            for alias in entry.triggers { XCTAssertTrue(store.remember(entryID: entry.id, label: entry.replacement, heard: alias)) }
        }
        let aliases = DictionaryTrainingSpellingPolicy.confirmed(accepted: word.triggers,
            attempts: ["ПИЧЧИ"],
            manual: ["пиччч"])
        XCTAssertTrue(service.confirm(word, spellings: aliases))
        XCTAssertFalse(store.rejects(entryID: word.id, label: word.replacement, heard: "пиччи"))
        XCTAssertFalse(store.rejects(entryID: word.id, label: word.replacement, heard: "пиччч"))
        XCTAssertTrue(store.rejects(entryID: word.id, label: word.replacement, heard: "пичии"))
        XCTAssertFalse(service.confirm(word, spellings: []))
        XCTAssertFalse(service.confirm(.init(triggers: word.triggers, replacement: word.replacement), spellings: word.triggers))
        XCTAssertTrue(service.confirm(word, spellings: word.triggers))
        XCTAssertFalse(store.rejects(entryID: word.id, label: word.replacement, heard: "пичии"))
        XCTAssertTrue(store.rejects(entryID: other.id, label: other.replacement, heard: "ране"))
        let hit = DictionaryHistoryReplacement(id: UUID(),
            entryID: word.id,
            label: word.replacement,
            heard: "previous",
            location: 0,
            length: 5,
            kind: .textRule,
            ruleInput: "пиччи")
        let job = try XCTUnwrap(service.enqueue(hit, corrected: "other", profile: PrivateProfileStorage.current))
        XCTAssertTrue(service.confirm(word, spellings: ["пиччи"]))
        let saved = await job.value
        XCTAssertFalse(saved)
        XCTAssertFalse(store.rejects(entryID: word.id, label: word.replacement, heard: "пиччи"))
        let retained = await service.remember(hit, corrected: "Pichi Voice", profile: PrivateProfileStorage.current)
        XCTAssertFalse(retained)
        await service.prepareForPrivateProfileTransition()
    }

    func testImportAndAPISyncDoNotRestoreRejectedSpelling() async throws {
        let word = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи"], replacement: "Pichi")
        let prefs = PrivateProfileDefaults.shared
        let key = "DictionaryRejectedSpellingsV1", previous = prefs.data(forKey: key)
        defer { prefs.set(previous, forKey: key) }
        let store = DictionaryTextRejectionStore.shared
        XCTAssertTrue(store.remember(entryID: word.id, label: word.replacement, heard: "пиччи"))
        let doc = DictionaryTransferDocument(replacements: [.init(from: word.triggers, to: word.replacement)], customWords: [])
        for mode in [DictionaryTransferImportMode.merge, .replace] {
            let state = try DictionaryTransferService.importState(document: doc,
                mode: mode,
                currentReplacements: [word],
                currentCustomWords: [])
            SettingsStore.shared.customDictionaryEntries = state.replacements
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(self.entries, [word])
            XCTAssertEqual(ASRService.applyCustomDictionary("пиччи"), "пиччи")
        }
        let body = Data(#"{"mode":"replace","entries":[{"triggers":["пиччи"],"replacement":"Pichi"}]}"#.utf8)
        let response = await DictionaryAPIController().handle(.init(method: "POST",
            path: "/v1/dictionary/replacements",
            query: [:],
            headers: ["content-type": "application/json"],
            body: body))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(self.entries, [word])
        XCTAssertTrue(store.rejects(entryID: word.id, label: word.replacement, heard: "пиччи"))
        XCTAssertEqual(ASRService.applyCustomDictionary("пиччи"), "пиччи")
    }
}
#endif
