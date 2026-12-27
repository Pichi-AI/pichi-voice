#if os(macOS)
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

nonisolated struct MeetingZoomWindowImage: Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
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
        guard window.width > 0, window.height > 0 else { return nil }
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
                guard let color = self.median(side), self.isVivid(color) else { continue }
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

    private static func isVivid(_ color: [Int]) -> Bool {
        guard let high = color.max(), let low = color.min() else { return false }
        return high >= 120 && high - low >= 70
    }

    private static func isClose(_ first: [Int], _ second: [Int], tolerance: Int = 48) -> Bool {
        zip(first, second).allSatisfy { abs($0 - $1) <= tolerance }
    }

    private static func share(of color: [Int], in side: [[Int]?]) -> Double {
        let matching = side.filter { sample in sample.map { self.isClose($0, color) } ?? false }
        return Double(matching.count) / Double(max(1, side.count))
    }
}

nonisolated protocol MeetingZoomWindowCapturing: Sendable {
    func capture(windowID: UInt32, frame: CGRect, completion: @escaping @Sendable (MeetingZoomWindowImage?) -> Void)
}

final nonisolated class MeetingZoomCaptureRequests: @unchecked Sendable {
    typealias Timer = @Sendable (_ delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> Void
    static let shared = MeetingZoomCaptureRequests()
    private static let timeout = 3.0

    private let after: Timer
    private let pause: MeetingCallReadingPause
    private let lock = NSLock()
    private var active: UUID?
    private var waiting: (id: UUID, completion: @Sendable (MeetingZoomWindowImage?) -> Void)?

    init(
        after: @escaping Timer = { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + $0, execute: $1) },
        pause: MeetingCallReadingPause = .shared
    ) {
        self.after = after
        self.pause = pause
    }

    /// The system calls cannot be cancelled: a request without an answer keeps its place, and its caller gets nil.
    func begin(_ completion: @escaping @Sendable (MeetingZoomWindowImage?) -> Void) -> UUID? {
        let id = UUID()
        let isAdmitted = self.lock.withLock { () -> Bool in
            guard self.active == nil else { return false }
            self.active = id
            self.waiting = (id, completion)
            return true
        }
        guard isAdmitted else {
            completion(nil)
            return nil
        }
        self.after(Self.timeout) { self.answer(id, with: nil) }
        return id
    }

    func isWaiting(_ id: UUID) -> Bool {
        self.pause.current != nil && self.lock.withLock { self.waiting?.id == id }
    }

    func finish(_ id: UUID, with image: MeetingZoomWindowImage?) {
        self.answer(id, with: image, releasesPlace: true)
    }

    private func answer(_ id: UUID, with image: MeetingZoomWindowImage?, releasesPlace: Bool = false) {
        let completion = self.lock.withLock { () -> (@Sendable (MeetingZoomWindowImage?) -> Void)? in
            if releasesPlace, self.active == id { self.active = nil }
            guard let waiting = self.waiting, waiting.id == id else { return nil }
            self.waiting = nil
            return waiting.completion
        }
        completion?(image)
    }
}

final nonisolated class MeetingZoomWindowCapturer: MeetingZoomWindowCapturing, @unchecked Sendable {
    private static let maximumWidth = 2048.0

    let requests: MeetingZoomCaptureRequests
    private let lock = NSLock()
    private var window: SCWindow?

    init(requests: MeetingZoomCaptureRequests = .shared) { self.requests = requests }

    func capture(windowID: UInt32, frame: CGRect, completion: @escaping @Sendable (MeetingZoomWindowImage?) -> Void) {
        guard CGPreflightScreenCaptureAccess() else { return completion(nil) }
        guard let id = self.requests.begin(completion) else { return }
        let known = self.lock.withLock { self.window }
        if let known, known.windowID == windowID,
           abs(known.frame.width - frame.width) <= 1, abs(known.frame.height - frame.height) <= 1 {
            self.takeImage(of: known, id: id)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { [requests] content, _ in
            guard requests.isWaiting(id), let window = content?.windows.first(where: { $0.windowID == windowID }) else {
                return requests.finish(id, with: nil)
            }
            self.lock.withLock { self.window = window }
            self.takeImage(of: window, id: id)
        }
    }

    private func takeImage(of window: SCWindow, id: UUID) {
        let size = window.frame.size
        guard size.width > 0, size.height > 0 else { return self.requests.finish(id, with: nil) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = min(Double(filter.pointPixelScale), Self.maximumWidth / Double(size.width))
        let configuration = SCStreamConfiguration()
        configuration.width = Int((Double(size.width) * scale).rounded())
        configuration.height = Int((Double(size.height) * scale).rounded())
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.captureMicrophone = false
        configuration.ignoreShadowsSingleWindow = true
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { [requests] image, _ in
            let isWaiting = requests.isWaiting(id)
            requests.finish(id, with: isWaiting ? image.flatMap { MeetingZoomWindowImage($0) } : nil)
        }
    }
}
#endif
