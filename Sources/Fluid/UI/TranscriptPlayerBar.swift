import SwiftUI

/// Holds the player of a transcript at the lower edge of its page. There it moves no word from under the pointer when a
/// click opens it, and its buttons stay in sight however long the text is.
struct TranscriptPlayerBar<Player: View>: View {
    /// The clicked word has no time of its own, so the sound began near it.
    let isApproximate: Bool
    let onClose: () -> Void
    @ViewBuilder let player: Player

    @Environment(\.theme) private var theme
    /// Beside the note nothing would be left of a short slider, so it goes below.
    @State private var isNarrow = true

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: self.theme.metrics.spacing.lg) {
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
            .padding(.horizontal, FluidPageLayout.inset)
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
