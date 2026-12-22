import AppKit
import SwiftUI

// Inert dependencies for the real theme environment. No application singleton,
// Keychain, persistent settings, microphone or visible window is initialized.
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()
    enum AccentColorOption { case brand }
    struct ThemePreference { let preferredColorScheme: ColorScheme? = nil }
    let themePreference = ThemePreference()
    let accentColorOption = AccentColorOption.brand
    var customAccentColorHex: String? = nil
    let accentColor = Color.purple
    var userTypingWPM = 55 // Inert target for the exact WPM editor presentation.
}

// The appearance observer is real; this icon dependency never touches an app
// bundle, installed brand state or application icon in nonactivating tests.
@MainActor enum BrandMarkView {
    static var appIcon: NSImage { NSImage(size: NSSize(width: 16, height: 16)) }
}

@main
struct UIContrastTests {
    /// The shipped and the example brand packages.
    static let packages = [
        ("pichi", "Sources/Fluid/Branding/brand-package.json"),
        ("sber", "Configuration/BrandExamples/sber-demo.json"),
        ("alfa", "Configuration/BrandExamples/alfa-demo.json"),
    ]
    /// A pale accent seen in saved settings. A fixture, never a product default or a settings change.
    private static let savedPaleAccent = "#A98CFF"

    static func components(_ color: Color) -> [Double] {
        let rgb = NSColor(color).usingColorSpace(.sRGB)!
        return [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)]
    }

    /// A translucent color as it looks on an opaque surface. Most of the look's fills and inks are translucent.
    static func composite(_ color: Color, over surface: Color) -> Color {
        let alpha = Double(NSColor(color).usingColorSpace(.sRGB)!.alphaComponent)
        let mixed = zip(self.components(color), self.components(surface)).map { $0 * alpha + $1 * (1 - alpha) }
        return Color(.sRGB, red: mixed[0], green: mixed[1], blue: mixed[2])
    }

    static func luminance(_ components: [Double]) -> Double {
        let channels = components.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722
    }

    static func contrast(_ first: [Double], _ second: [Double]) -> Double {
        let values = [self.luminance(first), self.luminance(second)]
        return (values.max()! + 0.05) / (values.min()! + 0.05)
    }

    /// Draws a view on a card and finds its ink in the picture. `textBackground` is the color right behind the ink.
    @MainActor
    static func verify(_ view: some View, name: String, theme: AppTheme, scheme: ColorScheme,
                       textBackground: [Double], directory: URL, expectedForeground: Color? = nil,
                       labelOnly: Bool = false, requiredContrast: Double? = 4.5, expectedSurface: Color? = nil) throws {
        let expected = self.components(expectedForeground ?? theme.palette.primaryText)
        if let requiredContrast {
            let contrast = self.contrast(expected, textBackground)
            precondition(contrast >= requiredContrast, "\(name): label contrast \(contrast) must meet \(requiredContrast):1")
        }
        let renderer = ImageRenderer(content: view
            .padding(12)
            .background(theme.palette.cardBackground)
            .appTheme(theme)
            .tint(theme.palette.accent)
            .environment(\.colorScheme, scheme))
        renderer.scale = 2
        let image = renderer.cgImage!
        let bitmap = NSBitmapImageRep(cgImage: image)
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("\(name).png"))
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if let expectedSurface {
            let surface = self.components(expectedSurface)
            // The rows checked this way are 160 by 44 points with 12 points around them.
            // Sample the inner left corner, away from the centered glyph and the border.
            let index = (32 * image.width + 32) * 4
            precondition(pixels[index + 3] == 255)
            for channel in 0..<3 {
                precondition(abs(Double(pixels[index + channel]) / 255 - surface[channel]) < 0.025,
                             "\(name): the row must draw its glyph on the expected opaque surface")
            }
        }
        var matching = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            if labelOnly {
                let x = (index / 4) % image.width
                let y = (index / 4) / image.width
                // Text only: leave out the symbol, the card around the control and its outline.
                guard x >= Int(Double(image.width) * 0.4), x < image.width - 24,
                      y >= Int(Double(image.height) * 0.3), y < Int(Double(image.height) * 0.7) else { continue }
            }
            var matches = pixels[index + 3] == 255
            for channel in 0..<3 {
                matches = matches && abs(Double(pixels[index + channel]) / 255 - expected[channel]) < 0.025
            }
            if matches { matching += 1 }
        }
        // The numbers above only prove the palette. This proves the control really draws that ink.
        precondition(matching >= 12, "\(name): the control must draw its text in the expected ink")
        print("\(name): \(String(format: "%.2f", self.contrast(expected, textBackground))):1, \(matching) ink pixels")
    }

    /// Runs `body` with system colors resolved for the scheme, as they are inside a window.
    static func drawing(in scheme: ColorScheme, _ body: () throws -> Void) throws {
        var failure: Error?
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            do { try body() } catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// One control, the ink its text must have and the color right behind that text.
    private struct Sample {
        let name: String
        let view: AnyView
        let ink: Color
        let fill: Color
        var required = 4.5
        var labelOnly = false
        var surface: Color?

        init(_ name: String, _ view: some View, ink: Color, on fill: Color, required: Double = 4.5, labelOnly: Bool = false, surface: Color? = nil) {
            self.name = name
            self.view = AnyView(view)
            self.ink = UIContrastTests.composite(ink, over: fill)
            self.fill = fill
            self.required = required
            self.labelOnly = labelOnly
            self.surface = surface
        }
    }

    /// Buttons whose ink must fit their own fill. They keep their contrast in every valid palette.
    @MainActor private static func actionSamples(_ theme: AppTheme) -> [Sample] {
        let palette = theme.palette
        let tones: [(String, Color)] = [("accent", palette.accent), ("white", .white), ("black", .black), ("yellow", .yellow), ("red", .red)]
        return [
            Sample("primary", Button("Main action") {}.fluidAction(.primary),
                   ink: palette.accentForeground, on: palette.accent, labelOnly: true),
            // The send button of Command Mode: the text ink as a fill, with the opposite ink on it.
            Sample("send", Button {} label: { Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)) }
                .fluidGlassAction(prominent: true, circular: true, tone: palette.primaryText),
                ink: palette.foreground(on: palette.primaryText), on: palette.primaryText),
            Sample("copied-notice", CopyToastFixture(), ink: palette.accentForeground, on: palette.accent, labelOnly: true),
        ] + tones.map { name, tone in
            Sample("tone-\(name)", Button("Tone action") {}.fluidGlassAction(prominent: true, tone: tone),
                   ink: palette.foreground(on: tone), on: tone, labelOnly: true)
        }
    }

    /// Text on the plain card, readable wherever the palette's own text is.
    @MainActor private static func cardSamples(_ theme: AppTheme) -> [Sample] {
        let look = theme.look
        let palette = theme.palette
        let card = palette.cardBackground
        let row = FluidSettingsRow(title: "Row title", description: "Row description", footnote: "Row footnote")
        let link = FluidNavigationRow(title: "Page title", detail: "Page detail") {}
        return [
            Sample("settings-row-title", row, ink: look.text, on: card),
            Sample("settings-row-description", row, ink: look.secondaryText, on: card, required: 3),
            Sample("settings-row-footnote", row, ink: look.tertiaryText, on: card, required: 3),
            Sample("page-row-title", link, ink: look.text, on: card),
            Sample("page-row-detail", link, ink: look.secondaryText, on: card, required: 3),
            Sample("warning", Text("Warning text").foregroundStyle(palette.readableText(palette.warning)),
                   ink: palette.readableText(palette.warning), on: card, required: 3),
            Sample("edit-symbol", Button {} label: { Image(systemName: "pencil").font(.system(size: 20, weight: .bold)) }
                .buttonStyle(FluidHoverIconButtonStyle()), ink: look.secondaryText, on: card, required: 3),
            Sample("icon-tile", FluidIconTile(icon: "gearshape.fill", tint: palette.accent),
                   ink: palette.readableText(palette.accent), on: palette.elevatedCardBackground, required: 3),
            // The knob says whether a switch is on.
            Sample("switch-on", Toggle("Switch", isOn: .constant(true)).fluidSettingsSwitch(),
                   ink: look.switchOnKnob, on: look.switchOn, required: 3),
        ]
    }

    /// Text on the look's own translucent fills. A palette at the very edge of the allowed contrast loses some of it
    /// there, so these are checked for the shipped and example packages only.
    @MainActor private static func fillSamples(_ theme: AppTheme) -> [Sample] {
        let look = theme.look
        let palette = theme.palette
        let card = palette.cardBackground
        let quiet = self.composite(look.secondaryAction.body.top, over: card)
        let notice = self.composite(look.surface, over: card)
        let banner = FluidNoticeBanner(title: "Notice title", message: "Notice message") { EmptyView() }
        let tooltip = StatsTooltip(title: "Monday", value: "123 words")
        let picked = self.composite(palette.accent.opacity(theme.metrics.pickerControl.selectedRowOpacity), over: card)
        return [
            Sample("secondary", Button("Other action") {}.fluidAction(), ink: look.secondaryAction.label, on: quiet, labelOnly: true),
            Sample("quiet", Button("Quiet action") {}.fluidGlassAction(quiet: true), ink: look.secondaryAction.label, on: card, labelOnly: true),
            Sample("emphasized", Button("Chosen action") {}.buttonStyle(FluidActionStyle(emphasized: true)),
                   ink: look.secondaryAction.label, on: look.selection, labelOnly: true),
            Sample("emphasized-destructive", Button("Delete key") {}.fluidCompactButton(foreground: .red, borderColor: .red),
                   ink: palette.readableText(.red), on: quiet, required: 3, labelOnly: true),
            Sample("destructive", Button("Delete item", role: .destructive) {}.fluidAction(),
                   ink: palette.readableText(.red), on: quiet, required: 3, labelOnly: true),
            Sample("accent-text", Button("Accent action") {}.fluidGlassAction(tone: palette.accent),
                   ink: palette.readableText(palette.accent), on: quiet, required: 3, labelOnly: true),
            Sample("chip-highlight", FluidChip(text: "Supported", style: .highlight),
                   ink: look.highlightText, on: self.composite(look.highlightFill, over: card)),
            Sample("chip-neutral", FluidChip(text: "Plain label"),
                   ink: look.secondaryText, on: self.composite(look.quietFill, over: card), required: 3),
            Sample("chip-outlined", FluidChip(text: "Recommended", style: .outlined), ink: look.text, on: card),
            Sample("chip-dashed", FluidChip(text: "Try first", style: .dashed), ink: look.text, on: card),
            Sample("chip-accent", FluidChip(text: "On device", style: .accent),
                   ink: palette.accentText, on: self.composite(palette.accent.opacity(0.14), over: card), required: 3),
            Sample("status", FluidStatusLabel(text: "In use"), ink: look.highlightText, on: card),
            Sample("notice-title", banner, ink: look.text, on: notice),
            Sample("notice-message", banner, ink: look.secondaryText, on: notice, required: 3),
            Sample("chart-label-title", tooltip, ink: look.secondaryText, on: look.sheet, required: 3),
            Sample("chart-label-value", tooltip, ink: look.text, on: look.sheet),
            Sample("picked-row", Text("Picked model").frame(width: 160, height: 44).searchablePickerSelectedRowBackground(isSelected: true),
                   ink: look.text, on: picked, labelOnly: true, surface: picked),
        ]
    }

    @MainActor private static func check(_ samples: [Sample], theme: AppTheme, scheme: ColorScheme, suffix: String, directory: URL) throws -> Int {
        for sample in samples {
            try self.verify(sample.view, name: "\(sample.name)-\(suffix)", theme: theme, scheme: scheme,
                textBackground: self.components(sample.fill), directory: directory, expectedForeground: sample.ink,
                labelOnly: sample.labelOnly, requiredContrast: sample.required, expectedSurface: sample.surface)
        }
        return samples.count
    }

    /// Every text role of the look on every opaque surface a page can put it on.
    private static func checkTextRoles(_ theme: AppTheme, name: String) -> Int {
        let look = theme.look
        let surfaces = [("page", look.canvas), ("sidebar", look.sidebar), ("sheet", look.sheet), ("card", look.card.top),
                        ("field", look.field)]
        let roles = [("text", look.text, 4.5), ("secondary", look.secondaryText, 3.0), ("tertiary", look.tertiaryText, 3.0),
                     ("accent", theme.palette.accentText, 4.5)]
        for (surfaceName, surface) in surfaces {
            for (role, ink, required) in roles {
                let contrast = self.contrast(self.components(ink), self.components(surface))
                precondition(contrast >= required, "\(name): \(role) text on the \(surfaceName) has only \(contrast):1")
            }
        }
        // A chosen item is marked by its fill alone, so that fill may not melt into the card or the sidebar.
        for (surfaceName, surface) in [("card", look.card.top), ("sidebar", look.sidebar)] {
            let distance = zip(self.components(look.selection), self.components(surface)).map { abs($0 - $1) }.max()!
            precondition(distance >= 0.05, "\(name): a chosen item cannot be told from the \(surfaceName)")
        }
        return surfaces.count * roles.count + 2
    }

    @MainActor
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        if CommandLine.arguments.contains("--speaker-palette-only") {
            try MeetingSpeakerPaletteContrastTests.run()
            return
        }
        if CommandLine.arguments.contains("--native-input-presentations-only") {
            try await NativeInputPresentationContrastTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--participant-input-only") {
            try await ParticipantInputContrastTests.run(directory: directory)
            try await NativeInputPresentationContrastTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--segmented-only") {
            try await AppSegmentedPickerTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--native-appearance-only") {
            try await NativePaletteAppearanceTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--native-sidebar-only") {
            try await NativeSidebarContrastTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--toolbar-ink-only") {
            try await ToolbarInkTests.run(directory: directory)
            return
        }
        if CommandLine.arguments.contains("--native-ink-only") {
            try await NativeInkTransitionTests.run(directory: directory)
            return
        }
        try self.checkPackages(directory: directory)
        try self.checkMarginalPalettes(directory: directory)
        try await AppSegmentedPickerTests.run(directory: directory)
        try await NativePaletteAppearanceTests.run(directory: directory)
        try await NativeSidebarContrastTests.run(directory: directory)
        print("SKIP: hover, press and the disabled state's lower opacity need the running app")
    }

    @MainActor private static func checkPackages(directory: URL) throws {
        var controls = 0
        var roles = 0
        for (name, path) in self.packages {
            let package = try BrandPackage.decode(Data(contentsOf: URL(fileURLWithPath: path)))
            for scheme: ColorScheme in [.light, .dark] {
                try self.drawing(in: scheme) {
                    let brandAccent = scheme == .dark ? package.profile.accentDark : package.profile.accentLight
                    for (variant, accent) in [("brand", brandAccent), ("saved-pale", self.savedPaleAccent)] {
                        let theme = AppTheme.adaptive(accent: Color(hex: accent)!, colorScheme: scheme, package: package)
                        let suffix = "\(name)-\(scheme == .dark ? "dark" : "light")-\(variant)"
                        roles += self.checkTextRoles(theme, name: suffix)
                        controls += try self.check(self.actionSamples(theme) + self.cardSamples(theme) + self.fillSamples(theme),
                                                   theme: theme, scheme: scheme, suffix: suffix, directory: directory)
                    }
                    // A saved white accent disappears on light surfaces, so text falls back to the palette's ink.
                    roles += self.checkTextRoles(AppTheme.adaptive(accent: .white, colorScheme: scheme, package: package), name: "\(name)-\(scheme)-white-accent")
                    let palette = AppTheme.adaptive(accent: Color(hex: brandAccent)!, colorScheme: scheme, package: package).palette
                    precondition(palette.readableText(palette.primaryText.opacity(0.05)) == palette.primaryText,
                                 "Nearly transparent ink must fall back before it disappears on the surface")
                }
            }
        }
        print("Shared controls: \(controls) drawings and \(roles) text roles keep their contrast in three brand packages, light and dark, with the brand's and a pale accent")
    }

    /// Valid palettes at the edge of what an imported brand package may bring.
    @MainActor private static func checkMarginalPalettes(directory: URL) throws {
        var checks = 0
        for (name, background, ink, accent) in [("gray-accent", "#FFFFFF", "#000000", "#949494"),
                                                ("opposite-inks", "#606060", "#FFFFFF", "#000000"),
                                                ("gray-secondary", "#FFFFFF", "#000000", "#000000")] {
            let backgrounds: Set<String> = ["windowBackground", "contentBackground", "sidebarBackground",
                                           "cardBackground", "elevatedCardBackground", "toolbarBackground"]
            var colors = Dictionary(uniqueKeysWithValues: BrandPalette.tokens.map { ($0, backgrounds.contains($0) ? background : ink) })
            if name == "gray-accent" { colors["warning"] = accent }
            if name == "gray-secondary" {
                colors["secondaryText"] = "#949494"
                colors["tertiaryText"] = "#949494"
                colors["accentForeground"] = "#FFFFFF"
            }
            let profile = BrandProfile(appName: "Contrast", meetingName: "Meet", assistantName: "AI", tagline: "Synthetic fixture",
                                       accentLight: accent, accentDark: accent, website: "https://example.invalid", support: "https://example.invalid")
            let palette = BrandPalette(colors: colors)
            let package = try BrandPackage.decode(BrandPackage(profile: profile, theme: BrandTheme(light: palette, dark: palette)).encoded())
            for scheme: ColorScheme in [.light, .dark] {
                try self.drawing(in: scheme) {
                    let theme = AppTheme.adaptive(accent: Color(hex: accent)!, colorScheme: scheme, package: package)
                    checks += self.checkTextRoles(theme, name: "\(name)-\(scheme)")
                    checks += try self.check(self.actionSamples(theme) + self.cardSamples(theme), theme: theme, scheme: scheme,
                                             suffix: "\(name)-\(scheme == .dark ? "dark" : "light")", directory: directory)
                }
            }
        }
        print("Shared controls: \(checks) checks with three palettes at the edge of the allowed contrast")
    }
}
