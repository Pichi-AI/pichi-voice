import AppKit
import SwiftUI

/// The shared search field and the statistics charts, drawn in a window that is never shown while the theme goes
/// from dark to light and back. A field must keep its editor and its text, a chart must redraw its axes.
enum NativeInkTransitionTests {
    @MainActor final class State: ObservableObject {
        @Published var theme: AppTheme
        @Published var query = ""
        init(theme: AppTheme) { self.theme = theme }
    }

    private struct Host: View {
        @ObservedObject var state: State
        let family: String
        let locale: Locale
        let period: StatsActivityPeriod
        @ViewBuilder private var component: some View {
            switch self.family {
            case "search": FluidSearchField(text: self.$state.query, placeholder: "Search meetings")
            case "list": FluidListHeader(searchText: self.$state.query, total: 3, itemName: "meeting", itemsName: "meetings") { EmptyView() }
            case "daily": ProductionDailyChartFixture(period: self.period)
            case "growth": ProductionGrowthChartFixture(period: self.period)
            case "rhythm": ProductionRhythmChartFixture(period: self.period)
            default: ProductionHoursChartFixture(period: self.period)
            }
        }

        var body: some View {
            self.component
                .frame(width: 400)
                .appTheme(self.state.theme)
                .environment(\.locale, self.locale)
                .background(self.state.theme.palette.cardBackground)
        }
    }

    private static func fields(_ view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField { return [field] }
        return view.subviews.flatMap(self.fields)
    }

    @MainActor private static func settle(_ host: NSView) async {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// The pixels of one drawing, measured in points.
    private struct Picture {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let scale: Double

        /// Pixels of a color inside a rectangle. `nil` leaves a side open.
        func count(_ color: [Double], left: Double = 0, right: Double? = nil, top: Double = 0, bottom: Double? = nil, tolerance: Double = 0.04) -> Int {
            var result = 0
            let lastRow = min(self.height, bottom.map { Int($0 * self.scale) } ?? self.height)
            let lastColumn = min(self.width, right.map { Int($0 * self.scale) } ?? self.width)
            for y in max(0, Int(top * self.scale))..<lastRow {
                for x in Int(left * self.scale)..<lastColumn {
                    let offset = (y * self.width + x) * 4
                    guard self.bytes[offset + 3] == 255 else { continue }
                    if (0..<3).allSatisfy({ abs(Double(self.bytes[offset + $0]) / 255 - color[$0]) < tolerance }) { result += 1 }
                }
            }
            return result
        }
    }

    @MainActor private static func picture(_ host: NSView, name: String, directory: URL) throws -> Picture {
        // Always 2x, like the limits below: without a Retina display a one point grid line would be one pixel wide
        // and blend into the surface.
        let bitmap = FixedScaleSnapshot.bitmap(of: host)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name + ".png"))
        let image = bitmap.cgImage!
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Picture(bytes: bytes, width: image.width, height: image.height, scale: Double(image.width) / host.bounds.width)
    }

    @MainActor private static func checkChart(_ picture: Picture, family: String, name: String, theme: AppTheme, height: Double) {
        let label = UIContrastTests.components(theme.look.secondaryText)
        let card = theme.palette.cardBackground
        precondition(picture.count(label, left: 40, top: height - 16) >= 15, "\(name): the labels under the chart are missing")
        guard family != "daily" else { return }
        precondition(picture.count(label, right: 28) >= 15, "\(name): the numbers beside the chart are missing")
        // Grid lines are thin and translucent. Their color must differ from the card enough to be told apart, and a
        // line that falls between two pixel rows covers each by half.
        let line = UIContrastTests.components(UIContrastTests.composite(theme.look.divider, over: card))
        let surface = UIContrastTests.components(card)
        let distance = zip(line, surface).map { abs($0 - $1) }.max()!
        precondition(distance >= 0.02, "\(name): grid lines cannot be told from the card")
        let half = zip(line, surface).map { ($0 + $1) / 2 }
        let grid = picture.count(line, left: 45, top: 20, bottom: height - 25, tolerance: min(0.025, distance * 0.3))
            + picture.count(half, left: 45, top: 20, bottom: height - 25, tolerance: min(0.015, distance * 0.15))
        precondition(grid >= 30, "\(name): grid lines are missing")
    }

    @MainActor static func run(directory: URL) async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        var checks = 0
        for (brand, path) in UIContrastTests.packages {
            let package = try BrandPackage.decode(Data(contentsOf: URL(fileURLWithPath: path)))
            func theme(_ scheme: ColorScheme) -> AppTheme {
                AppTheme.adaptive(accent: Color(hex: scheme == .dark ? package.profile.accentDark : package.profile.accentLight)!, colorScheme: scheme, package: package)
            }
            for language in ["en", "ru"] {
                let locale = Locale(identifier: language)
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = locale
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                let start = Date(timeIntervalSince1970: 1_760_054_400)
                let period = StatsActivityPeriod(activity: (0..<30).map {
                    (calendar.date(byAdding: .day, value: $0, to: start)!, 10 + $0 * 3)
                }, calendar: calendar)
                for (family, height) in [("search", 32), ("list", 32), ("daily", 124), ("growth", 150), ("rhythm", 150), ("hours", 140)] {
                    let state = State(theme: theme(.dark))
                    let host = NSHostingView(rootView: Host(state: state, family: family, locale: locale, period: period))
                    host.frame = NSRect(x: 0, y: 0, width: 400, height: height)
                    // The window only fixes the raster scale. It is never shown, so it cannot take focus.
                    let window = FixedScaleSnapshot.Window(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = host
                    defer { window.contentView = nil; window.close() }
                    await self.settle(host)
                    let field = self.fields(host).first
                    for (step, scheme) in [ColorScheme.dark, .light, .dark].enumerated() {
                        NSApp.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                        state.theme = theme(scheme)
                        await self.settle(host)
                        let name = "native-ink-\(brand)-\(language)-\(family)-\(step)-\(scheme)"
                        let look = state.theme.look
                        let first = try self.picture(host, name: name, directory: directory)
                        if family == "search" || family == "list" {
                            guard let field else { preconditionFailure("\(name): the search field must have a native editor") }
                            precondition(self.fields(host).first === field, "\(name): a theme change must keep the native field")
                            precondition(first.count(UIContrastTests.components(look.tertiaryText), right: 28) >= 5, "\(name): the search symbol is missing")
                            state.query = "Synthetic Ёё"
                            await self.settle(host)
                            precondition(field.stringValue == "Synthetic Ёё", "\(name): the field must show the query")
                            let typed = try self.picture(host, name: name + "-typed", directory: directory)
                            precondition(typed.count(UIContrastTests.components(look.text), left: 30) >= 40, "\(name): typed text is missing")
                            field.stringValue = "Native edit Ёё"
                            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
                            await self.settle(host)
                            precondition(state.query == "Native edit Ёё", "\(name): typing must reach the query")
                            state.query = ""
                            await self.settle(host)
                            precondition(field.stringValue.isEmpty, "\(name): clearing the query must empty the field")
                        } else {
                            self.checkChart(first, family: family, name: name, theme: state.theme, height: Double(height))
                        }
                        precondition(host.window?.isVisible != true && host.window?.isKeyWindow != true, "The probe never shows a window")
                        checks += 1
                    }
                }
            }
        }
        print("Search and charts: \(checks) checks from dark to light and back in three brand packages, both languages, two search fields and four charts")
        print("SKIP: real pointer and keyboard input need the running app")
    }
}
