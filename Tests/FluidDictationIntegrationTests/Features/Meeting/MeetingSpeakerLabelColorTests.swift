import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// A transcript asks for its speakers' ink once per paragraph on every pass, so the contrast check
/// behind it runs once per speaker colour, and a new appearance still gets its own answer.
@MainActor
final class MeetingSpeakerLabelColorTests: XCTestCase {
    private func theme(light: Bool, inkBlue: Double) -> AppTheme {
        let base = light ? AppTheme.light(accent: .purple) : AppTheme.dark(accent: .purple)
        let old = base.palette
        let surface = Color(.sRGB, red: light ? 0.97 : 0.05, green: light ? 0.97 : 0.05, blue: light ? 0.96 : 0.06)
        return AppTheme(palette: .init(
            windowBackground: surface, contentBackground: surface, sidebarBackground: surface,
            cardBackground: surface, elevatedCardBackground: surface, toolbarBackground: surface,
            cardBorder: old.cardBorder, separator: old.separator,
            primaryText: Color(.sRGB, red: 0.5, green: 0.5, blue: inkBlue),
            secondaryText: old.secondaryText, tertiaryText: old.tertiaryText,
            accent: old.accent, warning: old.warning, success: old.success
        ), typography: base.typography, metrics: base.metrics, materials: base.materials)
    }

    private func label(_ index: Int?, _ theme: AppTheme, _ scheme: ColorScheme) -> Color {
        MeetingSpeakerPalette.labelColor(forSpeakerIndex: index, theme: theme, colorScheme: scheme)
    }

    func testManyParagraphsCheckEachSpeakerColourOnce() {
        let theme = self.theme(light: true, inkBlue: 0.501)
        let before = MeetingSpeakerPalette.labelColorResolutions
        for paragraph in 0..<600 { _ = self.label(paragraph % 8, theme, .light) }
        XCTAssertEqual(MeetingSpeakerPalette.labelColorResolutions - before, 6,
            "Eight speakers share six colours, however many paragraphs they fill")
    }

    func testLightDarkAndBrandChangesGetTheirOwnColour() {
        let light = self.theme(light: true, inkBlue: 0.502), dark = self.theme(light: false, inkBlue: 0.502)
        let lightInk = self.label(0, light, .light), darkInk = self.label(0, dark, .dark)
        XCTAssertEqual(lightInk, MeetingSpeakerPalette.tint(forSpeakerIndex: 0, isDark: false))
        XCTAssertEqual(darkInk, MeetingSpeakerPalette.tint(forSpeakerIndex: 0, isDark: true))
        // A brand with light surfaces keeps the light tint when the system is dark.
        XCTAssertEqual(self.label(0, light, .dark), lightInk)

        // Mid-grey surfaces fail the check for every tint, so the brand's own ink is drawn.
        let grey = Color(.sRGB, red: 0.46, green: 0.46, blue: 0.46)
        func greyBrand(_ ink: Color) -> AppTheme {
            let old = light.palette
            return AppTheme(palette: .init(
                windowBackground: grey, contentBackground: grey, sidebarBackground: grey,
                cardBackground: grey, elevatedCardBackground: grey, toolbarBackground: grey,
                cardBorder: old.cardBorder, separator: old.separator, primaryText: ink,
                secondaryText: old.secondaryText, tertiaryText: old.tertiaryText,
                accent: old.accent, warning: old.warning, success: old.success
            ), typography: light.typography, metrics: light.metrics, materials: light.materials)
        }
        XCTAssertEqual(self.label(0, greyBrand(.white), .light), .white)
        XCTAssertEqual(self.label(0, greyBrand(.black), .light), .black, "Only the brand's ink changed")
        XCTAssertEqual(self.label(0, light, .light), lightInk, "Going back shows the first brand again")
        XCTAssertEqual(self.label(nil, light, .light), light.palette.secondaryText)
    }

    func testSystemSurfacesDoNotRememberTheAppearanceOfTheFirstRequest() throws {
        // Both looks of the app have colours of their own; a palette may still name colours that follow the system.
        let base = AppTheme.light(accent: .purple), old = base.palette
        let window = Color(nsColor: .windowBackgroundColor), content = Color(nsColor: .controlBackgroundColor)
        let light = AppTheme(palette: .init(
            windowBackground: window, contentBackground: content, sidebarBackground: window,
            cardBackground: content, elevatedCardBackground: window, toolbarBackground: window,
            cardBorder: old.cardBorder, separator: old.separator, primaryText: Color(nsColor: .labelColor),
            secondaryText: old.secondaryText, tertiaryText: old.tertiaryText,
            accent: old.accent, warning: old.warning, success: old.success
        ), typography: base.typography, metrics: base.metrics, materials: base.materials)
        for (scheme, other) in [(ColorScheme.light, NSAppearance.Name.darkAqua), (.dark, .aqua)] {
            // Asked first while the opposite appearance is current, as a panel of another look does.
            try XCTUnwrap(NSAppearance(named: other)).performAsCurrentDrawingAppearance {
                for index in 0..<6 {
                    XCTAssertEqual(self.label(index, light, scheme),
                        MeetingSpeakerPalette.tint(forSpeakerIndex: index, isDark: scheme == .dark))
                }
            }
        }
    }
}
