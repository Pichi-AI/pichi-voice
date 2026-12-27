import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class SeasonalAppearanceTests: XCTestCase {
    func testBrandedCanvasKeepsBothSeasonsAndLeavesPointerEventsAlone() throws {
        for (theme, other) in [(AppTheme.light, AppTheme.dark), (AppTheme.dark, AppTheme.light)] {
            let look = theme.look.branded(by: theme.palette)
            XCTAssertEqual(look.canvas, theme.palette.contentBackground)
            XCTAssertEqual(look.sun, theme.look.sun)
            XCTAssertEqual(look.snow, theme.look.snow)
            let sun = SunlightLayerView(sun: look.sun)
            sun.frame.size = CGSize(width: 480, height: 320)
            sun.layoutSubtreeIfNeeded()
            XCTAssertNil(sun.hitTest(NSPoint(x: 350, y: 80)))
            sun.sun = other.look.sun
            for style in [SeasonalParticlesView.Style.snow, .sunMotes] {
                let particles = SeasonalParticlesView(style: style, color: NSColor(look.snow))
                particles.frame.size = sun.frame.size
                particles.layoutSubtreeIfNeeded()
                XCTAssertNil(particles.hitTest(NSPoint(x: 100, y: 100)))
                let tiles = try XCTUnwrap(particles.layer?.sublayers as? [CAReplicatorLayer])
                XCTAssertEqual(tiles.count, style.depths.count)
                for tile in tiles {
                    XCTAssertNotNil(tile.animation(forKey: "drift"))
                    XCTAssertGreaterThan(tile.instanceCount, 1)
                }
                particles.color = NSColor(look.sun.color)
            }
        }
    }
}
