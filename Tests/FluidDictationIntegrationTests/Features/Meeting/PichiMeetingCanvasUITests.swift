@testable import FluidVoice_Debug
import AppKit
import Combine
import SwiftUI
import XCTest

/// Pichi: the recording and result canvases, the speaker sheet and the recording pill as merged with the
/// parent's meeting interface. Transcript text, names and titles are user data; labels are never read.
@MainActor
final class PichiMeetingCanvasUITests: XCTestCase {
    // MARK: - Recording canvas

    func testConcealedRecordingShowsNeitherNotesNorTitleWhileAGuestRecordingDoes() async throws {
        let notesText = "Synthetic agenda"
        var guest = PichiMeetingUIFixtures.session("Guest call", state: .recording)
        guest.requiresEncryptedPersistence = true
        guest.profileOwnership = .guest
        guest.notes = notesText
        var account = guest
        account.id = UUID()
        account.profileOwnership = nil
        XCTAssertFalse(guest.isLocalContentConcealed, "A guest's encrypted recording stays readable on this Mac")
        XCTAssertTrue(account.isLocalContentConcealed)

        let choices = [PichiMeetingUIFixtures.event("Weekly sync", start: guest.startedAt),
                       PichiMeetingUIFixtures.event("Design review", start: guest.startedAt)]
        for dark in [false, true] {
            for session in [guest, account] {
                let notes = MeetingNotesModel { _, _ in throw CancellationError() }
                notes.show(session)
                // The canvas opens on Notes because this meeting was last left there.
                let canvas = MeetingRecordingCanvas(session: session, trackHealth: [:], liveTranscript: .empty, isStopping: false,
                                                    notes: notes, onStop: {}, calendarChoices: choices,
                                                    notesTabSessionID: .constant(session.id))
                let host = PichiMeetingUIHost(canvas, size: NSSize(width: 900, height: 700), dark: dark)
                defer { host.close() }
                let concealed = session.isLocalContentConcealed
                let editorShown = await host.settle(timeout: concealed ? 0.6 : 2) {
                    host.textView(showing: notesText, editable: true) != nil
                }
                if concealed {
                    XCTAssertFalse(editorShown, "dark \(dark): a concealed recording never shows its notes\n\(host.dump())")
                    XCTAssertTrue(host.popUpButtons().isEmpty, "dark \(dark): nor its calendar chip")
                } else {
                    XCTAssertTrue(editorShown, "dark \(dark): the notes tab shows the meeting's notes\n\(host.dump())")
                    let editor = host.textView(showing: notesText, editable: true) as? NSTextView
                    XCTAssertEqual(editor.map(DictationTextTarget.accepts), true, "dark \(dark): the dictation key writes into the notes")
                    if !PichiMeetingUIHost.menusMayBeDrawnInSwiftUI {
                        XCTAssertFalse(host.popUpButtons().isEmpty, "dark \(dark): the calendar chip offers the choices")
                    }
                }
            }
        }
    }

    // MARK: - Result canvas

    func testResultCanvasOffersUnknownParagraphsASpeakerAndEditsAKnownOne() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let session = self.sessionWithAnUnknownLastParagraph()
        let ada = try XCTUnwrap(session.speakers.first)
        let grace = try XCTUnwrap(session.speakers.last)
        let first = try XCTUnwrap(session.transcriptSegments.first)
        let unknown = try XCTUnwrap(session.transcriptSegments.last)
        XCTAssertNil(unknown.speakerID)
        let reading = MeetingTranscriptExporter.speakerPresentations(in: session)
        XCTAssertEqual(reading[first.id]?.participantID, ada.id, "The first paragraph reads as Ada's")
        XCTAssertNotNil(reading[unknown.id], "The unattributed words form a paragraph")
        XCTAssertNil(reading[unknown.id]?.participantID, "The last paragraph has no speaker")

        for dark in [false, true] {
            var reassigned: [([MeetingTranscriptSegmentID], SessionSpeakerID)] = []
            var edited: [([MeetingTranscriptTextEdit], SessionSpeakerID?)] = []
            let notes = MeetingNotesModel { _, _ in throw CancellationError() }
            let canvas = MeetingResultCanvas(
                session: session, isQuiescent: true, canUndo: false, notes: notes,
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in },
                onReassignSegments: { reassigned.append(($0, $1)) },
                onEditTranscriptSegments: { edited.append(($0, $1)); return nil },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil }, onClose: nil
            )
            let host = PichiMeetingUIHost(canvas, size: NSSize(width: 1000, height: 900), dark: dark)
            defer { host.close() }
            // The reading column lays its rows out lazily, beside their timestamps; wait for every row.
            let rendered = await host.settle(timeout: 3) {
                session.transcriptSegments.allSatisfy { self.isRowParagraph($0.text, in: host) }
            }
            XCTAssertTrue(rendered, "dark \(dark): the transcript shows each paragraph in its row\n\(host.dump())")

            // Only the unknown paragraph offers a speaker menu, in the band above its text: every speaker,
            // then a new one. Choosing a speaker reassigns that paragraph alone.
            let unknownText = try XCTUnwrap(self.paragraphField(unknown.text, in: host))
            let unknownFrame = host.frameInWindow(unknownText)
            // The buttons of a paragraph appear with the pointer on it.
            let assign = AppLocalization.text("Assign speaker to unknown paragraph")
            host.movePointer(to: host.center(of: unknownText))
            await host.settle(timeout: 1) { !host.centers(ofControlsLabelled: assign).isEmpty }
            let menus = host.centers(ofControlsLabelled: assign)
            XCTAssertEqual(menus.count, 1, "dark \(dark): one speaker menu, for the unknown paragraph\n\(host.dump())")
            let menu = try XCTUnwrap(menus.first)
            XCTAssertTrue(menu.y > unknownFrame.maxY && menu.y < unknownFrame.maxY + 44, "dark \(dark): \(menu) above \(unknownFrame)")
            let titles = host.chooseFromMenu(at: menu) { items in items.firstIndex { $0.title == grace.displayName } } ?? []
            XCTAssertTrue(titles.contains(ada.displayName) && titles.contains(grace.displayName), "\(titles)")
            XCTAssertEqual(titles.count, 3, "Both speakers and a new one: \(titles)")
            XCTAssertEqual(reassigned.map(\.0), [[unknown.id]], "Only the unknown paragraph is reassigned")
            XCTAssertEqual(reassigned.map(\.1), [grace.id])
            let knownText = try XCTUnwrap(self.paragraphField(first.text, in: host))
            let knownFrame = host.frameInWindow(knownText)
            host.movePointer(to: host.center(of: knownText))
            await host.settle(timeout: 0.3)
            XCTAssertFalse(host.centers(ofControlsLabelled: assign).contains { $0.y > knownFrame.maxY && $0.y < knownFrame.maxY + 44 },
                           "dark \(dark): a paragraph with a speaker has no speaker menu")

            // A word is corrected where it stands. The rest of its stored line stays.
            let field = try await host.openCorrection(of: "Hello", in: try XCTUnwrap(host.transcript(showing: first.text)))
            XCTAssertEqual(field.stringValue, "Hello")
            try host.type("Welcome", into: field)
            host.pressReturn()
            await host.settle(timeout: 1) { !edited.isEmpty }
            XCTAssertEqual(edited.map(\.0), [[.init(segmentID: first.id, text: "Welcome there.", expectedRevision: first.revision)]],
                           "dark \(dark): the save names the stored line and the revision it corrects")
            XCTAssertEqual(edited.map(\.1), [ada.id], "And the speaker the paragraph is shown under")
        }
    }

    /// Recorded without speaker labels, reading estimates no owner for unattributed words, and after a
    /// two-minute pause nothing continues the previous speaker into them.
    private func sessionWithAnUnknownLastParagraph() -> MeetingSession {
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed), unknownLast: true)
        session.speakerLabelsEnabled = false
        let last = session.transcriptSegments.count - 1
        session.transcriptSegments[last].start = MeetingMediaTime(value: 120_000, timescale: 1000)
        session.transcriptSegments[last].end = MeetingMediaTime(value: 121_500, timescale: 1000)
        session.transcriptSegments[last].nativeTiming = .init(start: 120, end: 121.5)
        return session
    }

    /// The canvas of a finished meeting that nobody edits in the test.
    private func resultCanvas(_ session: MeetingSession) -> MeetingResultCanvas {
        MeetingResultCanvas(
            session: session, isQuiescent: true, canUndo: false, notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
            onEditTranscriptSegments: { _, _ in nil }, onNameUnknownSegment: { _, _ in }, onUndo: { false },
            onRenameSession: { _ in }, onAssignSpeakers: { _ in nil }, onClose: nil
        )
    }

    private func openTranscript(_ session: MeetingSession, dark: Bool = false) async -> PichiMeetingUIHost {
        let host = PichiMeetingUIHost(self.resultCanvas(session), size: NSSize(width: 1000, height: 900), dark: dark)
        let rendered = await host.settle(timeout: 3) { session.transcriptSegments.allSatisfy { self.isRowParagraph($0.text, in: host) } }
        XCTAssertTrue(rendered, "dark \(dark): the transcript shows its paragraphs\n\(host.dump())")
        return host
    }

    func testTheRenameDialogOfAPageTakesNoEmptyTitle() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Planning", state: .completed))
        var renamed: [String] = []
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let host = PichiMeetingUIHost(MeetingResultCanvas(
            session: session, isQuiescent: true, canUndo: false, notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
            onEditTranscriptSegments: { _, _ in nil }, onNameUnknownSegment: { _, _ in }, onUndo: { false },
            onRenameSession: { renamed.append($0) }, onAssignSpeakers: { _ in nil }, onClose: nil
        ), size: NSSize(width: 1000, height: 900))
        defer { host.close() }
        let shown = await host.settle(timeout: 3) {
            session.transcriptSegments.allSatisfy { self.isRowParagraph($0.text, in: host) }
        }
        XCTAssertTrue(shown, host.dump())
        // The "More" menu ends the row of the title. It is drawn without a pop-up button.
        let menus = host.centers(ofControlsLabelled: AppLocalization.text("More transcript actions"))
        let more = try XCTUnwrap(menus.first, host.dump())
        let title = AppLocalization.text("Rename meeting…")
        let items = host.chooseFromMenu(at: more) { items in items.firstIndex { $0.title == title } }
        if items == nil, PichiMeetingUIHost.menusMayBeDrawnInSwiftUI { throw XCTSkip("This system draws the menu without AppKit") }
        let sheet = await host.presentedSheet()
        let alert = try XCTUnwrap(sheet, "The menu opens the dialog\n\(host.dump())")
        let field = try XCTUnwrap(PichiMeetingUIHost.allDescendants(NSTextField.self, in: alert.contentView).first { $0.isEditable })
        let button = try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert), PichiMeetingUIHost.describeButtons(in: alert))
        XCTAssertTrue(button.isEnabled)
        try host.type(" ", into: field)
        await host.settle(timeout: 2) { !button.isEnabled }
        XCTAssertFalse(button.isEnabled, "An empty title would close the dialog and change nothing")
        try host.type("Second round", into: field)
        await host.settle(timeout: 2) { button.isEnabled }
        button.performClick(nil)
        await host.settle(timeout: 2) { !renamed.isEmpty }
        XCTAssertEqual(renamed, ["Second round"])
    }

    /// Audio belongs to the paragraph under the pointer, so a long transcript does not repeat it on every row.
    func testParagraphButtonsAppearOnlyUnderThePointer() async throws {
        let session = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed)))
        let texts = session.transcriptSegments.map(\.text)
        for dark in [false, true] {
            let host = await self.openTranscript(session, dark: dark)
            defer { host.close() }
            /// The right half of the band above each paragraph, where its buttons are drawn.
            func bands() throws -> [NSRect] {
                try texts.map { text in
                    let frame = host.frameInWindow(try XCTUnwrap(self.paragraphField(text, in: host)))
                    return NSRect(x: 520, y: frame.maxY + 4, width: 440, height: 30)
                }
            }
            func shown() throws -> [Bool] { try bands().map { try host.hasInk(in: $0) } }
            // With keyboard navigation on, a Mac setting, every paragraph shows its buttons, since Tab must reach them.
            guard !NSApp.isFullKeyboardAccessEnabled else { XCTAssertEqual(try shown(), [true, true, true]); continue }
            XCTAssertEqual(try shown(), [false, false, false], "dark \(dark): nothing is repeated while the pointer is elsewhere")
            for index in texts.indices {
                let field = try XCTUnwrap(self.paragraphField(texts[index], in: host))
                host.movePointer(to: host.center(of: field))
                let expected = texts.indices.map { $0 == index }
                await host.settle(timeout: 1) { (try? shown()) == expected }
                XCTAssertEqual(try shown(), expected, "dark \(dark): only paragraph \(index) offers its buttons")
            }
            // The pointer goes from the text up to the buttons without losing them.
            let band = try XCTUnwrap(bands().last)
            host.movePointer(to: NSPoint(x: band.midX, y: band.midY))
            await host.settle(timeout: 0.3)
            XCTAssertEqual(try shown(), [false, false, true], "dark \(dark)")
        }
    }

    /// What the buttons of a paragraph do is also in its context menu.
    func testTheContextMenuOfAParagraphHasItsActions() async throws {
        let silent = self.sessionWithAnUnknownLastParagraph()
        for (session, hasAudio) in [(silent, false), (PichiMeetingUIFixtures.withFinalizedAudio(silent), true)] {
            let host = await self.openTranscript(session)
            defer { host.close() }
            for segment in session.transcriptSegments {
                let text = try XCTUnwrap(host.transcript(showing: segment.text))
                // The same menu opens beside the text and on a word of it.
                for point in [NSPoint(x: 400, y: host.frameInWindow(text).maxY + 14), try host.point(of: String(segment.text.prefix(3)), in: text)] {
                    let menu = try XCTUnwrap(host.contextMenu(at: point), "\(segment.text) has a context menu\n\(host.dump())")
                    let items = host.populate(menu)
                    func item(_ title: String) throws -> NSMenuItem {
                        try XCTUnwrap(items.first { $0.title == AppLocalization.text(title) }, "\(title) in \(items.map(\.title))")
                    }
                    XCTAssertTrue(try item("Edit text").isEnabled)
                    XCTAssertEqual(try item("Audio").isEnabled, hasAudio, "Only saved audio can be played")
                    // For words without a speaker this names a new one.
                    XCTAssertTrue(try item("Rename Speaker").isEnabled)
                    XCTAssertNotNil(try item("Reassign to").submenu)
                }
            }
        }
    }

    /// The menu opened on a word corrects that word. Opened beside the text it hands the words to the keyboard.
    func testEditTextInTheContextMenuOpensTheWordItWasAskedFor() async throws {
        let session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed))
        let host = await self.openTranscript(session)
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: "Let us start."))
        let aside = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: host.point(of: "Let", in: text), modifierFlags: [], timestamp: 0,
            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        func chooseEditText(at point: NSPoint, control: Bool = false) {
            let titles = host.chooseFromMenu(at: point, rightClick: !control, modifiers: control ? .control : []) { items in
                text.mouseMoved(with: aside) // The pointer passes other words on its way to the item.
                return items.firstIndex { $0.title == AppLocalization.text("Edit text") }
            }
            XCTAssertEqual(titles?.contains(AppLocalization.text("Edit text")), true, "The menu opened: \(titles ?? [])")
        }
        for (word, control) in [("start", false), ("us", true)] {
            chooseEditText(at: try host.point(of: word, in: text), control: control)
            await host.settle(timeout: 2) { host.correctionField != nil }
            XCTAssertEqual(host.correctionField?.stringValue, word)
            host.press(53, "\u{1b}")
            await host.settle(timeout: 1) { host.correctionField == nil }
            XCTAssertNil(host.correctionField, "Escape closes the field")
        }

        // A menu closed without a choice leaves no word behind for the next one.
        XCTAssertNotNil(host.chooseFromMenu(at: try host.point(of: "start", in: text), rightClick: true))
        await host.settle(timeout: 0.7)
        host.window.makeFirstResponder(nil)
        chooseEditText(at: NSPoint(x: 400, y: host.frameInWindow(text).maxY + 14))
        await host.settle(timeout: 2) { text.chosenRange != nil }
        XCTAssertEqual(text.chosenRange, NSRange(location: 0, length: 3), "The first word waits for the keyboard")
        XCTAssertNil(host.correctionField)
    }

    /// One field is open at a time, and its paragraph stays on its page until it closes.
    func testOneParagraphIsCorrectedAtATime() async throws {
        let session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed))
        let host = await self.openTranscript(session)
        defer { host.close() }
        let first = try XCTUnwrap(host.transcript(showing: "Hello there.")), second = try XCTUnwrap(host.transcript(showing: "Let us start."))
        let field = try await host.openCorrection(of: "Hello", in: first)
        try host.type("Draft", into: field)
        host.doubleClick(try host.point(of: "start", in: second), throughApplication: true)
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "Draft", "A double click elsewhere does not lose what was typed")
        XCTAssertEqual(second.chosenRange, (second.string as NSString).range(of: "start"), "The clicked word is only highlighted")

        host.window.makeFirstResponder(field)
        host.press(53, "\u{1b}")
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.correctionField, "Whoever went back to the first field forgot the other word")
        XCTAssertEqual(first.string, "Hello there.")
        let next = try await host.openCorrection(of: "start", in: second)
        XCTAssertEqual(next.stringValue, "start", "Then the next one opens")
        host.doubleClick(try host.point(of: "Hello", in: first), throughApplication: true)
        await host.settle(timeout: 2) { host.correctionField?.stringValue == "Hello" }
        XCTAssertEqual(host.correctionField?.stringValue, "Hello", "One double click is enough while nothing is typed")
    }

    /// The name of an unknown speaker belongs to the whole paragraph, however many words store it.
    func testAnUnknownParagraphIsNamedAsAWhole() async throws {
        var session = PichiMeetingUIFixtures.wordByWord(self.sessionWithAnUnknownLastParagraph())
        session.transcriptSegments[session.transcriptSegments.count - 1].text = "Agreed"
        var more = session.transcriptSegments[session.transcriptSegments.count - 1]
        more.id = UUID(); more.text = "again."
        more.start = MeetingMediaTime(value: 121_500, timescale: 1000); more.end = MeetingMediaTime(value: 122_000, timescale: 1000)
        more.nativeTiming = .init(start: 121.5, end: 122); more.nativeUnitID = "synthetic-more"
        session.transcriptSegments.append(more)
        let unknown = Array(session.transcriptSegments.suffix(2))
        var named: [([MeetingTranscriptSegmentID], String)] = []
        let canvas = MeetingResultCanvas(
            session: session, isQuiescent: true, canUndo: false, notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
            onNameUnknownSegment: { named.append(($0, $1)) }, onUndo: { false }, onRenameSession: { _ in },
            onAssignSpeakers: { _ in nil }, onClose: nil
        )
        let host = PichiMeetingUIHost(canvas, size: NSSize(width: 1000, height: 900))
        defer { host.close() }
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        await host.settle(timeout: 3) { host.transcript(showing: "Agreed again.") != nil }
        let text = try XCTUnwrap(host.transcript(showing: "Agreed again."), host.dump())
        let menu = try XCTUnwrap(host.contextMenu(at: NSPoint(x: 400, y: host.frameInWindow(text).maxY + 14)))
        let items = host.populate(menu)
        let rename = try XCTUnwrap(items.firstIndex { $0.title == AppLocalization.text("Rename Speaker") }, "\(items.map(\.title))")
        menu.performActionForItem(at: rename)

        let presented = await host.presentedSheet()
        let alert = try XCTUnwrap(presented, "The name is asked for at once, without a list of words")
        let field = try XCTUnwrap(PichiMeetingUIHost.allDescendants(NSTextField.self, in: alert.contentView).first(where: \.isEditable))
        try host.type("Grace", into: field)
        await host.settle(timeout: 0.3)
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert), PichiMeetingUIHost.describeButtons(in: alert)).performClick(nil)
        await host.settle(timeout: 1) { !named.isEmpty }
        XCTAssertEqual(named.map(\.0), [unknown.map(\.id)], "Every word of the paragraph")
        XCTAssertEqual(named.map(\.1), ["Grace"])
    }

    /// The name line of a paragraph holds a name. Without one the text starts right after the previous paragraph.
    func testAParagraphWithoutANameKeepsNoEmptyLine() async throws {
        let named = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Named", state: .completed))
        var unnamed = named
        unnamed.speakerLabelsEnabled = false
        unnamed.speakers = []
        let sources = [MeetingAudioTrackID(), MeetingAudioTrackID()]
        for index in unnamed.transcriptSegments.indices {
            unnamed.transcriptSegments[index].speakerID = nil
            unnamed.transcriptSegments[index].attributionState = .unassigned
            // Without names only another source starts another paragraph.
            unnamed.transcriptSegments[index].sourceTrackID = sources[index % 2]
        }
        func gaps(_ session: MeetingSession) async throws -> [CGFloat] {
            let host = await self.openTranscript(session)
            defer { host.close() }
            let frames = try session.transcriptSegments.map { host.frameInWindow(try XCTUnwrap(self.paragraphField($0.text, in: host))) }
            return zip(frames, frames.dropFirst()).map { $0.minY - $1.maxY }
        }
        let spacing = AppTheme.light.metrics.spacing
        for gap in try await gaps(named) {
            XCTAssertEqual(gap, spacing.xxl + 28 + spacing.sm, accuracy: 2, "A name has its line, hidden buttons add nothing to it")
        }
        for gap in try await gaps(unnamed) {
            XCTAssertLessThan(gap, spacing.xxl + 14, "Without a name there is no line")
            XCTAssertGreaterThanOrEqual(gap, spacing.xxl, "Paragraphs stay apart")
        }
    }

    private final class Availability: ObservableObject {
        @Published var canEdit = true
    }

    private struct AvailabilityCanvas: View {
        @ObservedObject var availability: Availability
        let canvas: (Bool) -> MeetingResultCanvas
        var body: some View { self.canvas(self.availability.canEdit) }
    }

    /// Another meeting's audio cleanup or save briefly holds every meeting. The open field stays with its
    /// text, saves nothing meanwhile, and saves the same text afterwards.
    func testOpenParagraphEditorKeepsItsTextWhileTheMeetingIsBusy() async throws {
        let profile = try PichiMeetingGuestProfile()
        defer { profile.restore() }
        let session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Planning", state: .completed))
        let first = try XCTUnwrap(session.transcriptSegments.first)
        let availability = Availability()
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }
        var saved: [String] = []
        let host = PichiMeetingUIHost(AvailabilityCanvas(availability: availability) { canEdit in
            MeetingResultCanvas(
                session: session, isQuiescent: false, canUndo: false, notes: notes, canEdit: canEdit,
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onEditTranscriptSegments: { edits, _ in saved += edits.map(\.text); return nil },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil }, onClose: nil
            )
        }, size: NSSize(width: 1000, height: 900))
        defer { host.close() }
        let rendered = await host.settle(timeout: 3) { self.isRowParagraph(first.text, in: host) }
        XCTAssertTrue(rendered, host.dump())
        let field = try await host.openCorrection(of: "there", in: try XCTUnwrap(host.transcript(showing: first.text)))
        try host.type("typed for a while", into: field)
        await host.settle(timeout: 0.2)

        availability.canEdit = false
        await host.settle(timeout: 0.4)
        XCTAssertNotNil(host.textView(showing: "typed for a while", editable: true), "The draft stays open\n\(host.dump())")
        host.pressReturn()
        await host.settle(timeout: 0.3)
        XCTAssertEqual(saved, [], "Save waits for the meeting")

        availability.canEdit = true
        await host.settle(timeout: 0.3)
        host.pressReturn()
        await host.settle(timeout: 1) { !saved.isEmpty }
        XCTAssertEqual(saved, ["Hello typed for a while."])
    }

    /// A row's text sits right of its timestamp column; the selectable copy of the whole transcript does not.
    private func isRowParagraph(_ text: String, in host: PichiMeetingUIHost) -> Bool {
        self.paragraphField(text, in: host).map { host.frameInWindow($0).minX > 60 } ?? false
    }

    /// The paragraph as the reading column shows it: a text whose words are corrected in place.
    private func paragraphField(_ text: String, in host: PichiMeetingUIHost) -> NSView? { host.transcript(showing: text) }

    // MARK: - Assign speakers sheet

    func testSpeakerSheetShowsTheOwnerTranslatedWithoutTurningTheMarkIntoAName() {
        var owner = MeetingSessionSpeaker(id: UUID(), displayName: "You", diarizationClusterID: nil, trackKind: .microphone,
                                          isLocalUser: true, identityCandidates: [])
        let guest = MeetingSessionSpeaker(id: UUID(), displayName: "Ada", diarizationClusterID: nil, trackKind: .microphone,
                                          isLocalUser: false, identityCandidates: [])
        var edits = MeetingSpeakerEdits(names: [:])
        XCTAssertEqual(edits.shownName(of: owner, language: .russian), "Вы")
        XCTAssertEqual(edits.shownName(of: guest, language: .russian), "Ada")
        // The field writes back what it shows; the saved marker must not become the typed name "Вы".
        edits.setShownName("Вы", of: owner, language: .russian)
        XCTAssertNil(edits.names[owner.id])
        // The letters of a name may spell the marker on the way; the field keeps what was typed.
        for typed in ["Y", "You", "Yous", "Youssef"] {
            edits.setShownName(typed, of: owner, language: .russian)
            XCTAssertEqual(edits.shownName(of: owner, language: .russian), typed)
        }
        XCTAssertEqual(edits.names[owner.id], "Youssef")
        // A name the person gave themself is theirs, even when it reads like the marker.
        owner.usesCustomDisplayName = true
        edits.names[owner.id] = "You"
        XCTAssertEqual(edits.shownName(of: owner, language: .russian), "You")
    }

    func testAFailedMeetingIsRenamedOnItsPageLikeAnyOther() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let session = PichiMeetingUIFixtures.session("Lost call", state: .failed)
        // The meeting window supplies the page's editor and the rename permission.
        // A standalone failure view would use the shared AppKit field editor.
        let page = TitlePage(.failed(session: session, message: "Synthetic failure"))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 700, height: 600))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: session.displayTitle, in: host, replacingWith: "Budget call")
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        XCTAssertFalse(editor.isFieldEditor)
        XCTAssertTrue(page.renamed.isEmpty)
        host.pressReturn()
        await host.settle(timeout: 1) { !page.renamed.isEmpty && editor.window == nil }
        XCTAssertEqual(page.renamed, ["Lost call: Budget call"])
        XCTAssertNil(editor.window, "Return ends the edit")
    }

    // MARK: - A title being typed

    private final class TitlePage: ObservableObject {
        @Published var state: MeetingTranscriptionCanvasState
        @Published var canRename = true
        var renamed: [String] = []
        init(_ state: MeetingTranscriptionCanvasState) { self.state = state }
    }

    private struct TitlePageCanvas: View {
        @ObservedObject var page: TitlePage
        let settings: SettingsStore
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingTranscriptionCanvas(
                setupDraft: .constant(MeetingTranscriptionSetupDraft(settings: self.settings)), state: self.page.state,
                applications: [], microphones: [], readiness: .checking, errorMessage: nil, notes: self.notes,
                onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
                onNameUnknownSegment: { _, _, _ in }, onUndoCorrection: { _ in false },
                onRenameSession: { self.page.renamed.append("\($0.title): \($1)") },
                onAssignSpeakers: { _, _ in nil }, canUndoCorrection: { _ in false }, isQuiescent: false,
                canRenameSession: { _ in self.page.canRename },
                onRepairSetup: {}, isRetrying: false, onCloseSelection: nil
            )
        }
    }

    func testRoomVideoWarnsThatCallMuteDoesNotControlTheMicrophone() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let mic = MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Synthetic")
        var draft = MeetingTranscriptionSetupDraft(settings: settings)
        draft.mode = .inRoom
        draft.chooseMicrophone(mic)
        let video = MeetingVideoWindow(
            id: 55,
            processID: 42,
            bundleID: "synthetic.browser",
            application: "Browser",
            title: "Call",
            generation: PrivateProfileStorage.current.generation,
            screenSelection: .window(startedMicros: 33)
        )
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }
        let canvas = MeetingTranscriptionCanvas(
            setupDraft: .constant(draft),
            windowVideo: .constant(video),
            state: .setup(isStarting: false, recentSession: nil),
            applications: [],
            microphones: [.init(identity: mic)],
            readiness: .checking,
            errorMessage: nil,
            notes: notes,
            onStart: { XCTFail("No automatic start") },
            onStop: {},
            onRetrySession: { _ in },
            onRevealAudio: { _ in },
            onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in true },
            onExportTranscript: { _, _, _ in },
            onReassignSegments: { _, _, _ in },
            onNameUnknownSegment: { _, _, _ in },
            onUndoCorrection: { _ in false },
            onRenameSession: { _, _ in },
            onAssignSpeakers: { _, _ in nil },
            canUndoCorrection: { _ in false },
            isQuiescent: true,
            onRepairSetup: {},
            isRetrying: false,
            onCloseSelection: nil
        )
        let host = PichiMeetingUIHost(canvas, size: NSSize(width: 550, height: 840))
        defer { host.close() }
        let warned = await host.settle(timeout: 3) {
            AccessibilityTree.element("meeting.setup.independentMicrophone", under: host.view) != nil
        }
        XCTAssertTrue(warned, host.dump())
    }

    func testLastMeetingKeepsTwoHourDurationVisible() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        var session = PichiMeetingUIFixtures.session("Call", state: .completed)
        session.endedAt = session.startedAt.addingTimeInterval(7384.7)
        var widths: [CGFloat] = []
        for title in ["Call", String(repeating: "Планирование поездки ", count: 10)] {
            session.title = title
            let page = TitlePage(.setup(isStarting: false, recentSession: session))
            let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 540, height: 820))
            defer { host.close() }
            func clock() -> NSObject? { AccessibilityTree.plainTexts("2:03:04", under: host.view).first }
            await host.settle(timeout: 2) { clock() != nil }
            let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: try XCTUnwrap(clock())))
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(host.view.bounds.contains(frame), "The whole duration should fit next to the title: \(frame)")
            widths.append(frame.width)
        }
        XCTAssertEqual(widths[0], widths[1], accuracy: 1, "A long title must not compress the clock")
    }

    /// Saving, transcription and the result replace each other while a person types the meeting's name. The field
    /// stays open with its text and its cursor, also when a page locks the title for a moment.
    func testMeetingTitleOwnsItsEditorAndEscapeDoesNotReopenADiscardedDraft() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let session = PichiMeetingUIFixtures.session("Call", state: .processing)
        let page = TitlePage(.stopping(session: session, trackHealth: [:], liveTranscript: .empty))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "Call", in: host, replacingWith: "План 🎙️")
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        XCTAssertFalse(editor.isFieldEditor, "A page change must not tear down the shared window editor")
        XCTAssertTrue(DictationTextTarget.accepts(editor))
        await host.settle(timeout: 0.2)
        page.state = .processing(session: session, stage: .transcribing)
        try await self.typeOn(" №2", after: "План 🎙️", in: host)
        let resumed = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        XCTAssertEqual(resumed.string, "План 🎙️ №2")
        XCTAssertFalse(resumed.isFieldEditor)
        XCTAssertTrue(DictationTextTarget.accepts(resumed))
        host.press(53, "\u{1b}")
        let closed = await host.settle(timeout: 1) { host.textView(showing: "План 🎙️ №2", editable: true) == nil }
        XCTAssertTrue(closed)
        page.canRename = false
        await host.settle(timeout: 0.15)
        page.canRename = true
        await host.settle(timeout: 0.2)
        XCTAssertNil(host.textView(showing: "План 🎙️ №2", editable: true))
        XCTAssertTrue(page.renamed.isEmpty)
    }

    func testMeetingTitleSelectsTheOriginalNameAndTabDoesNotBecomeText() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let name = "Встреча команды"
        let session = PichiMeetingUIFixtures.session(name, state: .processing)
        let page = TitlePage(.processing(session: session, stage: .transcribing))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800), dark: true)
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: name, in: host)
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        let selected = await host.settle(timeout: 1) { editor.selectedRange() == NSRange(location: 0, length: (name as NSString).length) }
        XCTAssertTrue(selected)
        editor.insertText("Встреча\r\n№2", replacementRange: editor.selectedRange())
        await host.settle(timeout: 0.2)
        XCTAssertEqual(editor.string, "Встреча №2")
        host.press(48, "\t")
        let closed = await host.settle(timeout: 1) { host.window.firstResponder !== editor }
        XCTAssertTrue(closed)
        XCTAssertFalse(editor.string.contains("\t"))
        XCTAssertTrue(page.renamed.isEmpty)
    }

    func testMeetingTitlePasteInTheMiddleKeepsCaretUndoAndRedo() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let session = PichiMeetingUIFixtures.session("АБ и команда", state: .processing)
        let page = TitlePage(.processing(session: session, stage: .transcribing))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "АБ и команда", in: host)
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.insertText("X\r\nY", replacementRange: editor.selectedRange())
        editor.breakUndoCoalescing()
        await host.settle(timeout: 0.2)
        XCTAssertEqual(editor.string, "АX YБ и команда")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
        let history = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(history.canUndo)
        history.undo()
        await host.settle(timeout: 0.2)
        XCTAssertEqual(editor.string, "АБ и команда")
        XCTAssertTrue(history.canRedo)
        history.redo()
        await host.settle(timeout: 0.2)
        XCTAssertEqual(editor.string, "АX YБ и команда")
        host.pressReturn()
        await host.settle(timeout: 1) { !page.renamed.isEmpty }
        XCTAssertEqual(page.renamed, ["АБ и команда: АX YБ и команда"])
    }

    func testMeetingTitleReopensOnlyInItsOwnWindowWhileAnotherIsEdited() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let session = PichiMeetingUIFixtures.session("Договор", state: .processing)
        let page = TitlePage(.processing(session: session, stage: .transcribing))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "Договор", in: host, replacingWith: "Черновик")
        await host.settle(timeout: 0.2)
        page.canRename = false
        await host.settle(timeout: 0.25)

        let second = PichiMeetingUIFixtures.session("Другое", state: .processing)
        let other = TitlePage(.processing(session: second, stage: .transcribing))
        let next = PichiMeetingUIHost(TitlePageCanvas(page: other, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { next.close() }
        await next.settle()
        try await self.openTitleField(showing: "Другое", in: next, replacingWith: "Ещё одно")
        let untouched = try XCTUnwrap(next.window.firstResponder as? NSTextView)
        let selection = NSRange(location: 1, length: 3)
        untouched.setSelectedRange(selection)
        page.canRename = true
        await host.settle(timeout: 0.4)
        let resumed = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        XCTAssertEqual(resumed.string, "Черновик")
        XCTAssertTrue(next.window.firstResponder === untouched)
        XCTAssertEqual(untouched.string, "Ещё одно")
        XCTAssertEqual(untouched.selectedRange(), selection)
        XCTAssertTrue(page.renamed.isEmpty)
        XCTAssertTrue(other.renamed.isEmpty)
    }

    func testATitleBeingTypedSurvivesTheEndOfTheTranscription() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Call", state: .processing))
        let page = TitlePage(.stopping(session: session, trackHealth: [:], liveTranscript: .empty))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "Call", in: host, replacingWith: "Plan for A")
        await host.settle(timeout: 0.2)

        page.state = .processing(session: session, stage: .transcribing)
        try await self.typeOn("da", after: "Plan for A", in: host)
        session.state = .completed
        page.canRename = false
        page.state = .result(session)
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.textView(showing: "Plan for Ada", editable: true), "A locked title is not edited\n\(host.dump())")
        page.canRename = true
        try await self.typeOn(" and Grace", after: "Plan for Ada", in: host)

        XCTAssertEqual(page.renamed, [], "Nothing is saved before Return")
        host.pressReturn()
        await host.settle(timeout: 1) { !page.renamed.isEmpty }
        XCTAssertEqual(page.renamed, ["Call: Plan for Ada and Grace"])
        page.state = .processing(session: session, stage: .transcribing)
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.textView(showing: "Plan for Ada and Grace", editable: true), "Return ended the edit")
    }

    func testATitleBeingTypedEndsWithItsPageOrItsFocus() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let session = PichiMeetingUIFixtures.session("Call", state: .processing)
        let other = PichiMeetingUIFixtures.session("Other", state: .failed)
        let elsewhere: [(MeetingTranscriptionCanvasState, String)] = [
            (.failed(session: other, message: "Synthetic failure"), "another meeting"),
            (.setup(isStarting: false, recentSession: nil), "the setup"),
        ]
        for (state, name) in elsewhere {
            let page = TitlePage(.processing(session: session, stage: .transcribing))
            let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
            defer { host.close() }
            await host.settle()
            try await self.openTitleField(showing: "Call", in: host, replacingWith: "Private name")
            await host.settle(timeout: 0.2)
            page.state = state
            await host.settle(timeout: 0.4)
            XCTAssertNil(host.textView(showing: "Private name", editable: true), "\(name) does not take the text\n\(host.dump())")
            page.state = .processing(session: session, stage: .transcribing)
            await host.settle(timeout: 0.4)
            XCTAssertNil(host.textView(showing: "Private name", editable: true), "Leaving for \(name) ended the edit")
            XCTAssertEqual(page.renamed, [])
        }

        let page = TitlePage(.stopping(session: session, trackHealth: [:], liveTranscript: .empty))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "Call", in: host, replacingWith: "Left behind")
        await host.settle(timeout: 0.2)
        host.window.makeFirstResponder(nil)
        await host.settle(timeout: 0.4)
        page.state = .processing(session: session, stage: .transcribing)
        await host.settle(timeout: 0.4)
        XCTAssertNil(host.textView(showing: "Left behind", editable: true), "Leaving the field ended the edit")
        XCTAssertEqual(page.renamed, [])
    }

    /// The field was opened right after Stop and nothing typed yet. It waits for the first key while the pages replace
    /// each other, and shows the automatic title instead of hiding it.
    func testAnUntouchedTitleFieldFollowsTheTitleOfEveryPage() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Meeting, 22 Dec, 04:46", state: .processing))
        session.defaultTitleBase = "Meeting"
        let shown = session.displayTitle
        XCTAssertNotEqual(shown, session.title, "Every page names the meeting without its date")
        let page = TitlePage(.stopping(session: session, trackHealth: [:], liveTranscript: .empty))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: shown, in: host)

        page.state = .processing(session: session, stage: .transcribing)
        let waits = await host.settle(timeout: 2) {
            let editor = host.window.firstResponder as? NSTextView
            return editor?.string == shown && editor?.selectedRange() == NSRange(location: 0, length: (shown as NSString).length)
        }
        XCTAssertTrue(waits, "The first key replaces the default name on the next page too\n\(host.dump())")

        session.defaultTitleBase = nil
        session.title = "Budget review"
        session.state = .completed
        page.state = .result(session)
        // Return goes to the focused field, so the page is ready once its field took the focus.
        let follows = await host.settle(timeout: 2) { (host.window.firstResponder as? NSTextView)?.string == "Budget review" }
        XCTAssertTrue(follows, "The field shows the automatic title\n\(host.dump())")
        XCTAssertNil(host.textView(showing: shown, editable: true), "The default name does not hide the automatic one")
        host.pressReturn()
        let closed = await host.settle(timeout: 2) { host.textView(showing: "Budget review", editable: true) == nil }
        XCTAssertTrue(closed, "Return closes the field\n\(host.dump())")
        XCTAssertEqual(page.renamed, [], "Return leaves the automatic title as it is")
    }

    /// The title written from the transcript arrives seconds after the result is on screen. What a person has typed by
    /// then stays, also when saving that title locks the field for a moment, and Return names the meeting with it.
    func testATitleBeingTypedStaysWhenTheGeneratedTitleArrives() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Meeting", state: .completed))
        session.defaultTitleBase = "Meeting"
        var named = session
        XCTAssertTrue(named.applyGeneratedTitle("Budget review"))
        for locksTheField in [false, true] {
            let page = TitlePage(.result(session))
            let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
            defer { host.close() }
            await host.settle()
            try await self.openTitleField(showing: "Meeting", in: host, replacingWith: "Plan")
            await host.settle(timeout: 0.2)

            if locksTheField {
                page.canRename = false
                await host.settle(timeout: 0.3)
            }
            page.state = .result(named)
            await host.settle(timeout: 0.3)
            page.canRename = true
            try await self.typeOn(" for Ada", after: "Plan", in: host)
            host.pressReturn()
            await host.settle(timeout: 1) { !page.renamed.isEmpty }
            XCTAssertEqual(page.renamed, ["Budget review: Plan for Ada"], "locks \(locksTheField)")
        }
    }

    func testAnUntouchedTitleFieldTakesTheGeneratedTitle() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Meeting", state: .completed))
        session.defaultTitleBase = "Meeting"
        let page = TitlePage(.result(session))
        let host = PichiMeetingUIHost(TitlePageCanvas(page: page, settings: settings), size: NSSize(width: 1000, height: 800))
        defer { host.close() }
        await host.settle()
        try await self.openTitleField(showing: "Meeting", in: host)

        XCTAssertTrue(session.applyGeneratedTitle("Budget review"))
        page.state = .result(session)
        let waits = await host.settle(timeout: 2) {
            let editor = host.window.firstResponder as? NSTextView
            return editor?.string == "Budget review" && editor?.selectedRange() == NSRange(location: 0, length: 13)
        }
        XCTAssertTrue(waits, "The first key replaces the new title too\n\(host.dump())")
        host.pressReturn()
        await host.settle(timeout: 0.5)
        XCTAssertEqual(page.renamed, [], "Return leaves the generated title as it is")
        XCTAssertNil(host.textView(showing: "Budget review", editable: true), "Return closed the field")
    }

    /// One click on the title, or on the pencil beside it, renames a meeting on every page after Stop, as during its
    /// recording. A locked title has no pencil and stays as it is.
    func testOneClickRenamesAMeetingOnEveryPageAfterStop() async throws {
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = try PichiMeetingEnglishSpeechSettings.make()
        let pages: [(MeetingTranscriptionCanvasState, String)] = [
            (.processing(session: PichiMeetingUIFixtures.session("Call", state: .processing), stage: .transcribing), "transcription"),
            (.failed(session: PichiMeetingUIFixtures.session("Call", state: .failed), message: "Synthetic failure"), "failure"),
            (.result(PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Call", state: .completed))), "result"),
        ]
        for (state, name) in pages {
            for (part, x) in [("title", 40.0), ("pencil", 88.0)] {
                let page = TitlePage(state)
                page.canRename = false
                // The test app is never active, and SwiftUI leaves the first click on a text to the window it activates.
                let canvas = TitlePageCanvas(page: page, settings: settings).allowsWindowActivationEvents(true)
                let host = PichiMeetingUIHost(canvas, size: NSSize(width: 1000, height: 800))
                defer { host.close() }
                await host.settle()
                let top = try XCTUnwrap(self.titlePlace(in: host), "\(name): the title is on the page\n\(host.dump())").point.y
                let point = NSPoint(x: x, y: top - 12)
                host.click(point)
                await host.settle(timeout: 0.4)
                XCTAssertNil(host.textView(showing: "Call", editable: true), "\(name), \(part): a locked title stays as it is")

                page.canRename = true
                await host.settle(timeout: 0.3)
                host.click(point)
                let opened = await host.settle(timeout: 2) { host.textView(showing: "Call", editable: true) != nil }
                XCTAssertTrue(opened, "\(name), \(part): one click opens the field\n\(host.dump())")
                try host.type("Budget call", into: try XCTUnwrap(host.textView(showing: "Call", editable: true)))
                host.pressReturn()
                await host.settle(timeout: 1) { !page.renamed.isEmpty }
                XCTAssertEqual(page.renamed, ["Call: Budget call"], "\(name), \(part)")
            }
        }
    }

    /// The title is the first thing from the top with a context menu.
    private func titlePlace(in host: PichiMeetingUIHost) -> (point: NSPoint, menu: NSMenu)? {
        stride(from: host.view.bounds.height - 10, to: host.view.bounds.height / 2, by: -6).lazy
            .map { NSPoint(x: 60, y: $0) }
            .compactMap { point in host.contextMenu(at: point).map { (point, $0) } }
            .first { !$0.1.items.isEmpty }
    }

    /// Rename in the title's context menu, which every page of a meeting offers.
    private func openTitleField(showing title: String, in host: PichiMeetingUIHost, replacingWith text: String? = nil) async throws {
        let menu = try XCTUnwrap(self.titlePlace(in: host)?.menu, "The title offers Rename in a context menu\n\(host.dump())")
        XCTAssertTrue(menu.items[0].isEnabled)
        menu.performActionForItem(at: 0)
        // SwiftUI asks for focus after mounting the field. Starting another
        // field-editor session here can race AppKit when the page goes away.
        func currentEditor() -> NSTextView? {
            guard let editor = host.window.firstResponder as? NSTextView, editor.isEditable,
                  editor.string == title, let field = host.textView(showing: title, editable: true),
                  field === editor || (field as? NSTextField)?.currentEditor() === editor else { return nil }
            return editor
        }
        await host.settle(timeout: 2) { currentEditor() != nil }
        let editor = try XCTUnwrap(currentEditor(), "Rename must focus its own editor\n\(host.dump())")
        guard let text else { return }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        XCTAssertTrue(host.window.firstResponder === editor)
        XCTAssertEqual(editor.string, text)
    }

    /// Goes on typing where the cursor is, as the keyboard does after the page changed under the hands.
    private func typeOn(_ text: String, after typed: String, in host: PichiMeetingUIHost) async throws {
        let end = NSRange(location: (typed as NSString).length, length: 0)
        let isOpen = await host.settle(timeout: 2) {
            let editor = host.window.firstResponder as? NSTextView
            return editor?.string == typed && editor?.selectedRange() == end
        }
        XCTAssertTrue(isOpen, "The field reopens with \(typed) and the cursor after it\n\(host.dump())")
        let editor = try XCTUnwrap(host.window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        await host.settle(timeout: 0.2)
    }

    func testRedoSheetSaysThatEditsAndNamesAreNotKept() async {
        PichiHostedAccessibility.turnOn(for: self)
        let sheet = MeetingRetranscriptionLanguageSheet(languages: MeetingRetranscriptionLanguage.choices, currentLanguageCode: "en",
                                                        selection: .constant("en"), isBusy: false, onCancel: {}, onConfirm: {})
        let host = PichiMeetingUIHost(sheet, size: NSSize(width: 460, height: 320))
        defer { host.close() }
        let shown = await host.settle(timeout: 3) { AccessibilityTree.element("meeting.redo.losses", under: host.view) != nil }
        XCTAssertTrue(shown, host.dump())
    }

    func testSpeakerSheetNamesASpeakerFromTheInviteAndPlaysItsQuote() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        // Playback reads from the profile that is current when it is made.
        let profile = try PichiMeetingGuestProfile()
        defer { profile.restore() }
        let base = PichiMeetingUIFixtures.session("Planning", state: .completed)
        var session = PichiMeetingUIFixtures.withTranscript(base, names: ["Speaker 1", "Speaker 2"])
        session.calendarLink = MeetingCalendarLink(event: PichiMeetingUIFixtures.event("Planning", start: base.startedAt, attendees: [
            PichiMeetingUIFixtures.attendee("Linus", organizer: true), PichiMeetingUIFixtures.attendee("Grace"),
            PichiMeetingUIFixtures.attendee("Me", me: true),
        ]), source: .user)
        let first = try XCTUnwrap(session.speakers.first)
        let quotes = Dictionary(uniqueKeysWithValues: session.speakers.map {
            ($0.id, MeetingAssignSpeakersQuoteSource.sampleQuotes(for: $0.id, in: session.transcriptSegments))
        })
        XCTAssertEqual(quotes[first.id]?.count, 2)
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingCanvasUITests")
        defer { try? FileManager.default.removeItem(at: directory) }

        for dark in [false, true] {
            let playback = MeetingSegmentPlayback(store: MeetingSessionStore(rootDirectory: directory))
            var requested: [MeetingTranscriptSegmentID] = []
            let subscription = playback.$activeSegmentID.compactMap { $0 }.sink { requested.append($0) }
            defer { subscription.cancel() }
            let sheet = MeetingAssignSpeakersSheet(speakers: session.speakers, quotesBySpeaker: quotes,
                                                   audioPlayback: (playback, session.id), tints: [:], session: session,
                                                   onSave: { _ in nil }, onCancel: {})
            let host = PichiMeetingUIHost(sheet, size: NSSize(width: 700, height: 800), dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.6)
            let nameFields = host.descendants(NSTextField.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
                .sorted { host.frameInWindow($0).maxY > host.frameInWindow($1).maxY }
            XCTAssertEqual(nameFields.map(\.stringValue), session.speakers.map(\.displayName), host.dump())
            let firstField = try XCTUnwrap(nameFields.first)

            // A quote's play button, above the speaker's name, plays that quote from the meeting on screen.
            let fieldFrame = host.frameInWindow(firstField)
            let quoteBand = NSRect(x: host.view.bounds.width / 2, y: fieldFrame.maxY + 4,
                                   width: host.view.bounds.width / 2, height: 90)
            for point in host.candidatePoints(in: quoteBand, step: 10) where requested.isEmpty {
                host.click(point)
                await host.settle(timeout: 0.2) { !requested.isEmpty }
            }
            XCTAssertEqual(requested.count, 1, "dark \(dark): one play request\n\(host.dump())")
            XCTAssertTrue(Set(requested).isSubset(of: Set((quotes[first.id] ?? []).map(\.segmentID))),
                          "The first speaker's own quote plays")
            playback.stop()

            // The invite's people, others by name and then you, fill the name in one choice.
            let shownName = first.shownName(language: AppLocalization.language)
            let menus = host.centers(ofControlsLabelled: AppLocalization.format("Choose a name for %@ from the invite", shownName))
            XCTAssertEqual(menus.count, 1, "dark \(dark): one invite menu for the first speaker\n\(host.dump())")
            let menu = try XCTUnwrap(menus.first)
            XCTAssertEqual(menu.y, fieldFrame.midY, accuracy: 20, "dark \(dark): the menu sits beside the name")
            let titles = host.chooseFromMenu(at: menu) { items in items.firstIndex { $0.title == "Linus" } } ?? []
            XCTAssertEqual(titles.count, 3, "dark \(dark): the invite menu lists its three people: \(titles)\n\(host.dump())")
            XCTAssertEqual(Array(titles.prefix(2)), ["Grace", "Linus"], "Other people first, by name")
            XCTAssertTrue(titles.last?.hasPrefix("Me") == true, "You come last, under your own name: \(titles)")
            let named = await host.settle(timeout: 1) { firstField.stringValue == "Linus" }
            XCTAssertTrue(named, "dark \(dark): the chosen invitee's name fills the field, not \(firstField.stringValue)")
        }
    }

    // MARK: - Recording pill

    func testPillLeavesClicksOnItsLevelBarsToTheSurfaceButKeepsStop() async throws {
        XCTAssertFalse(MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: false, muteState: .muted).isMonitored,
                       "An in-room recording has no meeting mute to follow")
        XCTAssertTrue(MeetingRecordingPillContent.mutePresentation(capturesComputerAudio: true, muteState: .muted).isMonitored)

        let profile = try PichiMeetingGuestProfile()
        defer { profile.restore() }
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingCanvasUITests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let capture = PichiMeetingUIStubCapture()
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let coordinator = try PichiMeetingUICoordinators.make(store: store, capture: capture)
        let started = try await coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Pill meeting", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        // Stop capture even if an assertion below ends the test early.
        addTeardownBlock { @MainActor in
            if coordinator.isRecording { _ = try? await coordinator.stopAndTranscribe() }
        }
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(coordinator.microphoneMuteState, .notApplicable)
        let menu = MenuBarManager()
        menu.configure(meetingCoordinator: coordinator)
        let items = try XCTUnwrap(menu.menuForTesting)

        // Bind a synthetic window to the recording without starting ScreenCaptureKit.
        let video = MeetingWindowVideoInput()
        let indicator = MeetingWindowVideoIndicator.shared
        indicator.show(session: started.id, status: .recording, nearLimit: false, input: video)
        defer { indicator.show(session: started.id, status: .completed, nearLimit: false, input: nil) }
        XCTAssertNil(video.end)
        for dark in [false, true] {
            let host = PichiMeetingUIHost(MeetingRecordingPillContent(coordinator: coordinator),
                                          size: NSSize(width: 240, height: 120), dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.5)
            let surface = try XCTUnwrap(host.descendants(NSView.self).first { Self.isPillSurface($0) }, host.dump())
            let pill = host.frameInWindow(surface)
            XCTAssertEqual(pill.width, MeetingOverlayPresentation.pill.visibleSize.width, accuracy: 1, "The surface spans the pill")
            // Pause and Stop have separate targets. The level bars in between still open captions.
            let pause = NSPoint(x: pill.minX + 18, y: pill.midY)
            let bars = NSPoint(x: pill.midX, y: pill.midY)
            let stop = NSPoint(x: pill.maxX - 7 - 11, y: pill.midY)
            XCTAssertTrue(host.hitView(at: bars).map(Self.isPillSurface) == true,
                          "dark \(dark): clicks on the level bars reach the pill surface, which opens captions or drags")
            XCTAssertFalse(host.hitView(at: stop).map(Self.isPillSurface) ?? true, "dark \(dark): stop keeps its own clicks")
            for expected in [true, false] {
                XCTAssertTrue(host.click(pause))
                let toggled = await host.settle(timeout: 1) { coordinator.isPaused == expected }
                XCTAssertTrue(toggled, host.dump())
                XCTAssertTrue(coordinator.isRecording)
                XCTAssertEqual(coordinator.activeSession?.id, started.id)
                XCTAssertEqual(capture.pauses.last, expected)
                XCTAssertEqual(video.end?.0, .paused, "Resume must not reopen the selected window")
                indicator.show(session: started.id, status: .paused, nearLimit: false, input: nil)
                let status = AppLocalization.text(expected ? "Meeting recording paused" : "Meeting Recording in Progress")
                let label = AppBrand.text(expected ? "FluidVoice, meeting recording paused" : "FluidVoice, meeting recording")
                let updated = await host.settle(timeout: 2) {
                    items.items.contains { $0.title == status } && menu.menuBarIconForTesting.label == label
                }
                XCTAssertTrue(updated, "Menu and VoiceOver must follow Pause and Resume")
            }
        }
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.id, started.id)
    }

    private static func isPillSurface(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if String(describing: type(of: candidate)) == "MeetingPillInteractionView" { return true }
            current = candidate.superview
        }
        return false
    }
}
