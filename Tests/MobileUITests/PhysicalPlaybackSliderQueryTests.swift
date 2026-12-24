import Foundation
import XCTest

final class PhysicalPlaybackSliderQueryTests: XCTestCase {
    func testExactEnglishAndRussianNativeLabelsAreRecognized() {
        for label in ["Recording position", "Позиция воспроизведения"] {
            XCTAssertTrue(PhysicalPlaybackSliderQuery.predicate.evaluate(with: ["label": label]))
            XCTAssertTrue(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: 1, sliderCount: matches([label])))
        }
    }

    func testUnknownPartialAndChangedCaseLabelsAreNotAdopted() {
        for label in ["", "Recording", "recording position", "Recording position ",
                      "Recording position elsewhere", "Позиция", "Позиция воспроизведения "] {
            XCTAssertFalse(PhysicalPlaybackSliderQuery.predicate.evaluate(with: ["label": label]))
            XCTAssertFalse(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: 1, sliderCount: matches([label])))
        }
        XCTAssertFalse(PhysicalPlaybackSliderQuery.predicate.evaluate(with: ["identifier": "Recording position"]))
    }

    func testUnrelatedControlsDoNotHideTheSingleOwnedSlider() {
        let controls = ["Recording volume", "Позиция воспроизведения", "Another setting"]
        XCTAssertEqual(matches(controls), 1)
        XCTAssertTrue(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: 1, sliderCount: matches(controls)))
    }

    func testDuplicateOrMixedLocaleSlidersRemainAmbiguous() {
        for controls in [["Recording position", "Recording position"],
                         ["Позиция воспроизведения", "Позиция воспроизведения"],
                         ["Recording position", "Позиция воспроизведения"]] {
            XCTAssertEqual(matches(controls), 2)
            XCTAssertFalse(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: 1, sliderCount: matches(controls)))
        }
    }

    func testMissingOrAmbiguousParagraphCannotAuthorizeAValidSlider() {
        for count in [-1, 0, 2, 3] {
            XCTAssertFalse(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: count, sliderCount: 1))
        }
    }

    func testMissingOrInvalidSliderCountCannotBeAdopted() {
        for count in [-1, 0, 2, 3] {
            XCTAssertFalse(PhysicalPlaybackSliderQuery.isUniqueOwnedMatch(paragraphCount: 1, sliderCount: count))
        }
    }

    func testPreexistingPlayerGuardRecognizesEitherLocaleAndNeverTreatsDuplicatesAsAbsent() {
        XCTAssertEqual(matches(["Unrelated setting"]), 0)
        for controls in [["Recording position"], ["Позиция воспроизведения"],
                         ["Recording position", "Позиция воспроизведения"]] {
            XCTAssertGreaterThan(matches(controls), 0, "The no-existing-player admission must reject these controls")
        }
    }

    private func matches(_ labels: [String]) -> Int {
        let predicate = PhysicalPlaybackSliderQuery.predicate
        return labels.filter { predicate.evaluate(with: ["label": $0]) }.count
    }
}
