import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Windows and sheets on screens as small as 1024 x 640, where the menu bar and the Dock leave about 546 points of height.
@MainActor
final class PichiSmallScreenTests: XCTestCase {
    /// What a 1024 x 640 screen leaves to windows.
    private static let smallScreen = CGSize(width: 1024, height: 546)

    func testWhatsNewStaysInsideAShortWindowWithItsTitleAndCloseButton() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let content = try self.releaseNotes()
        for language in ["en", "ru"] {
            for room in [CGSize(width: 800, height: 500), Self.smallScreen] {
                let sheet = ReleaseHighlightsView(canExplore: true, content: content, limit: room) { _ in }
                    .environment(\.locale, Locale(identifier: language))
                let size = NSHostingView(rootView: sheet).fittingSize
                XCTAssertLessThanOrEqual(size.width, room.width, "\(language) \(room)")
                XCTAssertLessThanOrEqual(size.height, room.height, "\(language) \(room)")

                let (window, host) = self.window(sheet, size: size)
                defer { window.close() }
                await self.settle(host)
                let close = try XCTUnwrap(self.element(labelled: AppLocalization.text("Close what’s new"), under: host),
                                          "\(language) \(room)")
                let frame = try XCTUnwrap(close.value(forKey: "accessibilityFrame") as? NSValue).rectValue
                XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(frame), "\(language) \(room): \(frame) in \(window.frame)")
            }
        }
    }

    /// The default window is 1000 x 700, about 648 points under its title bar and toolbar. The same texts are a little
    /// higher on another macOS, so some points stay free.
    func testWhatsNewKeepsItsSizeWhereThereIsRoom() throws {
        let content = try self.releaseNotes()
        for language in ["en", "ru"] {
            func size(_ limit: CGSize?) -> CGSize {
                NSHostingView(rootView: ReleaseHighlightsView(canExplore: true, content: content, limit: limit) { _ in }
                    .environment(\.locale, Locale(identifier: language))).fittingSize
            }
            let natural = size(nil)
            XCTAssertEqual(natural.width, 800)
            XCTAssertEqual(size(CGSize(width: 1440, height: 860)), natural, language)
            XCTAssertEqual(size(CGSize(width: 1000, height: 640)), natural, "\(language): shorter cards keep their pictures")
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

    func testSheetsAreNoLargerThanTheScreen() {
        let room = CGSize(width: Self.smallScreen.width, height: Self.smallScreen.height - 52)
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        // Russian labels are longer, so its sheets are the taller ones.
        for language in ["en", "ru"] {
            setenv("PICHI_INTERFACE_LANGUAGE", language, 1)
            for (name, sheet) in self.sheets() {
                let size = NSHostingView(rootView: sheet.environment(\.pichiSheetRoom, room)
                    .environment(\.locale, Locale(identifier: language))).fittingSize
                XCTAssertLessThanOrEqual(size.width, room.width, "\(language) \(name)")
                XCTAssertLessThanOrEqual(size.height, room.height, "\(language) \(name)")
            }
        }
    }

    func testShortLabelsStandInOneRowUntilTheyWouldBeSqueezed() {
        func size(width: CGFloat) -> CGSize {
            let row = PichiRowOrColumn {
                ForEach(0..<3, id: \.self) { _ in Color.clear.frame(width: 100, height: 20) }
            }
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 1000))
        }
        XCTAssertEqual(size(width: 400).height, 20)
        XCTAssertEqual(size(width: 200).height, 68)
    }

    /// The narrowest main window, 800 points, leaves its page about 512.
    func testDictationHistoryPanesFitTheNarrowestWindow() async throws {
        let width: CGFloat = 512
        let history = TranscriptionHistoryView().appTheme(.light).frame(width: width, height: 420)
        let (window, host) = self.window(history, size: CGSize(width: width, height: 420))
        defer { window.close() }
        await self.settle(host)
        var pending = [host]
        var split: NSSplitView?
        while split == nil, let view = pending.popLast() {
            split = view as? NSSplitView
            pending += view.subviews
        }
        let panes = try XCTUnwrap(split).subviews.filter { !$0.isHidden && $0.frame.width > 2 }
        XCTAssertGreaterThanOrEqual(panes.count, 2)
        for pane in panes {
            let frame = pane.convert(pane.bounds, to: host)
            XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(frame)")
            XCTAssertLessThanOrEqual(frame.maxX, width + 1, "\(frame)")
        }
    }

    func testSheetsKeepTheirSizeOnALargeScreen() {
        let room = CGSize(width: 1728, height: 942)
        let expected: [String: CGSize] = [
            "management": CGSize(width: 720, height: 650),
            "meeting settings": CGSize(width: 820, height: 640),
        ]
        for (name, sheet) in self.sheets() {
            let size = NSHostingView(rootView: sheet.environment(\.pichiSheetRoom, room)).fittingSize
            if let expected = expected[name] {
                XCTAssertEqual(size, expected, name)
            } else {
                XCTAssertEqual(size.width, 640, name)
                XCTAssertGreaterThan(size.height, 494, "The card keeps its full size: \(name)")
            }
        }
    }

    private func sheets() -> [(String, AnyView)] {
        let management = FluidManagementSheet(title: "Model", subtitle: "Connection and models.", symbol: "network", close: {}) {
            Color.clear.frame(height: 900)
        }
        let readiness = MeetingSetupReadiness(
            isCheckingSources: false,
            meetingAudioStatus: "Ready",
            meetingAudioReady: true,
            microphoneStatus: "Ready",
            microphoneReady: true,
            modelStatus: "Ready",
            modelReady: true,
            storageStatus: "Ready",
            storageReady: true,
            activityStatus: "Ready",
            activityReady: true,
            showMicrophoneSettingsAction: false,
            showScreenRecordingSettingsAction: false,
            blockingMessage: nil
        )
        let meeting = MeetingRecordingSettingsSheet(
            draft: .constant(MeetingTranscriptionSetupDraft()),
            retentionPolicy: .constant(.days7),
            applications: [],
            microphones: [],
            readiness: readiness,
            isFirstSetup: false,
            onRefreshSources: {},
            onOpenMicrophoneSettings: {},
            onOpenScreenRecordingSettings: {},
            onOpenVoiceEngine: {},
            onCancel: {},
            onSave: {}
        )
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
        let share = StatsShareSheet(content: totals, close: {})
        return [("management", AnyView(management)), ("meeting settings", AnyView(meeting)), ("share", AnyView(share))]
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
