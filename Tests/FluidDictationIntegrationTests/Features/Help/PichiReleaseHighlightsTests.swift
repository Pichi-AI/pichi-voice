import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class PichiReleaseHighlightsTests: XCTestCase {
    private let markdown = """
    [English](#release-0-5-0-en) · [Русский](#release-0-5-0-ru)

    <a name="release-0-5-0-en"></a>

    ## English

    ### What's new

    - Calls respect **mute**.
    - Read the [privacy notes](https://example.com/privacy).

    ### Install

    Download the disk image.

    ---

    <a name="release-0-5-0-ru"></a>

    ## Русский

    ### Что нового

    - Звонки учитывают **отключение микрофона**.
    - Прочтите [заметки](https://example.com/privacy).

    ### Установка

    Скачайте образ диска.

    ---

    **Source** abc123
    """

    func testOfflineSheetPicksOnlyInstalledReleaseAndLocalizedChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bundle")
        let resources = directory.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.\(UUID().uuidString)", "CFBundlePackageType": "BNDL"], format: .xml, options: 0)
        try plist.write(to: directory.appendingPathComponent("Contents/Info.plist"))
        let versions = ["v0.5.0", "v0.5.0-beta.1", "v0.5.0+82-public.1"]
        for tag in versions {
            try self.markdown.replacingOccurrences(of: "Calls respect", with: "\(tag) respects")
                .write(to: resources.appendingPathComponent("PichiReleaseNotes-\(tag).md"), atomically: true, encoding: .utf8)
        }
        let bundle = try XCTUnwrap(Bundle(url: directory))
        func notes(_ tag: Any?, version: String = "0.5.0", build: String = "83") -> ReleaseHighlightsContent? {
            var info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleVersion": build]
            info["AppReleaseTag"] = tag
            return ReleaseHighlightsContent.load(info: info, bundle: bundle)
        }

        let release = try XCTUnwrap(notes("v0.5.0"))
        let english = release.notes(for: Locale(identifier: "en-US"))
        let russian = release.notes(for: Locale(identifier: "ru-RU"))
        XCTAssertEqual(english.map(\.kind), [.bullet, .bullet])
        XCTAssertEqual(russian.map(\.kind), [.bullet, .bullet])
        XCTAssertEqual(english.map { String($0.text.characters) }, ["v0.5.0 respects mute.", "Read the privacy notes."])
        XCTAssertEqual(russian.map { String($0.text.characters) }, ["Звонки учитывают отключение микрофона.", "Прочтите заметки."])
        XCTAssertTrue(english[0].text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(russian[1].text.runs.compactMap(\.link).map(\.absoluteString), ["https://example.com/privacy"])
        #if DEBUG
        XCTAssertEqual(notes(nil)?.displayVersion, "0.5.0")
        XCTAssertEqual(notes("")?.displayVersion, "0.5.0")
        #else
        XCTAssertNil(notes(nil))
        XCTAssertNil(notes(""))
        #endif
        let beta = try XCTUnwrap(notes("v0.5.0-beta.1"))
        XCTAssertEqual(beta.displayVersion, "0.5.0-beta.1")
        XCTAssertEqual(String(try XCTUnwrap(beta.notes(for: .init(identifier: "en")).first).text.characters), "v0.5.0-beta.1 respects mute.")
        XCTAssertNotNil(notes("v0.5.0+82-public.1", build: "82"))
        XCTAssertNil(notes("v0.5.0+82-public.1", build: "83"))
        XCTAssertNil(notes("v0.5.0", version: "0.6.0"))
        XCTAssertNil(notes("v0.5.0-beta.2"))
        XCTAssertNil(notes("../v0.5.0"))
        XCTAssertNil(notes(5))
    }

    func testMissingChangesNeverShowsInstallInstructionsOrTheOtherLanguage() {
        for title in ["### What's new", "### Что нового", "## Русский"] {
            let incomplete = self.markdown.replacingOccurrences(of: title, with: "### Install")
            XCTAssertNil(ReleaseHighlightsContent(markdown: incomplete, displayVersion: "0.5.0"))
        }
    }

    func testShippedReleaseNotesReachTheSheetFromTheAppBundle() throws {
        let urls = Bundle.main.urls(forResourcesWithExtension: "md", subdirectory: nil) ?? []
        let prefix = "PichiReleaseNotes-"
        let tags = urls.map { $0.deletingPathExtension().lastPathComponent }.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        XCTAssertFalse(tags.isEmpty, "A release build needs bundled notes")
        for tag in tags {
            let identity = try XCTUnwrap(UpdateReleaseSelection.pichiVersion(tag))
            let info = ["CFBundleShortVersionString": identity.version, "CFBundleVersion": identity.build ?? "1", "AppReleaseTag": tag]
            let release = try XCTUnwrap(ReleaseHighlightsContent.load(info: info, bundle: .main), tag)
            for language in ["en", "ru"] {
                XCTAssertFalse(release.notes(for: Locale(identifier: language)).isEmpty)
            }
        }
    }

    func testNewestShippedReleaseGivesEveryCardItsOwnIllustration() throws {
        let urls = Bundle.main.urls(forResourcesWithExtension: "md", subdirectory: nil) ?? []
        let prefix = "PichiReleaseNotes-"
        let tags = urls.map { $0.deletingPathExtension().lastPathComponent }.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        let releases = try tags.map { tag -> (tag: String, version: [Int], content: ReleaseHighlightsContent) in
            let identity = try XCTUnwrap(UpdateReleaseSelection.pichiVersion(tag), tag)
            let info = ["CFBundleShortVersionString": identity.version, "CFBundleVersion": identity.build ?? "1", "AppReleaseTag": tag]
            let content = try XCTUnwrap(ReleaseHighlightsContent.load(info: info, bundle: .main), tag)
            return (tag, identity.version.split(separator: ".").compactMap { Int($0) }, content)
        }
        let newest = try XCTUnwrap(releases.max { $0.version.lexicographicallyPrecedes($1.version) }, "A release build needs bundled notes")
        XCTAssertTrue(newest.content.illustratesEveryCard,
                      "\(newest.tag) needs its own card illustrations in ReleaseHighlightsContent.presentation(for:)")
        for language in ["en", "ru"] {
            let cards = newest.content.features(for: Locale(identifier: language))
            XCTAssertEqual(Set(cards.compactMap(\.preview)).count, cards.count, "Each card shows its own feature")
            for card in cards where card.destination != nil {
                XCTAssertFalse(card.action.isEmpty, "A card button names the place it opens")
            }
        }
    }

    func testMeetingReleaseCardsKeepTheirPlacesInBothLanguages() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.6.0", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.6.0", tag: "v0.6.0"))
        for language in ["en", "ru"] {
            let cards = release.features(for: Locale(identifier: language))
            XCTAssertEqual(cards.map(\.preview), [.meetingList, .transcriptPages, .browserCalls])
            XCTAssertEqual(cards.map(\.destination), [.meetings, nil, .meetings], "The page controls are on every long transcript, so that card opens nothing")
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
        }
    }

    func testMeetingPageCardsKeepTheirPlacesInBothLanguages() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.7.0", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.7.0", tag: "v0.7.0"))
        for language in ["en", "ru"] {
            let cards = release.features(for: Locale(identifier: language))
            XCTAssertEqual(cards.map(\.preview), [.meetingSearch, .meetingNotes, .calendarNames])
            XCTAssertEqual(cards.map(\.destination), [.meetings, .meetings, .meetings], "Search, notes and the calendar banner are all on the Meetings page")
            // The default format, "Summary with sources", never reads the notes, so the card names the one that does.
            let format = AppLocalization.text("Templates and custom prompt", locale: Locale(identifier: language))
            XCTAssertTrue(String(cards[1].detail.characters).contains(format), "\(language): \(format)")
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
        }
    }

    /// Fixed bugs are one line and never a card: "New features in detail, bugs in one line" in docs/development/release-notes.md.
    func testAReleaseOfCorrectionsKeepsTheCardsOfTheMainRecentFeatures() throws {
        let releases = try ["0.7.0", "0.7.1"].map { version -> ReleaseHighlightsContent in
            let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v\(version)", withExtension: "md"))
            return try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                          displayVersion: version, tag: "v\(version)"))
        }
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let features = releases[0].features(for: locale)
            let cards = releases[1].features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.meetingSearch, .meetingNotes, .calendarNames])
            XCTAssertEqual(cards.map(\.destination), features.map(\.destination))
            XCTAssertEqual(cards.map(\.title), features.map(\.title))
            XCTAssertEqual(cards.map(\.detail), features.map(\.detail))
            XCTAssertNotNil(releases[1].subtitle(for: locale), "The introduction says that bugs were fixed")
            XCTAssertEqual(releases[1].notes(for: locale).filter { $0.kind == .bullet }.count, 3)
        }
    }

    func testWordAndAgentCardsKeepTheirPlacesInBothLanguages() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.8.0", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.8.0", tag: "v0.8.0"))
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let cards = release.features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.wordPlayback, .savedCorrection, .agentAccess])
            XCTAssertEqual(cards.map(\.destination), [.meetings, .dictionary, .agents])
            XCTAssertTrue(String(cards[2].title.characters).localizedCaseInsensitiveContains(AppLocalization.text("AI Agents", locale: locale)),
                          "\(language): the card names the page as the app does")
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
            // The picture marks the word that plays, so the sentence must hold it in this language too.
            XCTAssertTrue(AppLocalization.text("I’ll share the numbers first.", locale: locale).contains(AppLocalization.text("numbers", locale: locale)), language)
        }
    }

    func testNewLookLeadsTheCardsInBothLanguages() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.0", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.0", tag: "v0.9.0"))
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let cards = release.features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.newLook, .wordPlayback, .agentAccess])
            XCTAssertEqual(cards.map(\.destination), [nil, .meetings, .agents], "The new look is on every page, so its card opens nothing")
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
            let bullets = release.notes(for: locale).filter { $0.kind == .bullet }.map { String($0.text.characters) }
            let page = AppLocalization.text("Speech & AI", locale: locale)
            XCTAssertTrue(bullets[0].contains(page), "\(language): the card names the page as the app does")
        }
    }

    func testFilesForAgentsLeadTheCardsBeforeTheMainRecentFeatures() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.1", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.1", tag: "v0.9.1"))
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let cards = release.features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.agentAccess, .wordPlayback, .newLook])
            XCTAssertEqual(cards.map(\.destination), [.agents, .meetings, nil])
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
            let bullets = release.notes(for: locale).filter { $0.kind == .bullet }.map { String($0.text.characters) }
            XCTAssertTrue(bullets[3].contains(AppLocalization.text("AI Agents", locale: locale)), "\(language): the text names the page as the app does")
        }
    }

    func testSmallerRecordingsLeadTheCardsOfTheirRelease() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.2", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.2", tag: "v0.9.2"))
        XCTAssertTrue(release.illustratesEveryCard)
        for language in ["en", "ru"] {
            let cards = release.features(for: Locale(identifier: language))
            XCTAssertEqual(cards.map(\.preview), [.compactRecordings, .agentAccess, .wordPlayback])
            XCTAssertEqual(cards.map(\.destination), [.meetings, .agents, .meetings])
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
        }
    }

    func testListeningToAWholeMeetingLeadsTheCardsOfItsRelease() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.3", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.3", tag: "v0.9.3"))
        XCTAssertTrue(release.illustratesEveryCard)
        for language in ["en", "ru"] {
            let cards = release.features(for: Locale(identifier: language))
            XCTAssertEqual(cards.map(\.preview), [.wordPlayback, .compactRecordings, .agentAccess])
            XCTAssertEqual(cards.map(\.destination), [.meetings, .meetings, .agents])
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
        }
    }

    func testTheSoundWaveLeadsTheCardsOfItsRelease() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.4", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.4", tag: "v0.9.4"))
        XCTAssertTrue(release.illustratesEveryCard)
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let cards = release.features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.soundWave, .agentAccess, .wordPlayback])
            XCTAssertEqual(cards.map(\.destination), [.dictations, .agents, .meetings])
            XCTAssertFalse(cards.contains { $0.title.characters.isEmpty || $0.detail.characters.isEmpty })
            XCTAssertTrue(String(cards[1].detail.characters).contains(AppLocalization.text("AI Agents", locale: locale)),
                          "\(language): the card names the page as the app does")
        }
    }

    func testNamesInCallsLeadTheCardsOfTheirRelease() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v0.9.7", withExtension: "md"))
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                             displayVersion: "0.9.7", tag: "v0.9.7"))
        XCTAssertTrue(release.illustratesEveryCard)
        for language in ["en", "ru"] {
            let locale = Locale(identifier: language)
            let cards = release.features(for: locale)
            XCTAssertEqual(cards.map(\.preview), [.callNames, .meeting, .agentAccess])
            XCTAssertEqual(cards.map(\.destination), [.meetingSettings, .meetings, .agents])
            XCTAssertTrue(String(cards[0].detail.characters).contains(AppLocalization.text("Use names from call tiles", locale: locale)),
                          "\(language): the card names the setting as the app does")
        }
    }

    func testReleaseWithoutCardEntriesShowsTextOnlyWithoutButtons() throws {
        let markdown = self.markdown.replacingOccurrences(of: "Calls respect **mute**.", with: "**Call audio.** Calls respect mute.")
        let content = try XCTUnwrap(ReleaseHighlightsContent(markdown: markdown, displayVersion: "9.9.9"))
        XCTAssertFalse(content.illustratesEveryCard)
        let cards = content.features(for: Locale(identifier: "en"))
        XCTAssertEqual(cards.map(\.preview), [nil, nil])
        XCTAssertEqual(cards.map(\.destination), [nil, nil])
        XCTAssertEqual(cards.map(\.eyebrow), ["", ""])
        XCTAssertEqual(String(cards[0].title.characters), "Call audio")
        XCTAssertEqual(String(cards[1].title.characters), "")
    }

    func testFeatureIllustrationsRenderInBothLanguages() throws {
        let markdown = self.markdown.replacingOccurrences(of: "Calls respect **mute**.", with: "**Call audio.** Calls respect mute.")
        let content = try XCTUnwrap(ReleaseHighlightsContent(markdown: markdown, displayVersion: "0.5.3"))
        for kind in [ReleaseHighlightsContent.Preview.savedRecording, .callDetection, .meetingList, .transcriptPages, .browserCalls,
                     .meetingSearch, .meetingNotes, .calendarNames, .meeting, .privacy, .wordPlayback, .savedCorrection, .agentAccess, .newLook,
                     .compactRecordings, .soundWave, .callNames] {
            for language in ["en", "ru"] {
                let preview = ReleaseFeaturePreview(kind: kind, content: content)
                    .frame(width: 240, height: 156)
                    .appTheme(.light)
                    .environment(\.locale, Locale(identifier: language))
                XCTAssertNotNil(ImageRenderer(content: preview).cgImage, "\(kind) \(language)")
            }
        }
    }

    func testShippedCardButtonsLeadToTheirFeatureWhenEligible() throws {
        PichiHostedAccessibility.turnOn(for: self)
        for (version, eligible) in [("0.5.3", false), ("0.5.3", true), ("0.6.0", false), ("0.6.0", true), ("0.7.0", false), ("0.7.0", true), ("0.7.1", true)] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v\(version)", withExtension: "md"))
            let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                                 displayVersion: version, tag: "v\(version)"))
            var destinations: [ReleaseHighlightsContent.Destination?] = []
            let view = ReleaseHighlightsView(canExplore: eligible, showsIllustrations: true, content: release) { destinations.append($0) }
                .appTheme(.light)
                .environment(\.locale, Locale(identifier: "en"))
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let places: [(label: String, opens: [ReleaseHighlightsContent.Destination?])] = switch version {
            case "0.5.3": [("Open meetings", []), ("Open meeting settings", [.meetingSettings])]
            // The switch on the 0.6.0 call card is on the Meetings page, so two of its buttons open that page.
            case "0.6.0": [("Open meetings", [.meetings, .meetings]), ("Open meeting settings", [])]
            default: [("Open meetings", [.meetings, .meetings, .meetings]), ("Open meeting settings", [])]
            }
            for (label, opens) in places {
                destinations = []
                let buttons = AccessibilityTree.elements(labelled: label, under: host)
                XCTAssertEqual(buttons.count, opens.count, "\(version) \(label)")
                for button in buttons {
                    XCTAssertEqual(AccessibilityTree.isEnabled(button), eligible, "\(version) \(label)")
                    if eligible { AccessibilityTree.press(button) }
                }
                XCTAssertEqual(destinations, eligible ? opens : [], "\(version) \(label)")
            }
            XCTAssertTrue(AccessibilityTree.elements(labelled: "Open this release on GitHub", under: host).isEmpty)
        }
    }

    /// The parent lays out its own cards in its policy test. Pichi's notes come in two languages and are longer in
    /// Russian, so the cards either fit or scroll. Nothing is cut.
    func testShippedCardsFitOrScrollInBothLanguagesAndAppearances() throws {
        func scrolls(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: scrolls) }
        for version in ["0.7.0", "0.7.1", "0.8.0", "0.9.0", "0.9.1", "0.9.2", "0.9.3", "0.9.4", "0.9.7"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "PichiReleaseNotes-v\(version)", withExtension: "md"))
            let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: try String(contentsOf: url, encoding: .utf8),
                                                                 displayVersion: version, tag: "v\(version)"))
            for language in ["en", "ru"] {
                for theme in [AppTheme.light, .dark] {
                    for illustrated in [false, true] {
                        let view = ReleaseHighlightsView(canExplore: true, showsIllustrations: illustrated, content: release) { _ in }
                            .appTheme(theme)
                            .environment(\.locale, Locale(identifier: language))
                        let whole = NSHostingView(rootView: view).fittingSize
                        let name = "\(version) \(language) pictures \(illustrated)"
                        XCTAssertEqual(whole.width, AppTheme.Look.releaseHighlightsWidth, accuracy: 1, name)
                        if illustrated {
                            XCTAssertLessThanOrEqual(whole.height, AppTheme.Look.releaseHighlightsExpandedHeight - 16,
                                                     "\(name): pictures appear only in a window that shows the cards whole")
                        }
                        let low = NSHostingView(rootView: view)
                        low.frame = NSRect(x: 0, y: 0, width: 784, height: whole.height - 60)
                        low.layoutSubtreeIfNeeded()
                        XCTAssertTrue(scrolls(low), "\(name): a low window scrolls")
                    }
                }
            }
        }
    }

    func testCardDestinationsOpenTheMatchingPlaceInTheApp() {
        XCTAssertEqual(ReleaseHighlightsRoute(.meetings, meetingsEnabled: true), .app(.meetingTranscription))
        XCTAssertEqual(ReleaseHighlightsRoute(.meetings, meetingsEnabled: false), .settings(.fluidMeet))
        XCTAssertEqual(ReleaseHighlightsRoute(.meetingSettings, meetingsEnabled: true), .settings(.fluidMeet))
        XCTAssertEqual(ReleaseHighlightsRoute(.history, meetingsEnabled: false), .app(.changelog))
        XCTAssertEqual(ReleaseHighlightsRoute(.privacy, meetingsEnabled: true), .settings(.dataAndDiagnostics))
        XCTAssertEqual(ReleaseHighlightsRoute(.dictionary, meetingsEnabled: true), .app(.customDictionary))
        XCTAssertEqual(ReleaseHighlightsRoute(.dictations, meetingsEnabled: true), .app(.history))
        XCTAssertEqual(ReleaseHighlightsRoute(.agents, meetingsEnabled: false), .settings(.agents))
    }

    func testCardsUsePublishedTitlesAndKeepInlineLinksInTheDetails() throws {
        let markdown = self.markdown.replacingOccurrences(of: "Calls respect **mute**.", with: "**Call audio.** Calls respect mute.")
        let content = try XCTUnwrap(ReleaseHighlightsContent(markdown: markdown, displayVersion: "0.5.1"))
        let cards = content.features(for: Locale(identifier: "en"))
        XCTAssertEqual(cards.map(\.destination), [nil, .history])
        XCTAssertEqual(String(cards[0].title.characters), "Call audio")
        XCTAssertEqual(String(cards[0].detail.characters), "Calls respect mute.")
        XCTAssertEqual(cards[1].detail.runs.compactMap(\.link).first?.absoluteString, "https://example.com/privacy")
    }

    func testHistoryPreviewIllustratesTheSelectedNotesWithoutRepeatingTheVersion() throws {
        func render(_ markdown: String, version: String, language: String) throws -> Data {
            let content = try XCTUnwrap(ReleaseHighlightsContent(markdown: markdown, displayVersion: version))
            let preview = ReleaseFeaturePreview(kind: .history, content: content)
                .frame(width: 360, height: 156)
                .appTheme(.light)
                .environment(\.locale, Locale(identifier: language))
            let image = try XCTUnwrap(ImageRenderer(content: preview).cgImage)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }

        let notes = self.markdown
            .replacingOccurrences(of: "Calls respect **mute**.", with: "**Call audio.** Calls respect mute.")
            .replacingOccurrences(of: "Read the [privacy notes]", with: "**Privacy.** Read the [privacy notes]")
        let edited = notes.replacingOccurrences(of: "**Call audio.**", with: "**Meeting audio.**")
        let original = try render(notes, version: "0.5.1", language: "en")
        XCTAssertEqual(original, try render(notes, version: "0.5.2", language: "en"))
        XCTAssertNotEqual(original, try render(edited, version: "0.5.1", language: "en"))
        XCTAssertEqual(try render(notes, version: "0.5.1", language: "ru"), try render(edited, version: "0.5.1", language: "ru"))
    }

    func testOnlyHistoryCardNavigatesWhenEligible() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let release = try XCTUnwrap(ReleaseHighlightsContent(markdown: self.markdown, displayVersion: "0.5.1"))
        for eligible in [false, true] {
            var destinations: [ReleaseHighlightsContent.Destination?] = []
            let view = ReleaseHighlightsView(canExplore: eligible, showsIllustrations: true, content: release) { destinations.append($0) }
                .appTheme(.light)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 800, accuracy: 1)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            // The left card explains how to reopen the sheet. Only the right card has an action.
            let title = AppLocalization.text(try XCTUnwrap(release.features(for: AppLocalization.locale).last).action)
            let buttons = AccessibilityTree.elements(labelled: title, under: host)
            XCTAssertEqual(buttons.count, 1, title)
            let button = window.convertFromScreen(AccessibilityTree.frame(of: try XCTUnwrap(buttons.first)))
            XCTAssertGreaterThan(button.minX, host.bounds.midX, "The action is on the right card")
            for x in [button.midX - host.bounds.midX, button.midX] {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type,
                        location: NSPoint(x: x, y: button.midY),
                        modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber,
                        context: nil,
                        eventNumber: 1,
                        clickCount: 1,
                        pressure: 1
                    ))
                    window.sendEvent(event)
                    await Task.yield()
                }
            }
            XCTAssertEqual(destinations, eligible ? [.history] : [])
        }
    }
}
