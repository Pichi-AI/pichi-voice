import SwiftUI
#if os(iOS)
import UIKit

#endif

/// Presentation only. Timed word-sized rows flow together without changing their source,
/// text, IDs or the canonical transcript. Boundaries depend on committed preceding text,
/// so a growing partial stays in the same paragraph as it becomes final.
nonisolated enum MeetingLiveCaptionParagraphs {
    struct Paragraph: Identifiable, Equatable, Sendable {
        let rows: [MeetingLiveBubbleComposer.Row]
        var id: UUID { rows[0].id }
        var speaker: MeetingLiveSpeaker { rows[0].speaker }
        var showsLabel: Bool { rows[0].showsLabel }
        /// Only recognition hypotheses: no word of this paragraph is protected yet.
        var isPartial: Bool { rows.allSatisfy(\.isPartial) }
        var participant: MeetingSpeakerPresentation? {
            guard let first = rows[0].participant else { return nil }
            return rows.contains { $0.participant?.isEstimated == true } ? first.markingEstimated() : first
        }

        func text(includingPartials: Bool = true) -> String {
            let visible = includingPartials ? rows : rows.filter { !$0.isPartial }
            return visible.enumerated().map { index, row in
                Self.separator(after: index > 0 ? visible[index - 1].text : nil, before: row.text) + row.text
            }.joined()
        }

        static func separator(after previous: String?, before next: String) -> String {
            MeetingTranscriptExporter.DisplayParagraph.separator(after: previous, before: next)
        }
    }

    /// A growing protected transcript is composed only when its rows change, not
    /// every time the microphone meter or pending waveform invalidates the view.
    static func composeForDisplay(_ rows: [MeetingLiveBubbleComposer.Row]) async throws -> [Paragraph] {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let paragraphs = Self.compose(rows)
            try Task.checkCancellation()
            return paragraphs
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: { work.cancel() }
    }

    static func compose(_ rows: [MeetingLiveBubbleComposer.Row]) -> [Paragraph] {
        var paragraphs: [Paragraph] = []
        var members: [MeetingLiveBubbleComposer.Row] = []
        var committedLength = 0
        for row in rows {
            let previous = members.last
            let endsSentence = previous.map { !$0.isPartial && ".!?…".contains($0.text.last ?? " ") } ?? false
            let startsParagraph = previous.map {
                !$0.hasSameSpeaker(as: row) || (!$0.isPartial && $0.text.contains("\n"))
                    || committedLength >= 512 || (committedLength >= 320 && endsSentence)
            } ?? false
            if startsParagraph {
                paragraphs.append(Paragraph(rows: members))
                members = []; committedLength = 0
            }
            members.append(row)
            if !row.isPartial { committedLength += row.text.count + 1 }
        }
        if !members.isEmpty { paragraphs.append(Paragraph(rows: members)) }
        return paragraphs
    }
}

extension MeetingLiveBubbleComposer.Row {
    var captionLabel: String {
        self.captionLabel(language: AppLocalization.language)
    }

    func captionLabel(language: PichiInterfaceLanguage) -> String {
        // Capture provenance is available even when no participant has been identified.
        let source = AppLocalization.text(self.speaker == .you ? "Microphone" : "Meeting audio",
            language: language, bundle: .main)
        guard self.hasReadableParticipant, let participant else { return source }
        return MeetingTranscriptExporter.timestampText(self.readingTurnStart) + " "
            + MeetingTranscriptExporter.speakerLabel(for: participant, language: language) + " · " + source
    }
}

extension MeetingLiveCaptionParagraphs.Paragraph {
    var captionLabel: String { rows[0].captionLabel }
}

extension MeetingLiveBubbleRow {
    /// One bubble per reading paragraph, the counterpart of the parent's one bubble
    /// per live utterance when streaming utterances are single words.
    init(paragraph: MeetingLiveCaptionParagraphs.Paragraph, hidesPartialFromAccessibility: Bool,
         interfaceLanguageID: String, isTail: Bool, pending: MeetingPendingSpeechSnapshot) {
        self.init(
            row: paragraph.rows[0],
            hidesPartialFromAccessibility: hidesPartialFromAccessibility,
            interfaceLanguageID: interfaceLanguageID,
            isTail: isTail,
            pending: pending,
            continuation: Array(paragraph.rows.dropFirst())
        )
    }
}

/// Snapshot-to-row work changes with protected recognition, not the much more frequent
/// capture meter and pending-waveform updates in the surrounding recording screen.
struct MeetingLiveTranscriptScrollList: View {
    let snapshot: MeetingLiveTranscriptSnapshot
    var pending: MeetingPendingSpeechSnapshot = .empty
    var hidesPartialFromAccessibility = true
    var documentStyle = false
    @State private var rows: [MeetingLiveBubbleComposer.Row] = []
    @State private var rowsRevision: UInt64?

    var body: some View {
        MeetingLiveBubbleScrollList(rows: self.rows, pending: self.pending,
            hidesPartialFromAccessibility: self.hidesPartialFromAccessibility, documentStyle: self.documentStyle,
            presentationRevision: self.rowsRevision)
            // The publication owner advances this revision for text, partials and speaker
            // refinements. Pending audio and health ticks must not compare the entire history.
            .task(id: self.snapshot.revision) {
                do {
                    let prepared = try await MeetingLiveBubbleComposer.rowsForDisplay(self.snapshot)
                    try Task.checkCancellation()
                    self.rows = prepared
                    self.rowsRevision = self.snapshot.revision
                } catch is CancellationError { }
                catch { assertionFailure("Caption row presentation failed: \(error)") }
            }
    }
}

#if !os(iOS)
extension MeetingLiveBubbleScrollList {
    private struct RowInsertionKey: Equatable {
        let count: Int
        let lastID: UUID?
    }

    var legacyViewport: some View {
        // Bubbles group word-sized rows into reading paragraphs like the document, so a
        // new word grows the tail bubble and a new paragraph fades in.
        let insertionKey = RowInsertionKey(count: self.paragraphs.count, lastID: self.paragraphs.last?.id)
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                        if self.documentStyle {
                            ForEach(self.paragraphs) { paragraph in
                                MeetingLiveParagraphRow(paragraph: paragraph,
                                    hidesPartialFromAccessibility: self.hidesPartialFromAccessibility,
                                    interfaceLanguageID: self.locale.identifier,
                                    isTail: paragraph.id == self.paragraphs.last?.id,
                                    pending: paragraph.id == self.paragraphs.last?.id ? self.inlinePending : .empty)
                                    .equatable()
                                    .id(paragraph.id)
                                    .transition(.opacity)
                            }
                        } else {
                            ForEach(self.paragraphs) { paragraph in
                                MeetingLiveBubbleRow(paragraph: paragraph,
                                    hidesPartialFromAccessibility: self.hidesPartialFromAccessibility,
                                    interfaceLanguageID: self.locale.identifier,
                                    isTail: paragraph.id == self.paragraphs.last?.id,
                                    pending: paragraph.id == self.paragraphs.last?.id ? self.inlinePending : .empty)
                                    .equatable()
                                    .id(paragraph.id)
                                    .transition(.opacity)
                            }
                        }
                        if !self.separatePending.tokens.isEmpty {
                            MeetingPendingSpeechView(pending: self.separatePending)
                                .padding(.top, self.theme.metrics.spacing.xs)
                        }
                        Color.clear.frame(height: 1).id(self.bottomAnchor).accessibilityHidden(true)
                    }
                    .background {
                        if #available(iOS 18, macOS 15, *) {
                            EmptyView()
                        } else {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: MeetingCaptionScrollTracking.GeometryKey.self,
                                    value: .init(contentBottom: geometry.frame(in: .named(self.scrollViewport)).maxY,
                                                 contentHeight: geometry.size.height,
                                                 contentOffset: -geometry.frame(in: .named(self.scrollViewport)).minY)
                                )
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                    }
                }
                .task(id: self.presentationKey) {
                    do {
                        let composed = try await MeetingLiveCaptionParagraphs.composeForDisplay(self.rows)
                        try Task.checkCancellation()
                        self.paragraphs = composed
                        self.renderedParagraphRevision &+= 1
                    } catch is CancellationError { }
                    catch { assertionFailure("Caption presentation failed: \(error)") }
                }
                .accessibilityIdentifier("meeting.liveTranscript.viewport")
                .animation(self.documentStyle || self.reduceMotion ? nil : .easeInOut(duration: 0.2), value: insertionKey)
                .modifier(MeetingCaptionScrollTracking(
                    viewport: self.scrollViewport, isPinnedToBottom: self.$isPinnedToBottom,
                    onLayoutChange: { self.scrollToBottomIfPinned(proxy: proxy) }
                ))
                .onChange(of: self.renderedParagraphRevision) {
                    // Detached composition may finish after the source update's layout.
                    // Follow the newly rendered paragraph IDs, not the preceding document.
                    self.scrollToBottomIfPinned(proxy: proxy)
                }
                .onChange(of: self.pending) {
                    self.scrollToBottomIfPinned(proxy: proxy)
                }
                .onChange(of: self.dynamicTypeSize) {
                    self.scrollToBottomIfPinned(proxy: proxy)
                }
                .onChange(of: self.locale.identifier) {
                    self.scrollToBottomIfPinned(proxy: proxy)
                }
                .onAppear { self.scrollToBottomIfPinned(proxy: proxy) }

                if !self.isPinnedToBottom {
                    self.latestButton {
                        self.isPinnedToBottom = true
                        self.scrollToBottom(proxy: proxy, animated: true)
                    }
                }
            }
        }
    }

    private func scrollToBottomIfPinned(proxy: ScrollViewProxy) {
        // Match the shared command workspace: wait for wrapped text's rendered height,
        // then recheck user intent instead of capturing a stale follow decision.
        guard self.isPinnedToBottom else { return }
        DispatchQueue.main.async {
            guard self.isPinnedToBottom else { return }
            self.scrollToBottom(proxy: proxy, animated: false)
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        guard animated, !self.reduceMotion else {
            proxy.scrollTo(self.bottomAnchor, anchor: .bottom)
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            proxy.scrollTo(self.bottomAnchor, anchor: .bottom)
        }
    }
}
#endif

/// iOS 17 has no scroll-geometry callback. This adapter measures the same scroll viewport
/// through preferences; rendering, IDs, follow actions and transcript ownership remain shared.
struct MeetingCaptionScrollTracking: ViewModifier {
    let viewport: Namespace.ID
    @Binding var isPinnedToBottom: Bool
    let onLayoutChange: () -> Void
    @State private var isUserScrolling = false
    @State private var isDraggingUp = false
    @State private var previousGeometry: Geometry?

    private var accessibilityOffsetIntent: Bool {
        #if os(iOS)
        UIAccessibility.isVoiceOverRunning
        #else
        false
        #endif
    }

    nonisolated struct Geometry: Equatable, Sendable {
        var contentBottom: CGFloat? = nil
        var viewportHeight: CGFloat? = nil
        var viewportWidth: CGFloat? = nil
        var contentHeight: CGFloat? = nil
        var contentOffset: CGFloat? = nil

        var isPinnedToBottom: Bool? {
            guard let contentBottom, let viewportHeight,
                  contentBottom.isFinite, viewportHeight.isFinite, viewportHeight > 0 else { return nil }
            return contentBottom <= viewportHeight + 4
        }

        func offsetChanged(from previous: Self) -> Bool {
            guard let contentOffset, let oldOffset = previous.contentOffset else { return false }
            return abs(contentOffset - oldOffset) > 0.5
        }

        func movedTowardEarlierText(from previous: Self) -> Bool {
            guard let contentOffset, let oldOffset = previous.contentOffset else { return false }
            return contentOffset < oldOffset - 0.5
        }

        func layoutChanged(from previous: Self) -> Bool {
            contentHeight != previous.contentHeight || viewportChanged(from: previous)
        }

        func viewportChanged(from previous: Self) -> Bool {
            viewportHeight != previous.viewportHeight || viewportWidth != previous.viewportWidth
        }

        func fallbackFollowPreference(after previous: Self, currentlyFollowing: Bool,
                                      upwardDrag: Bool, accessibilityOffsetIntent: Bool = false) -> Bool {
            // On iOS 17 a LazyVStack/TextKit layout correction can move the offset
            // after its height preference has settled. Offset-only movement therefore
            // does not establish user intent. The actual drag latches reading mode;
            // momentum retains that choice, and reaching the end resumes following.
            // Preserve the prior semantic-scroll behavior for VoiceOver without
            // replacing its native scroll action. Its layout ambiguity remains;
            // ordinary touch must not infer a gesture from that ambiguity.
            let clampedToBottom: Bool
            if let contentHeight, let viewportHeight, let contentOffset,
               let previousOffset = previous.contentOffset {
                let bottomOffset = max(0, contentHeight - viewportHeight)
                clampedToBottom = previousOffset > bottomOffset + 0.5 && abs(contentOffset - bottomOffset) < 2
            } else { clampedToBottom = false }
            let semanticMotion = accessibilityOffsetIntent && !layoutChanged(from: previous) && !clampedToBottom
            return followPreference(after: previous, currentlyFollowing: currentlyFollowing,
                userIsScrolling: upwardDrag || semanticMotion, upwardDrag: upwardDrag)
        }

        func followPreference(after previous: Self, currentlyFollowing: Bool,
                              userIsScrolling: Bool, upwardDrag: Bool = false) -> Bool {
            guard let nearBottom = isPinnedToBottom else { return currentlyFollowing }
            let crossedDuringGrowth: Bool
            if viewportHeight == previous.viewportHeight,
               let offset = contentOffset, let oldOffset = previous.contentOffset,
               let height = contentHeight, let oldHeight = previous.contentHeight,
               offset.isFinite, oldOffset.isFinite, height.isFinite, oldHeight.isFinite {
                crossedDuringGrowth = offset - oldOffset > max(0, height - oldHeight) + 0.5
            } else { crossedDuringGrowth = false }
            // Reaching the end is a position, not a scroll phase. SwiftUI may publish the
            // final kinetic offset after the phase has already become idle. Once reached,
            // rubber-band recoil moves toward earlier offsets while still at the end;
            // that is not an instruction to stop following. Layout-only changes cannot
            // opt a reader back in. Only the existing four-point rendering tolerance counts.
            if nearBottom, offsetChanged(from: previous),
               (!layoutChanged(from: previous) || crossedDuringGrowth),
               currentlyFollowing || !movedTowardEarlierText(from: previous) {
                return true
            }
            guard userIsScrolling, offsetChanged(from: previous) else { return currentlyFollowing }
            // Actual upward movement wins over a simultaneous caption wrap or rotation.
            // Layout changes alone cannot pause following because no user scroll is active.
            if let contentHeight, let viewportHeight, contentHeight > viewportHeight + 1,
               movedTowardEarlierText(from: previous) { return false }
            guard !layoutChanged(from: previous) else { return currentlyFollowing }
            if upwardDrag {
                // A finger gesture may belong to the outer recording view or bounce a short
                // document. Pause only when older text in this viewport actually moves.
                if let contentHeight, let viewportHeight, contentHeight > viewportHeight + 1,
                   movedTowardEarlierText(from: previous) { return false }
                return currentlyFollowing
            }
            // The latest-button animation moves downward through older positions. It must
            // not suspend its own follow choice before reaching the bottom.
            if !currentlyFollowing {
                return !movedTowardEarlierText(from: previous) && nearBottom
            }
            if movedTowardEarlierText(from: previous) { return nearBottom }
            return currentlyFollowing
        }
    }

    struct GeometryKey: PreferenceKey {
        static let defaultValue = Geometry()
        static func reduce(value: inout Geometry, nextValue: () -> Geometry) {
            let next = nextValue()
            if let bottom = next.contentBottom { value.contentBottom = bottom }
            if let height = next.viewportHeight { value.viewportHeight = height }
            if let width = next.viewportWidth { value.viewportWidth = width }
            if let height = next.contentHeight { value.contentHeight = height }
            if let offset = next.contentOffset { value.contentOffset = offset }
        }
    }

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content
                .onScrollPhaseChange { _, phase in
                    self.isUserScrolling = phase == .interacting || phase == .decelerating
                }
                .onScrollGeometryChange(for: Geometry.self) { geometry in
                    .init(contentBottom: geometry.contentSize.height - geometry.visibleRect.minY,
                          viewportHeight: geometry.visibleRect.height, viewportWidth: geometry.visibleRect.width,
                          contentHeight: geometry.contentSize.height,
                          contentOffset: geometry.contentOffset.y)
                } action: { previous, current in
                    let following = current.followPreference(after: previous,
                        currentlyFollowing: self.isPinnedToBottom, userIsScrolling: self.isUserScrolling)
                    if following != self.isPinnedToBottom { self.isPinnedToBottom = following }
                    // Lazy realization can change estimated document height while browsing
                    // older paragraphs. Content updates have their own rendered revision;
                    // only a viewport resize warrants an independent layout follow request.
                    if current.viewportChanged(from: previous) { self.onLayoutChange() }
                }
        } else {
            content
                .coordinateSpace(name: self.viewport)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: GeometryKey.self,
                            value: .init(viewportHeight: geometry.size.height, viewportWidth: geometry.size.width))
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .onPreferenceChange(GeometryKey.self) { geometry in
                    defer { self.previousGeometry = geometry }
                    if let previous = self.previousGeometry {
                        // Geometry observes position, while the drag below owns the
                        // decision to pause. Layout corrections must not become gestures.
                        let wasFollowing = self.isPinnedToBottom
                        self.isPinnedToBottom = geometry.fallbackFollowPreference(after: previous,
                            currentlyFollowing: self.isPinnedToBottom,
                            upwardDrag: self.isDraggingUp,
                            accessibilityOffsetIntent: self.accessibilityOffsetIntent)
                        if wasFollowing != self.isPinnedToBottom {
                            DebugLogger.shared.debug("following=\(self.isPinnedToBottom) upwardDrag=\(self.isDraggingUp) layoutChanged=\(geometry.layoutChanged(from: previous)) offset=\(geometry.contentOffset ?? 0) previousOffset=\(previous.contentOffset ?? 0) height=\(geometry.contentHeight ?? 0)", source: "MeetingCaptionScroll")
                        }
                        if geometry.viewportChanged(from: previous) { self.onLayoutChange() }
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        self.isDraggingUp = value.translation.height > 2
                        // Latch manual reading before the next layout preference or queued
                        // auto-follow callback can move the same viewport back to the tail.
                        if self.isDraggingUp,
                           let geometry = self.previousGeometry,
                           let height = geometry.contentHeight, let viewport = geometry.viewportHeight,
                           height > viewport + 1 {
                            self.isPinnedToBottom = false
                        }
                    }
                    .onEnded { _ in self.isDraggingUp = false })
        }
    }
}

// Like bubble rows, unchanged paragraphs should not rebuild their attributed
// text when only microphone health or pending capture feedback changes.
struct MeetingLiveParagraphRow: View, Equatable {
    let paragraph: MeetingLiveCaptionParagraphs.Paragraph
    let hidesPartialFromAccessibility: Bool
    let interfaceLanguageID: String
    var isTail = false
    var pending: MeetingPendingSpeechSnapshot = .empty
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: MeetingLiveParagraphRow, rhs: MeetingLiveParagraphRow) -> Bool {
        lhs.paragraph == rhs.paragraph
            && lhs.hidesPartialFromAccessibility == rhs.hidesPartialFromAccessibility
            && lhs.interfaceLanguageID == rhs.interfaceLanguageID
            && lhs.isTail == rhs.isTail && lhs.pending == rhs.pending
    }

    private var flowingText: Text {
        var text = AttributedString()
        for (index, row) in self.paragraph.rows.enumerated() {
            let separator = MeetingLiveCaptionParagraphs.Paragraph.separator(
                after: index > 0 ? self.paragraph.rows[index - 1].text : nil, before: row.text)
            var fragment = AttributedString(separator + row.text)
            fragment.foregroundColor = row.isPartial ? self.theme.palette.secondaryText : self.theme.palette.primaryText
            text.append(fragment)
        }
        return Text(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if self.paragraph.showsLabel {
                Text(self.paragraph.captionLabel)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(MeetingSpeakerPalette.labelColor(forSpeakerIndex: self.paragraph.participant?.participantIndex,
                        theme: self.theme, colorScheme: self.colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if self.isTail {
                    MeetingInlineCaptionText(rows: self.paragraph.rows, pending: self.pending)
                } else {
                    self.flowingText
                }
            }
                .font(self.theme.typography.body)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .transaction { $0.animation = nil }
                .padding(.vertical, self.theme.metrics.spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([
            self.paragraph.showsLabel ? self.paragraph.captionLabel : nil,
            self.paragraph.text(includingPartials: !self.hidesPartialFromAccessibility),
            self.pending.tokens.isEmpty ? nil : AppLocalization.text("Audio captured, waiting for transcription"),
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHidden(self.hidesPartialFromAccessibility && self.paragraph.rows.allSatisfy(\.isPartial)
            && self.pending.tokens.isEmpty)
        .accessibilityIdentifier("meeting.liveParagraph.\(self.paragraph.id.uuidString)")
    }
}
