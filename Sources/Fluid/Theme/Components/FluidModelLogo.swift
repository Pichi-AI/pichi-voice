import SwiftUI

/// A model's maker mark on a small rounded tile. Voice Engine, the model pop-ups and any other
/// model list use it, so a model looks the same everywhere. Proportions follow `size`; at 28
/// points it matches the original Voice Engine badge.
/// Pichi: a speech model draws its provider's registered mark, never one guessed from a name.
struct FluidModelLogo: View {
    enum Mark: Equatable {
        case speech(SettingsStore.SpeechModel)
        /// Fluid Intelligence cleanup models.
        case cleanup
    }

    let mark: Mark
    var size: CGFloat = 28

    private var scale: CGFloat {
        self.size / 28
    }

    var body: some View {
        switch self.mark {
        case .cleanup:
            self.cleanupMark
        case let .speech(model):
            SpeechModelProviderMark(
                presentation: model.provider.presentation,
                providerColor: Color(hex: model.brandColorHex),
                size: self.size
            )
        }
    }

    private var cleanupMark: some View {
        let shape = RoundedRectangle(cornerRadius: 7 * self.scale, style: .continuous)
        return ZStack {
            shape.fill(Color(red: 0.1, green: 0.1, blue: 0.12))
            if PrivateAIProviderFeature.shared.includesUpcomingModels {
                Image("Provider_Fluid1")
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: self.size * 0.9, height: self.size * 0.9)
            } else {
                // Another maker's model never wears the Fluid mark.
                Image(systemName: "sparkles")
                    .font(.fluidSystem(size: self.size / 2, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: self.size, height: self.size)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}
