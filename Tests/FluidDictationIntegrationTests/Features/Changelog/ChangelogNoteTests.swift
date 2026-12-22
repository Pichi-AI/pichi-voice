@testable import FluidVoice_Debug
import Foundation
import XCTest

final class ChangelogNoteTests: XCTestCase {
    func testBilingualReleaseKeepsLinksNativeSectionsAndDuplicateBullets() throws {
        let body = """
        [English](#release-en) · [Русский](#release-ru)

        <a name="release-en"></a>

        ## English

        ### What's new

        - [Download](https://example.org/download)
        - Again
        - Again

        ---

        <a id='release-ru'></a>

        ## Русский

        ### Что нового

        - **Новое** и `<code>`
        """
        let blocks = ChangelogNote.make(from: body, releaseTitle: "Example", version: "1")
        XCTAssertEqual(blocks.map(\.kind), [
            .paragraph, .heading(level: 2), .heading(level: 3), .bullet, .bullet, .bullet,
            .divider, .heading(level: 2), .heading(level: 3), .bullet,
        ])
        XCTAssertEqual(blocks.map { String($0.text.characters) }, [
            "English · Русский", "English", "What's new", "Download", "Again", "Again",
            "", "Русский", "Что нового", "Новое и <code>",
        ])
        XCTAssertEqual(blocks[0].text.runs.compactMap(\.link).map(\.relativeString), ["#release-en", "#release-ru"])
        XCTAssertTrue(blocks[0].isSectionNavigation)
        XCTAssertFalse(blocks[3].isSectionNavigation)
        XCTAssertEqual(blocks[3].text.runs.compactMap(\.link).first?.absoluteString, "https://example.org/download")
        XCTAssertEqual(blocks.compactMap(\.anchor), ["release-en", "release-ru"])
        XCTAssertEqual(blocks[1].anchor, "release-en")
        XCTAssertEqual(blocks[7].anchor, "release-ru")
        XCTAssertTrue(blocks[9].text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(blocks[9].text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }

    func testLegacyPlainNotesAndUpstreamBoilerplate() {
        let body = """
        # Example 1

        First paragraph.

        Second paragraph.

        ## Improvements

        * Corrected text

        [Report issues](https://github.com/altic-dev/FluidVoice/issues)

        ## Contributors

        Names
        """
        let blocks = ChangelogNote.make(from: body, releaseTitle: "Example 1", version: "1")
        XCTAssertEqual(blocks.map { String($0.text.characters) }, ["First paragraph.", "Second paragraph.", "Improvements", "Corrected text"])
    }

    func testDetailsRetainsContentWhileCodeExamplesRemainLiteral() {
        let body = """
        <details><summary>Changes</summary>

        A <em>small</em> fix.

        </details>

        ```
        <a name="sample"></a>
        ```
        """
        let blocks = ChangelogNote.make(from: body, releaseTitle: "Example", version: "1")
        XCTAssertEqual(blocks.map { String($0.text.characters).trimmingCharacters(in: .whitespacesAndNewlines) },
                       ["Changes", "A small fix.", "<a name=\"sample\"></a>"])
        XCTAssertTrue(blocks.compactMap(\.anchor).isEmpty)
    }

    /// Links in a fetched release body open only in-page anchors and http(s) pages.
    @MainActor
    func testReleaseBodyLinksOpenOnlyAnchorsAndWebPages() throws {
        let body = """
        [Русский](#release-ru) [Download](https://example.org/a) [Old](http://example.org/b) [Local](file:///etc/hosts)
        [App](x-fixture-app://run) [Mail](mailto:someone@example.org) [Script](javascript:alert(1)) [Relative](docs/page)

        <a name="release-ru"></a>

        ## Русский
        """
        let releaseURL = try XCTUnwrap(URL(string: "https://example.org/releases/tag/v1"))
        let release = SimpleUpdater.ReleaseNote(version: "v1", title: "Example", notes: body, publishedAt: nil,
                                                url: releaseURL, isPrerelease: false)
        var positions: [ChangelogReleaseCard.Position] = []
        let card = ChangelogReleaseCard(release: release, isLatest: true, theme: .dark, scrollTo: { positions.append($0) })
        let blocks = card.noteBlocks
        let links = blocks[0].text.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 8)
        let anchor = try XCTUnwrap(blocks.firstIndex { $0.anchor == "release-ru" })
        XCTAssertEqual(links.map { card.linkTarget($0, in: blocks) }, [
            .note(anchor),
            .web(try XCTUnwrap(URL(string: "https://example.org/a"))),
            .web(try XCTUnwrap(URL(string: "http://example.org/b"))),
            .discarded, .discarded, .discarded, .discarded, .discarded,
        ])
        // An anchor missing from the body resolves against the release page, never another scheme.
        let missing = try XCTUnwrap(URL(string: "#elsewhere"))
        XCTAssertEqual(card.linkTarget(missing, in: blocks), .web(try XCTUnwrap(URL(string: "https://example.org/releases/tag/v1#elsewhere"))))
        let unpublished = ChangelogReleaseCard(release: .init(version: "v1", title: "Example", notes: body, publishedAt: nil,
                                                              url: nil, isPrerelease: false), isLatest: true, theme: .dark, scrollTo: { _ in })
        XCTAssertEqual(unpublished.linkTarget(missing, in: blocks), .discarded)

        _ = card.openLink(links[0], in: blocks)
        _ = card.openLink(links[3], in: blocks)
        XCTAssertEqual(positions.map(\.index), [anchor], "Only the in-page anchor scrolls; a discarded link has no effect")
    }

    /// Pichi: a short "Feature name:" lead-in is bolded through its colon so long lists scan by name.
    @MainActor
    func testShortLeadInIsBoldedThroughItsColon() {
        let text = AttributedString("Auto-send: presses your send key after dictation.")
        let emphasized = ChangelogNoteBlock.emphasizingLeadIn(text)
        let bold = emphasized.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        XCTAssertEqual(bold.map { String(emphasized[$0.range].characters) }, ["Auto-send:"])
        XCTAssertEqual(String(emphasized.characters), String(text.characters))
    }

    /// Long, dotted, styled, linked or missing lead-ins stay as written.
    @MainActor
    func testLeadInStaysAsWrittenWhenItIsNotAShortPlainName() {
        let plain = [
            "No lead-in here, just a sentence.",
            String(repeating: "x", count: 41) + ": too long to be a name",
            "Version 1.2: a dotted lead-in",
        ]
        for value in plain {
            let text = AttributedString(value)
            XCTAssertEqual(ChangelogNoteBlock.emphasizingLeadIn(text), text, value)
        }
        let blocks = ChangelogNote.make(from: "- **Styled**: note\n- [Linked](https://example.org): note",
                                        releaseTitle: "Example", version: "1")
        XCTAssertEqual(blocks.map { String($0.text.characters) }, ["Styled: note", "Linked: note"])
        for block in blocks {
            XCTAssertEqual(ChangelogNoteBlock.emphasizingLeadIn(block.text), block.text)
        }
    }

    /// Pichi: the version and release date follow the interface language and its date format.
    @MainActor
    func testReleaseMetadataFollowsTheInterfaceLanguage() {
        let originalLanguage = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let originalLanguage { setenv("PICHI_INTERFACE_LANGUAGE", originalLanguage, 1) }
            else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        // Noon UTC keeps the same calendar day in every common time zone.
        let published = Date(timeIntervalSince1970: 1_796_990_400)
        func release(title: String, publishedAt: Date?) -> SimpleUpdater.ReleaseNote {
            .init(version: "v1.2.3", title: title, notes: "", publishedAt: publishedAt, url: nil, isPrerelease: false)
        }
        let named = release(title: "Winter update", publishedAt: published)
        let versioned = release(title: "Pichi Voice v1.2.3", publishedAt: published)

        setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.english.rawValue, 1)
        let english = PichiInterfaceLanguage.english.locale
        XCTAssertEqual(ChangelogReleaseCard.metadataText(for: named, locale: english), "Version v1.2.3, released December 11, 2026")
        XCTAssertEqual(ChangelogReleaseCard.metadataText(for: versioned, locale: english), "Released December 11, 2026")
        XCTAssertEqual(ChangelogReleaseCard.metadataText(for: release(title: "Winter update", publishedAt: nil), locale: english), "v1.2.3")
        XCTAssertNil(ChangelogReleaseCard.metadataText(for: release(title: "Pichi Voice v1.2.3", publishedAt: nil), locale: english))

        setenv("PICHI_INTERFACE_LANGUAGE", PichiInterfaceLanguage.russian.rawValue, 1)
        let russian = PichiInterfaceLanguage.russian.locale
        // The platform's Russian long date puts a narrow no-break space (U+202F) before "г.".
        // Which space it uses is CLDR data, not the language or format checked here.
        func plainSpaces(_ text: String?) -> String? {
            text?.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        XCTAssertEqual(plainSpaces(ChangelogReleaseCard.metadataText(for: named, locale: russian)), "Версия v1.2.3, выпущена 11 декабря 2026 г.")
        XCTAssertEqual(plainSpaces(ChangelogReleaseCard.metadataText(for: versioned, locale: russian)), "Выпущена 11 декабря 2026 г.")
    }
}
