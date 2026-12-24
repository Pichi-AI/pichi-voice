import SwiftUI
import UIKit

/// What a person names when they write about the app: which build runs, and on what.
struct MobileAppDetails: Equatable {
    let name: String
    /// "1.0 (48)": TestFlight builds of one version differ only in the number in parentheses.
    let version: String
    let system: String
    let device: String

    init(name: String, version: String?, build: String?, systemName: String, systemVersion: String, device: String) {
        self.name = name
        self.version = [version, build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        self.system = "\(systemName) \(systemVersion)"
        self.device = device
    }

    var text: String { "\(name) \(version), \(system), \(device)" }

    @MainActor static var current: MobileAppDetails {
        let info = Bundle.main.infoDictionary, device = UIDevice.current
        return MobileAppDetails(name: AppBrand.appName, version: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String, systemName: device.systemName, systemVersion: device.systemVersion,
            device: modelIdentifier)
    }

    /// "iPad7,1". `UIDevice.model` says only "iPad".
    private static var modelIdentifier: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// The app itself: its version and the rarely needed rows about it. Everyday settings stay on the root.
struct MobileAboutSettings: View {
    let canReplaySetup: Bool
    var details = MobileAppDetails.current
    var copy: (String) -> Void = { UIPasteboard.general.string = $0 }
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var privateProfile = PrivateProfileService.shared
    @State private var isCopied = false
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            Section {
                row("about.version", details.version).accessibilityIdentifier("about.version")
                row("about.system", details.system)
                row("about.device", details.device)
                Button(AppLocalization.text(isCopied ? "Copied" : "about.copy")) {
                    copy(details.text)
                    isCopied = true
                }
                .accessibilityIdentifier("about.copy")
                .task(id: isCopied) {
                    guard isCopied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                    isCopied = false
                }
            } header: {
                HStack(spacing: theme.metrics.spacing.md) {
                    BrandMarkView(size: 44, color: theme.palette.accent).accessibilityHidden(true)
                    Text(verbatim: details.name).font(theme.typography.sectionTitle).foregroundStyle(theme.palette.primaryText)
                }
                .textCase(nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, theme.metrics.spacing.lg)
            }
            if privateProfile.isPrivateDataVisible {
                Section {
                    Button {
                        guard canReplaySetup, privateProfile.isPrivateDataVisible,
                              !privateProfile.isTransitioning else { return }
                        settings.resetMobileSetupProgress()
                    } label: {
                        MobileSettingsRowLabel(AppLocalization.text("Replay onboarding"), systemImage: "arrow.counterclockwise")
                    }
                    // A native row like the ones below: full-row touch and highlight, no box inside it.
                    .buttonStyle(.automatic)
                    .disabled(!canReplaySetup || privateProfile.isTransitioning)
                    .accessibilityIdentifier("settings.replaySetup")
                } footer: {
                    MobileSettingsFooter(AppLocalization.text("Your recordings, models and voice profile are kept."))
                }
            }
            Section {
                NavigationLink(value: MobileSettingsDestination.licenses) {
                    MobileSettingsRowLabel(AppLocalization.text("Licenses"),
                        summary: AppLocalization.text("Components and model notices"), systemImage: "doc.text.magnifyingglass")
                }
                .accessibilityIdentifier("settings.licenses")
                if let privacyPolicyURL = AppBrand.privacyPolicyURL {
                    Link(destination: privacyPolicyURL) {
                        MobileSettingsRowLabel(AppLocalization.text("Privacy Policy"), systemImage: "doc.text.fill")
                    }
                    .buttonStyle(.automatic)
                    .accessibilityIdentifier("settings.privacyPolicy")
                }
            }
        }
        .listStyle(.insetGrouped)
        .mobileSettingsPage()
        .navigationTitle(AppLocalization.text("about.title"))
        .accessibilityIdentifier("settings.about.detail")
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value).foregroundStyle(theme.palette.secondaryText)
        } label: {
            Text(AppLocalization.text(title)).foregroundStyle(theme.palette.primaryText)
        }
        .font(theme.typography.body)
        .accessibilityElement(children: .combine)
    }
}
