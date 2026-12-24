import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Windows and pop-ups on screens as small as 1024 x 640, where the menu bar and the Dock leave about 546 points of height.
@MainActor
final class PichiSmallScreenTests: XCTestCase {
    /// What a 1024 x 640 screen leaves to windows.
    private static let smallScreen = CGSize(width: 1024, height: 546)

    /// The app's window on that screen: the pop-ups' own minimum is taller than what its title bar leaves.
    func testAPopupStaysInsideAWindowSmallerThanTheSharedPopupSize() throws {
        let page = CGSize(width: Self.smallScreen.width, height: Self.smallScreen.height - 52)
        XCTAssertLessThan(page.height, FluidPopupLayout.minimumSize.height)
        let (parent, popup, close) = try self.popup(Color.black, size: .standard, page: page)
        defer { close() }
        let content = parent.convertToScreen(parent.contentLayoutRect)
        XCTAssertTrue(content.insetBy(dx: -1, dy: -1).contains(popup.frame), "\(popup.frame) in \(content)")
    }

    func testPopupContentsShrinkToASmallWindow() {
        let room = CGSize(width: Self.smallScreen.width - 16, height: Self.smallScreen.height - 52 - 16)
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        // Russian labels are longer, so its pop-ups are the taller ones.
        for language in ["en", "ru"] {
            setenv("PICHI_INTERFACE_LANGUAGE", language, 1)
            for (name, content) in self.popupContents() {
                let size = NSHostingController(rootView: content.environment(\.locale, Locale(identifier: language)))
                    .sizeThatFits(in: room)
                XCTAssertLessThanOrEqual(size.width, room.width + 1, "\(language) \(name)")
                XCTAssertLessThanOrEqual(size.height, room.height + 1, "\(language) \(name)")
            }
        }
    }

    func testWhatsNewKeepsItsTitleAndCloseButtonInAShortWindow() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let content = try self.releaseNotes()
        for language in ["en", "ru"] {
            for page in [CGSize(width: 800, height: 448), CGSize(width: Self.smallScreen.width, height: Self.smallScreen.height - 52)] {
                let notes = ReleaseHighlightsView(canExplore: true, showsIllustrations: false, content: content) { _ in }
                    .environment(\.locale, Locale(identifier: language))
                let (_, popup, close) = try self.popup(notes, size: .fitted, page: page)
                defer { close() }
                let host = try XCTUnwrap(popup.contentView)
                await self.settle(host)
                let button = try XCTUnwrap(self.element(labelled: AppBrand.text("Close what’s new", locale: Locale(identifier: language)), under: host),
                                           "\(language) \(page)")
                let frame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSValue).rectValue
                XCTAssertTrue(popup.frame.insetBy(dx: -1, dy: -1).contains(frame), "\(language) \(page): \(frame) in \(popup.frame)")
            }
        }
    }

    func testALayoutMinimumLargerThanTheScreenIsReducedToTheScreen() async {
        let visible = NSRect(x: 0, y: 40, width: 1024, height: 546)
        let window = UnfittedWindow(frame: NSRect(x: 20, y: -100, width: 1000, height: 700))
        let sizing = FluidWindowSizingNSView(sizing: .minimum(width: 940, height: 700))
        sizing.visibleFrame = { _ in visible }
        window.contentView = sizing
        await self.drain()
        XCTAssertEqual(window.minSize, NSSize(width: 940, height: 546))
        XCTAssertEqual(window.frame.height, 546)
        XCTAssertTrue(visible.contains(window.frame), "\(window.frame)")
    }

    func testAScreenThatHoldsTheLayoutMinimumKeepsIt() async {
        let visible = NSRect(x: 0, y: 40, width: 1440, height: 860)
        let window = UnfittedWindow(frame: NSRect(x: 20, y: 60, width: 800, height: 500))
        let sizing = FluidWindowSizingNSView(sizing: .minimum(width: 940, height: 700))
        sizing.visibleFrame = { _ in visible }
        window.contentView = sizing
        await self.drain()
        XCTAssertEqual(window.minSize, NSSize(width: 940, height: 700))
        XCTAssertEqual(window.frame.size, NSSize(width: 940, height: 700))
        XCTAssertTrue(visible.contains(window.frame), "Growing at the edge must not push the window off the screen: \(window.frame)")
    }

    func testTheAppsWindowsFollowTheirOwnScreen() async throws {
        let window = UnfittedWindow(frame: NSRect(x: 20, y: 60, width: 800, height: 500))
        window.contentView = NSHostingView(rootView: Color.clear.fluidWindowSizing(.minimum(width: 20_000, height: 20_000)))
        // SwiftUI writes a minimum of its own into the window, sometimes after the app's. What the app asks for counts.
        let fitted = try XCTUnwrap(window.screen).visibleFrame.size
        for _ in 0..<200 where !window.minimums.contains(fitted) { await self.drain() }
        XCTAssertTrue(window.minimums.contains(fitted), "\(window.minimums)")
    }

    /// The player at the lower edge makes a page lower. The bar that a Mac with a mouse then shows takes nothing from the text.
    func testAScrollBarThatAppearsLeavesTheLinesOfATranscriptAsTheyAre() async throws {
        final class Room: ObservableObject { @Published var height: CGFloat = 400 }
        struct Page: View {
            @ObservedObject var room: Room
            var body: some View {
                TranscriptPage(inset: 16) { Marker().frame(maxWidth: .infinity).frame(height: 340) }.frame(width: 500, height: self.room.height)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        final class Mark: NSView {}
        struct Marker: NSViewRepresentable {
            func makeNSView(context _: Context) -> NSView { Mark() }
            func updateNSView(_: NSView, context _: Context) {}
        }
        let room = Room(), (window, host) = self.window(Page(room: room), size: CGSize(width: 500, height: 420))
        defer { window.close() }
        await self.settle(host)
        let scroll = try XCTUnwrap(self.scrollView(in: host)), long = FileTranscriptScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        let (paper, sheet) = self.window(Color.clear, size: CGSize(width: 500, height: 600))
        defer { paper.close() }
        sheet.addSubview(long)
        for view in [scroll, long] { view.scrollerStyle = .legacy }
        func marker(in view: NSView) -> NSView? { view is Mark ? view : view.subviews.lazy.compactMap { marker(in: $0) }.first }
        long.display(entryID: UUID(), text: String(repeating: "Words of a recording that go on. ", count: 60), font: .systemFont(ofSize: 13), color: .black, inset: 16)
        let lines = try XCTUnwrap(long.transcriptView.layoutManager), container = try XCTUnwrap(long.transcriptView.textContainer)
        lines.ensureLayout(for: container)
        let height = lines.usedRect(for: container).height + 32
        for (isLow, isBarShown) in [(false, false), (true, true), (false, false)] {
            room.height = isLow ? 360 : 400
            long.frame.size.height = height + (isLow ? -20 : 20)
            sheet.layoutSubtreeIfNeeded()
            await self.settle(host)
            XCTAssertEqual(scroll.verticalScroller?.isHidden, !isBarShown)
            XCTAssertEqual(long.verticalScroller?.isHidden, !isBarShown, "\(long.frame.height) for \(long.transcriptView.frame.height)")
            let frame = try XCTUnwrap(marker(in: host).map { $0.convert($0.bounds, to: host) })
            XCTAssertEqual([frame.minX, frame.width], [16, 500 - 16 - 20], "low: \(isLow)")
            XCTAssertEqual(container.size.width, 500 - 32, "low: \(isLow)")
        }
    }

    func testAnOnboardingPageScrollsRatherThanShrinkingItsTextFurther() async throws {
        let tall = OnboardingFittedContent(width: 760) { Color.clear.frame(height: 900) }
            .frame(width: 940, height: 400)
        let (window, host) = self.window(tall, size: CGSize(width: 940, height: 400))
        defer { window.close() }
        await self.settle(host)
        let scroll = try XCTUnwrap(self.scrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(document.frame.height, 900 * 0.72, accuracy: 2)
        XCTAssertEqual(scroll.contentView.bounds.height, 400, accuracy: 2)
    }

    func testAnOnboardingPageThatFitsByScalingDoesNotScroll() async throws {
        let page = OnboardingFittedContent(width: 760) { Color.clear.frame(height: 500) }
            .frame(width: 940, height: 400)
        let (window, host) = self.window(page, size: CGSize(width: 940, height: 400))
        defer { window.close() }
        await self.settle(host)
        let scroll = try XCTUnwrap(self.scrollView(in: host))
        XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height, 400, accuracy: 2)
    }

    /// The narrowest main window, 800 points, leaves its page about 512.
    func testDictationHistoryPanesFitTheNarrowestWindow() async throws {
        try await TranscriptionHistoryStore.shared.waitUntilLoaded()
        let width: CGFloat = 512
        let history = TranscriptionHistoryView().appTheme(.light).frame(width: width, height: 420)
        let (window, host) = self.window(history, size: CGSize(width: width, height: 420))
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer { window.close() }
        var split: NSSplitView?
        var seen: Set<String> = []
        for _ in 0..<5 where split == nil {
            host.displayIfNeeded()
            await self.settle(host)
            var pending = [host]
            while split == nil, let view = pending.popLast() {
                split = view as? NSSplitView
                seen.insert(String(describing: type(of: view)))
                pending += view.subviews
            }
        }
        let panes = try XCTUnwrap(split, "The page built only \(seen.sorted())").subviews.filter { !$0.isHidden && $0.frame.width > 2 }
        XCTAssertGreaterThanOrEqual(panes.count, 2)
        for pane in panes {
            let frame = pane.convert(pane.bounds, to: host)
            XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(frame)")
            XCTAssertLessThanOrEqual(frame.maxX, width + 1, "\(frame)")
        }
    }

    private func popup(_ content: some View, size: FluidPopupSize, page: CGSize) throws -> (NSWindow, NSWindow, () -> Void) {
        let parent = NSWindow(contentRect: NSRect(origin: .zero, size: page), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let anchor = NSView()
        parent.contentView?.addSubview(anchor)
        let controller = FluidPopupController()
        controller.anchor = anchor
        controller.size = size
        controller.show(AnyView(content.appTheme(.light)))
        return (parent, try XCTUnwrap(controller.window), {
            controller.close()
            parent.close()
        })
    }

    /// The forms and pages FluidVoice shows in pop-ups that are sized by their content.
    private func popupContents() -> [(String, AnyView)] {
        let totals = StatsShareContent(
            totalWords: 12_400,
            timeSavedMinutes: 210,
            currentStreak: 5,
            totalTranscriptions: 320,
            keystrokesSaved: 61000,
            aiPolishRate: 40,
            talkingWordsPerMinute: 130,
            biggestDayWords: 2100,
            longestDictationWords: 420,
            activity: Array(repeating: 3, count: 28)
        )
        let speakers = (1...6).map {
            SpeakerTranscriptSegment(speaker: "Speaker \($0)", startSeconds: Double($0), endSeconds: Double($0) + 1, text: "Sample")
        }
        let file = FileTranscriptionEntry(fileName: "sample.wav", duration: 7, processingTime: 1, confidence: 1,
                                          text: "Sample", speakerSegments: speakers)
        let word = SettingsStore.CustomDictionaryEntry(triggers: ["pitchy"], replacement: "Pichi")
        return [
            ("share", AnyView(StatsShareSheet(content: totals, close: {}).appTheme(.light))),
            ("analytics", AnyView(AnalyticsPrivacyView().appTheme(.light))),
            ("file speakers", AnyView(FileTranscriptSpeakersSheet(entry: file, focusedSpeaker: nil, onSave: { _ in }, onCancel: {})
                    .appTheme(.light))),
            ("meeting speakers", AnyView(MeetingAssignSpeakersSheet(speakers: [], quotesBySpeaker: [:], tints: [:],
                                                                    onSave: { _ in nil }, onCancel: {}).appTheme(.light))),
            ("dictionary word", AnyView(EditDictionaryEntrySheet(entry: word, existingTriggers: DictionaryTriggerIndex(entries: []),
                                                                 isCaptureBusy: false, onSave: { _ in }).appTheme(.light))),
        ]
    }

    /// The cards of the newest release. A test build's own version has no notes to show.
    private func releaseNotes() throws -> ReleaseHighlightsContent {
        let names = (Bundle.main.urls(forResourcesWithExtension: "md", subdirectory: nil) ?? [])
            .map { $0.deletingPathExtension().lastPathComponent }.filter { $0.hasPrefix("PichiReleaseNotes-v") }
        let tag = try XCTUnwrap(names.max { $0.compare($1, options: .numeric) == .orderedAscending }).dropFirst("PichiReleaseNotes-".count)
        let info = ["CFBundleShortVersionString": String(tag.dropFirst()), "CFBundleVersion": "1", "AppReleaseTag": String(tag)]
        return try XCTUnwrap(ReleaseHighlightsContent.load(info: info, bundle: .main))
    }

    private func window(_ view: some View, size: CGSize) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(size)
        return (window, host)
    }

    private func settle(_ view: NSView) async {
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            await self.drain()
        }
    }

    private func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { continuation.resume() }
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func element(labelled label: String, under root: NSObject) -> NSObject? {
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 10_000 {
            visited += 1
            let selector = NSSelectorFromString("accessibilityLabel")
            if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == label { return node }
            let children = NSSelectorFromString("accessibilityChildren")
            guard node.responds(to: children), let found = node.perform(children)?.takeUnretainedValue() as? [Any] else { continue }
            pending.append(contentsOf: found.compactMap { $0 as? NSObject })
        }
        return nil
    }
}

/// A window of any size and place: AppKit's own fitting to the Mac's real screen is kept out of the test.
@MainActor
private final class UnfittedWindow: NSWindow {
    /// Every minimum that the code under test asked for.
    private(set) var minimums: [NSSize] = []
    override var minSize: NSSize { didSet { self.minimums.append(self.minSize) } }

    init(frame: NSRect) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        self.isReleasedWhenClosed = false
        self.setFrame(frame, display: false)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect { frameRect }
}
