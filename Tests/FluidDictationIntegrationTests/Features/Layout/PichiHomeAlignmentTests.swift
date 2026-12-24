@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: on Home the texts of the setup steps start on one line, whatever the width of the symbol before them.
@MainActor
final class PichiHomeAlignmentTests: XCTestCase {
    private static let icons = ["waveform", "mic", "keyboard", "display"]
    private static let size = NSSize(width: 520, height: 60)

    private func picture(_ icon: String, scale: CGFloat = 2) throws -> NSBitmapImageRep {
        let card = DashboardSetupCard(title: "Microphone", detail: "Set up voice input", icon: icon, action: {})
            .frame(width: Self.size.width, height: Self.size.height)
            .background(Color.white)
            .appTheme(.light)
        let renderer = ImageRenderer(content: card)
        renderer.scale = scale
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
    }

    /// The columns of the card that hold ink, away from its rounded edge.
    private func inkColumns(_ image: NSBitmapImageRep) throws -> [Bool] {
        let rows = (image.pixelsHigh / 4)..<(image.pixelsHigh * 3 / 4)
        let paper = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)).brightnessComponent
        return (0..<image.pixelsWide).map { x in
            rows.contains { y in
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return abs(color.brightnessComponent - paper) > 0.25
            }
        }
    }

    func testTheTextsOfTheSetupStepsStartOnOneLine() throws {
        let scale = 2
        // The symbol stands in its own column; the text begins 12 points after it.
        let column = Int(FluidSurfaceCard<EmptyView>.standardPadding) * scale
        let textStart = column + Int(DashboardLayout.setupIconWidth) * scale + 6 * scale
        var starts: [String: Int] = [:]
        for icon in Self.icons {
            let ink = try self.inkColumns(self.picture(icon))
            XCTAssertTrue(ink[column..<textStart].contains(true), "\(icon) is drawn in its column")
            XCTAssertFalse(ink[(4 * scale)..<(column - scale)].contains(true), "\(icon) keeps inside its column")
            starts[icon] = try XCTUnwrap(ink[textStart...].firstIndex(of: true), icon)
        }
        XCTAssertEqual(Set(starts.values).count, 1, "The same title starts at the same place beside every symbol: \(starts)")
    }

    func testAQuietButtonStandsOnThePageEdgeWithItsText() {
        XCTAssertEqual(DashboardLayout.quietButtonOutset + FluidActionSize.regular.horizontalPadding, 0)
        XCTAssertLessThanOrEqual(-DashboardLayout.quietButtonOutset, DashboardLayout.inset, "Its hover shape stays inside the page")
    }
}
