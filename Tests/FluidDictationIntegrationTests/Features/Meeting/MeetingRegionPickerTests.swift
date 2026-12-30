#if os(macOS)
import AppKit
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingRegionPickerTests: XCTestCase {
    func testReverseDragClipsOnlyInsideDisplayAndRoundsInwards() {
        let size = CGSize(width: 1728, height: 1117)
        XCTAssertEqual(MeetingRegionView.rectangle(from: CGPoint(x: 1790, y: 970.6), to: CGPoint(x: 0.2, y: -33), size: size),
                       CGRect(x: 1, y: 0, width: 1727, height: 970))
        XCTAssertNil(MeetingRegionView.rectangle(from: .zero, to: CGPoint(x: 31.9, y: 900), size: size))
        XCTAssertNil(MeetingRegionView.rectangle(from: .zero, to: CGPoint(x: CGFloat.infinity, y: 900), size: size))
    }

    func testSelectionAndEscapeDeliverExactlyOnceWithoutOpeningAWindow() {
        for cancel in [true, false] {
            let view = MeetingRegionView(frame: CGRect(x: -900, y: 0, width: 900, height: 600))
            XCTAssertTrue(view.isFlipped)
            var results: [CGRect?] = []
            view.onFinish = { results.append($0) }
            view.begin(at: CGPoint(x: 25, y: 15))
            view.complete(at: CGPoint(x: 35, y: 18))
            XCTAssertTrue(results.isEmpty)
            view.begin(at: CGPoint(x: 105, y: 70))
            if cancel { view.cancelOperation(nil) }
            view.complete(at: CGPoint(x: 73, y: 38))
            view.cancelOperation(nil)
            XCTAssertEqual(results, [cancel ? nil : CGRect(x: 73, y: 38, width: 32, height: 32)])
        }
    }

    func testInvalidDisplayDoesNotChooseMainDisplay() async {
        let value = await MeetingRegionPicker.select(displayID: 0)
        XCTAssertNil(value)
    }
}
#endif
