import SwiftUI

// These layout probes have no speech engine or live preferences. Keep their canvas static.
extension SettingsStore {
    enum SpeechModel: Equatable { case synthetic }
}

struct FluidSeasonalBackdrop: View {
    var body: some View { EmptyView() }
}
