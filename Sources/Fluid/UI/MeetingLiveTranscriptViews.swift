import SwiftUI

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
    static func composeForDisplay(_ rows: [MeetingLiveBubbleComposer.Row], after shown: [Paragraph] = []) async throws -> [Paragraph] {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let paragraphs = Self.compose(rows, keeping: shown)
            try Task.checkCancellation()
            return paragraphs
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: { work.cancel() }
    }

    /// The same paragraphs, where an unchanged one keeps the array that is on screen. SwiftUI compares the old
    /// and the new text on the main thread: arrays that are one and the same are equal at once, and copies are
    /// compared word by word, in a long meeting for every new word.
    static func compose(_ rows: [MeetingLiveBubbleComposer.Row], keeping shown: [Paragraph]) -> [Paragraph] {
        let shownByID = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Self.compose(rows).map { paragraph in
            guard let old = shownByID[paragraph.id], old == paragraph else { return paragraph }
            return old
        }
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

    /// `namesSource` says which of two capture sources spoke. With one source it is left out, and a row
    /// with no identified participant then has nothing to say.
    func captionLabel(language: PichiInterfaceLanguage, namesSource: Bool = true) -> String {
        // Capture provenance is available even when no participant has been identified.
        let source = namesSource ? AppLocalization.text(self.speaker == .you ? "Microphone" : "Meeting audio",
            language: language, bundle: .main) : nil
        guard self.hasReadableParticipant, let participant else { return source ?? "" }
        let turn = MeetingTranscriptExporter.timestampText(self.readingTurnStart) + " "
            + MeetingTranscriptExporter.speakerLabel(for: participant, language: language)
        return [turn, source].compactMap { $0 }.joined(separator: " · ")
    }
}

extension MeetingLiveCaptionParagraphs.Paragraph {
    var captionLabel: String { rows[0].captionLabel }

    /// The words as one flowing text. A word with no colour from `color` takes the surrounding one.
    func flowingText(color: (MeetingLiveBubbleComposer.Row) -> Color?) -> Text {
        var text = AttributedString()
        for (index, row) in rows.enumerated() {
            var fragment = AttributedString(Self.separator(
                after: index > 0 ? rows[index - 1].text : nil, before: row.text) + row.text)
            fragment.foregroundColor = color(row)
            text.append(fragment)
        }
        return Text(text)
    }

    /// What VoiceOver reads: the shown label, the words and captured audio that has none yet.
    func spokenLabel(_ label: String, includingPartials: Bool, pending: MeetingPendingSpeechSnapshot) -> String {
        [
            showsLabel ? label : nil,
            text(includingPartials: includingPartials),
            pending.tokens.isEmpty ? nil : AppLocalization.text("Audio captured, waiting for transcription"),
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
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
                }
                .task(id: self.presentationKey) {
                    do {
                        let composed = try await MeetingLiveCaptionParagraphs.composeForDisplay(self.rows, after: self.paragraphs)
                        try Task.checkCancellation()
                        self.paragraphs = composed
                        self.renderedParagraphRevision &+= 1
                    } catch is CancellationError { }
                    catch { assertionFailure("Caption presentation failed: \(error)") }
                }
                .accessibilityIdentifier("meeting.liveTranscript.viewport")
                .animation(self.documentStyle || self.reduceMotion ? nil : .easeInOut(duration: 0.2), value: insertionKey)
                .modifier(MeetingCaptionScrollTracking(
                    isPinnedToBottom: self.$isPinnedToBottom,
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

/// Follows new captions until the reader scrolls toward earlier text, and again once they return to the end.
struct MeetingCaptionScrollTracking: ViewModifier {
    @Binding var isPinnedToBottom: Bool
    let onLayoutChange: () -> Void
    @State private var isUserScrolling = false

    nonisolated struct Geometry: Equatable, Sendable {
        let contentBottom: CGFloat
        let viewportHeight: CGFloat
        var viewportWidth: CGFloat = 0
        let contentHeight: CGFloat
        let contentOffset: CGFloat

        var isPinnedToBottom: Bool? {
            guard contentBottom.isFinite, viewportHeight.isFinite, viewportHeight > 0 else { return nil }
            return contentBottom <= viewportHeight + 4
        }

        func offsetChanged(from previous: Self) -> Bool {
            abs(contentOffset - previous.contentOffset) > 0.5
        }

        func movedTowardEarlierText(from previous: Self) -> Bool {
            contentOffset < previous.contentOffset - 0.5
        }

        func layoutChanged(from previous: Self) -> Bool {
            contentHeight != previous.contentHeight || viewportChanged(from: previous)
        }

        func viewportChanged(from previous: Self) -> Bool {
            viewportHeight != previous.viewportHeight || viewportWidth != previous.viewportWidth
        }

        func followPreference(after previous: Self, currentlyFollowing: Bool, userIsScrolling: Bool) -> Bool {
            guard let nearBottom = isPinnedToBottom else { return currentlyFollowing }
            let crossedDuringGrowth = viewportHeight == previous.viewportHeight
                && [contentOffset, previous.contentOffset, contentHeight, previous.contentHeight].allSatisfy(\.isFinite)
                && contentOffset - previous.contentOffset > max(0, contentHeight - previous.contentHeight) + 0.5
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
            if contentHeight > viewportHeight + 1, movedTowardEarlierText(from: previous) { return false }
            guard !layoutChanged(from: previous) else { return currentlyFollowing }
            // The latest-button animation moves downward through older positions. It must
            // not suspend its own follow choice before reaching the bottom.
            if !currentlyFollowing {
                return !movedTowardEarlierText(from: previous) && nearBottom
            }
            if movedTowardEarlierText(from: previous) { return nearBottom }
            return currentlyFollowing
        }
    }

    func body(content: Content) -> some View {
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
    }
}
#endif

// Like bubble rows, unchanged paragraphs should not rebuild their attributed
// text when only microphone health or pending capture feedback changes.
struct MeetingLiveParagraphRow: View, Equatable {
    let paragraph: MeetingLiveCaptionParagraphs.Paragraph
    let hidesPartialFromAccessibility: Bool
    let interfaceLanguageID: String
    var isTail = false
    var pending: MeetingPendingSpeechSnapshot = .empty
    /// iPhone and iPad record the microphone only, so naming it on every turn says nothing.
    var namesSource = MeetingLiveParagraphRow.recordsTwoSources
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    #if os(iOS)
    static let recordsTwoSources = false
    #else
    static let recordsTwoSources = true
    #endif

    /// iPhone and iPad give finished text the same line spacing, so it reads alike after Stop.
    static let lineSpacing: CGFloat = 5

    static func == (lhs: MeetingLiveParagraphRow, rhs: MeetingLiveParagraphRow) -> Bool {
        lhs.paragraph == rhs.paragraph
            && lhs.hidesPartialFromAccessibility == rhs.hidesPartialFromAccessibility
            && lhs.interfaceLanguageID == rhs.interfaceLanguageID
            && lhs.isTail == rhs.isTail && lhs.pending == rhs.pending
            && lhs.namesSource == rhs.namesSource
    }

    private var label: String {
        self.paragraph.rows[0].captionLabel(language: AppLocalization.language, namesSource: self.namesSource)
    }

    private var flowingText: Text {
        self.paragraph.flowingText { $0.isPartial ? self.theme.palette.secondaryText : self.theme.palette.primaryText }
    }

    /// On iPhone and iPad the name takes the height of a finished paragraph's header, which holds
    /// buttons under a finger.
    #if os(iOS)
    private static let headerHeight: CGFloat? = 44
    private static let headerSpacing: CGFloat = 0
    private var textPadding: CGFloat { 0 }
    #else
    private static let headerHeight: CGFloat? = nil
    private static let headerSpacing: CGFloat = 4
    private var textPadding: CGFloat { self.theme.metrics.spacing.sm }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerSpacing) {
            if self.paragraph.showsLabel {
                // The line is kept while there are no words for it, so the text stays put when the
                // draft phrase gets its time and name.
                Text(self.label.isEmpty ? " " : self.label)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(MeetingSpeakerPalette.labelColor(forSpeakerIndex: self.paragraph.participant?.participantIndex,
                        theme: self.theme, colorScheme: self.colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: Self.headerHeight, alignment: .leading)
            }
            Group {
                if self.isTail {
                    MeetingInlineCaptionText(rows: self.paragraph.rows, pending: self.pending)
                } else {
                    self.flowingText
                }
            }
                .font(self.theme.typography.body)
                .lineSpacing(Self.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .transaction { $0.animation = nil }
                .padding(.vertical, self.textPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(self.paragraph.spokenLabel(self.label,
            includingPartials: !self.hidesPartialFromAccessibility, pending: self.pending))
        .accessibilityHidden(self.hidesPartialFromAccessibility && self.paragraph.rows.allSatisfy(\.isPartial)
            && self.pending.tokens.isEmpty)
        .accessibilityIdentifier("meeting.liveParagraph.\(self.paragraph.id.uuidString)")
    }
}
