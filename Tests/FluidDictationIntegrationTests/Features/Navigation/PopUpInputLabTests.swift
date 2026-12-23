@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Temporary: which way of building a pop-up takes keys and clicks in a test.
@MainActor
final class PopUpInputLabTests: XCTestCase {
    final class Model: ObservableObject {
        @Published var open = false
        @Published var name = "Speaker 1"
        @Published var choice = "one"
        var saved = 0
        var cancelled = 0
    }

    struct Form: View {
        @ObservedObject var model: Model
        let styled: Bool
        let dropdown: Bool
        @FocusState private var focused: Bool
        var body: some View {
            VStack {
                TextField("Name", text: self.$model.name).textFieldStyle(.plain).focused(self.$focused)
                if self.dropdown {
                    FluidDropdownPicker("Choice", selectedTitle: self.model.choice, selection: self.$model.choice) {
                        Text("one").tag("one")
                        Text("two").tag("two")
                    }
                }
                HStack {
                    if self.styled {
                        Button("Cancel") { self.model.cancelled += 1; self.model.open = false }.fluidAction().keyboardShortcut(.cancelAction)
                        Button("Save") { self.model.saved += 1; self.model.open = false }.fluidAction(.primary).keyboardShortcut(.defaultAction)
                            .disabled(self.model.name == "Speaker 1")
                    } else {
                        Button("Cancel") { self.model.cancelled += 1; self.model.open = false }.keyboardShortcut(.cancelAction)
                        Button("Save") { self.model.saved += 1; self.model.open = false }.keyboardShortcut(.defaultAction)
                            .disabled(self.model.name == "Speaker 1")
                    }
                }
            }
            .frame(width: 400).padding(20)
            .task { await Task.yield(); self.focused = true }
        }
    }

    struct Page: View {
        @ObservedObject var model: Model
        let way: Int
        var body: some View {
            Color.white.modifier(Opener(model: self.model, way: self.way))
        }
    }

    struct Opener: ViewModifier {
        @ObservedObject var model: Model
        let way: Int
        func body(content: Content) -> some View {
            switch self.way {
            case 0: content.fluidPopup(isPresented: self.$model.open, size: .fitted, dismissesOnOutsideClick: false) { Form(model: self.model, styled: false, dropdown: true) }
            case 1: content.fluidPopup(isPresented: self.$model.open, size: .fitted, dismissesOnOutsideClick: false) { Form(model: self.model, styled: true, dropdown: true) }
            case 2: content.fluidPopup(isPresented: self.$model.open, dismissesOnOutsideClick: false) { Form(model: self.model, styled: true, dropdown: true) }
            case 3: content.fluidPopup(isPresented: self.$model.open, size: .fitted) { Form(model: self.model, styled: true, dropdown: true) }
            case 4: content.background(FluidPopupPresenter(isPresented: self.$model.open, size: .fitted, dismissesOnOutsideClick: false, content: { AnyView(Form(model: self.model, styled: true, dropdown: false)) }))
            case 5: content.background(FluidPopupPresenter(isPresented: self.$model.open, size: .fitted, dismissesOnOutsideClick: false, content: { AnyView(PichiPageRoot { Form(model: self.model, styled: true, dropdown: false) }) }))
            default: content.sheet(isPresented: self.$model.open) { Form(model: self.model, styled: true, dropdown: true) }
            }
        }
    }

    private func key(_ code: UInt16, _ characters: String, in window: NSWindow) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return false }
        if window.performKeyEquivalent(with: event) { return true }
        window.sendEvent(event)
        return false
    }

    func testWaysOfPopUps() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for way in 0...6 {
            for (code, characters) in [(UInt16(36), "\r"), (UInt16(53), "\u{1b}")] {
                let model = Model()
                let host = PichiMeetingUIHost(Page(model: model, way: way), size: NSSize(width: 1000, height: 760))
                defer { host.close() }
                model.open = true
                let opened = await host.openedWindow()
                let window = try XCTUnwrap(opened)
                await host.settle(timeout: 0.6)
                let view = try XCTUnwrap(window.contentView)
                var menu = "-"
                if way != 4, way != 5, code == 36, let picker = AccessibilityTree.menus(under: view).first {
                    let frame = window.convertFromScreen(AccessibilityTree.frame(of: picker.menu))
                    let point = NSPoint(x: frame.midX, y: frame.midY)
                    let hit = view.hitTest(point).map { "\(Swift.type(of: $0)) first \($0.acceptsFirstMouse(for: nil))" } ?? "nothing"
                    menu = "\(host.chooseFromMenu(at: point, in: window) ?? ["did not open"]) at \(point) hit \(hit)"
                }
                if code == 36 { model.name = "Ada" }
                await host.settle(timeout: 0.3)
                let state = "key \(window.isKeyWindow) visible \(window.isVisible) enabled \(PrivateProfileService.shared.isPrivateDataVisible) responder \(window.firstResponder.map { "\(Swift.type(of: $0))".prefix(40) } ?? "-")"
                let handled = self.key(code, characters, in: window)
                await host.settle(timeout: 0.5)
                print("LAB way \(way) key \(code): handled \(handled) saved \(model.saved) cancelled \(model.cancelled) open \(model.open) | \(state) | menu \(menu)")
                if way == 1, code == 36 { print("LAB TREE\n\(AccessibilityTree.describe(view))") }
            }
        }
    }
}
