import AppKit
import SwiftUI

@MainActor private final class SettingsViewportTestState: ObservableObject {
    @Published var scheme = ColorScheme.light
    @Published var themeOverride: AppTheme?
    var theme: AppTheme { self.themeOverride ?? AppTheme.adaptive(accent: .purple, colorScheme: self.scheme) }
}

@MainActor enum Probe {
    static var markers: [String: NSView] = [:]
}

struct Marker: NSViewRepresentable {
    let name: String
    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        Probe.markers[self.name] = view
        return view
    }
    func updateNSView(_: NSView, context _: Context) {}
}

private struct SettingsViewportRoot: View {
    @ObservedObject var state: SettingsViewportTestState
    let coordinator: SettingsSearchScrollCoordinator

    var body: some View {
        // ContentView.appBody: a fixed-width sidebar column and the detail in its inset content
        // panel, over one chrome surface. SettingsView puts its page in one FluidScrollView.
        HStack(spacing: 0) {
            Text("Sidebar")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .frame(width: MainSidebarLayout.expandedWidth)
                .clipped()
            FluidScrollView {
                RealContent()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .mainWindowContentPanel()
        }
        .background {
            self.state.theme.palette.sidebarBackground
                .ignoresSafeArea()
        }
        .appTheme(self.state.theme)
        .fluidViewport()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Theme", systemImage: "sun.max") {}
                Button("Report", systemImage: "ladybug") {}
            }
        }
        .toolbar(removing: .sidebarToggle)
    }
}

@main private struct SettingsViewportTests {
    @MainActor static func settle(_ window: NSWindow) {
        for _ in 0..<20 {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
        }
    }

    /// What AdaptiveAppTheme does to the window: no override while the system appearance
    /// already matches the palette, otherwise the palette's native appearance.
    @MainActor static func ownWindowAppearance(_ window: NSWindow, theme: AppTheme, logical: ColorScheme, system: ColorScheme) {
        let native = theme.palette.nativeColorScheme(fallback: theme.variant ?? logical)
        window.appearance = native == system ? nil : BrandAppearanceController.nativeAppearance(for: native)
    }

    /// The legacy style paints the track at rest, as for anyone who shows scroll bars
    /// always. Overlay scrollers draw nothing until they scroll.
    @MainActor static func showLegacyScroller(_ scroll: NSScrollView) {
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.verticalScroller?.isHidden = false
        scroll.verticalScroller?.alphaValue = 1
    }

    // AppKit paints the attached production scroller's track in the scroller's own effective
    // appearance. SwiftUI's scroller is overlay compatible and draws through layers that
    // cacheDisplay does not capture offscreen, so AppKit's knob slot drawing is asked directly.
    // No visible/key window or custom drawing substitutes for AppKit painting.
    @MainActor static func track(_ scroller: NSScroller, phase: String, background: Color) throws -> [String: Any] {
        guard let image = scroller.bitmapImageRepForCachingDisplay(in: scroller.bounds),
              let context = NSGraphicsContext(bitmapImageRep: image)
        else {
            throw NSError(domain: "SettingsViewportTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        scroller.effectiveAppearance.performAsCurrentDrawingAppearance {
            scroller.drawKnobSlot(in: scroller.rect(for: .knobSlot), highlight: false)
        }
        NSGraphicsContext.restoreGraphicsState()
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PICHI_SETTINGS_VIEWPORT_OUTPUT_DIR"] ?? ".build/settings-viewport-tests")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("scroller-\(phase).png")
        guard let data = image.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "SettingsViewportTests", code: 2)
        }
        try data.write(to: path)
        let knob = scroller.rect(for: .knob)
        let surface = NSColor(background).usingColorSpace(.sRGB)!
        var luminances = [Double]()
        var alphas = [Double]()
        var rawLuminances = [Double]()
        for y in 2..<(image.pixelsHigh - 2) {
            for x in 2..<(image.pixelsWide - 2) {
                let point = NSPoint(x: CGFloat(x) * scroller.bounds.width / CGFloat(image.pixelsWide),
                                    y: (scroller.isFlipped ? CGFloat(y) : CGFloat(image.pixelsHigh - y)) * scroller.bounds.height / CGFloat(image.pixelsHigh))
                guard !knob.insetBy(dx: -2, dy: -2).contains(point),
                      let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.01 else { continue }
                let alpha = Double(color.alphaComponent)
                alphas.append(alpha)
                rawLuminances.append(Double(color.redComponent) * 0.2126 + Double(color.greenComponent) * 0.7152 + Double(color.blueComponent) * 0.0722)
                let red = Double(color.redComponent) * alpha + Double(surface.redComponent) * (1 - alpha)
                let green = Double(color.greenComponent) * alpha + Double(surface.greenComponent) * (1 - alpha)
                let blue = Double(color.blueComponent) * alpha + Double(surface.blueComponent) * (1 - alpha)
                luminances.append(red * 0.2126 + green * 0.7152 + blue * 0.0722)
            }
        }
        return ["image": path.path, "paintedTrackPixels": luminances.count,
                "trackMinimumAlpha": alphas.min() ?? 0, "trackMaximumAlpha": alphas.max() ?? 0,
                "rawTrackMeanRGBLuminance": rawLuminances.isEmpty ? -1.0 : rawLuminances.reduce(0, +) / Double(rawLuminances.count),
                "compositionSurfaceRGB": [Double(surface.redComponent), Double(surface.greenComponent), Double(surface.blueComponent)],
                "trackMeanRGBLuminance": luminances.isEmpty ? -1.0 : luminances.reduce(0, +) / Double(luminances.count),
                "effectiveAppearance": scroller.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "unknown",
                "explicitAppearance": scroller.appearance?.name.rawValue ?? "inherited",
                "scrollerClass": String(describing: type(of: scroller)), "scrollerStyle": scroller.scrollerStyle.rawValue,
                "scrollerHidden": scroller.isHidden, "scrollerAlpha": Double(scroller.alphaValue),
                "scrollerSize": [Double(scroller.bounds.width), Double(scroller.bounds.height)],
                "knobProportion": Double(scroller.knobProportion), "usableParts": scroller.usableParts.rawValue]
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        defer { window.close() }
        let state = SettingsViewportTestState()
        let coordinator = SettingsSearchScrollCoordinator()
        window.contentView = NSHostingView(rootView: SettingsViewportRoot(state: state, coordinator: coordinator))
        self.settle(window)
        let header = Probe.markers["header"]!
        let lower = Probe.markers["row2"]!
        // The search coordinator scrolls the anchor's enclosing scroll view; measure the same one.
        let scroll = header.enclosingScrollView!
        let document = scroll.documentView!
        var states = [[String: Any]]()
        var failures = [String]()
        func record(_ phase: String, target: NSView = header) {
            let targetRect = target.convert(target.bounds, to: nil)
            let clearance = window.contentLayoutRect.maxY - targetRect.maxY
            // The header sits at the panel margin plus page padding. A search match sits 16
            // points below the top of the scroll view, which starts at the panel margin.
            let expected = target === header ? MainWindowChrome.margin + FluidPageLayout.inset : MainWindowChrome.margin + 16
            if abs(clearance - expected) > 1 { failures.append("\(phase): clearance \(clearance), expected \(expected)") }
            if Probe.markers["header"] !== header || Probe.markers["row2"] !== lower || scroll.documentView !== document {
                failures.append("\(phase): hosting or anchor identity changed")
            }
            if window.isVisible || window.isKeyWindow { failures.append("\(phase): window became visible or key") }
            states.append([
                "phase": phase, "clearance": clearance, "documentWidth": document.frame.width,
                "documentHeight": document.frame.height, "clipWidth": scroll.contentView.bounds.width,
                "clipHeight": scroll.contentView.bounds.height, "topInset": scroll.contentInsets.top,
                "visible": window.isVisible, "key": window.isKeyWindow,
            ])
        }
        record("initial")
        window.setContentSize(NSSize(width: 850, height: 520))
        self.settle(window)
        record("narrower")
        state.scheme = .dark
        self.settle(window)
        record("content-update")
        coordinator.register(lower, for: .lower)
        coordinator.requestScroll(to: .lower, requestID: 1)
        self.settle(window)
        record("search", target: lower)
        coordinator.requestScroll(to: nil, requestID: 2)
        window.setContentSize(NSSize(width: 1000, height: 700))
        self.settle(window)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        self.settle(window)
        record("wider-return-to-top")
        let application = NSApplication.shared
        let originalApplicationAppearance = application.appearance
        let originalWindowAppearance = window.appearance
        defer {
            application.appearance = originalApplicationAppearance
            window.appearance = originalWindowAppearance
        }
        let scroller = scroll.verticalScroller!
        let clip = scroll.contentView
        var appearanceStates = [[String: Any]]()
        let lightTheme = AppTheme.adaptive(accent: .purple, colorScheme: .light)
        let darkTheme = AppTheme.adaptive(accent: .purple, colorScheme: .dark)
        let surfaces: Set<String> = ["windowBackground", "contentBackground", "sidebarBackground", "cardBackground", "elevatedCardBackground", "toolbarBackground"]
        func palette(surface: String, ink: String) -> BrandPalette {
            var colors = Dictionary(uniqueKeysWithValues: BrandPalette.tokens.map { ($0, surfaces.contains($0) ? surface : ink) })
            colors["accentForeground"] = "#000000"
            return BrandPalette(colors: colors)
        }
        let package = try BrandPackage.decode(BrandPackage(
            profile: BrandProfile(appName: "Scroller fixture", meetingName: "Meet", assistantName: "AI", tagline: "Synthetic fixture",
                accentLight: "#949494", accentDark: "#949494", website: "https://example.invalid", support: "https://example.invalid"),
            theme: BrandTheme(light: palette(surface: "#151515", ink: "#FFFFFF"), dark: palette(surface: "#FFFFFF", ink: "#000000"))
        ).encoded())
        let invertedLight = AppTheme.adaptive(accent: Color(hex: "#949494")!, colorScheme: .light, package: package)
        let invertedDark = AppTheme.adaptive(accent: Color(hex: "#949494")!, colorScheme: .dark, package: package)
        // The scroll view takes no appearance of its own. The window owns it as the app does,
        // so each case names the system appearance and the palette the window follows.
        let appearanceCases: [(String, ColorScheme, ColorScheme, AppTheme)] = [
            ("app-light-theme-dark", .light, .dark, darkTheme),
            ("app-dark-theme-light", .dark, .light, lightTheme),
            ("system-flip-theme-light", .light, .light, lightTheme),
            ("live-theme-dark", .light, .dark, darkTheme),
            ("inverted-logical-light", .light, .light, invertedLight),
            ("inverted-logical-dark", .dark, .dark, invertedDark),
        ]
        self.showLegacyScroller(scroll)
        coordinator.requestScroll(to: .lower, requestID: 3)
        self.settle(window)
        for (phase, appScheme, logicalScheme, theme) in appearanceCases {
            let previousPosition = clip.bounds.origin
            application.appearance = NSAppearance(named: appScheme == .dark ? .darkAqua : .aqua)
            self.ownWindowAppearance(window, theme: theme, logical: logicalScheme, system: appScheme)
            let windowScheme: ColorScheme = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
            state.scheme = logicalScheme
            state.themeOverride = theme
            self.settle(window)
            let expected = theme.palette.nativeColorScheme(fallback: theme.variant ?? logicalScheme)
            let expectedName = expected == .dark ? NSAppearance.Name.darkAqua : .aqua
            var sample = try self.track(scroller, phase: phase, background: theme.palette.contentBackground)
            sample["phase"] = phase
            sample["expectedAppearance"] = expectedName.rawValue
            sample["appAppearance"] = application.effectiveAppearance.name.rawValue
            sample["windowAppearance"] = window.effectiveAppearance.name.rawValue
            sample["scrollAppearance"] = scroll.effectiveAppearance.name.rawValue
            sample["clipAppearance"] = clip.effectiveAppearance.name.rawValue
            sample["scrollDrawsBackground"] = scroll.drawsBackground
            sample["clipDrawsBackground"] = clip.drawsBackground
            clip.effectiveAppearance.performAsCurrentDrawingAppearance {
                let background = clip.backgroundColor.usingColorSpace(.sRGB)!
                sample["clipBackgroundRGBA"] = [Double(background.redComponent), Double(background.greenComponent), Double(background.blueComponent), Double(background.alphaComponent)]
            }
            sample["positionY"] = clip.bounds.origin.y
            if scroll.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != expectedName || clip.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != expectedName || scroller.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != expectedName {
                failures.append("\(phase): scroller inherits the wrong physical appearance")
            }
            let pixels = sample["paintedTrackPixels"] as! Int
            let luminance = (sample["trackMeanRGBLuminance"] as! NSNumber).doubleValue
            if pixels < 100 { failures.append("\(phase): native track failed to rasterize") }
            if expected == .dark ? luminance >= 0.5 : luminance <= 0.5 {
                failures.append("\(phase): track luminance \(luminance) disagrees with palette appearance")
            }
            if application.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != (appScheme == .dark ? .darkAqua : .aqua) || window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != (windowScheme == .dark ? .darkAqua : .aqua) {
                failures.append("\(phase): local update changed application or window appearance")
            }
            if scroll.documentView !== document || scroll.verticalScroller !== scroller || scroll.contentView !== clip || Probe.markers["header"] !== header || Probe.markers["row2"] !== lower {
                failures.append("\(phase): palette change replaced hosting, anchor, clip or scroller identity")
            }
            if abs(clip.bounds.origin.y - previousPosition.y) > 1 {
                failures.append("\(phase): palette change moved the current scroll position")
            }
            if window.isVisible || window.isKeyWindow { failures.append("\(phase): window became visible or key") }
            appearanceStates.append(sample)
        }
        // Cover a scroll view created under the palette's appearance as well as live updates,
        // with the system appearance opposite to the palette.
        for (phase, scheme, theme): (String, ColorScheme, AppTheme) in [
            ("make-dark-under-aqua", .dark, darkTheme),
            ("make-light-under-dark-aqua", .light, lightTheme),
        ] {
            let initialState = SettingsViewportTestState()
            initialState.scheme = scheme
            initialState.themeOverride = theme
            let initialWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            initialWindow.isReleasedWhenClosed = false
            defer { initialWindow.close() }
            let opposite = NSAppearance(named: scheme == .dark ? .aqua : .darkAqua)!
            application.appearance = opposite
            self.ownWindowAppearance(initialWindow, theme: theme, logical: scheme, system: scheme == .dark ? .light : .dark)
            Probe.markers["header"] = nil
            initialWindow.contentView = NSHostingView(rootView: SettingsViewportRoot(state: initialState, coordinator: SettingsSearchScrollCoordinator()))
            self.settle(initialWindow)
            let initialScroll = Probe.markers["header"]!.enclosingScrollView!
            self.showLegacyScroller(initialScroll)
            self.settle(initialWindow)
            let expectedName = scheme == .dark ? NSAppearance.Name.darkAqua : .aqua
            var sample = try self.track(initialScroll.verticalScroller!, phase: phase, background: theme.palette.contentBackground)
            sample["phase"] = phase
            sample["expectedAppearance"] = expectedName.rawValue
            sample["appAppearance"] = application.effectiveAppearance.name.rawValue
            sample["windowAppearance"] = initialWindow.effectiveAppearance.name.rawValue
            sample["scrollDrawsBackground"] = initialScroll.drawsBackground
            sample["clipDrawsBackground"] = initialScroll.contentView.drawsBackground
            let luminance = (sample["trackMeanRGBLuminance"] as! NSNumber).doubleValue
            if initialScroll.verticalScroller!.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != expectedName {
                failures.append("\(phase): initial scroller inherits the wrong physical appearance")
            }
            if (sample["paintedTrackPixels"] as! Int) < 100 || (scheme == .dark ? luminance >= 0.5 : luminance <= 0.5) {
                failures.append("\(phase): initial native track disagrees with palette appearance")
            }
            if initialWindow.isVisible || initialWindow.isKeyWindow { failures.append("\(phase): window became visible or key") }
            appearanceStates.append(sample)
        }
        let report: [String: Any] = ["states": states, "appearanceStates": appearanceStates,
            "failures": failures, "scope": "Offscreen production hosting geometry, scroller appearance and AppKit track pixels of the attached scroller, not app screenshot evidence"]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        assert(!NSApplication.shared.windows.contains(where: { $0.isVisible }))
    }
}
