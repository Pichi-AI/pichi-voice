import SwiftUI

/// Shared bubble look for final transcript and live captions; callers own alignment, labels, and insets.
struct MeetingBubbleStyle {
    var font: Font
    var lineSpacing: CGFloat
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var cornerRadius: CGFloat
    var fill: Color
    var foreground: Color

    static func final(fill: Color, foreground: Color) -> MeetingBubbleStyle {
        MeetingBubbleStyle(
            font: .fluidSystem(size: 15, design: .monospaced),
            lineSpacing: 5,
            horizontalPadding: 18,
            verticalPadding: 12,
            cornerRadius: 18,
            fill: fill,
            foreground: foreground
        )
    }
}

extension View {
    func meetingBubbleStyle(_ style: MeetingBubbleStyle) -> some View {
        self
            .font(style.font)
            .lineSpacing(style.lineSpacing)
            .foregroundStyle(style.foreground)
            .padding(.horizontal, style.horizontalPadding)
            .padding(.vertical, style.verticalPadding)
            .background(style.fill, in: RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous))
    }
}

/// Auto-follows the newest row only while the user is pinned to the bottom; scrolling up suspends
/// following and shows a jump-to-bottom button.
struct MeetingLiveBubbleScrollList: View {
    let source: MeetingLiveCaptionParagraphs.Source
    var pending: MeetingPendingSpeechSnapshot = .empty
    var hidesPartialFromAccessibility = true
    /// The Mac shows bubbles or a document. iPhone and iPad always show paragraphs.
    var documentStyle = false
    /// Versioned production callers avoid full-history equality on every capture update.
    /// Unversioned preview/test callers retain value-based invalidation, including corrections.
    var presentationRevision: UInt64? = nil

    @Environment(\.theme) var theme
    @Environment(\.locale) var locale
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var isPinnedToBottom = true
    struct Page {
        var paragraphs: [MeetingLiveCaptionParagraphs.Paragraph] = []
        var revision: UInt64 = 0
    }

    @State var page = Page()
    var paragraphs: [MeetingLiveCaptionParagraphs.Paragraph] { self.page.paragraphs }
    var renderedParagraphRevision: UInt64 { self.page.revision }
    let bottomAnchor = "meeting.liveTranscript.bottom"

    enum PresentationKey: Equatable {
        case revision(UInt64)
        case rows([MeetingLiveBubbleComposer.Row])
    }

    var presentationKey: PresentationKey {
        switch self.source {
        case .snapshot(let snapshot): return .revision(snapshot.revision)
        case .rows(let rows):
            if let presentationRevision { return .revision(presentationRevision) }
            return .rows(rows)
        }
    }

    private var tailSpeaker: MeetingLiveSpeaker? { self.paragraphs.last?.rows.last?.speaker }

    var inlinePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source == self.tailSpeaker }
        return snapshot
    }

    var separatePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source != self.tailSpeaker }
        return snapshot
    }

    var body: some View {
        self.viewport.task(id: self.presentationKey) {
            do {
                let composed = try await MeetingLiveCaptionParagraphs.composeForDisplay(self.source, after: self.paragraphs)
                try Task.checkCancellation()
                self.page = Page(paragraphs: composed, revision: self.page.revision &+ 1)
            } catch is CancellationError {
                // The next snapshot or a closed window superseded this work.
            } catch {
                assertionFailure("Caption presentation failed: \(error)")
            }
        }
    }

    @ViewBuilder private var viewport: some View {
        #if os(iOS)
        ZStack(alignment: .bottomTrailing) {
            MeetingNativeCaptionTable(paragraphs: self.paragraphs,
                revision: self.renderedParagraphRevision,
                textSize: self.dynamicTypeSize, pending: self.inlinePending,
                separatePending: self.separatePending,
                hidesPartialFromAccessibility: self.hidesPartialFromAccessibility,
                isPinned: self.$isPinnedToBottom)
            if !self.isPinnedToBottom {
                self.latestButton { self.isPinnedToBottom = true }
            }
        }
        #else
        self.legacyViewport
        #endif
    }

    func latestButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                #if os(iOS)
                .frame(width: 44, height: 44)
                #endif
        }
        .fluidAction(size: .icon)
        // Captions scroll behind the button, and its own fill is translucent.
        .background(self.theme.palette.contentBackground, in: Circle())
        .help(AppLocalization.text("Jump to latest captions"))
        .accessibilityLabel(AppLocalization.text("Jump to latest captions"))
        .accessibilityIdentifier("meeting.liveTranscript.latest")
        .padding(6)
    }
}

extension MeetingLiveBubbleScrollList {
    /// Precomposed rows from callers that do not own a transcript snapshot.
    init(rows: [MeetingLiveBubbleComposer.Row], pending: MeetingPendingSpeechSnapshot = .empty,
         hidesPartialFromAccessibility: Bool = true, documentStyle: Bool = false, presentationRevision: UInt64? = nil) {
        self.init(
            source: .rows(rows),
            pending: pending,
            hidesPartialFromAccessibility: hidesPartialFromAccessibility,
            documentStyle: documentStyle,
            presentationRevision: presentationRevision
        )
    }
}

struct MeetingLiveBubbleRow: View, Equatable {
    let row: MeetingLiveBubbleComposer.Row
    var hidesPartialFromAccessibility: Bool = true
    var documentStyle = false
    var interfaceLanguageID = AppLocalization.language.rawValue
    var isTail = false
    var pending: MeetingPendingSpeechSnapshot = .empty
    /// Later rows of the same reading paragraph, shown in this bubble after `row`.
    /// Streaming publishes one row per word; one bubble per word would make every
    /// follow scroll walk the whole meeting.
    var continuation: [MeetingLiveBubbleComposer.Row] = []

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: MeetingLiveBubbleRow, rhs: MeetingLiveBubbleRow) -> Bool {
        lhs.row == rhs.row && lhs.hidesPartialFromAccessibility == rhs.hidesPartialFromAccessibility
            && lhs.documentStyle == rhs.documentStyle && lhs.interfaceLanguageID == rhs.interfaceLanguageID
            && lhs.isTail == rhs.isTail && lhs.pending == rhs.pending && lhs.continuation == rhs.continuation
    }

    private var isMicrophone: Bool {
        self.row.speaker == .you
    }

    private var sourceLabel: String {
        self.row.captionLabel
    }

    private var rows: [MeetingLiveBubbleComposer.Row] { [self.row] + self.continuation }

    private var paragraph: MeetingLiveCaptionParagraphs.Paragraph { .init(rows: self.rows) }

    /// The composer orders protected words before partials, so a paragraph whose first
    /// row is partial holds only partials and `fill` can keep reading the first row.
    private var isPartial: Bool {
        self.paragraph.isPartial
    }

    /// Distinguish capture sources without claiming that either source belongs to a person.
    private var fill: Color {
        let scheme = self.theme.palette.nativeColorScheme(fallback: self.colorScheme)
        let base = self.isMicrophone ? self.theme.palette.accent
            : MeetingSpeakerPalette.tint(forSpeakerIndex: 0, isDark: scheme == .dark)
        return base.opacity(self.row.isPartial ? 0.05 : 0.10)
    }

    var body: some View {
        VStack(alignment: self.isMicrophone && !self.documentStyle ? .trailing : .leading, spacing: 4) {
            if self.row.showsLabel {
                Text(self.sourceLabel)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(MeetingSpeakerPalette.labelColor(forSpeakerIndex: self.row.participant?.participantIndex,
                        theme: self.theme, colorScheme: self.colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if self.isTail {
                    MeetingInlineCaptionText(rows: self.rows, pending: self.pending, documentStyle: self.documentStyle)
                } else if self.continuation.isEmpty {
                    Text(self.row.text)
                } else {
                    self.flowingText
                }
            }
                // The partial→final color swap solidifies in place; it must never animate.
                .transaction { $0.animation = nil }
                .meetingBubbleStyle(self.presentationStyle)
        }
        .frame(maxWidth: .infinity, alignment: self.isMicrophone && !self.documentStyle ? .trailing : .leading)
        .padding(self.isMicrophone ? .leading : .trailing, self.documentStyle ? 0 : 32)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(self.paragraph.spokenLabel(self.sourceLabel,
            includingPartials: !self.hidesPartialFromAccessibility, pending: self.pending))
        .accessibilityHidden(self.hidesPartialFromAccessibility && self.isPartial && self.pending.tokens.isEmpty)
    }

    /// Words of one paragraph flow in the bubble; a partial word keeps the partial color.
    private var flowingText: Text {
        // `paragraph` builds a new array on every read; bind it once so a long bubble stays linear.
        let paragraph = self.paragraph
        let allPartial = paragraph.isPartial
        return paragraph.flowingText { $0.isPartial && !allPartial ? self.theme.palette.secondaryText : nil }
    }

    private var presentationStyle: MeetingBubbleStyle {
        let foreground = self.isPartial ? self.theme.palette.secondaryText : self.theme.palette.primaryText
        guard self.documentStyle else { return .final(fill: self.fill, foreground: foreground) }
        return MeetingBubbleStyle(
            font: self.theme.typography.body,
            lineSpacing: 5,
            horizontalPadding: 0,
            verticalPadding: self.theme.metrics.spacing.sm,
            cornerRadius: 0,
            fill: .clear,
            foreground: foreground
        )
    }
}
