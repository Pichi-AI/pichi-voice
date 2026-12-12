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
    let rows: [MeetingLiveBubbleComposer.Row]
    var pending: MeetingPendingSpeechSnapshot = .empty
    var hidesPartialFromAccessibility = true
    var documentStyle = false
    /// Versioned production callers avoid full-history equality on every capture update.
    /// Unversioned preview/test callers retain value-based invalidation, including corrections.
    var presentationRevision: UInt64? = nil

    @Environment(\.theme) var theme
    @Environment(\.locale) var locale
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var isPinnedToBottom = true
    @State var paragraphs: [MeetingLiveCaptionParagraphs.Paragraph] = []
    @State var renderedParagraphRevision: UInt64 = 0
    @Namespace var scrollViewport
    let bottomAnchor = "meeting.liveTranscript.bottom"

    enum PresentationKey: Equatable {
        case revision(UInt64)
        case rows([MeetingLiveBubbleComposer.Row])
    }

    var presentationKey: PresentationKey {
        if let presentationRevision { return .revision(presentationRevision) }
        return .rows(self.rows)
    }

    var inlinePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source == self.rows.last?.speaker }
        return snapshot
    }

    var separatePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source != self.rows.last?.speaker }
        return snapshot
    }

    var body: some View {
        #if os(iOS)
        ZStack(alignment: .bottomTrailing) {
            MeetingNativeCaptionTable(
                rows: self.rows,
                paragraphs: self.paragraphs,
                revision: self.documentStyle ? self.renderedParagraphRevision : self.presentationRevision,
                textSize: self.dynamicTypeSize,
                documentStyle: self.documentStyle,
                pending: self.inlinePending,
                separatePending: self.separatePending,
                hidesPartialFromAccessibility: self.hidesPartialFromAccessibility,
                isPinned: self.$isPinnedToBottom
            )
            if !self.isPinnedToBottom {
                self.latestButton { self.isPinnedToBottom = true }
            }
        }
        .task(id: self.documentStyle ? self.presentationKey : nil) {
            guard self.documentStyle else { return }
            do {
                let composed = try await MeetingLiveCaptionParagraphs.composeForDisplay(self.rows)
                try Task.checkCancellation()
                self.paragraphs = composed
                self.renderedParagraphRevision &+= 1
            } catch is CancellationError {}
            catch { assertionFailure("Caption presentation failed: \(error)") }
        }
        #else
        self.legacyViewport
        #endif
    }

    func latestButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.fluidSystem(size: 12, weight: .semibold))
                .foregroundStyle(self.theme.palette.primaryText)
                .frame(width: 44, height: 44)
                .background(self.theme.palette.contentBackground, in: Circle())
        }
        .buttonStyle(.plain)
        .help(AppLocalization.text("Jump to latest captions"))
        .accessibilityLabel(AppLocalization.text("Jump to latest captions"))
        .accessibilityIdentifier("meeting.liveTranscript.latest")
        .padding(6)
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

    private var rows: [MeetingLiveBubbleComposer.Row] {
        [self.row] + self.continuation
    }

    private var paragraph: MeetingLiveCaptionParagraphs.Paragraph {
        .init(rows: self.rows)
    }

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
                    .foregroundStyle(MeetingSpeakerPalette.labelColor(
                        forSpeakerIndex: self.row.participant?.participantIndex,
                        theme: self.theme,
                        colorScheme: self.colorScheme
                    ))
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
        .accessibilityLabel([
            self.row.showsLabel ? self.sourceLabel : nil,
            self.paragraph.text(includingPartials: !self.hidesPartialFromAccessibility),
            self.pending.tokens.isEmpty ? nil : AppLocalization.text("Audio captured, waiting for transcription"),
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHidden(self.hidesPartialFromAccessibility && self.isPartial && self.pending.tokens.isEmpty)
    }

    /// Words of one paragraph flow in the bubble; a partial word keeps the partial color.
    private var flowingText: Text {
        // `rows` builds a new array on every read; bind it once so a long bubble stays linear.
        let rows = self.rows
        let allPartial = rows.allSatisfy(\.isPartial)
        var text = AttributedString()
        for (index, row) in rows.enumerated() {
            var fragment = AttributedString(MeetingLiveCaptionParagraphs.Paragraph.separator(
                after: index > 0 ? rows[index - 1].text : nil, before: row.text
            ) + row.text)
            if row.isPartial && !allPartial { fragment.foregroundColor = self.theme.palette.secondaryText }
            text.append(fragment)
        }
        return Text(text)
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
