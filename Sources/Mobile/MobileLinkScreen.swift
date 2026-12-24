import SwiftUI

/// What Pichi shows while it answers a link of another app: one line instead of its screens, so
/// that nothing is read or drawn that the person, who goes straight back, would never look at.
struct MobileLinkScreen: View {
    let phase: MobileLinkPhase
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.palette.windowBackground.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: phase == .starting ? "mic.fill" : "stop.fill")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(theme.palette.accent)
                    .accessibilityHidden(true)
                Text(verbatim: Self.title(phase))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(theme.palette.primaryText)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(32)
        }
        .accessibilityIdentifier("localAPI.linkScreen")
    }

    static func title(_ phase: MobileLinkPhase) -> String {
        switch phase {
        case .starting: return AppLocalization.text("localAPI.link.starting", defaultValue: "Starting the recording")
        case .stopping: return AppLocalization.text("localAPI.link.stopping", defaultValue: "Finishing the recording")
        }
    }
}

private struct MobileLinkAnsweringKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A link of another app is being answered; screens read nothing until it is done.
    var mobileLinkAnswering: Bool {
        get { self[MobileLinkAnsweringKey.self] }
        set { self[MobileLinkAnsweringKey.self] = newValue }
    }
}

/// Lays the link screen over the app. The screens stay mounted under it, so their state survives.
struct MobileLinkCover: ViewModifier {
    let bridge: MobileLocalAPIBridge?

    func body(content: Content) -> some View {
        if let bridge { Observing(bridge: bridge, content: content) } else { content }
    }

    private struct Observing<Covered: View>: View {
        @ObservedObject var bridge: MobileLocalAPIBridge
        let content: Covered

        var body: some View {
            content
                .environment(\.mobileLinkAnswering, bridge.linkPhase != nil)
                .accessibilityHidden(bridge.linkPhase != nil)
                .overlay { if let phase = bridge.linkPhase { MobileLinkScreen(phase: phase) } }
        }
    }
}
