@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoCaptureTests: XCTestCase {
    func testWholeWindowIsAsLargeAsFitsInTheMiddle() {
        let expected: [(window: CGSize, place: CGRect)] = [
            (.init(width: 1920, height: 1080), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 1402, height: 801), .init(x: 14, y: 0, width: 1890, height: 1080)),
            (.init(width: 1773, height: 801), .init(x: 0, y: 106, width: 1920, height: 868)),
            (.init(width: 2804, height: 1602), .init(x: 14, y: 0, width: 1890, height: 1080)),
            (.init(width: 3840, height: 2160), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 192, height: 108), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 400, height: 900), .init(x: 720, y: 0, width: 480, height: 1080)),
            (.init(width: 1600, height: 100), .init(x: 0, y: 480, width: 1920, height: 120)),
        ]
        for (window, place) in expected { XCTAssertEqual(MeetingVideoCapture.placement(of: window), place, "\(window)") }
    }

    func testEveryWindowStaysInsideWithEvenEdgesAndItsProportions() throws {
        for width in stride(from: 201.0, through: 3900, by: 37) {
            for height in stride(from: 151.0, through: 2300, by: 41) {
                let place = try XCTUnwrap(MeetingVideoCapture.placement(of: .init(width: width, height: height)))
                XCTAssertTrue(CGRect(origin: .zero, size: MeetingVideoEncoder.pictureSize).contains(place), "\(width)×\(height)")
                XCTAssertTrue(place.width == 1920 || place.height == 1080, "\(width)×\(height)")
                for edge in [place.minX, place.minY, place.width, place.height] { XCTAssertEqual(edge.remainder(dividingBy: 2), 0, "\(width)×\(height)") }
                let scale = min(1920 / width, 1080 / height)
                XCTAssertEqual(place.width, width * scale, accuracy: 1.001, "\(width)×\(height)")
                XCTAssertEqual(place.height, height * scale, accuracy: 1.001, "\(width)×\(height)")
            }
        }
    }

    func testWindowWithNothingToShowHasNoPlace() {
        let empty: [CGSize] = [
            .zero, .init(width: 0, height: 800), .init(width: 800, height: 0), .init(width: -1402, height: 801), .init(width: 100_000, height: 1),
            .init(width: 1, height: 100_000), .init(width: CGFloat.nan, height: 801), .init(width: 1402, height: CGFloat.infinity),
        ]
        for window in empty { XCTAssertNil(MeetingVideoCapture.placement(of: window), "\(window)") }
    }
}
