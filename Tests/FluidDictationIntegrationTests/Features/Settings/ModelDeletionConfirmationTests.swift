import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: a downloaded model is deleted only after the question every model page now shares.
@MainActor
final class ModelDeletionConfirmationTests: XCTestCase {
    private final class Page: ObservableObject {
        @Published var pending: ModelDeletionRequest?
        var deletions = 0

        func askToDelete() {
            self.pending = ModelDeletionRequest(modelName: "Synthetic model") { self.deletions += 1 }
        }
    }

    private struct PageView: View {
        @ObservedObject var page: Page
        var body: some View {
            Color.clear.frame(width: 400, height: 300).confirmsModelDeletion(self.$page.pending)
        }
    }

    private func settle(_ view: NSView, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { self.buttons(in: $0) }
    }

    func testCancelKeepsTheModelAndOnlyDeleteRemovesIt() async throws {
        let page = Page()
        let host = NSHostingView(rootView: PageView(page: page))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        // A titled window, so the alert attaches to it as a sheet instead of running app-modal.
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        page.askToDelete()
        try await self.settle(host) { window.attachedSheet != nil }
        let question = try XCTUnwrap(window.attachedSheet, "Deleting a model asks first")
        XCTAssertEqual(page.deletions, 0)
        try XCTUnwrap(self.buttons(in: question.contentView).first { $0.keyEquivalent == "\u{1b}" }, "The question can be cancelled")
            .performClick(nil)
        try await self.settle(host) { window.attachedSheet == nil && page.pending == nil }
        XCTAssertNil(page.pending)
        XCTAssertEqual(page.deletions, 0, "Cancel keeps the model")

        page.askToDelete()
        try await self.settle(host) { window.attachedSheet != nil }
        let secondQuestion = try XCTUnwrap(window.attachedSheet)
        try XCTUnwrap(self.buttons(in: secondQuestion.contentView).first { !$0.title.isEmpty && $0.keyEquivalent != "\u{1b}" })
            .performClick(nil)
        try await self.settle(host) { page.deletions == 1 && window.attachedSheet == nil }
        XCTAssertEqual(page.deletions, 1)
        XCTAssertNil(page.pending)
    }

    func testTheQuestionNamesTheModelInBothLanguages() {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        let request = ModelDeletionRequest(modelName: "Synthetic model") {}
        for (language, phrase) in [(PichiInterfaceLanguage.english, "download it again"), (.russian, "загрузить её снова")] {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            XCTAssertTrue(request.message.contains("Synthetic model"), request.message)
            XCTAssertTrue(request.message.contains(phrase), request.message)
        }
    }
}
