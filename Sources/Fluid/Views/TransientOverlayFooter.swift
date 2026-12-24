import SwiftUI

/// Pichi: the last line of a notice over other apps, a short note with the buttons beside it. Russian notes and
/// buttons are longer than the English ones, so a note that does not fit there gets a line of its own.
struct TransientOverlayFooter<Buttons: View>: View {
    let note: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                self.noteText.lineLimit(1)
                Spacer(minLength: 8)
                self.buttons
            }
            VStack(alignment: .leading, spacing: 10) {
                self.noteText.fixedSize(horizontal: false, vertical: true)
                // The longest Russian pair of buttons takes the whole width of the card.
                HStack(spacing: 6) { self.buttons }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var noteText: some View {
        Text(self.note)
            .font(.fluidSystem(size: 11))
            .foregroundStyle(.white.opacity(0.58))
    }
}
