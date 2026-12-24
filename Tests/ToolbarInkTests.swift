import AppKit
import SwiftUI

/// The title bar's symbols and its statistics button, exactly as the toolbar declares them, on the color of the title
/// bar. The bar itself belongs to AppKit and needs the running app.
enum ToolbarInkTests {
    private static let kinds = ["sidebar", "theme", "issue", "update", "today-empty", "today-active"]

    private struct Fixture: View {
        let kind: String
        let theme: AppTheme
        let scheme: ColorScheme
        let locale: Locale

        @ViewBuilder private var label: some View {
            switch self.kind {
            case "sidebar": ProductionToolbarSidebarFixture()
            case "theme": ProductionToolbarThemeFixture()
            case "issue": ProductionToolbarIssueFixture()
            case "update": ProductionToolbarUpdateFixture()
            case "today-empty": ProductionToolbarTodayFixture(hasActivity: false, action: {})
            default: ProductionToolbarTodayFixture(hasActivity: true, action: {})
            }
        }

        var body: some View {
            self.label
                .buttonStyle(.plain)
                .frame(width: 240, height: 48)
                .background(self.theme.palette.sidebarBackground)
                // A title bar takes its ink from the window's native appearance, not from the page's text color.
                .environment(\.theme, self.theme)
                .environment(\.colorScheme, self.scheme)
                .environment(\.locale, self.locale)
        }
    }

    @MainActor private static func check(_ image: CGImage, name: String, theme: AppTheme, showsAccent: Bool, directory: URL) throws {
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name + ".png"))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bar = UIContrastTests.components(theme.palette.sidebarBackground)
        let accent = UIContrastTests.components(theme.palette.accent)
        var readable = 0, accentPixels = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            guard bytes[offset + 3] == 255 else { continue }
            let pixel = (0..<3).map { Double(bytes[offset + $0]) / 255 }
            if UIContrastTests.contrast(pixel, bar) >= 4.5 { readable += 1 }
            if zip(pixel, accent).allSatisfy({ abs($0 - $1) < 0.04 }) { accentPixels += 1 }
        }
        if showsAccent {
            precondition(accentPixels >= 20, "\(name): a waiting update must stand out in the accent color")
        } else {
            precondition(readable >= 40, "\(name): the label cannot be read on the title bar")
        }
    }

    @MainActor static func run(directory: URL) async throws {
        var checks = 0
        var packages = try UIContrastTests.packages.map { ($0.0, try BrandPackage.decode(Data(contentsOf: URL(fileURLWithPath: $0.1)))) }
        // A package may bring light surfaces for the dark variant and the reverse. The window follows its surfaces.
        var inverted = packages[0].1
        let profile = inverted.profile
        inverted.profile = BrandProfile(appName: profile.appName, meetingName: profile.meetingName,
            assistantName: profile.assistantName, tagline: profile.tagline,
            accentLight: profile.accentDark, accentDark: profile.accentLight,
            website: profile.website, support: profile.support)
        inverted.theme = BrandTheme(light: inverted.theme!.dark, dark: inverted.theme!.light)
        packages.append(("inverted", try BrandPackage.decode(inverted.encoded())))
        for (brand, package) in packages {
            for appScheme: ColorScheme in [.dark, .light] {
                let theme = AppTheme.adaptive(accent: Color(hex: appScheme == .dark ? package.profile.accentDark : package.profile.accentLight)!,
                                              colorScheme: appScheme, package: package)
                let native = theme.palette.nativeColorScheme(fallback: appScheme)
                precondition((native == appScheme) == (brand != "inverted"), "\(brand): the window must follow the palette's surfaces")
                for language in ["en", "ru"] {
                    for kind in self.kinds {
                        let renderer = ImageRenderer(content: Fixture(kind: kind, theme: theme, scheme: native, locale: Locale(identifier: language)))
                        renderer.scale = 2
                        let name = "toolbar-ink-\(brand)-\(language)-app-\(appScheme)-\(kind)"
                        guard let image = renderer.cgImage else { preconditionFailure("\(name): nothing was drawn") }
                        try self.check(image, name: name, theme: theme, showsAccent: kind == "update", directory: directory)
                        checks += 1
                    }
                }
            }
        }
        print("Title bar: \(checks) labels stay readable in three brand packages and an inverted palette, in both languages")
        print("SKIP: how AppKit draws the bar, and its disabled and pressed states, need the running app")
    }
}
