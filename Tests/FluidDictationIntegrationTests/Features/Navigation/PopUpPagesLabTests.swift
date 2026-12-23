@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Temporary: in which pop-ups keys and clicks arrive.
@MainActor
final class PopUpPagesLabTests: XCTestCase {
    struct Item: Identifiable { let id = UUID() }
    final class Model: ObservableObject {
        @Published var item: Item?
        @Published var name = "Speaker 1"
        var cancelled = 0
        var isOpen: Binding<Bool> { Binding(get: { self.item != nil }, set: { if !$0 { self.item = nil } }) }
    }

    enum Scroll { case none, plain, fluid }

    struct Form: View {
        @ObservedObject var model: Model
        let scroll: Scroll
        @FocusState private var focused: Bool
        var fields: some View {
            VStack {
                TextField("Name", text: self.$model.name).textFieldStyle(.plain).focused(self.$focused)
                FluidDropdownPicker("Choice", selectedTitle: "one", selection: .constant(1)) { Text("one").tag(1); Text("two").tag(2) }
            }
        }
        var body: some View {
            VStack {
                switch self.scroll {
                case .none: self.fields
                case .plain: ScrollView { self.fields }
                case .fluid: FluidScrollView { self.fields }
                }
                Button("Cancel") { self.model.cancelled += 1; self.model.item = nil }.fluidAction().keyboardShortcut(.cancelAction)
            }
            .frame(width: 500).frame(minHeight: 0, idealHeight: 400, maxHeight: .infinity)
            .task { await Task.yield(); self.focused = true }
        }
    }

    static let entry = FileTranscriptionEntry(
        timestamp: Date(), fileName: "lab.wav", duration: 3, processingTime: 1, confidence: 0.9, text: "Hello there. Hi.",
        speakerSegments: [SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 2, text: "Hello there."),
                          SpeakerTranscriptSegment(speaker: "Speaker 2", startSeconds: 2, endSeconds: 3, text: "Hi.")]
    )

    struct Page: View {
        @ObservedObject var model: Model
        let way: Int
        var names: some View {
            FileTranscriptSpeakersSheet(entry: PopUpPagesLabTests.entry, focusedSpeaker: nil, onSave: { _ in }, onCancel: { self.model.cancelled += 1; self.model.item = nil })
        }
        var body: some View {
            switch self.way {
            case 0: Color.white.fluidPopup(isPresented: self.model.isOpen, size: .fitted, dismissesOnOutsideClick: false) { Form(model: self.model, scroll: .none) }
            case 1: Color.white.fluidPopup(isPresented: self.model.isOpen, size: .fitted, dismissesOnOutsideClick: false) { Form(model: self.model, scroll: .plain) }
            case 2: Color.white.fluidPopup(isPresented: self.model.isOpen, size: .fitted, dismissesOnOutsideClick: false) { Form(model: self.model, scroll: .fluid) }
            case 3: Color.white.fluidPopup(item: self.$model.item, size: .fitted, dismissesOnOutsideClick: false) { _ in Form(model: self.model, scroll: .none) }
            case 4: Color.white.fluidPopup(isPresented: self.model.isOpen, size: .fitted, dismissesOnOutsideClick: false) { self.names }
            case 5: Color.white.fluidPopup(item: self.$model.item, size: .fitted, dismissesOnOutsideClick: false) { _ in self.names }
            default: Color.white.sheet(item: self.$model.item) { _ in self.names }
            }
        }
    }

    private func escape(in window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                           charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    private func look(_ name: String, host: PichiMeetingUIHost, model: Model?, cancel: String) async throws {
        let opened = await host.openedWindow()
        guard let window = opened, let view = window.contentView else { return print("LAB3 \(name): no window") }
        await host.settle(timeout: 0.7)
        view.layoutSubtreeIfNeeded()
        var menu = "-"
        if let picker = AccessibilityTree.menus(under: view).first {
            let frame = window.convertFromScreen(AccessibilityTree.frame(of: picker.menu))
            let point = NSPoint(x: frame.midX, y: frame.midY)
            let hit = view.hitTest(point).map { "\(Swift.type(of: $0))" } ?? "nothing"
            menu = "\(host.chooseFromMenu(at: point, in: window) ?? ["did not open"]) hit \(hit)"
        }
        let button = AccessibilityTree.elements(labelled: cancel, under: view).first
        let state = "cancel enabled \(button.flatMap(AccessibilityTree.isEnabled).map(String.init) ?? "none") windows \(host.window.childWindows?.count ?? 0) responder \(window.firstResponder.map { "\(Swift.type(of: $0))" } ?? "-")"
        let tree = PichiMeetingUIHost.viewTree(view)
        let handled = self.escape(in: window)
        await host.settle(timeout: 0.5)
        var result = "handled \(handled) cancelled \(model?.cancelled ?? -1) gone \(host.window.attachedSheet == nil && host.popUp == nil)"
        if !handled, let button {
            AccessibilityTree.press(button)
            await host.settle(timeout: 0.5)
            result += " | after a press by VoiceOver: cancelled \(model?.cancelled ?? -1) gone \(host.window.attachedSheet == nil && host.popUp == nil)"
        }
        print("LAB3 \(name): \(result) | menu \(menu) | \(state)\nLAB3TREE\n\(tree)")
    }

    func testWhereKeysArrive() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for way in 0...6 {
            let model = Model()
            let host = PichiMeetingUIHost(Page(model: model, way: way), size: NSSize(width: 1000, height: 760))
            defer { host.close() }
            model.item = Item()
            try await self.look("way \(way)", host: host, model: model, cancel: "Cancel")
        }
        // The real page of files with its own button.
        let store = FileTranscriptionHistoryStore.shared
        let selected = store.selectedEntryID
        store.addEntry(TranscriptionResult(text: "Hello there. Hi.", confidence: 0.9, duration: 3, processingTime: 1, fileName: "lab.wav", speakerSegments: Self.entry.speakerSegments))
        let entry = try XCTUnwrap(store.entries.first { $0.fileName == "lab.wav" })
        store.selectedEntryID = entry.id
        defer { store.deleteEntry(id: entry.id); store.selectedEntryID = selected }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let service = FileTranscriptionService(asrService: asr)
        let page = PichiMeetingUIHost(FileTranscriptionView(asrService: asr, transcriptionService: service, revealTarget: .constant(.transcript(entry.id))), size: NSSize(width: 1000, height: 760))
        defer { page.close() }
        await page.settle(timeout: 5) { !AccessibilityTree.elements(labelled: "Edit speakers", under: page.view).isEmpty }
        if let button = AccessibilityTree.elements(labelled: "Edit speakers", under: page.view).first {
            AccessibilityTree.press(button)
            try await self.look("files page", host: page, model: nil, cancel: "Cancel")
        } else { print("LAB3 files page: no button\n\(AccessibilityTree.describe(page.view))") }
    }
}
