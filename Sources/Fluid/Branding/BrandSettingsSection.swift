import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct BrandSettingsSection: View {
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale
    @State private var errorMessage: String?
    @State private var importing = false

    /// Rows of the Appearance group, in the shapes every settings page uses.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FluidSettingsRow(title: "Theme") {
                AppSegmentedPicker(title: "Theme", options: SettingsStore.ThemePreference.allCases.map {
                    (value: $0, title: AppLocalization.text($0.displayName, locale: self.interfaceLocale))
                }, selection: Binding(get: { self.settings.themePreference }, set: { self.settings.themePreference = $0 }))
                .frame(width: 240)
            }
            FluidHairline().padding(.leading, FluidSettingsLayout.rowInset)
            FluidSettingsBlock { self.brandPackage }
        }
    }

    private var brandPackage: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Text(AppLocalization.text("Brand package")).fluidText(.rowTitle).foregroundStyle(self.theme.look.text)
                    if self.importing { ProgressView().controlSize(.small) }
                }
                Text(AppBrand.appName).fluidText(.body).foregroundStyle(self.theme.look.secondaryText)
                Text(AppLocalization.text("One JSON file contains names, logos, light and dark palettes, style and links. Import applies them immediately. Installation identity and network policy belong to the signed distribution."))
                    .fluidText(.label).foregroundStyle(self.theme.look.tertiaryText)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The four names stand whole on their own line; a narrow window gives them two.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: self.theme.metrics.spacing.sm) { self.fileActions; self.logoActions }
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    HStack(spacing: self.theme.metrics.spacing.sm) { self.fileActions }
                    HStack(spacing: self.theme.metrics.spacing.sm) { self.logoActions }
                }
            }
            .disabled(self.importing)
            if let errorMessage {
                Text(AppLocalization.text(errorMessage)).fluidText(.label).foregroundStyle(self.theme.palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var fileActions: some View {
        Button(AppLocalization.text("Import brand"), action: self.importPackage).fluidAction()
        Button(AppLocalization.text("Export brand"), action: self.exportPackage).fluidAction()
    }

    @ViewBuilder private var logoActions: some View {
        Button("Import logo", action: self.importLogo).fluidAction()
        Button("Reset", action: self.reset).fluidAction()
    }

    private func importPackage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        self.performImport {
            let attributes = try url.resourceValues(forKeys: [.fileSizeKey])
            guard (attributes.fileSize ?? Int.max) <= BrandPackage.maximumBytes else {
                throw BrandProfile.ValidationError.invalid("Brand package is larger than 17 MB.")
            }
            return try Data(contentsOf: url)
        }
    }

    private func importLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        self.performImport {
            let attributes = try url.resourceValues(forKeys: [.fileSizeKey])
            guard (attributes.fileSize ?? Int.max) <= BrandLogo.maximumBytes else {
                throw BrandProfile.ValidationError.invalid("Logo must be no larger than 4 MB.")
            }
            let logo = try BrandLogo(data: Data(contentsOf: url))
            var package = BrandPackageStore.shared.current()
            package.logos = BrandLogos(primary: logo)
            return try package.encoded()
        }
    }

    private func performImport(_ read: @escaping @Sendable () throws -> Data) {
        self.importing = true
        Task {
            do {
                let package = try await Task.detached(priority: .userInitiated) {
                    try BrandPackageStore.shared.importData(read())
                }.value
                self.settings.accentColorOption = .brand
                if let appearance = package.style?.defaultAppearance {
                    self.settings.themePreference = SettingsStore.ThemePreference(rawValue: appearance.rawValue) ?? .system
                }
                BrandAppearanceController.apply()
                self.errorMessage = nil
            } catch { self.errorMessage = error.localizedDescription }
            self.importing = false
        }
    }

    private func exportPackage() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "brand.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try BrandPackageStore.shared.exportData().write(to: url, options: .atomic)
            self.errorMessage = nil
        } catch { self.errorMessage = error.localizedDescription }
    }

    private func reset() {
        do { try BrandPackageStore.shared.reset() }
        catch { self.errorMessage = error.localizedDescription; return }
        self.settings.accentColorOption = .brand
        self.settings.themePreference = SettingsStore.ThemePreference(rawValue: AppBrand.package.style?.defaultAppearance.rawValue ?? "system") ?? .system
        BrandAppearanceController.apply()
        self.errorMessage = nil
    }
}
