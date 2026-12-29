import CoreGraphics
import XCTest
@testable import FluidVoice_Debug

final class MeetingZoomSpeakerFrameTests: XCTestCase {
    private typealias Frame = MeetingZoomSpeakerFrame

    func testOnlyTheOutlinedTileIsFramed() throws {
        for framed in 0..<3 {
            for scale in [1, 2] {
                let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: framed, scale: scale))
                XCTAssertEqual(try self.framedTiles(image), [framed], "tile \(framed), scale \(scale)")
            }
        }
    }

    func testOutlineIsFoundWhenTheReportedTileIsSlightlyOff() throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1))
        for offset in [-1.5, 1.5] {
            let tiles = SyntheticZoomWindow.tiles.map { $0.offsetBy(dx: offset, dy: offset) }
            let outlines = try XCTUnwrap(Frame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: tiles))
            XCTAssertEqual(outlines.map(\.isFramed), [false, true, false])
        }
    }

    func testTilesWithoutAnOutlineAreNotFramed() throws {
        XCTAssertEqual(try self.framedTiles(XCTUnwrap(SyntheticZoomWindow.image(framed: nil))), [])
    }

    func testPlainGreenVideoAndGreyOutlineAreNotASpeaker() throws {
        let green = try XCTUnwrap(SyntheticZoomWindow.image(framed: nil, fill: SyntheticZoomWindow.green))
        XCTAssertEqual(try self.framedTiles(green), [])
        let grey = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1, outline: [150, 150, 150]))
        XCTAssertEqual(try self.framedTiles(grey), [])
    }

    func testOutlineMissingOnOneSideIsNotASpeaker() throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 1, openBottom: true))
        XCTAssertEqual(try self.framedTiles(image), [])
    }

    func testImageOfAnotherShapeIsRejected() throws {
        let image = try XCTUnwrap(MeetingZoomWindowImage(width: 100, height: 100, pixels: [UInt8](repeating: 0, count: 40_000)))
        XCTAssertNil(Frame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
    }

    func testNativeImageKeepsItsTopRowFirst() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 3, width: 4, height: 1))
        let image = try XCTUnwrap(MeetingZoomWindowImage(XCTUnwrap(context.makeImage())))
        XCTAssertGreaterThan(try XCTUnwrap(image.color(x: 1, y: 0))[0], 200)
        XCTAssertLessThan(try XCTUnwrap(image.color(x: 1, y: 3))[0], 50)
    }

    func testUnansweredCaptureReturnsNothingAndLetsNoOtherOneStart() throws {
        let timer = ManualTimer()
        let requests = MeetingZoomCaptureRequests(after: timer.schedule)
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 0))
        let answers = CaptureAnswers()
        let hung = try XCTUnwrap(requests.begin { answers.append("hung", $0) })
        XCTAssertNil(requests.begin { answers.append("second", $0) })
        XCTAssertEqual(answers.values, ["second nil"])
        XCTAssertTrue(requests.isWaiting(hung))

        timer.fire()
        XCTAssertFalse(requests.isWaiting(hung))
        XCTAssertEqual(answers.values, ["second nil", "hung nil"])
        XCTAssertNil(requests.begin { answers.append("third", $0) })

        requests.finish(hung, with: image)
        XCTAssertEqual(answers.values, ["second nil", "hung nil", "third nil"])
        let next = try XCTUnwrap(requests.begin { answers.append("next", $0) })
        requests.finish(hung, with: image)
        XCTAssertNil(requests.begin { answers.append("fifth", $0) })
        requests.finish(next, with: image)
        timer.fire()
        XCTAssertEqual(answers.values, ["second nil", "hung nil", "third nil", "fifth nil", "next image"])
    }

    func testNoImageIsAwaitedDuringAPause() throws {
        let pause = MeetingCallReadingPause()
        let requests = MeetingZoomCaptureRequests(after: ManualTimer().schedule, pause: pause)
        let id = try XCTUnwrap(requests.begin { _ in })
        XCTAssertTrue(requests.isWaiting(id))
        pause.setPaused(true)
        XCTAssertFalse(requests.isWaiting(id), "The window list can arrive after the pause began")
        pause.setPaused(false)
        XCTAssertTrue(requests.isWaiting(id))
    }

    func testNextCaptureCanStartFromTheAnswerOfThePreviousOne() throws {
        let requests = MeetingZoomCaptureRequests(after: ManualTimer().schedule)
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 0))
        let answers = CaptureAnswers()
        let first = try XCTUnwrap(requests.begin {
            answers.append("first", $0)
            if let next = requests.begin({ answers.append("next", $0) }) { requests.finish(next, with: image) }
        })
        requests.finish(first, with: image)
        XCTAssertEqual(answers.values, ["first image", "next image"])
        XCTAssertNotNil(requests.begin { _ in })
    }

    func testRecordingsShareOnePlaceForCaptures() {
        XCTAssertTrue(MeetingZoomWindowCapturer().requests === MeetingZoomWindowCapturer().requests)
    }

    private func framedTiles(_ image: MeetingZoomWindowImage) throws -> [Int] {
        let outlines = try XCTUnwrap(Frame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
        return outlines.indices.filter { outlines[$0].isFramed }
    }
}

private final nonisolated class ManualTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [@Sendable () -> Void] = []

    var schedule: MeetingZoomCaptureRequests.Timer {
        { _, action in self.lock.withLock { self.actions.append(action) } }
    }

    func fire() {
        let due = self.lock.withLock {
            defer { self.actions = [] }
            return self.actions
        }
        due.forEach { $0() }
    }
}

private final nonisolated class CaptureAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String] = []
    var values: [String] { self.lock.withLock { self.answers } }
    func append(_ name: String, _ image: MeetingZoomWindowImage?) {
        self.lock.withLock { self.answers.append("\(name) \(image == nil ? "nil" : "image")") }
    }
}

nonisolated enum SyntheticZoomWindow {
    static let frame = CGRect(x: 100, y: 50, width: 400, height: 260)
    static let tiles = [
        CGRect(x: 110, y: 60, width: 180, height: 110),
        CGRect(x: 296, y: 60, width: 180, height: 110),
        CGRect(x: 200, y: 180, width: 180, height: 110),
    ]
    static let green: [UInt8] = [40, 200, 90]

    static func image(
        framed: Int?,
        scale: Int = 1,
        outline: [UInt8] = Self.green,
        fill: [UInt8] = [34, 36, 38],
        openBottom: Bool = false
    ) -> MeetingZoomWindowImage? {
        let width = Int(self.frame.width) * scale
        let height = Int(self.frame.height) * scale
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (index, tile) in self.tiles.enumerated() {
            let left = Int(tile.minX - self.frame.minX) * scale
            let top = Int(tile.minY - self.frame.minY) * scale
            let right = left + Int(tile.width) * scale
            let bottom = top + Int(tile.height) * scale
            let border = 2 * scale
            for y in top..<bottom {
                for x in left..<right {
                    let onBottom = y >= bottom - border
                    let onEdge = x < left + border || x >= right - border || y < top + border || onBottom
                    let color = index == framed && onEdge && !(openBottom && onBottom) ? outline : fill
                    let offset = (y * width + x) * 4
                    pixels.replaceSubrange(offset..<(offset + 3), with: color)
                }
            }
        }
        return MeetingZoomWindowImage(width: width, height: height, pixels: pixels)
    }
}
