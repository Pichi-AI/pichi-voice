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
            recordAgain: { _ in }, openIntegrations: {}, openSettings: {}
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
