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
                for mode in ["new", "audio", "word", "existing", "protected", "protectedAudio", "readonly", "archive", "failed", "group"] {
                    self.panel.dismiss()
                    for index in 0..<(mode == "group" ? 12 : 1) {
                        let entry = entries[index]
                        var receipt = DictionaryAudioLearningService.SavedCorrection(id: UUID(),
                            entry: entry,
                            heardText: examples[index].0,
                            correctedText: entry.replacement,
                            profile: PrivateProfileStorage.current,
                            createdEntry: mode != "existing",
                            wasAlreadyPresent: mode == "existing",
                            audioWasSaved: ["audio", "archive", "protectedAudio"].contains(mode))
                        receipt.protectedSpelling = mode.hasPrefix("protected")
                        if mode == "new" || mode == "group" { receipt.addedTrigger = examples[index].0 }
                        if mode == "failed" { self.panel.show(candidate: .init(heardText: "пи чи", correctedText: "Pichi")) { _ in } } else {
                            self.panel.showSavedCorrection(receipt)
                            if mode == "readonly" || index == 1 { self.panel.setRepeatWarning(receiptID: receipt.id) }
                            if mode == "archive" {
                                self.panel.setArchiveWarning(AppLocalization.text("The correction is saved, but its audio example could not be stored.",
                                    locale: Locale(identifier: language)), receiptID: receipt.id)
                            }
                        }
                    }
                    let state = DictionaryCorrectionOverlayState()
                    state.sessions = self.panel.presentedSessions
                    XCTAssertEqual(state.sessions.count, mode == "group" ? 12 : 1)
                    let view = DictionaryCorrectionOverlayGroupView(state: state,
                        onDismissAll: {},
                        onDismissRow: { _ in },
                        onConfirmRow: { _ in },
                        onDragBegan: {},
                        onDragEnded: { _ in },
                        onIgnore: { _ in },
                        onFrequencyChange: { _ in },
                        onDisableSuggestions: {},
                        onLayout: {})
                        .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                        .environment(\.colorScheme, scheme).environment(\.locale, Locale(identifier: language))
                    let host = NSHostingView(rootView: view)
                    let window = NSPanel(contentRect: .init(x: -10000, y: -10000, width: 500, height: 560),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    defer { window.contentView = nil; window.close() }
                    for _ in 0..<3 {
                        host.layoutSubtreeIfNeeded()
                        window.setContentSize(host.fittingSize)
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertGreaterThan(host.bounds.height, 80)
                    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    XCTAssertGreaterThan(data.count, 2_000)
                    if let output { try data.write(to: output.appendingPathComponent("\(language)-\(scheme)-\(mode).png")) }
                }
            }
        }
    }
}
#endif
