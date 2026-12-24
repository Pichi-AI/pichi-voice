@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the options of the correction window are the parent's, drawn with our theme and in Russian too.
@MainActor
final class PichiCorrectionWindowLookTests: XCTestCase {
    private let size = NSSize(width: 500, height: 460)

    override func setUp() async throws {
        try await super.setUp()
        PichiHostedAccessibility.turnOn(for: self)
    }

    /// The window with one correction and its options open, once the option with this name is on screen.
    private func openOptions(dark: Bool, showing name: String) async throws -> PichiMeetingUIHost {
        let session = AutomaticDictionaryTrainingSession(
            candidate: .init(heardText: "Alhpa", correctedText: "Alpha"), asr: AppServices.shared.asr, audioLearning: nil, savedCorrection: nil
        )
        let state = DictionaryCorrectionOverlayState()
        state.sessions = [session]
        session.showOptions()
        let window = DictionaryCorrectionOverlayGroupView(
            state: state, onDismissAll: {}, onDismissRow: { _ in }, onConfirmRow: { _ in }, onDragBegan: {}, onDragEnded: { _ in },
            onIgnore: { _ in }, onFrequencyChange: { _ in }, onDisableSuggestions: {}, onLayout: {}
        )
        let host = PichiMeetingUIHost(window.environment(\.locale, AppLocalization.locale), size: self.size, dark: dark)
        let isOpen = await host.settle(timeout: 3) { AccessibilityTree.elements(labelled: name, under: host.view).first != nil }
        XCTAssertTrue(isOpen, "No option “\(name)”")
        // The options fade in.
        await host.settle(timeout: 0.5)
        return host
    }

    private func frame(of name: String, in host: PichiMeetingUIHost) throws -> NSRect {
        host.window.convertFromScreen(AccessibilityTree.frame(of: try XCTUnwrap(AccessibilityTree.elements(labelled: name, under: host.view).first, name)))
    }

    /// Two options share a line. The Russian name of the first was longer than its half.
    func testEveryOptionShowsItsWholeName() async throws {
        for language in [PichiInterfaceLanguage.russian, .english] {
            try await PichiInterfaceLanguageOverride.run(language) {
                let ignore = AppLocalization.text("Ignore This Correction"), stop = AppLocalization.text("Stop asking")
                let host = try await self.openOptions(dark: false, showing: ignore)
                defer { host.close() }
                let wanted = [
                    ignore: NSHostingView(rootView: Button(ignore, systemImage: "eye.slash") {}.fluidAction()).fittingSize.width,
                    stop: NSHostingView(rootView: Button(stop) {}.fluidAction()).fittingSize.width,
                ]
                for (name, width) in wanted {
                    XCTAssertGreaterThanOrEqual(try self.frame(of: name, in: host).width + 0.5, width, "“\(name)” is cut")
                }
            }
        }
    }

    /// The fill of an option lies over the mark of the chosen one, so it must let the mark through.
    func testTheChosenNumberOfCorrectionsStandsOut() async throws {
        let chosen = SettingsStore.shared.automaticDictionarySuggestionFrequency
        let other = try XCTUnwrap(SettingsStore.AutomaticDictionarySuggestionFrequency.allCases.first { $0 != chosen })
        for dark in [false, true] {
            let host = try await self.openOptions(dark: dark, showing: AppLocalization.text(other.displayName))
            defer { host.close() }
            let image = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / self.size.width
            /// The colour near the left end of an option, before its words, or above it on the window.
            func color(of frequency: SettingsStore.AutomaticDictionarySuggestionFrequency, above: Bool = false) throws -> NSColor {
                let frame = try self.frame(of: AppLocalization.text(frequency.displayName), in: host)
                let y = self.size.height - (above ? frame.maxY + 5 : frame.midY)
                return try XCTUnwrap(image.colorAt(x: Int((frame.minX + 8) * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            }
            func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
                abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
            }
            let window = try color(of: other, above: true)
            let plain = distance(try color(of: other), window), marked = distance(try color(of: chosen), window)
            XCTAssertGreaterThan(plain, 0.05, "An option must show on the window (dark: \(dark))")
            XCTAssertGreaterThan(marked, plain + 0.05, "The chosen option must differ from the others (dark: \(dark))")
        }
    }
}
