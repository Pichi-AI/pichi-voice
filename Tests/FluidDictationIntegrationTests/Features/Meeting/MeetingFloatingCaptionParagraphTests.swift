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

    /// SwiftUI compares the text before and after every new word. Paragraphs that did not change must be the very
    /// arrays that are on screen, or a two-hour meeting is compared word by word on the main thread.
    func testANewWordKeepsTheArraysOfUnchangedParagraphs() async throws {
        func storage(_ paragraph: MeetingLiveCaptionParagraphs.Paragraph) -> UnsafeRawPointer? {
            paragraph.rows.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        }
        let history = Self.history(words: 3_000, partial: "следующее слово")
        let shown = try await MeetingLiveCaptionParagraphs.composeForDisplay(MeetingLiveBubbleComposer.rows(for: history))
        var rows = MeetingLiveBubbleComposer.rows(for: history)
        rows[rows.count - 1].text = "следующее слово растёт"
        rows[20].text = "исправлено"
        let next = try await MeetingLiveCaptionParagraphs.composeForDisplay(rows, after: shown)
        XCTAssertEqual(next, MeetingLiveCaptionParagraphs.compose(rows), "What is on screen never changes the text")
        let changed = zip(shown, next).enumerated().filter { storage($0.element.0) != storage($0.element.1) }.map(\.offset)
        XCTAssertEqual(changed, [1, next.count - 1], "Only the corrected and the growing paragraph are new")

        // Words can also go away, and another meeting shares nothing with the shown one.
        let shorter = try await MeetingLiveCaptionParagraphs.composeForDisplay(Array(rows.prefix(30)), after: next)
        XCTAssertEqual(shorter, MeetingLiveCaptionParagraphs.compose(Array(rows.prefix(30))))
        let other = MeetingLiveBubbleComposer.rows(for: Self.history(words: 40, partial: "другая встреча"))
        let replaced = try await MeetingLiveCaptionParagraphs.composeForDisplay(other, after: shorter)
        XCTAssertEqual(replaced, MeetingLiveCaptionParagraphs.compose(other))
    }

    func testGrowthIsLayoutChangeRatherThanScrollIntent() {
        let originalViewport = MeetingCaptionScrollTracking.Geometry(contentBottom: 320, viewportHeight: 320,
            viewportWidth: 520, contentHeight: 1000, contentOffset: 680)
        let realizedHistory = MeetingCaptionScrollTracking.Geometry(contentBottom: 1040, viewportHeight: 320,
            viewportWidth: 520, contentHeight: 1040, contentOffset: 0)
        XCTAssertTrue(realizedHistory.layoutChanged(from: originalViewport))
        XCTAssertFalse(realizedHistory.viewportChanged(from: originalViewport),
                       "Realizing older lazy paragraphs cannot issue a viewport-resize follow request")
        let narrower = MeetingCaptionScrollTracking.Geometry(contentBottom: 1040, viewportHeight: 320,
            viewportWidth: 340, contentHeight: 1040, contentOffset: 0)
        XCTAssertTrue(narrower.viewportChanged(from: realizedHistory), "Width reflow remains a real viewport change")
        typealias Geometry = MeetingCaptionScrollTracking.Geometry
        let before = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 600, contentOffset: 300)
        let grown = Geometry(contentBottom: 900, viewportHeight: 300, contentHeight: 1200, contentOffset: 300)
        XCTAssertEqual(before.isPinnedToBottom, true)
        XCTAssertEqual(grown.isPinnedToBottom, false, "Proximity changes, but the follow preference must not")
        XCTAssertTrue(grown.layoutChanged(from: before))
        XCTAssertFalse(grown.offsetChanged(from: before))
        XCTAssertTrue(grown.followPreference(after: before, currentlyFollowing: true, userIsScrolling: true))
        let userScrolled = Geometry(contentBottom: 450, viewportHeight: 300, contentHeight: 600, contentOffset: 150)
        XCTAssertFalse(userScrolled.layoutChanged(from: before))
        XCTAssertTrue(userScrolled.offsetChanged(from: before))
        XCTAssertEqual(userScrolled.isPinnedToBottom, false)
        XCTAssertFalse(userScrolled.followPreference(after: before, currentlyFollowing: true, userIsScrolling: true))
        let reflow = Geometry(contentBottom: 850, viewportHeight: 300, contentHeight: 1200, contentOffset: 350)
        XCTAssertTrue(reflow.followPreference(after: before, currentlyFollowing: true, userIsScrolling: true),
                      "A reflow that also adjusts the offset must retain the follow preference")
    }

    func testFastBottomCrossingLatchesFollowThroughRubberBandRecoil() {
        typealias Geometry = MeetingCaptionScrollTracking.Geometry
        let older = Geometry(contentBottom: 450, viewportHeight: 300, contentHeight: 900, contentOffset: 450)
        let overshoot = Geometry(contentBottom: 276, viewportHeight: 300, contentHeight: 900, contentOffset: 624)
        let rebound = Geometry(contentBottom: 292, viewportHeight: 300, contentHeight: 900, contentOffset: 608)
        let bottom = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 900, contentOffset: 600)
        var following = overshoot.followPreference(after: older, currentlyFollowing: false, userIsScrolling: true)
        XCTAssertTrue(following, "A fast gesture can cross the bottom without stopping on its exact offset")
        following = rebound.followPreference(after: overshoot, currentlyFollowing: following, userIsScrolling: true)
        XCTAssertTrue(following, "Bottom recoil must not be interpreted as scrolling up to read older text")
        following = bottom.followPreference(after: rebound, currentlyFollowing: following, userIsScrolling: true)
        XCTAssertTrue(following)
        let grown = Geometry(contentBottom: 350, viewportHeight: 300, contentHeight: 950, contentOffset: 600)
        XCTAssertTrue(grown.followPreference(after: bottom, currentlyFollowing: following, userIsScrolling: true),
                      "New content after reaching the bottom retains follow intent")
        let upward = Geometry(contentBottom: 322, viewportHeight: 300, contentHeight: 900, contentOffset: 578)
        XCTAssertFalse(upward.followPreference(after: bottom, currentlyFollowing: following, userIsScrolling: true),
                       "A subsequent genuine upward drag still pauses following")
    }

    func testFinalBottomGeometryCanArriveAfterScrollPhaseBecameIdle() {
        typealias Geometry = MeetingCaptionScrollTracking.Geometry
        let almost = Geometry(contentBottom: 322, viewportHeight: 300, contentHeight: 900, contentOffset: 578)
        let bottom = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 900, contentOffset: 600)
        XCTAssertTrue(bottom.followPreference(after: almost, currentlyFollowing: false, userIsScrolling: false),
                      "The final geometry callback must resume even when the phase callback has already delivered idle")
        let near = Geometry(contentBottom: 320, viewportHeight: 300, contentHeight: 900, contentOffset: 580)
        XCTAssertFalse(near.followPreference(after: almost, currentlyFollowing: false, userIsScrolling: false),
                       "Moving toward the end without reaching it must not resume following")
        XCTAssertFalse(bottom.followPreference(after: bottom, currentlyFollowing: false, userIsScrolling: false),
                       "An unchanged position carries no new user intent")
        let beforeShrink = Geometry(contentBottom: 450, viewportHeight: 300, contentHeight: 1050, contentOffset: 600)
        XCTAssertFalse(bottom.followPreference(after: beforeShrink, currentlyFollowing: false, userIsScrolling: true),
                       "Content shrink alone must not opt an older-text reader back into following")
        let duringGrowth = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 1050, contentOffset: 750)
        XCTAssertFalse(duringGrowth.followPreference(after: bottom, currentlyFollowing: false, userIsScrolling: true),
                       "Layout compensation alone must not opt the reader back into following")
    }

    func testBottomCrossingCoalescedWithNewCaptionsStillResumes() {
        typealias Geometry = MeetingCaptionScrollTracking.Geometry
        let older = Geometry(contentBottom: 450, viewportHeight: 300, contentHeight: 900, contentOffset: 450)
        let crossed = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 950, contentOffset: 650)
        XCTAssertTrue(crossed.followPreference(after: older, currentlyFollowing: false, userIsScrolling: true))
        XCTAssertTrue(crossed.followPreference(after: older, currentlyFollowing: false, userIsScrolling: false),
                      "The same genuine travel can arrive after the kinetic phase ends")
        let overshoot = Geometry(contentBottom: 280, viewportHeight: 300, contentHeight: 950, contentOffset: 670)
        XCTAssertTrue(crossed.followPreference(after: overshoot, currentlyFollowing: true, userIsScrolling: true))
        let compensated = Geometry(contentBottom: 450, viewportHeight: 300, contentHeight: 950, contentOffset: 500)
        XCTAssertFalse(compensated.followPreference(after: older, currentlyFollowing: false, userIsScrolling: true),
                       "Height compensation is not genuine finger travel toward the bottom")
    }

    func testUpwardDragPausesOnlyScrollableTextAndLatestMotionKeepsFollowing() {
        typealias Geometry = MeetingCaptionScrollTracking.Geometry
        let short = Geometry(contentBottom: 100, viewportHeight: 300, contentHeight: 100, contentOffset: 0)
        let bounce = Geometry(contentBottom: 120, viewportHeight: 300, contentHeight: 100, contentOffset: -20)
        XCTAssertTrue(bounce.followPreference(after: short, currentlyFollowing: true, userIsScrolling: true))
        let bottom = Geometry(contentBottom: 300, viewportHeight: 300, contentHeight: 900, contentOffset: 600)
        let up = Geometry(contentBottom: 320, viewportHeight: 300, contentHeight: 900, contentOffset: 580)
        XCTAssertFalse(up.followPreference(after: bottom, currentlyFollowing: true, userIsScrolling: true))
        let growingWhileUp = Geometry(contentBottom: 360, viewportHeight: 300, contentHeight: 940, contentOffset: 580)
        XCTAssertFalse(growingWhileUp.followPreference(after: bottom, currentlyFollowing: true, userIsScrolling: true),
                       "New captions must not override simultaneous reading of older text")
        XCTAssertTrue(growingWhileUp.followPreference(after: bottom, currentlyFollowing: true, userIsScrolling: false),
                      "Layout growth without a user gesture must keep following")
        let momentumUp = Geometry(contentBottom: 330, viewportHeight: 300, contentHeight: 900, contentOffset: 570)
        XCTAssertFalse(momentumUp.followPreference(after: up, currentlyFollowing: false, userIsScrolling: true),
                       "A small deliberate upward drag must remain paused during deceleration")
        let older = Geometry(contentBottom: 700, viewportHeight: 300, contentHeight: 900, contentOffset: 200)
        let movingDown = Geometry(contentBottom: 600, viewportHeight: 300, contentHeight: 900, contentOffset: 300)
        XCTAssertTrue(movingDown.followPreference(after: older, currentlyFollowing: true, userIsScrolling: true),
                      "An explicit latest action must remain active during its animation")
        XCTAssertFalse(movingDown.followPreference(after: older, currentlyFollowing: false, userIsScrolling: true),
                       "A reader moving down through older text has not reached the bottom yet")
        XCTAssertFalse(up.followPreference(after: movingDown, currentlyFollowing: false, userIsScrolling: true),
                       "Twenty points above the bottom must not resume following")
        XCTAssertTrue(bottom.followPreference(after: movingDown, currentlyFollowing: false, userIsScrolling: true))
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
            "The pinned panel rests at the grown tail after the next capture tick. "
                + "Tick \(floating.source.pending.revision) observed \(floating.source.observedTick), "
                + "before \(grown), after \(String(describing: floating.geometry()))")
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
        // Track delivery without publishing an extra update that could scroll the list.
        var observedTick: UInt64 = 0
        init(snapshot: MeetingLiveTranscriptSnapshot) { self.snapshot = snapshot }
    }

    /// Same embedding and size as the floating panel content.
    private struct Harness: View {
        @ObservedObject var source: Source
        let documentStyle: Bool

        var body: some View {
            MeetingLiveTranscriptScrollList(snapshot: self.source.snapshot, pending: self.source.pending,
                hidesPartialFromAccessibility: false, documentStyle: self.documentStyle)
                .onChange(of: self.source.pending.revision) { _, revision in self.source.observedTick = revision }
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
            var atBottom: Bool { abs(self.documentHeight - self.visibleMaxY) <= 2 }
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

        /// Count stability only after this update is visible. An old layout can sit still
        /// while rows are being composed. One slow run-loop turn is not a settled layout.
        func settle(cap: TimeInterval = 20, until condition: (Geometry) -> Bool) -> Geometry? {
            let deadline = ContinuousClock.now.advanced(by: .seconds(cap))
            var previous: Geometry?
            var stableSince = ContinuousClock.now
            var turns = 0
            while ContinuousClock.now < deadline {
                self.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                guard let current = self.geometry(), condition(current) else {
                    previous = nil
                    continue
                }
                if current != previous {
                    previous = current
                    stableSince = .now
                    turns = 0
                }
                turns += 1
                if turns >= 4, stableSince.duration(to: .now) >= .milliseconds(60) { return current }
            }
            return nil
        }

        private var pendingRevision: UInt64 = 0

        /// Capture-meter publications with an empty waveform set, as recording sends them,
        /// until the list rests at the tail. Nil when `limit` ticks do not get there.
        func followWithCaptureTicks(limit: Int = 10) -> Geometry? {
            for tick in 0..<limit {
                self.pendingRevision += 1
                let revision = self.pendingRevision
                self.source.pending = MeetingPendingSpeechSnapshot(isCapturing: true, revision: revision)
                // Intermediate ticks can correct an estimate. On the final tick, wait for
                // the actual bottom within the same deadline, without posting another tick.
                let geometry = self.settle { current in
                    self.source.observedTick == revision && (tick + 1 < limit || current.atBottom)
                }
                guard let geometry else { return nil }
                if geometry.atBottom { return geometry }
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
