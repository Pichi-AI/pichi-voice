import AVFAudio
import SwiftUI
import UIKit

extension MobileLocalAPIEnvironment {
    /// The app's own system integration: the visible profile, a native consent alert above any
    /// sheet, opening the caller's return link and a short background task.
    static func production(services: AppServices, settings: SettingsStore,
                           kiosk: MobileKioskAccess) -> MobileLocalAPIEnvironment {
        let profiles = services.privateProfiles
        return MobileLocalAPIEnvironment(
            waitUntilReady: { [weak services] in
                // A link can launch the app; it waits for the account restore the UI starts.
                for _ in 0..<150 {
                    guard let services, !services.hasRestoredAccount else { return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            },
            visibleProfileID: {
                let profile = PrivateProfileStorage.current
                guard profiles.isPrivateDataVisible, !profiles.isTransitioning, PrivateProfileStorage.acceptsNewWork,
                      PrivateProfileStorage.isReadable(profile) else { return nil }
                return profile.id
            },
            refusal: {
                if kiosk.isEnabled { return "restricted_mode" }
                if !settings.mobileSetupCompleted { return "setup_required" }
                return nil
            },
            confirm: { request in await MobileLocalAPIConsentAlert.ask(request) },
            open: { url in
                UIApplication.shared.open(url, options: [:]) { opened in
                    if !opened { DebugLogger.shared.warning("Local API return link did not open", source: "MobileLocalAPI") }
                }
            },
            microphoneDenied: {
                #if DEBUG
                // A development file input replaces the microphone, as the capture engine allows.
                if IOSMeetingDebugFileInput.isRequested { return false }
                #endif
                return AVAudioApplication.shared.recordPermission == .denied
            },
            beginBackgroundActivity: { name in
                let activity = MobileBackgroundActivity(name: name)
                return { activity.end() }
            })
    }
}

/// One UIKit background task, ended exactly once by its owner or by the system's expiration.
@MainActor
private final class MobileBackgroundActivity {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// A native alert on the top-most presented controller, so it also appears over open sheets.
@MainActor
enum MobileLocalAPIConsentAlert {
    static func ask(_ request: MobileLocalAPIBridge.ConsentRequest) async -> Bool {
        // A cold launch delivers the link before its window is key.
        var presenter = topController()
        for _ in 0..<30 where presenter == nil {
            try? await Task.sleep(for: .milliseconds(100))
            presenter = topController()
        }
        guard let presenter else { return false }
        return await ask(request, over: presenter)
    }

    static func ask(_ request: MobileLocalAPIBridge.ConsentRequest, over presenter: UIViewController) async -> Bool {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<Bool, Never>? = continuation
            func answer(_ allowed: Bool) {
                pending?.resume(returning: allowed)
                pending = nil
            }
            let alert = UIAlertController(title: title(request), message: message(request), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: AppLocalization.text("localAPI.consent.deny", defaultValue: "Don’t Allow"),
                                          style: .cancel) { _ in answer(false) })
            alert.addAction(UIAlertAction(title: AppLocalization.text("localAPI.consent.allow", defaultValue: "Allow and Start Recording"),
                                          style: .default) { _ in answer(true) })
            alert.view.accessibilityIdentifier = "localAPI.consent"
            presenter.present(alert, animated: true)
            Task { @MainActor in
                // An alert that never appears, or is taken down with the screen under it, calls
                // no action. Links run one at a time, so an unanswered one would block the rest.
                repeat { try? await Task.sleep(for: .milliseconds(500)) } while alert.presentingViewController != nil
                try? await Task.sleep(for: .milliseconds(500))
                answer(false)
            }
        }
    }

    static func title(_ request: MobileLocalAPIBridge.ConsentRequest) -> String {
        AppLocalization.format("localAPI.consent.title", request.returnScheme)
    }

    static func message(_ request: MobileLocalAPIBridge.ConsentRequest) -> String {
        AppLocalization.format("localAPI.consent.message", request.returnScheme, AppBrand.appName)
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.filter { $0.activationState == .foregroundActive }.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed { controller = presented }
        return controller
    }
}

extension MeetingSession {
    /// Shown with a recording that nobody stopped, so that its end is no riddle.
    var expiredKeepAliveNotice: String? {
        expiredKeepAliveSeconds.map {
            AppLocalization.format("localAPI.recording.appWentSilent", Duration.seconds($0).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(AppLocalization.locale)))
        }
    }
}

/// Settings > Connected apps: who may start recordings and read their live transcript.
struct MobileLocalAPISettings: View {
    @ObservedObject var bridge: MobileLocalAPIBridge
    @Environment(\.theme) private var theme
    @State private var disconnecting: MobileLocalAPI.Grant?

    var body: some View {
        List {
            Section {
                if bridge.grants.isEmpty {
                    Text(AppLocalization.format("localAPI.settings.empty", AppBrand.appName))
                        .font(theme.typography.body).foregroundStyle(theme.palette.secondaryText)
                        .accessibilityIdentifier("localAPI.settings.empty")
                }
                ForEach(bridge.grants) { grant in
                    HStack(alignment: .center, spacing: theme.metrics.spacing.sm) {
                        VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                            Text(verbatim: grant.returnScheme).font(theme.typography.body)
                                .foregroundStyle(theme.palette.primaryText)
                            Text(AppLocalization.format("localAPI.settings.connectedOn",
                                grant.createdAt.formatted(.dateTime.day().month(.abbreviated).hour().minute()
                                    .locale(AppLocalization.locale))))
                                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                        }
                        Spacer(minLength: 0)
                        disconnectButton(grant)
                    }
                    .padding(.vertical, theme.metrics.spacing.xs)
                    // A container, so the button inside keeps an identifier of its own.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("localAPI.settings.app.\(grant.returnScheme)")
                }
            } footer: {
                MobileSettingsFooter(AppLocalization.format("localAPI.settings.footer", AppBrand.appName))
            }
        }
        .listStyle(.insetGrouped)
        .mobileSettingsPage()
        .navigationTitle(AppLocalization.text("localAPI.settings.title", defaultValue: "Connected apps"))
        .accessibilityIdentifier("settings.connectedApps.detail")
    }

    /// Red like the app's other destructive actions, and confirmed: the app loses its access at once.
    private func disconnectButton(_ grant: MobileLocalAPI.Grant) -> some View {
        Button(role: .destructive) { disconnecting = grant } label: {
            Text(AppLocalization.text("localAPI.settings.disconnect", defaultValue: "Disconnect"))
                .foregroundStyle(theme.palette.readableText(.red))
        }
        // Only the button reacts, not the whole row.
        .buttonStyle(.borderless)
        .accessibilityIdentifier("localAPI.settings.disconnect.\(grant.returnScheme)")
        // Attached to the button, so an iPad popover points at it.
        .confirmationDialog(AppLocalization.format("localAPI.settings.disconnectConfirm.title", grant.returnScheme),
                            isPresented: Binding(get: { disconnecting == grant }, set: { if !$0 { disconnecting = nil } }),
                            titleVisibility: .visible) {
            Button(AppLocalization.text("localAPI.settings.disconnect", defaultValue: "Disconnect"), role: .destructive) {
                disconnecting = nil
                bridge.revoke(grant)
            }
            .accessibilityIdentifier("localAPI.settings.disconnect.confirm")
            Button(AppLocalization.text("Cancel"), role: .cancel) { disconnecting = nil }
        } message: {
            Text(AppLocalization.format("localAPI.settings.disconnectConfirm.message", AppBrand.appName))
        }
    }
}
