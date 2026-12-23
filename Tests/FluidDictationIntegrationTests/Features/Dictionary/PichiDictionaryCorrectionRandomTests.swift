@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// A single in-memory store, with a counter at the actual dictionary persistence boundary.
private final class CorrectionDefaults: UserDefaults, @unchecked Sendable {
    private var payload: Data?
    private(set) var writes = 0
    override func data(forKey key: String) -> Data? { self.payload }
    override func set(_ value: Any?, forKey key: String) {
        self.payload = value as? Data
        self.writes += 1
    }
    func reset() { self.payload = nil; self.writes = 0 }
}

@MainActor
final class PichiDictionaryCorrectionRandomTests: XCTestCase {
    func testSeededCorrectionSequences() async throws {
        var seed: UInt64 = 0x2312_2026_5056
        func pick(_ size: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 32) % size
        }
        let settings = SettingsStore.shared
        let enabled = settings.automaticDictionaryLearningEnabled, completed = settings.onboardingCompleted
        settings.automaticDictionaryLearningEnabled = true
        settings.onboardingCompleted = true
        defer { settings.automaticDictionaryLearningEnabled = enabled; settings.onboardingCompleted = completed }
        let defaults = try XCTUnwrap(CorrectionDefaults(suiteName: nil))
        let memory = SettingsStore(defaults: defaults, initializeDesktop: false)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("samples.json"))
        var time = Date(timeIntervalSince1970: 1_000)
        let worker = DictionaryAudioLearningService(store: store, settings: memory, ownershipNow: { time }, canProcess: { false })
        let panel = DictionaryCorrectionOverlayController(audioLearning: worker, presentsPanel: false)
        let clock = CorrectionTestClock()
        let field = CorrectionTestField()
        let tracker = AutomaticDictionaryCorrectionTracker(editor: field, learning: worker, overlay: panel, schedule: clock.schedule)
        var notices = 0, changes = 0, attempts = 0, approvals = 0
        panel.onPresentation = { _ in notices += 1 }
        let positives = [("пиччи", "Pichi"), ("пи чи", "Pichi"), ("чат джи пи ти", "ChatGPT"), ("пичьи", "pichi.ai"),
                         ("питчи", "Pichi"), ("нодаа", "Node.js"), ("сиплюсс", "C++"), ("сишарпп", "C#")]
        let negatives = [("Orbit", "Orbit Desk"), ("Orbit Desk", "Orbit"), ("слово", "слова"), ("письмо", "письма"),
                         ("42", "43"), ("пример", "пример!"), ("кино", "кино завтра"), ("сегодня", "завтра")]
        var modes = [Int](repeating: 0, count: CorrectionTestField.Response.allCases.count)
        for iteration in 0..<5_000 {
            tracker.cancel()
            panel.dismiss()
            defaults.reset()
            notices = 0
            time.addTimeInterval(601)
            field.writes = 0
            field.focused = true
            let mode = pick(modes.count)
            field.response = CorrectionTestField.Response.allCases[mode]
            modes[mode] += 1
            let real = pick(4) != 0
            let (old, new) = real ? positives[pick(positives.count)] : negatives[pick(negatives.count)]
            let prefix = ["", "😀 ", "Тест: ", "До поля. "][pick(4)]
            let count = 1 + pick(5)
            let variants = (0..<count).map { _ in pick(2) == 0 ? old.uppercased() : old }
            let tail = ", " + variants.joined(separator: ", ") + ". X" + old + "Y"
            let original = old + tail
            field.value = prefix + original
            field.selection = NSRange(location: field.value.utf16.count, length: 0)
            tracker.beginObservingInsertion(original, targetPID: nil)
            field.value = prefix + new + tail
            field.selection = .init(location: (prefix + new).utf16.count, length: 0)
            tracker.observe(field.snapshot())
            for _ in 0..<pick(5) { tracker.observe(field.snapshot()) }
            let continuation = pick(6)
            switch continuation {
            case 0: field.value = ""; tracker.observe(field.snapshot())
            case 1:
                // A look into another program in the middle of the word finishes nothing.
                field.focused = false
                tracker.observe(field.snapshot())
                clock.advance(.seconds(4))
                await tracker.settleCorrections()
                XCTAssertEqual(defaults.writes, 0)
                field.focused = true
                tracker.observe(field.snapshot())
            case 2: tracker.finishForDictation()
            case 3: field.selection = .init(location: field.value.utf16.count, length: 0); tracker.observe(field.snapshot())
            default: clock.advance(.seconds(4))
            }
            await tracker.settleCorrections()
            if field.response != .missingEvent {
                for _ in 0..<pick(6) { tracker.observe(field.snapshot()) }
            }
            clock.advance(.seconds(4))
            await tracker.settleCorrections()
            let context = "seed=231220265056 case=\(iteration) mode=\(mode) continuation=\(continuation)"
            let entries = worker.dictionaryEntries
            if real { approvals += 1 }
            changes += defaults.writes
            attempts += field.writes
            guard defaults.writes == (real ? 1 : 0), notices == defaults.writes,
                  entries.count == defaults.writes, field.writes <= (real ? 1 : 0),
                  Set(entries.map { DictionaryCorrectionEditPolicy.identity($0.replacement) }).count == entries.count else {
                XCTFail("\(context) writes=\(defaults.writes), notices=\(notices), attempts=\(field.writes)")
                break
            }
            if real, continuation >= 3 {
                let successful = [.applied, .falseFailure, .missingEvent].contains(field.response)
                let expected = prefix + new + ", " + Array(repeating: new, count: count).joined(separator: ", ") + ". X" + old + "Y"
                XCTAssertEqual(field.writes, 1, context)
                if successful { XCTAssertEqual(field.value, expected, context) }
                XCTAssertEqual(panel.presentedSessions.last?.repeatFailed, !successful, context)
                XCTAssertEqual(entries.first?.triggers, [old], context)
            }
        }
        XCTAssertGreaterThan(approvals, 3_500)
        XCTAssertEqual(changes, approvals)
        XCTAssertLessThanOrEqual(attempts, approvals)
        XCTAssertTrue(modes.allSatisfy { $0 > 600 })
        print("CORRECTION_RANDOM seed=0x231220265056 iterations=5000 corrections=\(approvals) mutations=\(changes) writes=\(attempts) modes=\(modes)")
        await tracker.prepareForPrivateProfileTransition()
        panel.concealPrivatePresentation()
        await worker.prepareForPrivateProfileTransition()
    }
}
#endif
