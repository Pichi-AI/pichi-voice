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

    func testWindowBoundsAndNonSpeakerHighlightsAreRejected() throws {
        let image = try XCTUnwrap(SyntheticZoomWindow.image(framed: 2, outline: [230, 60, 60]))
        XCTAssertEqual(try self.framedTiles(image), [])
        XCTAssertNil(Frame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: [CGRect(x: 0, y: 0, width: 100, height: 80)]))
        XCTAssertNil(MeetingZoomWindowImage(width: Int.max, height: 10, pixels: []))
        XCTAssertNil(Frame.imageSize(frame: .zero))
        XCTAssertEqual(Frame.imageSize(frame: CGRect(x: 0, y: 0, width: 2_048, height: 4_096)), CGSize(width: 1_024, height: 2_048))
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

    private func framedTiles(_ image: MeetingZoomWindowImage) throws -> [Int] {
        let outlines = try XCTUnwrap(Frame.outlines(in: image, window: SyntheticZoomWindow.frame, tiles: SyntheticZoomWindow.tiles))
        return outlines.indices.filter { outlines[$0].isFramed }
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
