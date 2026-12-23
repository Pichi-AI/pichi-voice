import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// The list behind an open page: kept, but not renewed by what happens on that page.
@MainActor
final class FluidKeptListTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var isShown = true
        @Published var stamp = 0
        @Published var text = "first"
        var shown: [String] = []
    }

    private struct Page: View {
        @ObservedObject var model: Model

        var body: some View {
            let text = self.model.text
            FluidKeptList(isShown: self.model.isShown, stamp: self.model.stamp) { self.list(text) }
        }

        private func list(_ text: String) -> some View {
            self.model.shown.append(text)
            return Color.clear
        }
    }

    func testAListOffScreenIsRenewedOnlyByItsStampAndItsReturn() async {
        let model = Model()
        let host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 200, height: 200))
        defer { host.close() }
        await host.settle(timeout: 1) { !model.shown.isEmpty }
        XCTAssertEqual(model.shown.last, "first")

        // SwiftUI prepares the comparison of a new kind of view in the background and until then takes it as changed.
        for isShown in [false, true] {
            model.isShown = isShown
            await host.settle(timeout: 0.3)
        }

        model.text = "second"
        await host.settle(timeout: 1) { model.shown.last == "second" }
        XCTAssertEqual(model.shown.last, "second", "On screen the list follows every change")

        let count = model.shown.count
        model.isShown = false
        await host.settle(timeout: 0.2)
        XCTAssertEqual(model.shown.count, count, "Opening an item does not build the list it leaves")
        model.text = "third"
        await host.settle(timeout: 0.2)
        XCTAssertEqual(model.shown.count, count, "Off screen the open page's updates do not reach the list")

        model.stamp = 1
        await host.settle(timeout: 1) { model.shown.last == "third" }
        XCTAssertEqual(model.shown.last, "third", "A profile change renews it at once")

        model.text = "fourth"
        await host.settle(timeout: 0.2)
        XCTAssertEqual(model.shown.last, "third")
        model.isShown = true
        await host.settle(timeout: 1) { model.shown.last == "fourth" }
        XCTAssertEqual(model.shown.last, "fourth", "Back on screen the list is up to date")
    }
}
