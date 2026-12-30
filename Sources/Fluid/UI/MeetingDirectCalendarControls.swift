import SwiftUI

/// The home page chooser and Settings share the enrollment and removal actions.
/// Settings already has a ranked calendar list, so only the chooser needs switches here.
struct MeetingDirectCalendarControls: View {
    @ObservedObject var connection: MeetingCalendarConnection
    let showSelection: Bool
    @Environment(\.theme) private var theme
    @State private var removing: DirectCalendarAccount?
    @State private var enrollment: Task<Void, Never>?
    @State private var presenter = PresentationWindow()

    private final class PresentationWindow {
        weak var window: NSWindow?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            FluidSettingsGroup {
                ForEach(DirectCalendarProvider.allCases, id: \.self) { provider in
                    FluidSettingsRow(title: provider.title, icon: self.icon(provider)) {
                        if self.connection.clients[provider] == nil {
                            Text("Not configured in this build")
                                .fluidText(.label)
                                .foregroundStyle(self.theme.look.secondaryText)
                        } else if self.connection.connecting == provider {
                            Button("Cancel") { self.connection.cancelConnection() }
                                .fluidAction()
                        } else {
                            Button("Connect directly") {
                                let source = self.presenter
                                self.enrollment = Task { @MainActor in
                                    // The attachment callback is scheduled by AppKit on the first layout.
                                    // Capture the originating view, then take its window before leaving MainActor.
                                    if source.window == nil { await Task.yield() }
                                    guard !Task.isCancelled else { return }
                                    await self.connection.connectDirect(provider, presenting: source.window)
                                }
                            }
                            .fluidAction()
                            .disabled(self.connection.connecting != nil || self.connection.isConnecting)
                            .accessibilityIdentifier("meeting.calendar.connect." + provider.rawValue)
                        }
                    }
                }
            }
            if self.connection.clients.isEmpty {
                Text("Direct sign-in requires a registered app. You can use accounts synced with Apple Calendar.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Only invitations with a link to a video meeting are shown.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Read-only account access. Pichi checks only the calendars you choose and shows meetings with a call link. The title, time and room are saved with the matching recording on your Mac.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = self.connection.directError { FluidWarningLabel(error) }
            ForEach(self.connection.accounts) { account in
                self.accountRow(account)
            }
        }
        .background(ReleaseHighlightsWindowReader { self.presenter.window = $0 })
        .onDisappear { self.enrollment?.cancel() }
        .alert(
            "Disconnect this calendar account?",
            isPresented: Binding(
                get: { self.removing != nil },
                set: { if !$0 { self.removing = nil } }
            ),
            presenting: self.removing
        ) { account in
            Button("Disconnect", role: .destructive) {
                Task { await self.connection.disconnectDirect(account) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The key is removed from this Mac. To revoke the app’s permission, use the provider’s access page.")
        }
    }

    private func icon(_ provider: DirectCalendarProvider) -> Image {
        switch provider {
        case .google: Image("GoogleCalendar")
        case .outlook: Image("MicrosoftOutlook")
        case .yandex: Image(systemName: "calendar")
        }
    }

    private func accountRow(_ account: DirectCalendarAccount) -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack {
                Text(verbatim: account.title).fluidText(.rowTitle)
                Spacer()
                Button("Disconnect") { self.removing = account }
                    .fluidAction()
                    .accessibilityIdentifier("meeting.calendar.disconnect." + account.id.uuidString)
            }
            HStack {
                if let url = URL(string: account.provider.permissionsPage) {
                    Link("Manage access", destination: url)
                }
                if account.provider == .outlook, let url = URL(string: "https://account.live.com/consent/Manage") {
                    Link("Personal Microsoft account", destination: url)
                }
            }
            .fluidText(.label)
            if account.removalPending {
                FluidWarningLabel("Calendar access is paused. Retry disconnecting to remove the saved key.")
            } else if self.connection.needsSignIn.contains(account.id) {
                FluidWarningLabel("Calendar access is paused. Disconnect the account and sign in again.")
                    .accessibilityIdentifier("meeting.calendar.paused." + account.id.uuidString)
            } else if self.connection.unavailable.contains(account.id) {
                FluidWarningLabel("Calendar unavailable. Check your connection or disconnect and sign in again.")
            }
            if self.showSelection {
                ForEach(self.connection.directSources[account.id] ?? []) { source in
                    HStack {
                        Text(verbatim: source.title).fluidText(.body).lineLimit(1)
                        Spacer()
                        Toggle("Use \(source.title)", isOn: Binding(
                            get: { self.connection.isEnabled(source.id) },
                            set: { self.connection.setEnabled($0, for: source.id) }
                        ))
                        .fluidSwitch()
                        .labelsHidden()
                    }
                }
            }
        }
    }
}
