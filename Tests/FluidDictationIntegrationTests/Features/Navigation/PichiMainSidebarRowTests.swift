@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the fixed-width main sidebar fits Russian titles and draws its rows with theme roles.
@MainActor
final class PichiMainSidebarRowTests: XCTestCase {
    /// ContentView places every row 8 points inside the sidebar column.
    private static let rowInset: CGFloat = 8

    private static let items: [SidebarItem] = [
        .welcome, .voiceEngine, .aiEnhancements, .cleanupStyles, .fileTranscription, .meetingTranscription,
        .customDictionary, .stats, .history, .changelog, .feedback, .commandMode, .rewriteMode,
    ]

    private func theme(_ design: BrandStyle.FontDesign, accent: Color = .purple) -> AppTheme {
        AppTheme.adaptive(accent: accent, colorScheme: .light, package: BrandPackage(
            profile: .neutral, style: BrandStyle(bodyFontDesign: design, titleFontDesign: design)
        ))
    }

    /// The production row as ContentView builds it. The title never truncates, so this is its natural width.
    private func rowWidth(_ title: String, theme: AppTheme, isCollapsed: Bool) -> CGFloat {
        let row = Button {} label: {
            MainSidebarLabel(title: title, systemImage: "gearshape", isCollapsed: isCollapsed)
        }
        .buttonStyle(MainSidebarButtonStyle())
        .appTheme(theme)
        return NSHostingController(rootView: row).sizeThatFits(in: NSSize(width: 1, height: 200)).width
    }

    /// Every main, settings and footer title, as the sidebar shows it in `language`.
    private func titles(_ language: PichiInterfaceLanguage) -> [String] {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        return Self.items.map(\.title) + SettingsSection.allCases.map(\.title)
            + ["Back to app", "Settings", "Help"].map { AppLocalization.text($0) }
    }

    func testRussianAndEnglishTitlesFitTheFixedSidebar() {
        let russian = self.titles(.russian)
        XCTAssertNotEqual(russian, self.titles(.english), "The sidebar must show Russian titles")
        for language in [PichiInterfaceLanguage.russian, .english] {
            for design in BrandStyle.FontDesign.allCases {
                let theme = self.theme(design)
                for title in self.titles(language) {
                    XCTAssertLessThanOrEqual(
                        self.rowWidth(title, theme: theme, isCollapsed: false),
                        MainSidebarLayout.expandedWidth - 2 * Self.rowInset + 0.5,
                        "\"\(title)\" (\(design)) does not fit the \(MainSidebarLayout.expandedWidth)-point sidebar"
                    )
                }
            }
        }
    }

    func testCollapsedRowsShowOnlyTheirIconsWithinTheCollapsedSidebar() {
        let theme = self.theme(.sans)
        for title in self.titles(.russian) {
            XCTAssertEqual(self.rowWidth(title, theme: theme, isCollapsed: true),
                           MainSidebarLayout.collapsedWidth - 2 * Self.rowInset, accuracy: 0.5,
                           "A collapsed row keeps \"\(title)\" for its help and accessibility label only")
        }
    }

    func testSelectedRowInkContrastsWithLightAndDarkAccents() throws {
        for hex in ["#FFD60A", "#8CE0C4", "#3A2A8C"] {
            let accent = try XCTUnwrap(Color(hex: hex))
            let theme = self.theme(.sans, accent: accent)
            let ink = theme.palette.accentForeground
            XCTAssertGreaterThanOrEqual(self.contrast(ink, theme.palette.accent), 4.5, hex)
            let row = Button {} label: {
                MainSidebarLabel(title: "Общие Ёё", systemImage: "gearshape", isCollapsed: false, isSelected: true)
            }
            .buttonStyle(MainSidebarButtonStyle(isSelected: true))
            .frame(width: MainSidebarLayout.expandedWidth - 2 * Self.rowInset)
            .appTheme(theme)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage, hex)
            let pixels = self.pixels(image)
            // The selected surface fills the row with the accent, inside its 8-point corners.
            XCTAssertTrue(self.matches(pixels.at(x: 12, y: image.height / 2), theme.palette.accent), "\(hex): selected surface")
            // Title glyphs start after 10 points of padding, the 20-point icon and 8 points of spacing.
            let titleInk = pixels.count(fromX: 38 * 2) { self.matches($0, ink) }
            XCTAssertGreaterThanOrEqual(titleInk, 20, "\(hex): the selected title uses the accent foreground")
            let iconInk = pixels.count(fromX: 10 * 2, toX: 30 * 2) { self.matches($0, ink) }
            XCTAssertGreaterThanOrEqual(iconInk, 12, "\(hex): the selected icon uses the accent foreground")
        }
    }

    // MARK: - Pixels

    private struct Pixels {
        let bytes: [UInt8]
        let width: Int
        func at(x: Int, y: Int) -> [UInt8] { Array(self.bytes[((y * self.width + x) * 4)..<((y * self.width + x) * 4 + 4)]) }
        func count(fromX start: Int, toX end: Int? = nil, where predicate: ([UInt8]) -> Bool) -> Int {
            var total = 0
            for offset in stride(from: 0, to: self.bytes.count, by: 4) {
                let x = (offset / 4) % self.width
                guard x >= start, x < (end ?? self.width) else { continue }
                if predicate(Array(self.bytes[offset..<(offset + 4)])) { total += 1 }
            }
            return total
        }
    }

    private func pixels(_ image: CGImage) -> Pixels {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Pixels(bytes: bytes, width: image.width)
    }

    private func components(_ color: Color) -> [Double] {
        let rgb = NSColor(color).usingColorSpace(.sRGB)!
        return [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)]
    }

    private func matches(_ pixel: [UInt8], _ color: Color) -> Bool {
        let expected = self.components(color)
        return pixel[3] == 255 && (0..<3).allSatisfy { abs(Double(pixel[$0]) / 255 - expected[$0]) < 0.04 }
    }

    private func contrast(_ first: Color, _ second: Color) -> Double {
        func luminance(_ components: [Double]) -> Double {
            let linear = components.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        let values = [luminance(self.components(first)), luminance(self.components(second))]
        return (values.max()! + 0.05) / (values.min()! + 0.05)
    }
}
