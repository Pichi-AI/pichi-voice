import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// The main window lays out its page without measuring what is on it.
@MainActor
final class AppPageHostMeasuringTests: XCTestCase {
    private final class Reads {
        var count = 0
    }

    private final class CountedConstraint: NSLayoutConstraint {
        var reads: Reads?

        override var firstAnchor: NSLayoutAnchor<AnyObject> {
            self.reads?.count += 1
            return super.firstAnchor
        }
    }

    /// Something on the page with constraints of its own, larger than any window.
    private struct Content: NSViewRepresentable {
        let reads: Reads

        func makeNSView(context _: Context) -> NSView {
            let view = NSView()
            let inner = NSView()
            inner.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(inner)
            let width = CountedConstraint(item: inner, attribute: .width, relatedBy: .equal, toItem: nil,
                                          attribute: .notAnAttribute, multiplier: 1, constant: 3000)
            width.reads = self.reads
            inner.addConstraint(width)
            inner.leadingAnchor.constraint(equalTo: view.leadingAnchor).isActive = true
            return view
        }

        func updateNSView(_: NSView, context _: Context) {}
    }

    /// The same container without the page host's answer, to show that the count notices measuring.
    private struct MeasuredHost: NSViewRepresentable {
        let reads: Reads

        func makeNSView(context _: Context) -> NSView {
            let container = NSView()
            let page = NSHostingView(rootView: Content(reads: self.reads))
            page.sizingOptions = []
            page.autoresizingMask = [.width, .height]
            container.addSubview(page)
            return container
        }

        func updateNSView(_: NSView, context _: Context) {}
    }

    private final class Sidebar: ObservableObject {
        @Published var width: CGFloat = 100
    }

    private struct Window<Page: View>: View {
        @ObservedObject var sidebar: Sidebar
        let page: Page

        var body: some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: self.sidebar.width)
                ZStack { self.page }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func readsDuringLayout<Page: View>(of page: Page, _ reads: Reads) async -> (reads: Int, host: PichiMeetingUIHost) {
        let sidebar = Sidebar()
        let host = PichiMeetingUIHost(Window(sidebar: sidebar, page: page), size: NSSize(width: 700, height: 500))
        await host.settle(timeout: 0.3)
        reads.count = 0
        for width in [120, 140, 160] {
            sidebar.width = CGFloat(width)
            await host.settle(timeout: 0.1)
        }
        return (reads.count, host)
    }

    func testThePageTakesTheSizeItIsGivenAndIsNotMeasured() async throws {
        let control = Reads()
        let measured = await self.readsDuringLayout(of: MeasuredHost(reads: control), control)
        measured.host.close()
        XCTAssertGreaterThan(measured.reads, 0, "The count notices a container that is measured")

        let reads = Reads()
        let inputs = AppPageInputs(colorScheme: .light, accentColor: .brand, customAccentColorHex: nil, accessibilityEnabled: true,
                                   isSettingsPresented: false)
        let page = AppPageHost(page: .welcome, inputs: inputs, prewarmPages: [], canPrewarm: { false }) { _, _ in
            AnyView(Content(reads: reads).frame(maxWidth: .infinity, maxHeight: .infinity))
        }
        let result = await self.readsDuringLayout(of: page, reads)
        defer { result.host.close() }
        XCTAssertEqual(result.reads, 0, "Laying out the window reads nothing on the page")
        let shown = result.host.descendants(NSHostingView<AnyView>.self).first { $0 !== result.host.view }
        let frame = try XCTUnwrap(shown.map { result.host.frameInWindow($0) }, result.host.dump())
        XCTAssertEqual(frame, NSRect(x: 160, y: 0, width: 540, height: 500), "The page fills what the sidebar leaves")
    }
}
