import SwiftUI

/// The part of a transcript page that scrolls, above its player. The player makes it lower, and where a Mac always shows
/// scroll bars, one can appear then. It stands in the margin, or the lines would break anew under the pointer.
struct TranscriptPage<Content: View>: View {
    var inset = FluidPageLayout.inset
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { page in
            FluidScrollView {
                self.content
                    // The margin at the right is always wider than a scroll bar.
                    .frame(width: max(0, page.size.width - self.inset - FluidPageLayout.inset), alignment: .leading)
                    .padding([.leading, .vertical], self.inset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Holds the player of a transcript at the lower edge of its page. There it moves no word from under the pointer when a
/// click opens it, and its buttons stay in sight however long the text is.
struct TranscriptPlayerBar<Player: View>: View {
    /// The clicked word has no time of its own, so the sound began near it.
    let isApproximate: Bool
    let onClose: () -> Void
    @ViewBuilder let player: Player

    @Environment(\.theme) private var theme
    /// Beside the note nothing would be left of a short slider, so it goes below and the buttons move closer.
    @State private var isNarrow = true

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: self.isNarrow ? self.theme.metrics.spacing.sm : self.theme.metrics.spacing.lg) {
                    self.player.frame(maxWidth: .infinity, alignment: .leading)
                    if self.isApproximate, !self.isNarrow { self.note }
                    Button(action: self.onClose) { Image(systemName: "xmark") }
                        .fluidGlassAction(circular: true)
                        .help(AppLocalization.text("Close audio player"))
                        .accessibilityLabel(AppLocalization.text("Close audio player"))
                        .accessibilityIdentifier("transcript.player.close")
                }
                if self.isApproximate, self.isNarrow { self.note.padding(.bottom, self.theme.metrics.spacing.xs) }
            }
            .padding(.leading, FluidPageLayout.inset)
            .padding(.trailing, self.isNarrow ? self.theme.metrics.spacing.sm : FluidPageLayout.inset)
            .padding(.vertical, self.theme.metrics.spacing.xs)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 520 } action: { self.isNarrow = $0 }
        .background(self.theme.palette.contentBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcript.player")
    }

    private var note: some View {
        Text("Approximate place")
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
            .fixedSize()
    }
}
