import AppKit
import SwiftUI

// The production label receives already-localized titles. Synthetic row data
// exercises both alphabets without app services or installed navigation state.
struct SidebarItem: Hashable, Identifiable {
    let id: Int
    let title: String
    let systemImage: String
}

enum NativeSidebarContrastTests {
    enum Family: String { case main, settings }
    @MainActor final class State: ObservableObject {
        @Published var selection: SidebarItem?
        @Published var theme: AppTheme
        let items: [SidebarItem]
        init(theme: AppTheme, russian: Bool, family: Family) {
            self.theme = theme
            self.items = [
                .init(id: 0, title: russian ? "Общие Ёё" : "General Ёё", systemImage: family == .main ? "house.fill" : "gearshape"),
                .init(id: 1, title: russian ? "Диктовка Ёё" : "Dictation Ёё", systemImage: family == .main ? "waveform" : "mic"),
            ]
            self.selection = self.items[0]
        }
    }

    @MainActor final class RowFrames {
        var frames: [Int: CGRect] = [:]
    }

    /// The production row label and style in the production sidebar column, as both row families build them.
    private struct Host: View {
        @ObservedObject var state: State
        let frames: RowFrames
        var body: some View {
            HStack(spacing: 0) {
                VStack(spacing: 4) {
                    ForEach(self.state.items) { item in
                        let isSelected = self.state.selection == item
                        Button {
                            self.state.selection = item
                        } label: {
                            MainSidebarLabel(title: item.title, systemImage: item.systemImage, isCollapsed: false, isSelected: isSelected)
                        }
                        .buttonStyle(MainSidebarButtonStyle(isSelected: isSelected))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("sidebar")) } action: { self.frames.frames[item.id] = $0 }
                    }
                }
                .padding(.horizontal, 8)
                .frame(width: MainSidebarLayout.expandedWidth)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(self.state.theme.palette.sidebarBackground)
                .coordinateSpace(name: "sidebar")
                Text("Synthetic detail").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .appTheme(self.state.theme)
            .preferredColorScheme(self.state.theme.palette.nativeColorScheme(fallback: self.state.theme.variant!))
        }
    }

    /// One row of a full-window snapshot, cropped at the snapshot's fixed scale.
    @MainActor private static func row(_ bitmap: NSBitmapImageRep, frame: CGRect) -> NSBitmapImageRep? {
        let scale = CGFloat(FixedScaleSnapshot.scale)
        let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale).integral
        return bitmap.cgImage?.cropping(to: rect).map(NSBitmapImageRep.init(cgImage:))
    }

    @MainActor private static func settle(_ host: NSView, until predicate: () -> Bool) async {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        preconditionFailure("Actual sidebar rows did not materialize")
    }

    @MainActor private static func pixels(_ bitmap: NSBitmapImageRep, name: String, ink: Color, iconInk: Color, directory: URL) throws {
        // Always 2x, like the thresholds below: a runner without a Retina display would otherwise draw icon
        // strokes one pixel wide and report the ink as absent.
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name + ".png"))
        let (matching, iconMatching) = self.inkCounts(bitmap, ink: ink, iconInk: iconInk)
        precondition(matching >= 20, "\(name): actual native sidebar palette ink is absent")
        precondition(iconMatching >= 12, "\(name): actual native sidebar icon ink is absent")
    }

    /// Opaque pixels drawn in the text ink right of the icon, and in the icon ink within it. A row label has
    /// 10 points of padding, a 20-point icon and 8 points of spacing before its title.
    @MainActor private static func inkCounts(_ bitmap: NSBitmapImageRep, ink: Color, iconInk: Color) -> (text: Int, icon: Int) {
        let image = bitmap.cgImage!
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let expected = UIContrastTests.components(ink)
        let expectedIcon = UIContrastTests.components(iconInk)
        let scale = Double(FixedScaleSnapshot.scale)
        let iconEnd = Int(ceil(30 * scale))
        let textStart = Int(ceil(38 * scale))
        var matching = 0, iconMatching = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            guard bytes[offset + 3] == 255 else { continue }
            let x = (offset / 4) % image.width
            if x >= textStart && (0..<3).allSatisfy({ abs(Double(bytes[offset + $0]) / 255 - expected[$0]) < 0.04 }) { matching += 1 }
            if x < iconEnd && (0..<3).allSatisfy({ abs(Double(bytes[offset + $0]) / 255 - expectedIcon[$0]) < 0.04 }) { iconMatching += 1 }
        }
        return (matching, iconMatching)
    }

    @MainActor static func run(directory: URL) async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        let fields = Set(["windowBackground", "contentBackground", "sidebarBackground",
                          "cardBackground", "elevatedCardBackground", "toolbarBackground"])
        var checks = 0
        for physical: ColorScheme in [.light, .dark] {
            let app: ColorScheme = physical == .light ? .dark : .light
            NSApp.appearance = NSAppearance(named: app == .dark ? .darkAqua : .aqua)
            let ink = physical == .dark ? "#FFFFFF" : "#000000"
            let surface = physical == .dark ? "#201A2C" : "#F4F0FA"
            var values = Dictionary(uniqueKeysWithValues: BrandPalette.tokens.map { ($0, fields.contains($0) ? surface : ink) })
            values["accentForeground"] = physical == .dark ? "#000000" : "#FFFFFF"
            let palette = BrandPalette(colors: values)
            let accent = physical == .dark ? "#A98CFF" : "#6845AD"
            let profile = BrandProfile(appName: "Synthetic", meetingName: "Meet", assistantName: "AI", tagline: "Synthetic",
                accentLight: accent, accentDark: accent, website: "https://example.invalid", support: "https://example.invalid")
            for design in BrandStyle.FontDesign.allCases {
                var style = BrandStyle()
                style.bodyFontDesign = design
                style.titleFontDesign = design
                let package = try BrandPackage.decode(BrandPackage(profile: profile, theme: BrandTheme(light: palette, dark: palette), style: style).encoded())
                let theme = AppTheme.adaptive(accent: Color(hex: profile.accentLight)!, colorScheme: app, package: package)
                for russian in [false, true] {
                    for family: Family in [.main, .settings] {
                        let state = State(theme: theme, russian: russian, family: family)
                        let frames = RowFrames()
                        let controller = NSHostingController(rootView: Host(state: state, frames: frames))
                        let window = FixedScaleSnapshot.Window(contentRect: NSRect(x: 0, y: 0, width: 700, height: 350),
                                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.contentViewController = controller
                        defer { window.close() }
                        await self.settle(controller.view) { frames.frames.count == 2 }
                        for selected in [0, 1] {
                            state.selection = state.items[selected]
                            // Rows select their page and draw the selected surface themselves, so wait for the ink.
                            await self.settle(controller.view) {
                                guard let bitmap = FixedScaleSnapshot.bitmap(of: controller.view),
                                      let row = self.row(bitmap, frame: frames.frames[selected]!) else { return false }
                                return self.inkCounts(row, ink: theme.palette.accentForeground, iconInk: theme.palette.accentForeground).text >= 20
                            }
                            precondition(state.selection == state.items[selected])
                            let bitmap = FixedScaleSnapshot.bitmap(of: controller.view)!
                            for row in [0, 1] {
                                let frame = frames.frames[row]!
                                precondition(abs(frame.width - (MainSidebarLayout.expandedWidth - 16)) < 0.5, "Rows fill the fixed sidebar column")
                                let name = "native-sidebar-\(physical)-app-\(app)-\(design)-\(russian ? "ru" : "en")-\(family.rawValue)-selected\(selected)-row\(row)"
                                try self.pixels(self.row(bitmap, frame: frame)!, name: name,
                                    ink: row == selected ? theme.palette.accentForeground : theme.palette.primaryText,
                                    iconInk: row == selected ? theme.palette.accentForeground : theme.palette.secondaryText,
                                    directory: directory)
                                checks += 1
                            }
                            precondition(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == (physical == .dark ? .darkAqua : .aqua))
                            precondition(!window.isVisible && !window.isKeyWindow && !window.isMainWindow)
                        }
                    }
                }
            }
        }
        print("Sidebar rows: \(checks) actual MainSidebarLabel selected/unselected row ink checks; opposite app/window appearances, RU/EN and shared font designs")
        let foregrounds = ["primaryText": "#767676", "secondaryText": "#949494", "tertiaryText": "#949494",
                           "warning": "#949494", "success": "#949494", "accentForeground": "#FFFFFF"]
        var marginalValues = Dictionary(uniqueKeysWithValues: BrandPalette.tokens.map { ($0, "#FFFFFF") })
        for (key, value) in foregrounds { marginalValues[key] = value }
        let marginalPalette = BrandPalette(colors: marginalValues)
        let profile = BrandProfile(appName: "Synthetic marginal", meetingName: "Meet", assistantName: "AI", tagline: "Synthetic",
            accentLight: "#767676", accentDark: "#767676", website: "https://example.invalid", support: "https://example.invalid")
        let marginal = try BrandPackage.decode(BrandPackage(profile: profile, theme: BrandTheme(light: marginalPalette, dark: marginalPalette)).encoded())
        let theme = AppTheme.adaptive(accent: Color(hex: "#767676")!, colorScheme: .light, package: marginal)
        let fills = UIContrastTests.components(theme.palette.elevatedCardBackground)
        // Hovered and pressed rows share one surface; the search results keep their own hover modifier.
        let row = MainSidebarLabel(title: "Marginal sidebar", systemImage: "gearshape", isCollapsed: false).frame(width: 160, height: 44)
        for (name, view) in [("row-highlighted", AnyView(row.background(MainSidebarRowSurface(isSelected: false, isHighlighted: true, palette: theme.palette)))),
                             ("search-result-hover", AnyView(ProductionSidebarHoveredFixture()))] {
            try UIContrastTests.verify(view, name: "sidebar-marginal-\(name)", theme: theme, scheme: .light,
                textBackground: fills, directory: directory, expectedForeground: theme.palette.primaryText,
                requiredContrast: 4.5, expectedSurface: theme.palette.elevatedCardBackground)
        }
        print("Sidebar marginal palette: 2 actual hover/pressed rendering checks with validated opaque surfaces")
        // Row titles and icons are drawn straight on the window material. Under Reduce Transparency it is one
        // opaque grey per appearance, so the shipped and example brands must stay readable on it.
        var chromeChecks = 0
        for (brand, path) in [("pichi", "Sources/Fluid/Branding/brand-package.json"),
                              ("sber", "Configuration/BrandExamples/sber-demo.json"),
                              ("alfa", "Configuration/BrandExamples/alfa-demo.json")] {
            let package = try BrandPackage.decode(Data(contentsOf: URL(fileURLWithPath: path)))
            for scheme: ColorScheme in [.light, .dark] {
                let accent = Color(hex: scheme == .dark ? package.profile.accentDark : package.profile.accentLight)!
                let palette = AppTheme.adaptive(accent: accent, colorScheme: scheme, package: package).palette
                let chrome = UIContrastTests.components(Color(nsColor: MainWindowChrome.opaqueChromeColor(dark: scheme == .dark)))
                for (part, ink, required) in [("title", palette.primaryText, 4.5), ("icon", palette.secondaryText, 3.0)] {
                    let contrast = UIContrastTests.contrast(UIContrastTests.components(ink), chrome)
                    precondition(contrast >= required, "\(brand) \(scheme): sidebar \(part) contrast on the opaque window chrome is \(contrast)")
                    chromeChecks += 1
                }
            }
        }
        print("Sidebar chrome: \(chromeChecks) shipped and example brand inks keep their contrast on the opaque window chrome")
        print("SKIP: native focus, pointer, AX interaction and visible sidebar material contrast require parent frozen-app screenshots")
    }
}
