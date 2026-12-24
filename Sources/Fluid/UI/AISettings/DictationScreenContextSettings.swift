import SwiftUI

/// One opt-in for local context. Unsupported models never read it.
struct DictationScreenContextSettings: View {
    @Environment(\.theme) private var theme
    @ObservedObject var settings: SettingsStore
    let isBusy: Bool

    @StateObject private var permission: DictationScreenPermissionController
    @State private var permissionRequestTask: Task<Void, Never>?

    init(settings: SettingsStore, isBusy: Bool, permission: DictationScreenPermissionController? = nil) {
        self.settings = settings
        self.isBusy = isBusy
        self._permission = StateObject(wrappedValue: permission ?? DictationScreenPermissionController())
    }

    /// Two rows for a Settings group: the switch, then screen access. The switch row is always
    /// present, so it owns the permission refresh and the request cleanup.
    var body: some View {
        FluidSettingsRow(
            title: "Use my active screen to improve dictation accuracy",
            description: self.supportedModelsDescription
        ) {
            Toggle("Use my active screen to improve dictation accuracy", isOn: self.enabledBinding)
                .fluidSettingsSwitch()
                .disabled(self.isBusy)
        }
        .task { await self.permission.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.permission.refresh() }
        }
        .onChange(of: self.isBusy) { _, isBusy in
            if isBusy { self.cancelScreenPermissionRequest() }
        }
        .onDisappear {
            self.cancelScreenPermissionRequest()
        }

        self.permissionRow
    }

    /// The feature switch never requests permission or opens System Settings.
    var enabledBinding: Binding<Bool> {
        Binding(
            get: { self.settings.dictationScreenContextEnabled },
            set: { self.settings.dictationScreenContextEnabled = $0 }
        )
    }

    @ViewBuilder private var permissionRow: some View {
        if !self.permission.hasChecked {
            FluidSettingsRow(title: "Screen access") {
                Text("Checking…")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
        } else if self.permission.isAllowed {
            FluidSettingsRow(title: "Screen access") {
                FluidStatusLabel(text: "Allowed")
            }
        } else {
            FluidSettingsRow(
                title: "Screen access",
                description: self.permission.requiresSettings
                    ? AppLocalization.format("Allow %@ under Screen & System Audio Recording.", self.permissionApplicationName)
                    : "macOS calls this Screen Recording access."
            ) {
                Button(self.permission.requiresSettings ? "Open System Settings" : "Allow screen access") {
                    self.beginScreenPermissionRequest()
                }
                .fluidAction()
                .disabled(self.isBusy || self.permission.isRequesting)
            }
        }
    }

    /// System Settings identifies the signed installation, independently of imported appearance.
    private var permissionApplicationName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ProcessInfo.processInfo.processName
    }

    private var supportedModelsDescription: String {
        let feature = PrivateAIProviderFeature.shared
        let names = PrivateAIIntegrationService.dictationContextModelIDs.compactMap { feature.model(id: $0)?.displayName }
        return AppLocalization.format("Off by default. Supported models: %@. Everything is processed on your device. Research preview: review your text before sending; context may cause inaccurate changes.", names.joined(separator: ", "))
    }

    private func beginScreenPermissionRequest() {
        guard !self.isBusy, self.permissionRequestTask == nil else { return }
        self.permissionRequestTask = Task {
            defer { self.permissionRequestTask = nil }
            await self.requestScreenAccess()
        }
    }

    /// The permission button's UI-to-service boundary. Refresh/toggles never call it.
    func requestScreenAccess() async {
        guard !self.isBusy else { return }
        await self.permission.requestIfNeeded { !self.isBusy && !Task.isCancelled }
    }

    func cancelScreenPermissionRequest() {
        self.permissionRequestTask?.cancel()
        self.permission.cancel()
    }
}
