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

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPinnedToBottom = true
    @State private var paragraphs: [MeetingLiveCaptionParagraphs.Paragraph] = []
    @State private var renderedParagraphRevision: UInt64 = 0
    @Namespace private var scrollViewport
    private let bottomAnchor = "meeting.liveTranscript.bottom"

    private enum PresentationKey: Equatable {
        case revision(UInt64)
        case rows([MeetingLiveBubbleComposer.Row])
    }

    private var presentationKey: PresentationKey {
        if let presentationRevision { return .revision(presentationRevision) }
        return .rows(self.rows)
    }

    private struct RowInsertionKey: Equatable {
        let count: Int
        let lastID: UUID?
    }

    private var inlinePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source == self.rows.last?.speaker }
        return snapshot
    }

    private var separatePending: MeetingPendingSpeechSnapshot {
        var snapshot = self.pending
        snapshot.tokens = snapshot.tokens.filter { $0.source != self.rows.last?.speaker }
        return snapshot
    }

    var body: some View {
        #if os(iOS)
        ZStack(alignment: .bottomTrailing) {
            MeetingNativeCaptionTable(rows: self.rows, paragraphs: self.paragraphs,
                revision: self.documentStyle ? self.renderedParagraphRevision : self.presentationRevision,
                textSize: self.dynamicTypeSize,
                documentStyle: self.documentStyle, pending: self.inlinePending,
                separatePending: self.separatePending,
                hidesPartialFromAccessibility: self.hidesPartialFromAccessibility,
                isPinned: self.$isPinnedToBottom)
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
            } catch is CancellationError { }
            catch { assertionFailure("Caption presentation failed: \(error)") }
        }
        #else
        self.legacyViewport
        #endif
    }

    private func latestButton(action: @escaping () -> Void) -> some View {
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

    #if !os(iOS)
    private var legacyViewport: some View {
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
    #endif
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

    private var rows: [MeetingLiveBubbleComposer.Row] { [self.row] + self.continuation }

    private var paragraph: MeetingLiveCaptionParagraphs.Paragraph { .init(rows: self.rows) }

    /// The composer orders protected words before partials, so a paragraph whose first
    /// row is partial holds only partials and `fill` can keep reading the first row.
    private var isPartial: Bool { self.paragraph.isPartial }

    private var isMicrophone: Bool { self.row.speaker == .you }

    private var sourceLabel: String {
        self.row.captionLabel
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
                after: index > 0 ? rows[index - 1].text : nil, before: row.text) + row.text)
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
