import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// How the macOS live caption views and the per-update main-actor work scale with a
/// word-sized streaming transcript (one live utterance per protected word). Synthetic
/// text only; windows stay offscreen and cannot become key or main. A measurement, not
/// a gate: it takes tens of seconds, so it runs only with PICHI_CAPTION_SCALING_MEASURE=1
/// and prints CAPTIONS_PERF lines (also attached to the result bundle).
@MainActor
final class MeetingLiveCaptionScalingTests: XCTestCase {
    private static let sizes = [500, 3_000, 12_000]

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["PICHI_CAPTION_SCALING_MEASURE"] == "1" else {
            throw XCTSkip("Set PICHI_CAPTION_SCALING_MEASURE=1 to measure live caption scaling")
        }
    }

    /// Off-main projection and the main-actor pending-speech reconciliation per checkpoint.
    func testMeasureProtectedHistoryProjectionCost() async throws {
        var report: [String] = []
        let clock = ContinuousClock()
        for count in Self.sizes {
            let session = Self.session(words: count)
            var history = MeetingLiveTranscriptSnapshot.empty
            let projection = try await clock.measure {
                history = try await MeetingSessionCoordinator.protectedLiveHistory(session: session, revision: 1, preview: nil)
            }
            XCTAssertEqual(history.utterances.count, count, "Every protected word is one live utterance")
            var rows: [MeetingLiveBubbleComposer.Row] = []
            let composition = clock.measure { rows = MeetingLiveBubbleComposer.rows(for: history) }
            XCTAssertEqual(rows.count, count)
            var pendingProjection = MeetingPendingSpeechProjection()
            history.partials[.you] = .init(id: UUID(), text: "синтетический предпросмотр", start: Double(count), end: Double(count) + 1)
            let reconcile = clock.measure { pendingProjection.reconcile(visible: history) }
            report.append("CAPTIONS_PERF words=\(count) projectionMs=\(Self.ms(projection)) rowsMs=\(Self.ms(composition)) "
                + "reconcileMs=\(Self.ms(reconcile))")
        }
        self.publish(report, name: "live-caption-projection-scaling")
    }

    /// Synchronous on purpose: an async MainActor test body would keep the main queue
    /// busy, so the list's deferred follow scroll and detached composition never land.
    /// Costs are main-thread CPU time, so idle settling and machine load waits are excluded.
    func testMeasureLiveCaptionViewCostForWordSizedTranscripts() throws {
        var report: [String] = []
        for count in Self.sizes {
            let history = Self.history(words: count)
            let rows = MeetingLiveBubbleComposer.rows(for: history)
            for documentStyle in [false, true] {
                let style = documentStyle ? "document" : "floating"
                let host = Host(rows: rows, documentStyle: documentStyle)
                defer { host.close() }
                let first = host.settle()
                let firstGeometry = try XCTUnwrap(host.scrollGeometry(), "The hosted caption list has no native scroll view")
                XCTAssertGreaterThan(firstGeometry.documentHeight, firstGeometry.visibleHeight * 2,
                    "\(style) \(count): the long history is laid out")
                // One protected checkpoint of a 49-word window.
                let appended = Self.appending(words: 49, to: history)
                host.source.update(rows: MeetingLiveBubbleComposer.rows(for: appended))
                let append = host.settle()
                let appendGeometry = try XCTUnwrap(host.scrollGeometry())
                // Twenty preview revisions: the partial grows by one word each time.
                var revisions: [Host.Cost] = []
                var preview = appended
                for step in 0..<20 {
                    preview = preview.settingPartial(.init(id: Self.previewID,
                        text: Array(repeating: "слово", count: step + 1).joined(separator: " "),
                        start: Double(count + 50)), for: .them)
                    host.source.update(rows: MeetingLiveBubbleComposer.rows(for: preview))
                    revisions.append(host.settle())
                }
                // Twenty pending-speech (capture meter) changes with unchanged text.
                var pendingChanges: [Host.Cost] = []
                for step in 0..<20 {
                    host.source.pending = MeetingPendingSpeechSnapshot(tokens: [.init(id: UInt64(step + 1), source: .them,
                        start: Double(count + 60 + step), end: Double(count + 61 + step), widthHint: 1, level: 0.5)],
                        isCapturing: true, revision: UInt64(step + 1))
                    pendingChanges.append(host.settle())
                }
                let last = try XCTUnwrap(host.scrollGeometry())
                let all = [first, append] + revisions + pendingChanges
                XCTAssertTrue(all.allSatisfy(\.settled), "\(style) \(count): every update settles")
                // After the capture ticks the pinned list rests at the newest text.
                XCTAssertEqual(last.visibleMaxY, last.documentHeight, accuracy: 2, "\(style) \(count): the list follows the tail")
                XCTAssertFalse(host.window.isVisible)
                XCTAssertFalse(host.window.isKeyWindow)
                func summary(_ costs: [Host.Cost]) -> String {
                    let cpu = costs.map(\.cpuMs)
                    return String(format: "avg=%.1f max=%.1f", cpu.reduce(0, +) / Double(cpu.count), cpu.max() ?? 0)
                }
                report.append("CAPTIONS_PERF words=\(count) style=\(style) mainCpuMs "
                    + String(format: "first=%.1f append49=%.1f ", first.cpuMs, append.cpuMs)
                    + "revision[\(summary(revisions))] pending[\(summary(pendingChanges))] "
                    + "documentHeight=\(Int(last.documentHeight)) tailGap first=\(Int(firstGeometry.documentHeight - firstGeometry.visibleMaxY)) "
                    + "append=\(Int(appendGeometry.documentHeight - appendGeometry.visibleMaxY)) last=\(Int(last.documentHeight - last.visibleMaxY))")
            }
        }
        self.publish(report, name: "live-caption-view-scaling")
    }

    private func publish(_ report: [String], name: String) {
        for line in report { print(line) }
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = name
        attachment.lifetime = .keepAlways
        self.add(attachment)
    }

    // MARK: - Fixture

    private static func ms(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }

    private static let vocabulary = ["план", "встречи", "проект", "review", "отчёт", "ёлка", "data", "сроки", "Ёжик", "next"]

    /// Two capture sources alternate in synthetic turns of 17 words, as streaming
    /// checkpoints publish them: one segment per word.
    private static func session(words count: Int) -> MeetingSession {
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic transcript",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1,
                machTimebaseDenominator: 1, firstPresentationTime: nil))
        let microphone = UUID(), application = UUID(), owner = UUID(), guest = UUID()
        session.audioTracks = [
            .init(id: microphone, kind: .microphone, sourceIdentifier: "synthetic-mic", sourceDisplayName: "Synthetic microphone",
                  format: nil, timebase: session.timebase, health: .waiting, chunks: []),
            .init(id: application, kind: .applicationAudio, sourceIdentifier: "synthetic-app", sourceDisplayName: "Synthetic app",
                  format: nil, timebase: session.timebase, health: .waiting, chunks: []),
        ]
        session.speakers = [(owner, true, MeetingAudioTrackKind.microphone), (guest, false, .applicationAudio)].enumerated().map { index, value in
            .init(id: value.0, displayName: "Participant \(index + 1)", diarizationClusterID: nil,
                  trackKind: value.2, isLocalUser: value.1, identityCandidates: [], generatedParticipantNumber: index + 1)
        }
        session.transcriptSegments = (0..<count).map { index in
            let local = (index / 17) % 2 == 0
            let start = Double(index) * 0.25
            return MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64(start * 1000), timescale: 1000),
                end: .init(value: Int64((start + 0.2) * 1000), timescale: 1000),
                sourceTrackID: local ? microphone : application, speakerID: local ? owner : guest,
                text: Self.vocabulary[index % Self.vocabulary.count], revision: 0,
                status: .final, overlap: .none, completeness: .complete, attributionState: .assigned)
        }
        return session
    }

    private static let previewID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// The live projection of `session(words:)`: one utterance per word, two sources.
    private static func history(words count: Int) -> MeetingLiveTranscriptSnapshot {
        var snapshot = MeetingLiveTranscriptSnapshot.empty
        snapshot.revision = 1
        snapshot.availability = .available
        snapshot.utterances = (0..<count).map { index in
            let start = Double(index) * 0.25
            return .init(id: UUID(), speaker: (index / 17) % 2 == 0 ? .you : .them,
                text: Self.vocabulary[index % Self.vocabulary.count], start: start, end: start + 0.2)
        }
        return snapshot
    }

    private static func appending(words: Int, to snapshot: MeetingLiveTranscriptSnapshot) -> MeetingLiveTranscriptSnapshot {
        var next = snapshot.settingPartial(nil, for: .you)
        let base = next.utterances.count
        let last = next.utterances.last
        for index in 0..<words {
            let start = Double(base + index) * 0.25
            next.utterances.append(.init(id: UUID(), speaker: .them, text: Self.vocabulary[index % Self.vocabulary.count],
                start: start, end: start + 0.2, participant: last?.speaker == .them ? last?.participant : nil))
        }
        next.revision += 1
        return next
    }

    private final class Source: ObservableObject {
        @Published private(set) var rows: [MeetingLiveBubbleComposer.Row]
        @Published private(set) var revision: UInt64 = 1
        @Published var pending: MeetingPendingSpeechSnapshot = .empty

        init(rows: [MeetingLiveBubbleComposer.Row]) { self.rows = rows }

        func update(rows: [MeetingLiveBubbleComposer.Row]) {
            self.rows = rows
            self.revision += 1
        }
    }

    /// The same list the floating captions panel (bubble rows) and the recording screen
    /// (document paragraphs) embed, sized like the panel.
    private struct Harness: View {
        @ObservedObject var source: Source
        let documentStyle: Bool

        var body: some View {
            MeetingLiveBubbleScrollList(rows: self.source.rows, pending: self.source.pending,
                hidesPartialFromAccessibility: false, documentStyle: self.documentStyle,
                presentationRevision: self.source.revision)
                .padding(14)
                .frame(width: 400, height: 480, alignment: .topLeading)
        }
    }

    private final class Host {
        final class QuietWindow: NSWindow {
            override var canBecomeKey: Bool { false }
            override var canBecomeMain: Bool { false }
        }

        let source: Source
        let window: QuietWindow
        let view: NSView

        init(rows: [MeetingLiveBubbleComposer.Row], documentStyle: Bool) {
            let theme = AppTheme.adaptive(accent: .purple, colorScheme: .light)
            self.source = Source(rows: rows)
            self.view = NSHostingView(rootView: Harness(source: self.source, documentStyle: documentStyle)
                .appTheme(theme).environment(\.colorScheme, .light))
            self.window = QuietWindow(contentRect: CGRect(x: -10000, y: -10000, width: 400, height: 480),
                styleMask: [.borderless], backing: .buffered, defer: false)
            self.window.isReleasedWhenClosed = false
            self.window.contentView = self.view
        }

        struct Cost {
            let cpuMs: Double
            let settled: Bool
        }

        /// Layout and run-loop turns until the scroll geometry has been unchanged for
        /// 60 ms: the deferred follow scroll and any detached paragraph composition have
        /// landed. Returns the main thread's CPU time spent meanwhile.
        func settle(cap: TimeInterval = 15) -> Cost {
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let deadline = Date().addingTimeInterval(cap)
            var turns = 0
            var previous: ScrollGeometry?
            var stableSince = Date()
            var settled = false
            while Date() < deadline {
                self.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                turns += 1
                let current = self.scrollGeometry()
                if current != previous { previous = current; stableSince = Date() }
                if turns >= 4, Date().timeIntervalSince(stableSince) >= 0.06 { settled = true; break }
            }
            let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
            return Cost(cpuMs: cpu, settled: settled)
        }

        struct ScrollGeometry: Equatable {
            let documentHeight: CGFloat
            let visibleHeight: CGFloat
            let visibleMaxY: CGFloat
        }

        func scrollGeometry() -> ScrollGeometry? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            guard let scroll = find(self.view), let document = scroll.documentView else { return nil }
            let visible = scroll.contentView.bounds
            // Measure the distance from the document top in either coordinate orientation.
            let bottom = document.isFlipped ? visible.maxY : document.frame.height - visible.minY
            return .init(documentHeight: document.frame.height, visibleHeight: visible.height, visibleMaxY: bottom)
        }

        func close() { self.window.close() }
    }
}
