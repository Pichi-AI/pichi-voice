#if os(iOS)
import SwiftUI

/// What a person agrees to before any transcript can leave the device. Raise `version` when
/// the data, the recipient or the AI providers change: an older agreement then stops sending
/// until the new text is accepted.
nonisolated enum MobileCloudSharingDisclosure {
    static let version = 1

    enum Topic: String, CaseIterable {
        case sent, recipient, ai, choice

        var title: String { AppLocalization.text("cloud.sharing.\(rawValue).title") }
        func body(host: String) -> String {
            self == .recipient ? AppLocalization.format("cloud.sharing.recipient.body", host)
                : AppLocalization.text("cloud.sharing.\(rawValue).body")
        }
    }
}

/// Stands between the switch and the publication service. Turning sending on always asks
/// first; only the explicit agreement reaches the service. Turning it off never asks.
@MainActor final class MobileCloudSharingRequest: ObservableObject {
    @Published var isAsking = false

    func setEnabled(_ enabled: Bool, service: PichiCloudPublicationService, interaction: MobileCloudInteraction) {
        if enabled, service.requiredSharingDisclosure != nil { isAsking = true; return }
        isAsking = false
        interaction.run(.toggle(enabled)) { _ in try await service.setCloudSyncEnabled(enabled) }
    }

    func agree(service: PichiCloudPublicationService, interaction: MobileCloudInteraction) {
        guard isAsking else { return }
        isAsking = false
        interaction.run(.toggle(true)) { _ in
            try await service.setCloudSyncEnabled(true, acceptedDisclosure: MobileCloudSharingDisclosure.version)
        }
    }
}

struct MobileCloudSharingConsentSheet: View {
    let host: String
    let agree: @MainActor () -> Void
    let decline: @MainActor () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.lg) {
                Text(AppLocalization.text("cloud.sharing.title"))
                    .font(theme.typography.title).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("cloud.sharing.title")
                Text(AppLocalization.text("cloud.sharing.intro")).font(theme.typography.body)
                ForEach(MobileCloudSharingDisclosure.Topic.allCases, id: \.self) { topic in
                    VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                        Text(topic.title).font(theme.typography.bodyStrong).accessibilityAddTraits(.isHeader)
                        Text(topic.body(host: host)).font(theme.typography.body)
                            .foregroundStyle(theme.palette.secondaryText)
                            .accessibilityIdentifier("cloud.sharing.\(topic.rawValue)")
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let url = AppBrand.aiProvidersURL {
                        link("cloud.sharing.providers", url: url, identifier: "cloud.sharing.providers")
                    }
                    if let url = AppBrand.privacyPolicyURL {
                        link("Privacy Policy", url: url, identifier: "cloud.sharing.privacyPolicy")
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24).padding(.vertical, 28)
            .frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
        }
        .foregroundStyle(theme.palette.primaryText)
        .background(theme.palette.windowBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud.sharing.consent")
    }

    private var actions: some View {
        VStack(spacing: theme.metrics.spacing.sm) {
            Button(action: agree) {
                Text(AppLocalization.text("cloud.sharing.agree")).font(theme.typography.bodyStrong)
                    .foregroundStyle(theme.palette.accentForeground)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).accessibilityIdentifier("cloud.sharing.agree")
            Button(action: decline) {
                Text(AppLocalization.text("Not now")).font(theme.typography.body)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("cloud.sharing.decline")
        }
        .frame(maxWidth: 640).padding(.horizontal, 24).padding(.vertical, 12)
        .frame(maxWidth: .infinity).background(theme.palette.toolbarBackground)
    }

    private func link(_ key: String, url: URL, identifier: String) -> some View {
        Link(destination: url) {
            Text(AppLocalization.text(key)).font(theme.typography.body)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.accessibilityIdentifier(identifier)
    }
}
#endif
