import AppKit
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// A page takes its toolbar actions away after it was taken apart, never while SwiftUI is destroying it.
/// Closing the main window destroys the kept pages inside the window's own graph, whose toolbar observes the store.
/// A change of the store at that moment ended the app: "Fatal access conflict detected".
@MainActor
final class PageToolbarTeardownTests: XCTestCase {
    private final class Navigation: ObservableObject {
        @Published var page = SidebarItem.changelog
        @Published var build = 0
    }

    private static func page(_ page: SidebarItem, _ store: FluidPageToolbarStore) -> some View {
        Text("Page")
            .fluidPageActions { Button("Refresh") {} }
            .environment(\.fluidPageToolbarStore, store)
            .environment(\.fluidPageToolbarPage, page)
    }

    /// The main window: the toolbar's reader of the store and the host that keeps the visited pages.
    private struct Window: View {
        @ObservedObject var navigation: Navigation
        let store: FluidPageToolbarStore

        var body: some View {
            VStack {
                FluidPageToolbarActions(store: self.store, page: self.navigation.page)
                AppPageHost(
                    page: self.navigation.page,
                    inputs: AppPageInputs(colorScheme: .light, accentColor: .brand, customAccentColorHex: nil, accessibilityEnabled: true,
                                          isSettingsPresented: false),
                    prewarmPages: [], canPrewarm: { false }
                ) { page, _ in AnyView(PageToolbarTeardownTests.page(page, self.store)) }
            }
        }
    }

    /// A page that SwiftUI builds again when the number changes.
    private struct RebuiltPage: View {
        @ObservedObject var navigation: Navigation
        let store: FluidPageToolbarStore

        var body: some View {
            PageToolbarTeardownTests.page(.stats, self.store).id(self.navigation.build)
        }
    }

    /// Owns the only strong references, so that `close` destroys the views in the pool of the caller.
    @MainActor
    private final class Host {
        private var window: NSWindow?
        private(set) weak var view: NSView?

        init(_ root: some View) {
            autoreleasepool {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let view = NSHostingView(rootView: AnyView(root))
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                self.window = window
                self.view = view
            }
        }

        var anchors: [NSView] {
            var found: [NSView] = []
            var views = self.view.map { [$0] } ?? []
            while let view = views.popLast() {
                if String(describing: type(of: view)) == "FluidPageToolbarAnchorView" { found.append(view) }
                views.append(contentsOf: view.subviews)
            }
            return found
        }

        func close() {
            autoreleasepool {
                self.window?.contentView = nil
                self.window?.close()
                self.window = nil
            }
        }
    }

    /// Each turn has its own pool, as in the app's loop: the views must not wait for the end of the test.
    @discardableResult
    private func runMainLoop(for seconds: TimeInterval = 5, until condition: () -> Bool = { false }) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !autoreleasepool(invoking: condition) {
            guard Date() < deadline else { return false }
            autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
        }
        return true
    }

    func testClosingTheWindowWithAKeptPageDoesNotEndTheApp() {
        let store = FluidPageToolbarStore()
        let navigation = Navigation()
        let host = Host(Window(navigation: navigation, store: store))
        XCTAssertTrue(self.runMainLoop { store.actions[.changelog] != nil })
        navigation.page = .stats
        XCTAssertTrue(self.runMainLoop { store.actions[.stats] != nil })
        XCTAssertNotNil(store.actions[.changelog], "The page visited before is kept with its actions")

        host.close()
        XCTAssertNil(host.view, "The window's graph is destroyed here")
        XCTAssertEqual(Set(store.actions.keys), [.changelog, .stats], "Its destruction changes nothing the toolbar observes")
        XCTAssertTrue(self.runMainLoop { store.actions.isEmpty }, "The actions of both pages leave afterwards")
    }

    func testARemovedPageWithdrawsItsActionsInALaterTurn() {
        let store = FluidPageToolbarStore()
        let host = Host(Self.page(.stats, store))
        XCTAssertTrue(self.runMainLoop { store.actions[.stats] != nil })
        weak var anchor: NSView?
        autoreleasepool { anchor = host.anchors.first }
        XCTAssertNotNil(anchor)
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }

        host.close()
        XCTAssertNil(host.view)
        XCTAssertEqual(changes, 0, "Taking the page apart publishes nothing in the same call")
        XCTAssertNotNil(store.actions[.stats])
        XCTAssertTrue(self.runMainLoop { store.actions[.stats] == nil })
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(self.runMainLoop { anchor == nil }, "Nothing keeps the page's view afterwards")
    }

    func testAPageRemovedBeforeItPublishedNeverReachesTheToolbar() {
        let store = FluidPageToolbarStore()
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        let host = Host(Self.page(.stats, store))
        autoreleasepool { XCTAssertEqual(host.anchors.count, 1, "The page is built and its actions wait") }

        host.close()
        self.runMainLoop(for: 0.2)
        XCTAssertEqual(changes, 0)
        XCTAssertNil(store.actions[.stats])
    }

    func testAPageBuiltAgainKeepsItsActionsWhenTheOldOneIsTakenApart() {
        let store = FluidPageToolbarStore()
        let navigation = Navigation()
        let host = Host(RebuiltPage(navigation: navigation, store: store))
        XCTAssertTrue(self.runMainLoop { store.actions[.stats] != nil })
        weak var first: NSView?
        autoreleasepool { first = host.anchors.first }
        XCTAssertNotNil(first)

        navigation.build += 1
        XCTAssertTrue(self.runMainLoop { first == nil }, "SwiftUI replaced the page")
        self.runMainLoop(for: 0.1)
        XCTAssertNotNil(store.actions[.stats], "The late withdrawal of the old page leaves the new actions alone")

        // The same page in another window's host: the older one goes only now, long after the newer has published.
        let newer = Host(Self.page(.stats, store))
        self.runMainLoop(for: 0.1)
        host.close()
        self.runMainLoop(for: 0.1)
        XCTAssertNotNil(store.actions[.stats])
        newer.close()
        XCTAssertTrue(self.runMainLoop { store.actions[.stats] == nil }, "The page that published last takes its actions away")
    }
}
