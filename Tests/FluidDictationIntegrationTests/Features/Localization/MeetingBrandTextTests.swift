@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: meeting copy on the Dashboard and in the meeting list names the packaged meeting product,
/// never the parent's, in every interface language.
final class MeetingBrandTextTests: XCTestCase {
    func testMeetingProductCopyNamesThePackagedBrandInEnglishAndRussian() {
        let profile = AppBrand.packagedPackage.profile
        XCTAssertEqual(profile.meetingName, "Pichi Meet")
        let expected: [(key: String, english: String, russian: String)] = [
            ("FluidMeet settings", "Pichi Meet settings", "Настройки Pichi Meet"),
            ("Record a meeting in FluidMeet to see its transcript here.",
             "Record a meeting in Pichi Meet to see its transcript here.",
             "Запишите встречу в Pichi Meet, и её расшифровка появится здесь."),
            ("Open FluidMeet", "Open Pichi Meet", "Открыть Pichi Meet"),
            ("Opens the meeting transcript in FluidMeet", "Opens the meeting transcript in Pichi Meet",
             "Открывает расшифровку встречи в Pichi Meet"),
        ]
        for entry in expected {
            let english = AppBrand.text(entry.key, profile: profile, language: .english)
            let russian = AppBrand.text(entry.key, profile: profile, language: .russian)
            XCTAssertEqual(english, entry.english)
            XCTAssertEqual(russian, entry.russian)
            for text in [english, russian] {
                XCTAssertNil(text.range(of: "fluid", options: .caseInsensitive), "Parent product name in: \(text)")
            }
        }
    }
}
