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
}
