import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the dictation key works in the app's own text fields as it does in any other app, and says so
/// when no field can take the words.
@MainActor
final class OwnWindowDictationTests: XCTestCase {
    private let focus = TypingService.CapturedFocusTarget(
        pid: ProcessInfo.processInfo.processIdentifier, window: nil, element: AXUIElementCreateSystemWide()
    )

    /// Every editable text view and text field of the page, by the text it shows.
    private func editor(showing text: String, in host: PichiMeetingUIHost) throws -> NSTextView {
        if let view = host.descendants(NSTextView.self).first(where: { $0.isEditable && !$0.isFieldEditor && $0.string == text }) {
            XCTAssertTrue(host.window.makeFirstResponder(view))
            return view
        }
        let field = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && $0.stringValue == text }, host.dump())
        XCTAssertTrue(host.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        return editor
    }

    /// The production repeat route with an opaque AX handle and the offscreen window as the focus source.
    private func repeatWords(
        _ text: String, in window: NSWindow, duringProcessing: () -> Void = {}
    ) async -> TextDeliveryFailure? {
        let target = TypingService.RecordingTargetContext(
            id: UUID(), pid: self.focus.pid, bundleIdentifier: nil, window: nil, element: self.focus.element
        )
        let editor = DictationTextTarget.RepeatedEditor(window: window)
        await Task.yield()
        duringProcessing()
        let output = ContentView.routeRepeatedDictation(text, to: target) { words, focus in
            DictationTextTarget.deliver(words, recordingFocus: focus, repeatedEditor: editor, window: window) {
                $0.element === self.focus.element
            }
        }
        XCTAssertFalse(output.shouldTypeExternally)
        return output.failure
    }

    func testRepeatWritesOnceToAMarkedEditorButRefusesAnotherMarkedEditor() async throws {
        var answer = "Second"
        let host = PichiMeetingUIHost(VStack {
            TextEditor(text: .constant("First")).background(DictationTextTarget())
            TextEditor(text: Binding(get: { answer }, set: { answer = $0 })).background(DictationTextTarget())
        }, size: NSSize(width: 400, height: 300))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let second = try self.editor(showing: "Second", in: host)
        let first = try self.editor(showing: "First", in: host)
        let failure = await self.repeatWords("private", in: host.window) {
            XCTAssertTrue(host.window.makeFirstResponder(second))
        }
        XCTAssertEqual(failure, .targetUnavailable)
        XCTAssertEqual(first.string, "First")
        XCTAssertEqual(second.string, "Second")
        second.setSelectedRange(NSRange(location: 6, length: 0))
        let moved = await self.repeatWords("private", in: host.window) {
            second.setSelectedRange(NSRange(location: 0, length: 6))
        }
        XCTAssertEqual(moved, .targetUnavailable)
        let empty = await self.repeatWords("", in: host.window)
        XCTAssertEqual(empty, .emptyText)
        XCTAssertEqual(second.string, "Second")
        second.setSelectedRange(NSRange(location: 6, length: 0))
        let delivered = await self.repeatWords(" once", in: host.window)
        XCTAssertNil(delivered)
        XCTAssertEqual(second.string, "Second once")
        await host.settle { answer == "Second once" }
        XCTAssertEqual(answer, "Second once")
    }

    func testRepeatDoesNotOverwriteManualChangesOrFollowTheSharedFieldEditor() async throws {
        var word = "First"
        var replacement = "First manual"
        let host = PichiMeetingUIHost(VStack {
            TextField("", text: Binding(get: { word }, set: { word = $0 }))
                .dictionaryDictationInput(focused: true)
            TextField("", text: Binding(get: { replacement }, set: { replacement = $0 }))
                .dictionaryDictationInput(focused: true)
        }.environmentObject(AppServices.shared), size: NSSize(width: 400, height: 200))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let first = try self.editor(showing: word, in: host)
        let second = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.stringValue == replacement })
        let captured = DictationTextTarget.RepeatedEditor(window: host.window)
        let lost = DictationTextTarget.deliver("private", recordingFocus: self.focus, repeatedEditor: captured, window: host.window) { _ in false }
        XCTAssertEqual(lost, .targetUnavailable)
        XCTAssertEqual(first.string, word)
        let changed = await self.repeatWords("repeat", in: host.window) {
            first.insertText(" manual", replacementRange: first.selectedRange())
        }
        XCTAssertEqual(changed, .targetUnavailable)
        XCTAssertEqual(first.string, "First manual")
        // Match the contents and selection, so the control itself must still be checked.
        let selection = first.selectedRange()
        let switched = await self.repeatWords("private", in: host.window) {
            XCTAssertTrue(host.window.makeFirstResponder(second))
            (second.currentEditor() as? NSTextView)?.setSelectedRange(selection)
        }
        XCTAssertEqual(switched, .targetUnavailable)
        XCTAssertEqual(word, "First manual")
        XCTAssertEqual(replacement, "First manual")
        XCTAssertEqual(second.currentEditor()?.string, "First manual")
    }

    func testDictionaryReceivesOnlyTheRepeatThroughItsNativeEditor() async throws {
        var word = "Old word"
        var phrases = "Old phrase"
        let host = PichiMeetingUIHost(VStack {
            TextField("", text: Binding(get: { word }, set: { word = $0 }))
                .textFieldStyle(.plain)
                .dictionaryDictationInput(focused: true)
            TextEditor(text: Binding(get: { phrases }, set: { phrases = $0 }))
                .dictionaryDictationInput(focused: true)
        }.environmentObject(AppServices.shared), size: NSSize(width: 400, height: 260))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        for original in [word, phrases] {
            let editor = try self.editor(showing: original, in: host)
            editor.setSelectedRange(NSRange(location: 0, length: 3))
            XCTAssertNil(DictationTextTarget.deliver("live", recordingFocus: self.focus, window: host.window) { _ in true })
            XCTAssertEqual(editor.string, original, "The field already has its own live finalText subscriber")
            let failure = await self.repeatWords("New", in: host.window)
            XCTAssertNil(failure)
            XCTAssertEqual(editor.string, original.replacingOccurrences(of: "Old", with: "New"))
        }
        await host.settle { word == "New word" && phrases == "New phrase" }
        XCTAssertEqual(word, "New word")
        XCTAssertEqual(phrases, "New phrase")
    }

    func testRepeatCannotSilentlySkipAnUnmarkedField() async throws {
        let host = PichiMeetingUIHost(VStack {
            TextField("", text: .constant("Dictionary")).dictionaryDictationInput(focused: true)
            TextEditor(text: .constant("Own")).padding(20)
        }.environmentObject(AppServices.shared), size: NSSize(width: 400, height: 200))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let marker = try XCTUnwrap(host.descendants(DictionaryRepeatTarget.Marker.self).first)
        XCTAssertNil(marker.hitTest(NSPoint(x: 1, y: 1)))
        let editor = try self.editor(showing: "Own", in: host)
        let failure = await self.repeatWords("private", in: host.window)
        XCTAssertEqual(failure, .noEditableTarget)
        XCTAssertEqual(editor.string, "Own")
    }

    func testFeedbackMessageTakesDictationAtTheCursor() async throws {
        let model = FeedbackFormModel(delivery: .email("hello@example.com")) { _, _, _ in true }
        model.message = "It stops"
        let host = PichiMeetingUIHost(FeedbackView(model: model), size: NSSize(width: 700, height: 900))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let editor = try self.editor(showing: "It stops", in: host)
        editor.setSelectedRange(NSRange(location: 8, length: 0))

        XCTAssertNil(DictationTextTarget.deliver(" after a call", recordingFocus: self.focus, window: host.window) { _ in true })
        await host.settle { model.message == "It stops after a call" }
        XCTAssertEqual(model.message, "It stops after a call")
    }

    func testSurveyAnswerTakesDictation() async throws {
        let model = PichiSurveyPromptModel(prompt: .crash)
        model.text = "I was"
        let host = PichiMeetingUIHost(PichiSurveyPromptView(model: model), size: NSSize(width: 560, height: 420))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let editor = try self.editor(showing: "I was", in: host)
        editor.setSelectedRange(NSRange(location: 5, length: 0))

        XCTAssertNil(DictationTextTarget.deliver(" exporting", recordingFocus: self.focus, window: host.window) { _ in true })
        await host.settle { model.text == "I was exporting" }
        XCTAssertEqual(model.text, "I was exporting")
    }

    /// The composer is a text field, so the words go through the window's shared field editor.
    func testCommandComposerTakesDictation() async throws {
        let host = PichiMeetingUIHost(
            CommandModeView(service: CommandModeService(), isActive: true).environmentObject(AppServices.shared),
            size: NSSize(width: 980, height: 680)
        )
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let composer = host.descendants(NSTextField.self).filter(\.isEditable).first { field in
            host.window.makeFirstResponder(field) && (field.currentEditor() as? NSTextView).map(DictationTextTarget.accepts) == true
        }
        let editor = try XCTUnwrap(composer?.currentEditor() as? NSTextView, host.dump())
        editor.selectAll(nil)

        XCTAssertNil(DictationTextTarget.deliver("List my downloads", recordingFocus: self.focus, window: host.window) { _ in true })
        XCTAssertEqual(editor.string, "List my downloads", "The words wait in the composer until they are sent")
    }

    /// The fields of a meeting: its name, a paragraph being corrected, and the search of the list.
    func testMeetingFieldsTakeDictation() async throws {
        let size = NSSize(width: 700, height: 500)
        let title = PichiMeetingUIHost(Text("Weekly").editableTitle("Weekly", id: "meeting") { _ in }, size: size)
        defer { title.close() }
        await title.settle()
        let menu = try XCTUnwrap(title.contextMenu(at: NSPoint(x: size.width / 2, y: size.height / 2)), title.dump())
        menu.performActionForItem(at: 0)
        await title.settle(timeout: 2) { title.textView(showing: "Weekly", editable: true) != nil }

        let paragraph = PichiMeetingUIHost(CorrectableTranscriptText(text: "First words", identity: "first", status: .constant(nil)) { _, _ in nil }, size: size)
        defer { paragraph.close() }
        await paragraph.settle(timeout: 2) { paragraph.transcript(showing: "First words") != nil }
        _ = try await paragraph.openCorrection(of: "First", in: try XCTUnwrap(paragraph.transcript(showing: "First words"), paragraph.dump()))

        let actions = MeetingHomeActions(
            openMeeting: { _ in }, startRecording: {}, retry: { _ in }, revealAudio: { _ in }, exportAudio: { _ in },
            exportTranscript: { _, _ in }, requestAudioDeletion: { _ in }, requestDeletion: { _ in }, rename: { _, _ in },
            recordAgain: { _ in }, openIntegrations: {}
        )
        let list = MeetingHomeList(sessions: [PichiMeetingUIFixtures.session("Planning", state: .completed)], historyErrorMessage: nil,
                                   actionErrorMessage: nil, isLoading: false, isQuiescent: true, canStartRecording: true, actions: actions)
        let search = PichiMeetingUIHost(list, size: size)
        defer { search.close() }
        await search.settle(timeout: 0.5)

        for (host, text) in [(title, "Weekly"), (paragraph, "First"), (search, "")] {
            let editor = try self.editor(showing: text, in: host)
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            XCTAssertNil(DictationTextTarget.deliver(" spoken", recordingFocus: self.focus, window: host.window) { _ in true })
            XCTAssertEqual(editor.string, "\(text) spoken")
        }
    }

    func testWordsWithoutAPlaceAreReportedLikeInOtherApps() async throws {
        let model = FeedbackFormModel(delivery: .email("hello@example.com")) { _, _, _ in true }
        model.message = "Unchanged"
        let host = PichiMeetingUIHost(FeedbackView(model: model), size: NSSize(width: 700, height: 900))
        defer { host.close() }
        await host.settle(timeout: 0.5)

        host.window.makeFirstResponder(nil)
        XCTAssertEqual(DictationTextTarget.deliver("words", recordingFocus: self.focus, window: host.window) { _ in true }, .noEditableTarget)
        XCTAssertEqual(DictationTextTarget.deliver("words", recordingFocus: self.focus, window: nil) { _ in true }, .noEditableTarget)

        _ = try self.editor(showing: "Unchanged", in: host)
        XCTAssertEqual(DictationTextTarget.deliver("words", recordingFocus: self.focus, window: host.window) { _ in false }, .targetUnavailable,
                       "The cursor moved to another field while recording")
        XCTAssertEqual(DictationTextTarget.deliver("words", recordingFocus: nil, window: host.window) { _ in true }, .targetUnavailable)
        XCTAssertEqual(model.message, "Unchanged")
    }

    /// Dictionary fields and the first-run practice insert the result themselves.
    func testAFieldThatTakesTheResultItselfIsLeftAlone() async throws {
        let host = PichiMeetingUIHost(TextEditor(text: .constant("Own")).padding(20), size: NSSize(width: 400, height: 200))
        defer { host.close() }
        await host.settle(timeout: 0.5)
        let editor = try self.editor(showing: "Own", in: host)

        XCTAssertNil(DictationTextTarget.deliver("words", recordingFocus: self.focus, window: host.window) { _ in true })
        XCTAssertEqual(editor.string, "Own")
    }
}
