@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: an unsent command text belongs to its own chat and leaves with it. Kept from the standalone probe that the
/// parent dropped.
final class CommandSessionDraftsTests: XCTestCase {
    func testDraftsBelongToTheirChats() {
        var drafts = CommandSessionDrafts()
        drafts.set("Explain this file", for: "first")
        drafts.set("line one\n  line two  ", for: "second")
        XCTAssertEqual(drafts.text(for: "first"), "Explain this file")
        XCTAssertEqual(drafts.text(for: "second"), "line one\n  line two  ", "Formatting and spaces stay while editing")
        XCTAssertEqual(drafts.text(for: "third"), "")
        drafts.set("", for: "first")
        XCTAssertEqual(drafts.text(for: "first"), "")
        XCTAssertEqual(drafts.text(for: "second"), "line one\n  line two  ")
        drafts.set("orphan", for: nil)
        XCTAssertEqual(drafts.text(for: nil), "")

        var copy = drafts
        copy.set("other edit", for: "second")
        XCTAssertEqual(drafts.text(for: "second"), "line one\n  line two  ", "A copied window cannot change this one's draft")
    }

    func testRemovedChatsNeverGetTheirDraftBack() {
        var drafts = CommandSessionDrafts()
        var live: [String] = []
        for index in 0..<300 {
            let id = "session-\(index)"
            drafts.set("draft-\(index)", for: id)
            live.append(id)
            if live.count > 30 {
                let removed = live.removeFirst()
                drafts.retain(sessionIDs: live)
                XCTAssertEqual(drafts.text(for: removed), "")
            }
            XCTAssertEqual(drafts.text(for: id), "draft-\(index)")
        }
        XCTAssertTrue((270..<300).allSatisfy { drafts.text(for: "session-\($0)") == "draft-\($0)" })
        drafts.retain(sessionIDs: [])
        drafts.retain(sessionIDs: live)
        XCTAssertTrue(live.allSatisfy { drafts.text(for: $0).isEmpty })
    }

    func testHistoryDocksOnlyInAWideWindowAndOnlyWhenWanted() {
        let threshold = CommandWorkspaceLayout.dockedHistoryMinimumWidth
        for width: CGFloat in [0, 640, threshold - 0.5] {
            XCTAssertFalse(CommandWorkspaceLayout.showsDockedHistory(width: width, preferred: true), "\(width)")
        }
        for width: CGFloat in [threshold, threshold + 0.5, 1440] {
            XCTAssertTrue(CommandWorkspaceLayout.showsDockedHistory(width: width, preferred: true), "\(width)")
            XCTAssertFalse(CommandWorkspaceLayout.showsDockedHistory(width: width, preferred: false), "\(width)")
        }
        XCTAssertLessThan(CommandWorkspaceLayout.sidebarWidth, threshold)
    }
}
