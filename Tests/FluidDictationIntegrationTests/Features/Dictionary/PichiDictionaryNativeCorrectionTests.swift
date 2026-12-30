import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import WebKit
import XCTest

#if DEBUG
@MainActor
private final class NativeCorrectionEditor: DictionaryCorrectionEditor {
    let read: () -> String
    let write: (String, NSRange) -> Void
    var selection: NSRange
    init(_ text: String, read: @escaping () -> String, write: @escaping (String, NSRange) -> Void) {
        self.read = read
        self.write = write
        self.selection = .init(location: text.utf16.count, length: 0)
    }
    func snapshot() -> DictionaryCorrectionSnapshot { .init(value: self.read(), selection: self.selection) }
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool {
        guard self.read() == plan.sourceText else { return false }
        self.write(plan.text, selection)
        self.selection = selection
        return self.read() == plan.text
    }
}

@MainActor
final class PichiDictionaryNativeCorrectionTests: XCTestCase {
    private let initial = "пиччи, Пиччи!"
    private let edited = "Pichi, Пиччи!"
    private let expected = "Pichi, Pichi!"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var worker = DictionaryAudioLearningService(store: PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("test.json")))
    private lazy var panel = DictionaryCorrectionOverlayController(audioLearning: self.worker, presentsPanel: false)
    private let clock = CorrectionTestClock()

    override func setUp() async throws {
        try await super.setUp()
        let settings = SettingsStore.shared
        let old = settings.customDictionaryEntries, enabled = settings.automaticDictionaryLearningEnabled
        let onboarding = settings.onboardingCompleted
        settings.onboardingCompleted = true
        settings.automaticDictionaryLearningEnabled = true
        settings.customDictionaryEntries = []
        self.addTeardownBlock { @MainActor [self] in
            self.panel.concealPrivatePresentation()
            await self.worker.prepareForPrivateProfileTransition()
            settings.customDictionaryEntries = old
            settings.automaticDictionaryLearningEnabled = enabled
            settings.onboardingCompleted = onboarding
            ASRService.invalidateDictionaryCache()
            try? FileManager.default.removeItem(at: self.directory)
        }
    }

    private func exercise(_ editor: NativeCorrectionEditor, edit: () -> Void) async {
        let tracker = AutomaticDictionaryCorrectionTracker(editor: editor, learning: self.worker, overlay: self.panel, schedule: self.clock.schedule)
        tracker.beginObservingInsertion(self.initial, targetPID: nil)
        edit()
        editor.selection = .init(location: 5, length: 0)
        tracker.observe(editor.snapshot())
        self.clock.advance(.seconds(4))
        await tracker.settleCorrections()
        XCTAssertEqual(editor.read(), self.expected)
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, ["пиччи"])
        await tracker.prepareForPrivateProfileTransition()
    }

    private func delayedSelection() throws -> [NSRange] {
        let scope = NSRange(location: 0, length: self.edited.utf16.count)
        let caret = NSRange(location: 5, length: 0)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: self.edited,
            range: (self.edited as NSString).range(of: "Пиччи"),
            replacement: "Pichi"))
        var requests: [NSRange] = []
        XCTAssertEqual(plan.writeOnce(scope: scope,
            before: caret,
            after: caret,
            access: (true, true),
            read: { .init(value: self.edited, selection: caret) },
            select: { requests.append($0); return true },
            send: { _, _ in XCTFail("Unconfirmed selection"); return true }), .refused)
        XCTAssertEqual(requests, [scope, caret])
        return requests
    }

    func testDelayedSelectionInTextViewAndTextField() async throws {
        for field in [false, true] {
            let view = NSTextView(frame: .init(x: 0, y: 0, width: 420, height: 80))
            let control = NSTextField(string: self.edited)
            if field {
                view.isFieldEditor = true
                control.cell?.select(withFrame: control.bounds, in: control, editor: view, delegate: nil, start: 5, length: 0)
            } else {
                view.string = self.edited
            }
            XCTAssertEqual(view.string, self.edited)
            let delayed = try self.delayedSelection()
            try await Task.sleep(for: .milliseconds(30))
            for range in delayed { view.setSelectedRange(range) }
            XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
            view.insertText("x", replacementRange: view.selectedRange())
            XCTAssertEqual(view.string, "Pichix, Пиччи!")
            if field { control.cell?.endEditing(view) }
        }
    }

    func testTextView() async {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 450, height: 80))
        view.string = self.initial
        view.allowsUndo = true
        let editor = NativeCorrectionEditor(self.initial, read: { view.string }) { value, selection in
            view.insertText(value, replacementRange: .init(location: 0, length: view.string.utf16.count))
            view.setSelectedRange(selection)
        }
        await self.exercise(editor) { view.insertText("Pichi", replacementRange: .init(location: 0, length: 5)) }
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
    }

    func testTextField() async {
        let field = NSTextField(string: self.initial)
        let editor = NativeCorrectionEditor(self.initial, read: { field.stringValue }) { value, _ in field.stringValue = value }
        await self.exercise(editor) { field.stringValue = self.edited }
    }

    func testTextarea() async throws { try await self.exerciseWeb(contentEditable: false) }
    func testContentEditable() async throws { try await self.exerciseWeb(contentEditable: true) }

    private func exerciseWeb(contentEditable: Bool) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .init(x: 0, y: 0, width: 420, height: 140), configuration: configuration)
        defer { web.stopLoading() }
        let element = contentEditable ? "<div contenteditable id='field'></div>" : "<textarea id='field'></textarea>"
        web.loadHTMLString("<html><body>\(element)</body></html>", baseURL: nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while web.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let property = contentEditable ? "textContent" : "value"
        let js = "document.getElementById('field')." + property
        let initial = try await web.evaluateJavaScript(js + " = '\(self.initial)'") as? String
        XCTAssertEqual(initial, self.initial)
        // WebKit's DOM bridge is asynchronous. Feed the exact DOM event into the same
        // tracker as AX, then read the actual field back before claiming success.
        var value = initial ?? ""
        var planToApply: String?
        let editor = NativeCorrectionEditor(self.initial, read: { value }) { replacement, _ in
            planToApply = replacement
            value = replacement
        }
        let tracker = AutomaticDictionaryCorrectionTracker(editor: editor, learning: self.worker, overlay: self.panel, schedule: self.clock.schedule)
        defer { tracker.cancel() }
        tracker.beginObservingInsertion(self.initial, targetPID: nil)
        let observed = try await web.evaluateJavaScript(js + " = '\(self.edited)'; document.getElementById('field').dispatchEvent(new Event('input')); " + js)
        value = try XCTUnwrap(observed as? String)
        editor.selection = .init(location: 5, length: 0)
        tracker.observe(editor.snapshot())
        self.clock.advance(.seconds(4))
        await tracker.settleCorrections()
        let proposed = try XCTUnwrap(planToApply)
        let applied = try await web.callAsyncJavaScript("""
            const field = document.getElementById("field")
            if (field[property] !== expected) return false
            field[property] = updated
            field.dispatchEvent(new Event('input', {bubbles: true}))
            if (property === "value") field.setSelectionRange(5, 5)
            else {
                const range = document.createRange()
                range.setStart(field.firstChild, 5)
                range.collapse(true)
                const selection = window.getSelection()
                selection.removeAllRanges()
                selection.addRange(range)
            }
            return field[property] === updated
            """,
            arguments: ["property": property, "expected": self.edited, "updated": proposed],
            in: nil,
            contentWorld: .page)
        XCTAssertEqual(applied as? Bool, true)
        let text = try await web.evaluateJavaScript(js)
        XCTAssertEqual(text as? String, self.expected)
        let offset = try await web.evaluateJavaScript(contentEditable ? "getSelection().anchorOffset" : "document.getElementById('field').selectionStart")
        XCTAssertEqual(offset as? Int, 5)
        let delayed = try self.delayedSelection()
        let result = try await web.callAsyncJavaScript("""
            const field = document.getElementById("field")
            field[property] = original
            await new Promise(resolve => setTimeout(resolve, 30))
            for (const [start, end] of requests) {
                if (property === "value") field.setSelectionRange(start, end)
                else {
                    const r = document.createRange()
                    r.setStart(field.firstChild, start)
                    r.setEnd(field.firstChild, end)
                    const s = getSelection()
                    s.removeAllRanges()
                    s.addRange(r)
                }
            }
            if (property === "value") field.setRangeText("x")
            else {
                const r = getSelection().getRangeAt(0)
                r.deleteContents()
                r.insertNode(document.createTextNode("x"))
            }
            return field[property]
            """,
            arguments: ["property": property, "original": self.edited, "requests": delayed.map { [$0.location, NSMaxRange($0)] }],
            in: nil,
            contentWorld: .page)
        XCTAssertEqual(result as? String, "Pichix, Пиччи!")
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, ["пиччи"])
    }

    func testListFitsWholeRowsUntilScrollingIsNecessary() {
        let height = DictionaryCorrectionOverlayGroupView.listHeight
        XCTAssertEqual(height([93, 108, 93, 93, 93], 420), 390)
        XCTAssertEqual(height([120, 90], 400), 211)
        XCTAssertEqual(height([470], 420), 420)
    }

    private func receipt(present: Bool, protected: Bool = false) -> DictionaryAudioLearningService.SavedCorrection {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["пиччи"], replacement: "Pichi")
        SettingsStore.shared.customDictionaryEntries = [entry]
        var receipt = DictionaryAudioLearningService.SavedCorrection(id: UUID(),
            entry: entry,
            heardText: "пиччи",
            correctedText: "Pichi",
            profile: PrivateProfileStorage.current,
            createdEntry: !present,
            wasAlreadyPresent: present,
            audioWasSaved: false)
        receipt.protectedSpelling = protected
        return receipt
    }

    func testUndoIsOfferedOnlyForWhatItCanTakeBack() throws {
        var isComplete = false, clicks = 0
        let present = self.receipt(present: true)
        self.panel.showSavedCorrection(present) { done in clicks += 1; done(isComplete) }
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertFalse(row.canUndo, "A word that was already there and nowhere replaced has nothing to undo")
        self.panel.setRepeated(receiptID: present.id)
        XCTAssertTrue(row.canUndo)
        XCTAssertTrue(row.undoesOnlyRepeats)
        row.undoSavedCorrection()
        XCTAssertTrue(row.isUndoIncomplete)
        XCTAssertFalse(row.didUndoSavedCorrection)
        XCTAssertTrue(row.canUndo)
        isComplete = true
        row.undoSavedCorrection()
        XCTAssertFalse(row.isUndoIncomplete)
        XCTAssertTrue(row.didUndoSavedCorrection)
        XCTAssertFalse(row.canUndo)
        XCTAssertEqual(row.successTitle, "Replacements undone")
        XCTAssertEqual(clicks, 2)

        self.panel.dismiss()
        self.panel.showSavedCorrection(self.receipt(present: false))
        let added = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertTrue(added.canUndo)
        XCTAssertFalse(added.undoesOnlyRepeats)
    }

    func testAWordThatWasThereIsNeverCalledSaved() {
        XCTAssertEqual(self.receipt(present: true).noticeStatus, "Already in Dictionary")
        XCTAssertEqual(self.receipt(present: true, protected: true).noticeStatus, "Already in Dictionary")
        XCTAssertEqual(self.receipt(present: false, protected: true).noticeStatus, "Word saved without automatic replacement.")
        var recorded = self.receipt(present: true, protected: true)
        recorded.audioWasSaved = true
        XCTAssertEqual(recorded.noticeStatus, "Word and audio saved without automatic replacement.")
    }

    func testAListOnceShortenedByALowFieldIsWholeAgainAtTheScreenEdge() {
        self.panel.state.maximumListHeight = 90
        // Without a size of its own the window stays closed.
        self.panel.showAtScreenEdge(NSPanel(), hostingView: NSView())
        XCTAssertEqual(self.panel.state.maximumListHeight, 420)
    }

    func testARowSaysOnlyWhatTheTitleDoesNot() throws {
        typealias Receipt = DictionaryAudioLearningService.SavedCorrection
        func row(present: Bool = false, _ change: (inout Receipt) -> Void = { _ in }) throws -> AutomaticDictionaryTrainingSession {
            var receipt = self.receipt(present: present)
            change(&receipt)
            self.panel.dismiss()
            self.panel.showSavedCorrection(receipt) { $0(true) }
            return try XCTUnwrap(self.panel.presentedSessions.first)
        }
        let changes: [(inout Receipt) -> Void] = [{ $0.addedTrigger = "пиччи" }, { $0.audioWasSaved = true }]
        for change in changes {
            let plain = try row(change)
            XCTAssertTrue(plain.isNewlySaved)
            XCTAssertNil(plain.ownOutcome)
        }
        XCTAssertEqual(try row().ownOutcome, "Word saved. Audio clip not saved.")
        XCTAssertEqual(try row { $0.protectedSpelling = true }.ownOutcome, "Word saved without automatic replacement.")
        let present = try row(present: true)
        XCTAssertFalse(present.isNewlySaved, "The title must not say that this word was saved now")
        XCTAssertEqual(present.ownOutcome, "Already in Dictionary")
    }

    func testTheSmallButtonsOfARowWork() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        var saved = self.receipt(present: false)
        saved.addedTrigger = "пиччи"
        var undone = 0, confirmed: [UUID] = []
        self.panel.showSavedCorrection(saved) { done in undone += 1; done(true) }
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        let state = DictionaryCorrectionOverlayState()
        state.sessions = [row]
        let host = NSHostingView(rootView: self.group(state, language: "ru", scheme: .light, confirm: { confirmed.append($0) }))
        let window = NSPanel(contentRect: .init(x: -10000, y: -10000, width: 500, height: 200), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        func button(_ name: String) async throws -> NSObject {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while AccessibilityTree.element("DictionaryCorrection." + name, under: host) == nil, ContinuousClock.now < limit {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(AccessibilityTree.element("DictionaryCorrection." + name, under: host), name)
        }
        let undo = try await button("arrow.uturn.backward")
        let texts = AccessibilityTree.texts(under: host)
        for said in ["Сохранено в словарь", "Отменить сохранение", "Открыть словарь", "Готово"] { XCTAssertTrue(texts.contains(said), said) }
        XCTAssertTrue(AccessibilityTree.plainTexts("Вариант сохранён для следующих диктовок.", under: host).isEmpty, "The title has said it")
        AccessibilityTree.press(try await button("checkmark"))
        XCTAssertEqual(confirmed, [row.candidate.id])
        AccessibilityTree.press(undo)
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !row.didUndoSavedCorrection, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(row.didUndoSavedCorrection)
        XCTAssertEqual(undone, 1)
    }

    private func group(_ state: DictionaryCorrectionOverlayState, language: String, scheme: ColorScheme, confirm: @escaping (UUID) -> Void = { _ in }) -> some View {
        DictionaryCorrectionOverlayGroupView(state: state,
            onDismissAll: {},
            onDismissRow: { _ in },
            onConfirmRow: confirm,
            onDragBegan: {},
            onDragEnded: { _ in },
            onIgnore: { _ in },
            onFrequencyChange: { _ in },
            onDisableSuggestions: {},
            onLayout: {})
            .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
            .environment(\.colorScheme, scheme).environment(\.locale, Locale(identifier: language))
    }

    func testAWindowWithoutAFieldKeepsThePlaceItWasGiven() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800), size = CGSize(width: 500, height: 200)
        let frame = DictionaryCorrectionOverlayPlacement.edgeFrame
        XCTAssertEqual(frame(size, screen, CGPoint(x: 100, y: 500)), CGRect(x: 100, y: 300, width: 500, height: 200))
        XCTAssertEqual(frame(size, screen, nil), CGRect(x: 688, y: 588, width: 500, height: 200))
        XCTAssertTrue(screen.contains(frame(size, screen, CGPoint(x: 5000, y: -50))))
    }

    func testTheFirstPlaceWaitsForTheFieldButNotForLong() async throws {
        let geometry = DictionaryCorrectionEditorGeometry()
        XCTAssertFalse(geometry.isSettled)
        let settled = self.expectation(description: "The window may appear")
        settled.assertForOverFulfill = false
        geometry.refresh { if geometry.isSettled { settled.fulfill() } }
        XCTAssertFalse(geometry.isSettled, "The window must not appear before the first answer")
        await self.fulfillment(of: [settled], timeout: 10)
        geometry.reset()
        XCTAssertFalse(geometry.isSettled)
    }

    /// A newly attached SwiftUI view can yield a valid, entirely transparent PNG
    /// before the first display pass, even when its fitting size is already final.
    private func renderNotice(_ host: NSView) async throws -> NSBitmapImageRep {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let center = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)
            if (center?.alphaComponent ?? 0) > 0.1 { return image }
            guard ContinuousClock.now < deadline else {
                XCTFail("The correction panel never drew its background")
                return image
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testOverlayVariants() async throws {
        let output = ProcessInfo.processInfo.environment["PICHI_CORRECTION_EVIDENCE"].map { URL(fileURLWithPath: $0) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        let examples = [("пи чи", "Pichi"), ("чат джи пи ти", "ChatGPT"), ("орбид", "Орбит"), ("нод", "Node.js"),
                        ("сишарпп", "C#"), ("сиплюсс", "C++"), ("рд", "R&D"), ("лумаа", "Luma"),
                        ("эйпи", "API"), ("пиччи войс", "Pichi Voice"), ("зэноро", "Zynoro"), ("велорра", "Velora")]
        let entries = examples.map { SettingsStore.CustomDictionaryEntry(triggers: [$0.0], replacement: $0.1) }
        SettingsStore.shared.customDictionaryEntries = entries
        for language in ["ru", "en"] {
            for scheme in [ColorScheme.light, .dark] {
                for mode in ["new", "audio", "word", "existing", "protected", "protectedAudio", "readonly", "archive", "expired", "failed", "group", "repeated", "undoLeft"] {
                    self.panel.dismiss()
                    for index in 0..<(mode == "group" ? 12 : 1) {
                        let entry = entries[index], present = ["existing", "repeated", "undoLeft"].contains(mode)
                        var receipt = DictionaryAudioLearningService.SavedCorrection(id: UUID(),
                            entry: entry,
                            heardText: examples[index].0,
                            correctedText: entry.replacement,
                            profile: PrivateProfileStorage.current,
                            createdEntry: !present,
                            wasAlreadyPresent: present,
                            audioWasSaved: ["audio", "archive", "protectedAudio"].contains(mode),
                            savedAt: mode == "expired" ? .distantPast : Date())
                        receipt.protectedSpelling = mode.hasPrefix("protected")
                        if mode == "new" || mode == "group" { receipt.addedTrigger = examples[index].0 }
                        if mode == "failed" { self.panel.show(candidate: .init(heardText: "пи чи", correctedText: "Pichi")) { _ in } } else {
                            self.panel.showSavedCorrection(receipt) { $0(false) }
                            if ["repeated", "undoLeft"].contains(mode) { self.panel.setRepeated(receiptID: receipt.id) }
                            if mode == "undoLeft" { self.panel.presentedSessions.first?.undoSavedCorrection() }
                            if mode == "readonly" || index == 1 { self.panel.setRepeatWarning(true, receiptID: receipt.id) }
                            if mode == "expired" {
                                let row = try XCTUnwrap(self.panel.presentedSessions.first)
                                row.undoSavedCorrection()
                                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                                while row.isUndoingSavedCorrection, ContinuousClock.now < deadline { await Task.yield() }
                                XCTAssertTrue(row.isUndoExpired)
                                XCTAssertFalse(row.canUndo)
                                XCTAssertFalse(row.isSaveUndone)
                            }
                            if mode == "archive" {
                                self.panel.setArchiveWarning(AppLocalization.text("The correction is saved, but its audio example could not be stored.",
                                    locale: Locale(identifier: language)), receiptID: receipt.id)
                            }
                        }
                    }
                    let state = DictionaryCorrectionOverlayState()
                    state.sessions = self.panel.presentedSessions
                    XCTAssertEqual(state.sessions.count, mode == "group" ? 12 : 1)
                    let host = NSHostingView(rootView: self.group(state, language: language, scheme: scheme))
                    let window = NSPanel(contentRect: .init(x: -10000, y: -10000, width: 500, height: 560),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    // Do not make the nonactivating, off-screen test panel key.
                    // SwiftUI can suspend display of a window that was never ordered.
                    window.orderBack(nil)
                    defer { window.contentView = nil; window.close() }
                    for _ in 0..<3 {
                        host.layoutSubtreeIfNeeded()
                        window.setContentSize(host.fittingSize)
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertGreaterThan(host.bounds.height, 80)
                    let image = try await self.renderNotice(host)
                    let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    XCTAssertGreaterThan(data.count, 2_000)
                    if let output { try data.write(to: output.appendingPathComponent("\(language)-\(scheme)-\(mode).png")) }
                }
            }
        }
    }
}
#endif
