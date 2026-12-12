import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// The floating captions panel groups word-sized streaming rows into one bubble per
/// reading paragraph, so its lazy list and every follow scroll stay proportional to
/// paragraphs instead of words. Synthetic text only; windows stay offscreen.
@MainActor
final class MeetingFloatingCaptionParagraphTests: XCTestCase {
    func testParagraphIsPartialOnlyWhenNoWordIsProtected() {
        let final = MeetingLiveBubbleComposer.Row(id: UUID(), speaker: .them, text: "план", isPartial: false, showsLabel: true)
        let partial = MeetingLiveBubbleComposer.Row(id: UUID(), speaker: .them, text: "ёлка", isPartial: true, showsLabel: false)
        XCTAssertFalse(MeetingLiveCaptionParagraphs.Paragraph(rows: [final, partial]).isPartial)
        XCTAssertTrue(MeetingLiveCaptionParagraphs.Paragraph(rows: [partial]).isPartial)
        XCTAssertEqual(MeetingLiveCaptionParagraphs.Paragraph(rows: [final, partial]).text(includingPartials: false), "план")
    }

    /// A bubble is skipped by `.equatable()` when it compares equal, so a word appended
    /// to the same paragraph must make the bubble unequal or the panel shows stale text.
    func testParagraphBubbleChangesWhenItsParagraphGainsAWord() {
        let first = MeetingLiveBubbleComposer.Row(id: UUID(), speaker: .you, text: "Ёжик", isPartial: false, showsLabel: true)
        let second = MeetingLiveBubbleComposer.Row(id: UUID(), speaker: .you, text: "идёт", isPartial: false, showsLabel: false)
        func bubble(_ rows: [MeetingLiveBubbleComposer.Row]) -> MeetingLiveBubbleRow {
            MeetingLiveBubbleRow(paragraph: .init(rows: rows), hidesPartialFromAccessibility: true,
                interfaceLanguageID: "ru", isTail: true, pending: .empty)
        }
        let grown = bubble([first, second])
        XCTAssertEqual(bubble([first]).row, grown.row, "The bubble keeps the paragraph's identity row")
        XCTAssertNotEqual(bubble([first]), grown)
        XCTAssertEqual(grown, bubble([first, second]))
        XCTAssertEqual(grown.continuation, [second])
    }

    func testWordRowsComposeIntoOneParagraphPerReadingTurn() {
        let snapshot = Self.history(words: 3_000, partial: "следующее слово")
        let rows = MeetingLiveBubbleComposer.rows(for: snapshot)
        let paragraphs = MeetingLiveCaptionParagraphs.compose(rows)
        XCTAssertEqual(rows.count, 3_001)
        // 177 alternating 17-word turns; a turn never exceeds the 320-character split.
        XCTAssertEqual(paragraphs.count, 177)
        XCTAssertEqual(paragraphs.flatMap(\.rows), rows, "Grouping keeps every word, its order and identity")
        XCTAssertTrue(paragraphs.allSatisfy { paragraph in paragraph.rows.allSatisfy { $0.hasSameSpeaker(as: paragraph.rows[0]) } })
        XCTAssertEqual(paragraphs.map(\.showsLabel), Array(repeating: true, count: paragraphs.count))
        XCTAssertEqual(paragraphs.last?.rows.last?.text, "следующее слово", "The growing partial stays in the tail paragraph")
    }

    /// The panel's own list, driven by snapshots the way the coordinator publishes them.
    /// Regression: one bubble per word made the floating document about twelve times
    /// taller than the paragraph document and every follow scroll walked every word.
    func testFloatingListRendersParagraphBubblesAndFollowsProtectedUpdates() throws {
        let initial = Self.history(words: 3_000, partial: nil)
        let floating = Host(snapshot: initial, documentStyle: false)
        defer { floating.close() }
        let document = Host(snapshot: initial, documentStyle: true)
        defer { document.close() }
        let floatingStart = try XCTUnwrap(floating.settle { $0.documentHeight > $0.visibleHeight * 2 })
        let documentStart = try XCTUnwrap(document.settle { $0.documentHeight > $0.visibleHeight * 2 })
        XCTAssertLessThan(floatingStart.documentHeight, documentStart.documentHeight * 4,
            "Bubbles hold reading paragraphs, not single words")
        // A lazy list scrolls by estimated row heights, so one follow scroll can land short
        // of a newly realized tail; the capture ticks that arrive continuously while
        // recording each follow again.
        let opened = try XCTUnwrap(floating.followWithCaptureTicks(), "The pinned panel opens at the newest words")

        // A protected checkpoint of 49 words followed by a preview of the next turn.
        var next = initial
        for index in 0..<49 {
            let start = Double(3_000 + index) * 0.25
            next.utterances.append(.init(id: UUID(), speaker: .them, text: "слово\(index)", start: start, end: start + 0.2))
        }
        next.revision += 1
        next = next.settingPartial(.init(id: UUID(), text: "ещё", start: Double(3_049) * 0.25), for: .you)
        next.revision += 1
        floating.source.snapshot = next
        XCTAssertNotNil(floating.settle { $0.documentHeight > floatingStart.documentHeight })
        let followed = try XCTUnwrap(floating.followWithCaptureTicks(), "The pinned panel follows the appended words")
        XCTAssertGreaterThan(followed.documentHeight, opened.documentHeight)

        // The microphone protects a word under its preview: a new tail paragraph starts.
        next.utterances.append(.init(id: UUID(), speaker: .you, text: "ровно", start: Double(3_049) * 0.25, end: Double(3_049) * 0.25 + 0.2))
        next.revision += 1
        floating.source.snapshot = next
        XCTAssertNotNil(floating.settle { _ in floating.tailText()?.contains("ровно") == true },
            "The new tail paragraph shows the protected word")
        let started = try XCTUnwrap(floating.followWithCaptureTicks())

        // The normal streaming case: protected words join the existing tail bubble, which
        // keeps its identity and grows by several lines without a capture tick.
        let added = (0..<10).map { "продолжение\($0)" }
        for (index, word) in added.enumerated() {
            let start = Double(3_050 + index) * 0.25
            next.utterances.append(.init(id: UUID(), speaker: .you, text: word, start: start, end: start + 0.2))
        }
        next.revision += 1
        floating.source.snapshot = next
        let grown = try XCTUnwrap(floating.settle { _ in floating.tailText()?.contains(added[added.count - 1]) == true },
            "The tail bubble shows words appended to its paragraph")
        XCTAssertTrue(try XCTUnwrap(floating.tailText()).hasPrefix("ровно"), "The words grow the same bubble")
        // Right after the growth the lazy document can still report a stale, larger height
        // (about 130 pt in the integration gate) until the next update. One capture tick, which
        // recording sends continuously, settles it without moving the visible tail.
        let settled = try XCTUnwrap(floating.followWithCaptureTicks(limit: 1),
            "The pinned panel rests at the grown tail after the next capture tick")
        XCTAssertGreaterThan(settled.documentHeight, started.documentHeight + 20, "The tail bubble grew by whole lines")
        XCTAssertEqual(grown.visibleMaxY, settled.visibleMaxY, accuracy: 2,
            "The pinned panel followed the growing tail bubble before any capture tick")
        XCTAssertFalse(floating.window.isVisible)
        XCTAssertFalse(floating.window.isKeyWindow)
    }

    // MARK: - Fixture

    private static let vocabulary = ["план", "встречи", "проект", "review", "отчёт", "ёлка", "data", "сроки", "Ёжик", "next"]

    /// One utterance per protected word, two capture sources alternating in 17-word turns.
    static func history(words count: Int, partial: String?) -> MeetingLiveTranscriptSnapshot {
        var snapshot = MeetingLiveTranscriptSnapshot.empty
        snapshot.revision = 1
        snapshot.availability = .available
        snapshot.utterances = (0..<count).map { index in
            let start = Double(index) * 0.25
            return .init(id: UUID(), speaker: (index / 17) % 2 == 0 ? .you : .them,
                text: Self.vocabulary[index % Self.vocabulary.count], start: start, end: start + 0.2)
        }
        if let partial {
            let speaker: MeetingLiveSpeaker = (count / 17) % 2 == 0 ? .you : .them
            snapshot = snapshot.settingPartial(.init(id: UUID(), text: partial, start: Double(count) * 0.25), for: speaker)
        }
        return snapshot
    }

    private final class Source: ObservableObject {
        @Published var snapshot: MeetingLiveTranscriptSnapshot
        @Published var pending: MeetingPendingSpeechSnapshot = .empty
        init(snapshot: MeetingLiveTranscriptSnapshot) { self.snapshot = snapshot }
    }

    /// Same embedding and size as the floating panel content.
    private struct Harness: View {
        @ObservedObject var source: Source
        let documentStyle: Bool

        var body: some View {
            MeetingLiveTranscriptScrollList(snapshot: self.source.snapshot, pending: self.source.pending,
                hidesPartialFromAccessibility: false, documentStyle: self.documentStyle)
                .padding(14)
                .frame(width: 400, height: 480, alignment: .topLeading)
        }
    }

    private final class Host {
        final class QuietWindow: NSWindow {
            override var canBecomeKey: Bool { false }
            override var canBecomeMain: Bool { false }
        }

        struct Geometry: Equatable {
            let documentHeight: CGFloat
            let visibleHeight: CGFloat
            let visibleMaxY: CGFloat
        }

        let source: Source
        let window: QuietWindow
        let view: NSView

        init(snapshot: MeetingLiveTranscriptSnapshot, documentStyle: Bool) {
            let theme = AppTheme.adaptive(accent: .purple, colorScheme: .light)
            self.source = Source(snapshot: snapshot)
            self.view = NSHostingView(rootView: Harness(source: self.source, documentStyle: documentStyle)
                .appTheme(theme).environment(\.colorScheme, .light))
            self.window = QuietWindow(contentRect: CGRect(x: -10000, y: -10000, width: 400, height: 480),
                styleMask: [.borderless], backing: .buffered, defer: false)
            self.window.isReleasedWhenClosed = false
            self.window.contentView = self.view
        }

        /// Runs layout and run-loop turns until the condition holds and the geometry has
        /// been unchanged for 60 ms (detached row and paragraph composition plus the
        /// deferred follow scroll have landed). Nil when that does not happen in time.
        func settle(cap: TimeInterval = 20, until condition: (Geometry) -> Bool) -> Geometry? {
            let deadline = Date().addingTimeInterval(cap)
            var previous: Geometry?
            var stableSince = Date()
            while Date() < deadline {
                self.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                let current = self.geometry()
                if current != previous { previous = current; stableSince = Date() }
                if let current, condition(current), Date().timeIntervalSince(stableSince) >= 0.06 { return current }
            }
            return nil
        }

        private var pendingRevision: UInt64 = 0

        /// Capture-meter publications with an empty waveform set, as recording sends them,
        /// until the list rests at the tail. Nil when `limit` ticks do not get there.
        func followWithCaptureTicks(limit: Int = 10) -> Geometry? {
            for _ in 0..<limit {
                self.pendingRevision += 1
                self.source.pending = MeetingPendingSpeechSnapshot(isCapturing: true, revision: self.pendingRevision)
                if let geometry = self.settle(until: { _ in true }),
                   abs(geometry.documentHeight - geometry.visibleMaxY) <= 2 { return geometry }
            }
            return nil
        }

        func geometry() -> Geometry? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            guard let scroll = find(self.view), let document = scroll.documentView else { return nil }
            let visible = scroll.contentView.bounds
            let bottom = document.isFlipped ? visible.maxY : document.frame.height - visible.minY
            return .init(documentHeight: document.frame.height, visibleHeight: visible.height, visibleMaxY: bottom)
        }

        /// The text the tail bubble's native caption view currently holds.
        func tailText() -> String? {
            func texts(in view: NSView) -> [NSTextView] {
                ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(texts(in:))
            }
            return texts(in: self.view).last { $0.accessibilityIdentifier() == "meeting.inlineCaption.text" }?.string
        }

        func close() { self.window.close() }
    }
}
