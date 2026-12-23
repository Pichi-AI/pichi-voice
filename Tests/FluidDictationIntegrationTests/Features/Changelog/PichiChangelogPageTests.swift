import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: release cards size headings by level, keep each note on its own line and show the release date;
/// the changelog page shows the saved notes of the current update channel and publishes its refresh action to
/// the window toolbar. A prewarmed page never fetches release notes.
@MainActor
final class PichiChangelogPageTests: XCTestCase {
    /// The shape of the page's saved notes, as `ChangelogView` encodes them.
    private struct SavedNotes: Codable {
        let releases: [SimpleUpdater.ReleaseNote]
        let savedAt: Date
    }

    private func release(_ notes: String, title: String = "Pichi Voice 1.2.3", publishedAt: Date? = nil) -> SimpleUpdater.ReleaseNote {
        SimpleUpdater.ReleaseNote(version: "1.2.3", title: title, notes: notes, publishedAt: publishedAt, url: nil, isPrerelease: false)
    }

    private func card(_ release: SimpleUpdater.ReleaseNote, theme: AppTheme) -> some View {
        ChangelogReleaseCard(release: release, isLatest: false, theme: theme, scrollTo: { _ in })
    }

    /// Height at the page's card width, or the ideal size when `width` is nil.
    private func size(_ view: some View, theme: AppTheme, width: CGFloat? = 640) -> CGSize {
        let measured = width == nil ? AnyView(view.fixedSize().appTheme(theme)) : AnyView(view.appTheme(theme))
        return NSHostingController(rootView: measured).sizeThatFits(in: NSSize(width: width ?? 4_000, height: 10_000))
    }

    private func block(_ markdown: String) throws -> ChangelogNote {
        try XCTUnwrap(ChangelogNote.make(from: markdown, releaseTitle: "Pichi Voice 1.2.3", version: "1.2.3").first)
    }

    private func settle(_ view: NSView, timeout: TimeInterval = 2, until condition: () -> Bool = { false }) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testHeadingsOutsizeTheNotesAndBulletsCarryNoMarker() throws {
        let section = try self.block("## Faster start")
        let subsection = try self.block("### Faster start")
        let bullet = try self.block("- Faster start")
        let paragraph = try self.block("Faster start")
        XCTAssertEqual([section, subsection, bullet, paragraph].map(\.kind), [.heading(level: 2), .heading(level: 3), .bullet, .paragraph])
        for theme in [AppTheme.light, .dark] {
            let widths = [section, subsection, bullet, paragraph].map {
                self.size(ChangelogNoteBlock(block: $0, theme: theme), theme: theme, width: nil).width
            }
            XCTAssertGreaterThan(widths[0], widths[1], "A section heading uses the larger title role")
            XCTAssertGreaterThan(widths[1], widths[3], "A subheading still outsizes the notes")
            XCTAssertEqual(widths[2], widths[3], accuracy: 0.5, "Each note is its own line, without a marker")
        }
    }

    func testReleaseDateAddsAMetadataLineUnlessTheTitleAlreadyNamesTheVersion() throws {
        let notes = "Faster start."
        let published = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12)))
        let dated = self.release(notes, title: "Pichi Voice", publishedAt: published)
        let bare = self.release(notes)
        XCTAssertNil(ChangelogReleaseCard.metadataText(for: bare, locale: Locale(identifier: "en")))
        for theme in [AppTheme.light, .dark] {
            XCTAssertGreaterThan(self.size(self.card(dated, theme: theme), theme: theme).height,
                                 self.size(self.card(bare, theme: theme), theme: theme).height + 8,
                                 "The version and release date get their own line")
        }
    }

    func testTheNewestReleaseCarriesABadgeInTheInterfaceLanguage() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        for (language, badge) in [("ru", "Последняя"), ("en", "Latest")] {
            setenv("PICHI_INTERFACE_LANGUAGE", language, 1)
            for isLatest in [true, false] {
                let card = ChangelogReleaseCard(release: self.release("Faster start."), isLatest: isLatest, theme: .light, scrollTo: { _ in })
                let host = NSHostingView(rootView: AnyView(card.frame(width: 640, height: 300)
                    .environment(\.locale, AppLocalization.locale).appTheme(.light)))
                host.frame = NSRect(x: 0, y: 0, width: 640, height: 300)
                let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 300),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFrontRegardless()
                defer { window.contentView = nil; window.close() }
                try await self.settle(host) { AccessibilityTree.texts(under: host).contains { $0.contains("Pichi Voice 1.2.3") } }
                XCTAssertEqual(AccessibilityTree.texts(under: host).contains(badge), isLatest, "\(language), newest: \(isLatest)")
            }
        }
    }

    /// The notes of a release begin with links to their languages and part them with a line.
    func testACardLinksToItsReleaseAndToTheSectionsOfItsNotes() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let notes = "[English](#english) · [Русский](#russian)\n\n## English\n\nFaster start.\n\n---\n\n## Русский\n\nБыстрый запуск."
        let kinds = ChangelogNote.make(from: notes, releaseTitle: "Pichi Voice 1.2.3", version: "1.2.3").map(\.kind)
        XCTAssertEqual(kinds, [.paragraph, .heading(level: 2), .paragraph, .divider, .heading(level: 2), .paragraph])
        let release = SimpleUpdater.ReleaseNote(
            version: "1.2.3", title: "Pichi Voice 1.2.3", notes: notes, publishedAt: nil, url: URL(string: "https://example.com/release"), isPrerelease: false
        )
        await PichiInterfaceLanguageOverride.run(.russian) {
            let card = self.card(release, theme: .light).environment(\.locale, PichiInterfaceLanguage.russian.locale)
            let host = PichiMeetingUIHost(card, size: NSSize(width: 640, height: 500))
            defer { host.close() }
            let expected: Set = ["Открыть этот выпуск на GitHub", "English", "Русский", "Faster start.", "Быстрый запуск."]
            let isShown = await host.settle(timeout: 3) { AccessibilityTree.texts(under: host.view).isSuperset(of: expected) }
            let texts = AccessibilityTree.texts(under: host.view)
            XCTAssertTrue(isShown, "Missing: \(expected.subtracting(texts).sorted())")
            XCTAssertFalse(texts.contains { $0.trimmingCharacters(in: .whitespaces) == "·" }, "The dot between the links is not read aloud")
        }
    }

    func testPageShowsTheSavedNotesOfItsChannelAndPublishesItsRefreshAction() async throws {
        let key = "FluidVoiceChangelogCache.\(SettingsStore.shared.betaReleasesEnabled ? "beta" : "stable")"
        let original = UserDefaults.standard.data(forKey: key)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }

        /// The page as the window builds it ahead of a visit: the prewarm holds back its network refresh.
        func contentHeight(theme: AppTheme) async throws -> CGFloat {
            let prewarm = FluidPagePrewarmState()
            prewarm.begin()
            defer { prewarm.end(presented: false) }
            let toolbar = FluidPageToolbarStore()
            let page = ChangelogView()
                .environment(\.fluidPagePrewarmState, prewarm)
                .environment(\.fluidPageToolbarStore, toolbar)
                .environment(\.fluidPageToolbarPage, .changelog)
                .frame(width: 760, height: 600)
                .appTheme(theme)
            let host = NSHostingView(rootView: AnyView(page))
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 600),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await self.settle(host) { toolbar.actions[.changelog] != nil }
            XCTAssertNotNil(toolbar.actions[.changelog], "The page publishes its refresh action to the toolbar")
            try await self.settle(host, timeout: 0.2)
            let height = self.scrollContentHeight(in: host)
            host.rootView = AnyView(EmptyView())
            try await self.settle(host) { toolbar.actions[.changelog] == nil }
            XCTAssertNil(toolbar.actions[.changelog], "A removed page takes its action out of the toolbar")
            return height
        }

        UserDefaults.standard.removeObject(forKey: key)
        let empty = try await contentHeight(theme: .light)
        let notes = (1...8).map { "Saved paragraph \($0) of the release notes." }.joined(separator: "\n\n")
        UserDefaults.standard.set(try JSONEncoder().encode(SavedNotes(releases: [self.release(notes)], savedAt: Date())), forKey: key)
        let saved = try await contentHeight(theme: .dark)
        XCTAssertGreaterThan(saved, empty + 100, "The saved notes of the current channel replace the empty card")
    }

    private func scrollContentHeight(in view: NSView) -> CGFloat {
        var heights: [CGFloat] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView { heights.append(document.frame.height) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return heights.max() ?? 0
    }
}
