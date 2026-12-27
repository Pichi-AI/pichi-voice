#if os(macOS)
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

nonisolated struct MeetingZoomWindowImage: Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, width <= 4096, height <= 4096, pixels.count == width * height * 4 else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init?(_ image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: pixels)
    }

    func color(x: Int, y: Int) -> [Int]? {
        guard (0..<self.width).contains(x), (0..<self.height).contains(y) else { return nil }
        let offset = (y * self.width + x) * 4
        return [Int(self.pixels[offset]), Int(self.pixels[offset + 1]), Int(self.pixels[offset + 2])]
    }
}

nonisolated enum MeetingZoomSpeakerFrame {
    struct Outline: Equatable, Sendable {
        var share = 0.0
        var inset = 0.0
        var isFramed = false
    }

    private struct Line {
        let color: [Int]
        let share: Double
        let inset: Double
    }

    static let minimumShare = 0.75
    private static let insets = stride(from: -3.0, through: 5.0, by: 0.5)
    private static let samplesPerSide = 24
    private static let interiorDistance = 10.0

    static func outlines(in image: MeetingZoomWindowImage, window: CGRect, tiles: [CGRect]) -> [Outline]? {
        guard window.width >= 1, window.height >= 1, window.width <= 16_384, window.height <= 16_384,
              window.minX.isFinite, window.minY.isFinite, tiles.count <= 32,
              tiles.allSatisfy({ !$0.isEmpty && window.contains($0) }) else { return nil }
        let scale = Double(image.width) / Double(window.width)
        guard abs(Double(image.height) - Double(window.height) * scale) <= max(4, Double(window.height) * scale * 0.02) else { return nil }
        return tiles.map { self.outline(of: $0.offsetBy(dx: -window.minX, dy: -window.minY), in: image, scale: scale) }
    }

    private static func outline(of tile: CGRect, in image: MeetingZoomWindowImage, scale: Double) -> Outline {
        guard tile.width >= 60, tile.height >= 40 else { return Outline() }
        var lines = [Line?](repeating: nil, count: 4)
        for inset in self.insets {
            let sides = self.sides(of: tile.insetBy(dx: inset, dy: inset), in: image, scale: scale)
            for (index, side) in sides.enumerated() {
                guard let color = self.median(side), self.isSpeakerGreen(color) else { continue }
                let share = self.share(of: color, in: side)
                if share > lines[index]?.share ?? 0 { lines[index] = Line(color: color, share: share, inset: inset) }
            }
        }
        let found = lines.compactMap { $0 }
        guard found.count == lines.count, let weakest = found.min(by: { $0.share < $1.share }) else { return Outline() }
        let isOneColor = found.allSatisfy { self.isClose($0.color, found[0].color, tolerance: 90) }
        let isThin = zip(found.indices, found).allSatisfy { index, line in
            let depth = line.inset + self.interiorDistance
            let interior = self.sides(of: tile.insetBy(dx: depth, dy: depth), in: image, scale: scale)[index]
            return self.share(of: line.color, in: interior) < 0.5
        }
        return Outline(
            share: weakest.share,
            inset: weakest.inset,
            isFramed: weakest.share >= self.minimumShare && isOneColor && isThin
        )
    }

    private static func sides(of ring: CGRect, in image: MeetingZoomWindowImage, scale: Double) -> [[[Int]?]] {
        let steps = (0..<self.samplesPerSide).map { 0.12 + 0.76 * Double($0) / Double(self.samplesPerSide - 1) }
        let left = Double(ring.minX)
        let top = Double(ring.minY)
        let width = Double(ring.width)
        let height = Double(ring.height)
        func color(_ x: Double, _ y: Double) -> [Int]? {
            image.color(x: Int((x * scale).rounded(.down)), y: Int((y * scale).rounded(.down)))
        }
        return [
            steps.map { color(left + width * $0, top) },
            steps.map { color(left + width * $0, top + height - 1 / scale) },
            steps.map { color(left, top + height * $0) },
            steps.map { color(left + width - 1 / scale, top + height * $0) },
        ]
    }

    private static func median(_ colors: [[Int]?]) -> [Int]? {
        let known = colors.compactMap { $0 }
        guard !known.isEmpty else { return nil }
        return (0..<3).map { channel in known.map { $0[channel] }.sorted()[known.count / 2] }
    }

    private static func isSpeakerGreen(_ color: [Int]) -> Bool {
        color[1] >= 120 && color[1] - color[0] >= 55 && color[1] - color[2] >= 30
    }

    private static func isClose(_ first: [Int], _ second: [Int], tolerance: Int = 48) -> Bool {
        zip(first, second).allSatisfy { abs($0 - $1) <= tolerance }
    }

    private static func share(of color: [Int], in side: [[Int]?]) -> Double {
        let matching = side.filter { sample in sample.map { self.isClose($0, color) } ?? false }
        return Double(matching.count) / Double(max(1, side.count))
    }
}

nonisolated extension MeetingZoomSpeakerFrame {
    // ScreenCaptureKit has no cancellation handle. Keep a single lease until
    // its callback returns, even when the consumer has stopped listening.
    private static let requests = MeetingMicrophoneMuteMonitor.NativeRequestLease()

    static func capture(windowID: UInt32, processID: Int32, frame: CGRect) async -> MeetingZoomWindowImage? {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(), let lease = self.requests.acquire() else { return nil }
        let pair = AsyncStream<MeetingZoomWindowImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let operation = Task.detached(priority: .utility) {
            defer {
                self.requests.release(lease)
                pair.continuation.finish()
            }
            guard !Task.isCancelled,
                  let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
                  let window = content.windows.first(where: { $0.windowID == windowID }),
                  window.owningApplication?.processID == processID, window.owningApplication?.bundleIdentifier == "us.zoom.xos",
                  window.isOnScreen, window.windowLayer == 0, window.frame == frame,
                  let size = self.imageSize(frame: frame), !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.showsCursor = false
            configuration.capturesAudio = false
            configuration.captureMicrophone = false
            configuration.ignoreShadowsSingleWindow = true
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration),
                  !Task.isCancelled, let pixels = MeetingZoomWindowImage(image) else { return }
            pair.continuation.yield(pixels)
        }
        defer { operation.cancel() }
        for await image in pair.stream { return image }
        return nil
    }

    static func imageSize(frame: CGRect) -> CGSize? {
        guard (120...16_384).contains(frame.width), (80...16_384).contains(frame.height) else { return nil }
        let scale = min(2, 2048 / max(frame.width, frame.height))
        return CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
    }
}
#endif
