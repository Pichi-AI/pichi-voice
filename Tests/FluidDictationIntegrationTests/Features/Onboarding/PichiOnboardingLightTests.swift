@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the onboarding backdrop draws a glow from the brand accent over the window background,
/// in both appearances, and its breath settles at rest or rises, as the caller asks.
@MainActor
final class PichiOnboardingLightTests: XCTestCase {
    private func sample(dark: Bool, glowCenter: UnitPoint) async throws -> (glow: NSColor, corner: NSColor) {
        let size = NSSize(width: 600, height: 500)
        let host = PichiMeetingUIHost(
            FluidOnboardingLight(glowCenter: glowCenter, breathes: false), size: size, dark: dark
        )
        defer { host.close() }
        await host.settle(timeout: 0.3)
        let image = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / size.width
        func pixel(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
        }
        return (try pixel(size.width * glowCenter.x, size.height * glowCenter.y), try pixel(size.width - 2, size.height - 2))
    }

    private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
    }

    func testGlowTintsTheBackdropAroundItsCenterInLightAndDark() async throws {
        for dark in [false, true] {
            let backdrop = try await self.sample(dark: dark, glowCenter: UnitPoint(x: 0.5, y: 0.2))
            XCTAssertGreaterThan(self.distance(backdrop.glow, backdrop.corner), 0.03,
                                 "The glow must show against the plain background (dark: \(dark))")
        }
    }

    func testGlowMovesWithItsCenter() async throws {
        let topLeft = try await self.sample(dark: false, glowCenter: UnitPoint(x: 0.1, y: 0.1))
        let bottomRight = try await self.sample(dark: false, glowCenter: UnitPoint(x: 0.9, y: 0.9))
        // The bottom right corner is under the second glow and far from the first.
        XCTAssertGreaterThan(self.distance(topLeft.glow, topLeft.corner), 0.03)
        XCTAssertGreaterThan(self.distance(bottomRight.corner, topLeft.corner), 0.01)
    }

    /// The parent's onboarding is always dark and so are the keys on it. Ours follows the window, and light keys
    /// on a light page cannot be read.
    func testShortcutKeysAreReadableInLightAndDark() async throws {
        func luminance(_ color: NSColor) -> Double {
            let parts = [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
                .map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        }
        let size = NSSize(width: 160, height: 60)
        for dark in [false, true] {
            let keys = OnboardingShortcutKeycaps(shortcuts: ["Right ⌥"], isPressed: false, isListening: false)
            let page = (dark ? AppTheme.dark : AppTheme.light).palette.windowBackground
            let host = PichiMeetingUIHost(keys.frame(width: size.width, height: size.height).background(page), size: size, dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.3)
            let image = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: image)
            func pixel(_ x: Int, _ y: Int) throws -> Double { luminance(try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))) }
            let background = try pixel(2, 2)
            var best = 1.0
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    let ink = try pixel(x, y)
                    best = max(best, (max(ink, background) + 0.05) / (min(ink, background) + 0.05))
                }
            }
            XCTAssertGreaterThan(best, 4.5, "The key must stand out from the page (dark: \(dark))")
        }
    }

    func testBreathStartsOnlyWhenMotionIsAllowed() {
        var isBreathing = false
        let binding = Binding(get: { isBreathing }, set: { isBreathing = $0 })
        FluidOnboardingMotion.breathe(binding, isStill: false)
        XCTAssertTrue(isBreathing)
        FluidOnboardingMotion.breathe(binding, isStill: true)
        XCTAssertFalse(isBreathing, "A still backdrop settles at rest")
    }
}
