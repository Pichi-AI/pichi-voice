@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingAgentLocalizationTests: XCTestCase {
    func testBrowserMeetingLabelsTranslateOnlyTheSurroundingCopy() {
        let service = "Meeting"
        let browser = "Settings"
        XCTAssertEqual(AppLocalization.format("%@ · in %@", language: .english, bundle: .main,
                                                arguments: [service, browser]), "Meeting · in Settings")
        XCTAssertEqual(AppLocalization.format("%@ · in %@", language: .russian, bundle: .main,
                                                arguments: [service, browser]), "Meeting · в Settings")
        XCTAssertEqual(service, "Meeting")
        XCTAssertEqual(browser, "Settings")
    }

    func testBuildFailureCopySubstitutesTheBrandAfterLocalizationWithoutTranslatingItsName() {
        let profile = BrandProfile(
            appName: "Settings", meetingName: "Meeting", assistantName: "Assistant",
            tagline: "Fixture", accentLight: "#123456", accentDark: "#654321",
            website: "https://example.invalid", support: "https://example.invalid/support"
        )
        let message = AppBrand.text("This build of FluidVoice cannot share meetings with coding agents.",
                                    profile: profile, language: .russian)
        XCTAssertEqual(message, "В этой сборке Settings нельзя предоставить агентам для программирования доступ к встречам.")
        XCTAssertFalse(message.contains("FluidVoice"))
        XCTAssertFalse(message.contains("Настройки"))
    }

    func testReleaseNotesSheetControlsHaveRussianTranslations() {
        XCTAssertEqual(AppLocalization.text("What’s new in this release", language: .russian, bundle: .main), "Что нового в этой версии")
        for key in ["What’s new in this release", "Close what’s new", "Change logs"] {
            let english = AppLocalization.text(key, language: .english, bundle: .main)
            let russian = AppLocalization.text(key, language: .russian, bundle: .main)
            XCTAssertEqual(english, key)
            XCTAssertNotEqual(russian, english)
            XCTAssertFalse(russian.isEmpty)
        }
    }
}
