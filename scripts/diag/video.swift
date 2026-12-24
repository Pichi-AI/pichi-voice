// Run on the Mac during a call:
//   swiftc -O scripts/diag/video.swift -o /tmp/pichi-video && /tmp/pichi-video
// Records the picture of one window (no sound) at two qualities. Files stay in ~/Movies/pichi-video-probe.
// Options: --app <bundle id>  --window <id>  --seconds <n>  --fps <n>  --list  --titles
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func fail(_ message: String) -> Never {
    print("ERROR \(message)")
    exit(1)
}

func describe(_ error: Error) -> String {
    let error = error as NSError
    return "\(error.domain) \(error.code)"
}

/// One output file. Every call happens on the recorder's queue.
final class Track {
    let name: String, url: URL, width: Int, height: Int
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var written = 0, skipped = 0

    init(name: String, folder: URL, width: Int, height: Int, kbps: Int, fps: Int) throws {
        self.name = name
        self.width = width
        self.height = height
        self.url = folder.appendingPathComponent("\(name).mov")
        self.writer = try AVAssetWriter(outputURL: self.url, fileType: .mov)
        // An interrupted file stays playable up to its last fragment.
        self.writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: kbps * 1000,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 10,
            AVVideoAllowFrameReorderingKey: false,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
        ]
        self.input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        self.input.expectsMediaDataInRealTime = true
        self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: self.input, sourcePixelBufferAttributes: nil)
        guard self.writer.canAdd(self.input) else { throw CocoaError(.fileWriteUnknown) }
        self.writer.add(self.input)
    }

    func start(at time: CMTime) {
        guard self.writer.startWriting() else {
            fail("\(self.name) did not start: \(self.writer.error.map(describe) ?? "unknown")")
        }
        self.writer.startSession(atSourceTime: time)
    }

    func append(_ pixels: CVPixelBuffer, at time: CMTime) {
        guard self.writer.status == .writing, self.input.isReadyForMoreMediaData,
              self.adaptor.append(pixels, withPresentationTime: time)
        else {
            self.skipped += 1
            return
        }
        self.written += 1
    }

    func finish(at time: CMTime, completion: @escaping () -> Void) {
        guard self.writer.status == .writing else {
            completion()
            return
        }
        self.writer.endSession(atSourceTime: time)
        self.input.markAsFinished()
        self.writer.finishWriting(completionHandler: completion)
    }

    func report(seconds: Double) -> String {
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: self.url.path))?[.size] as? NSNumber)?.doubleValue ?? 0
        let perHour = seconds > 0 ? bytes / seconds * 3600 / 1_000_000 : 0
        let state = self.writer.status == .completed ? "ok" : "FAILED \(self.writer.error.map(describe) ?? "")"
        return String(format: "%@ %dx%d: %.1f MB, %.0f MB/hour, frames=%d skipped=%d %@",
                      self.name, self.width, self.height, bytes / 1_000_000, perHour, self.written, self.skipped, state)
    }
}

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "video-probe")
    private let tracks: [Track]
    private let log: FileHandle
    private var stream: SCStream?
    private var lastPixels: CVPixelBuffer?
    private var firstTime: CMTime?, lastTime = CMTime.zero, lastNewFrame = CMTime.zero
    private var newFrames = 0, repeatedFrames = 0, longestPause = 0.0
    private var paused = false, black = false, finished = false
    private var windowID: CGWindowID
    private var lastWindows = ""
    private let began = CMClockGetTime(CMClockGetHostTimeClock())

    init(tracks: [Track], log: FileHandle, windowID: CGWindowID) {
        self.tracks = tracks
        self.log = log
        self.windowID = windowID
    }

    func say(_ message: String) {
        let elapsed = (CMClockGetTime(CMClockGetHostTimeClock()) - self.began).seconds
        let line = String(format: "%7.1f  ", elapsed) + message
        print(line)
        self.log.write(Data((line + "\n").utf8))
    }

    func start(window: SCWindow, configuration: SCStreamConfiguration) async throws {
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                              configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
        self.queue.sync { self.stream = stream }
        try await stream.startCapture()
    }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !self.finished,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sample)
        else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        if self.firstTime == nil {
            self.firstTime = time
            self.tracks.forEach { $0.start(at: time) }
            self.say("first frame")
        } else {
            let pause = (time - self.lastNewFrame).seconds
            self.longestPause = max(self.longestPause, pause)
            if self.paused { self.say(String(format: "new frames again after %.1f s", pause)) }
        }
        self.paused = false
        self.lastNewFrame = time
        self.newFrames += 1
        self.lastPixels = pixels
        self.write(pixels, at: time)
        self.checkBlack(pixels)
    }

    func stream(_: SCStream, didStopWithError error: Error) {
        self.queue.async { self.say("capture stopped by the system: \(describe(error))") }
    }

    /// A still window sends no frames, so the last picture is repeated to keep the real duration.
    func tick() {
        guard !self.finished, self.firstTime != nil, let pixels = self.lastPixels else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if !self.paused, (now - self.lastNewFrame).seconds > 5 {
            self.paused = true
            self.say("no new frames for 5 s")
        }
        guard (now - self.lastTime).seconds >= 1 else { return }
        self.repeatedFrames += 1
        self.write(pixels, at: now)
    }

    private func write(_ pixels: CVPixelBuffer, at time: CMTime) {
        let earliest = self.lastTime + CMTime(value: 1, timescale: 1000)
        let time = self.lastTime == .zero ? time : CMTimeMaximum(time, earliest)
        self.lastTime = time
        self.tracks.forEach { $0.append(pixels, at: time) }
    }

    private func checkBlack(_ pixels: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0), height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        var brightest: UInt8 = 0
        for y in Swift.stride(from: 0, to: height, by: 16) {
            for x in Swift.stride(from: 0, to: width, by: 16) { brightest = max(brightest, bytes[y * stride + x]) }
        }
        let isBlack = brightest < 24
        if isBlack != self.black {
            self.black = isBlack
            self.say(isBlack ? "BLACK picture" : "picture is back")
        }
    }

    /// Logs the app's windows when they change and moves to another one if ours is gone.
    func follow(bundleID: String) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            self.queue.async { self.say("window list is unavailable") }
            return
        }
        let windows = callWindows(content, bundleID: bundleID)
        let summary = windows.map {
            "\($0.windowID):\(Int($0.frame.width))x\(Int($0.frame.height))\($0.isOnScreen ? "" : "(hidden)")"
        }.joined(separator: " ")
        let (current, stream) = self.queue.sync { () -> (CGWindowID, SCStream?) in
            if summary != self.lastWindows {
                self.lastWindows = summary
                self.say("recording \(self.windowID), windows: \(summary.isEmpty ? "none" : summary)")
            }
            return (self.windowID, self.finished ? nil : self.stream)
        }
        guard let stream, !windows.contains(where: { $0.windowID == current }),
              let next = windows.first(where: { $0.isOnScreen }) else { return }
        do {
            try await stream.updateContentFilter(SCContentFilter(desktopIndependentWindow: next))
            self.queue.sync {
                self.windowID = next.windowID
                self.say("window \(current) is gone, moved to \(next.windowID)")
            }
        } catch {
            self.queue.sync { self.say("could not move to \(next.windowID): \(describe(error))") }
        }
    }

    func finish() async {
        guard let stream = self.queue.sync(execute: { () -> SCStream? in
            guard !self.finished else { return nil }
            self.finished = true
            return self.stream
        }) else { return }
        try? await stream.stopCapture()
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        guard let first = self.queue.sync(execute: { self.firstTime }) else {
            self.queue.sync { self.say("RESULT no frames at all") }
            return
        }
        for track in self.tracks {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                self.queue.async { track.finish(at: end) { done.resume() } }
            }
        }
        let seconds = (end - first).seconds
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        self.queue.sync {
            self.say(String(format: "RESULT %.0f s, new frames=%d repeated=%d longest pause=%.1f s, own CPU=%.1f%%",
                            seconds, self.newFrames, self.repeatedFrames, self.longestPause, cpu / max(seconds, 1) * 100))
            self.tracks.forEach { self.say("RESULT " + $0.report(seconds: seconds)) }
        }
    }
}

/// Large enough to be the call itself, biggest first.
func callWindows(_ content: SCShareableContent, bundleID: String) -> [SCWindow] {
    content.windows
        .filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0
                && $0.frame.width >= 300 && $0.frame.height >= 200
        }
        .sorted { ($0.isOnScreen ? 1 : 0, $0.frame.width * $0.frame.height) > ($1.isOnScreen ? 1 : 0, $1.frame.width * $1.frame.height) }
}

func size(of window: SCWindow, height limit: Int) -> (width: Int, height: Int) {
    let scale = CGFloat(SCContentFilter(desktopIndependentWindow: window).pointPixelScale)
    let height = min(CGFloat(limit), window.frame.height * scale)
    let width = height * window.frame.width / window.frame.height
    return (max(2, Int(width / 2) * 2), max(2, Int(height / 2) * 2))
}

func run() async throws {
    let bundleID = option("--app") ?? "us.zoom.xos"
    let fps = max(1, option("--fps").flatMap { Int($0) } ?? 5)
    let seconds = max(5, option("--seconds").flatMap { Double($0) } ?? 60)
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
        fail("allow Screen Recording for the terminal in System Settings, then restart the terminal")
    }
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let windows = callWindows(content, bundleID: bundleID)
    if arguments.contains("--list") {
        for window in windows {
            let title = arguments.contains("--titles") ? " \(window.title ?? "")" : ""
            print("\(window.windowID) \(Int(window.frame.width))x\(Int(window.frame.height)) onScreen=\(window.isOnScreen)\(title)")
        }
        return
    }
    let requested = option("--window").flatMap { CGWindowID($0) }
    guard let window = requested.map({ id in windows.first { $0.windowID == id } }) ?? windows.first else {
        fail("no window of \(bundleID); open the call first or check --list")
    }

    let stamp = DateFormatter()
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Movies/pichi-video-probe/\(stamp.string(from: Date()))", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let logURL = folder.appendingPathComponent("log.txt")
    FileManager.default.createFile(atPath: logURL.path, contents: nil)

    let small = size(of: window, height: 720), large = size(of: window, height: 1080)
    let tracks = [
        try Track(name: "720p-170kbps", folder: folder, width: small.width, height: small.height, kbps: 170, fps: fps),
        try Track(name: "1080p-400kbps", folder: folder, width: large.width, height: large.height, kbps: 400, fps: fps),
    ]
    let recorder = Recorder(tracks: tracks, log: try FileHandle(forWritingTo: logURL), windowID: window.windowID)

    let configuration = SCStreamConfiguration()
    configuration.width = large.width
    configuration.height = large.height
    configuration.scalesToFit = true
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
    configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    configuration.queueDepth = 8
    configuration.showsCursor = false
    configuration.capturesAudio = false

    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    let stop = AsyncStream<Void> { continuation in
        interrupt.setEventHandler {
            continuation.yield()
            continuation.finish()
        }
        interrupt.resume()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.finish() }
    }
    let system = ProcessInfo.processInfo.operatingSystemVersionString
    recorder.queue.sync { recorder.say("macOS \(system), \(bundleID), \(fps) fps, up to \(Int(seconds)) s. Ctrl+C to stop") }
    try await recorder.start(window: window, configuration: configuration)

    let timer = DispatchSource.makeTimerSource(queue: recorder.queue)
    timer.schedule(deadline: .now() + 1, repeating: 0.25)
    timer.setEventHandler { recorder.tick() }
    timer.resume()
    let watcher = Task {
        while !Task.isCancelled {
            await recorder.follow(bundleID: bundleID)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
    for await _ in stop { break }
    watcher.cancel()
    await watcher.value
    await recorder.finish()
    timer.cancel()
    interrupt.cancel()
    print("Files: \(folder.path)")
}

_ = NSApplication.shared
Task {
    do {
        try await run()
        exit(0)
    } catch {
        fail(describe(error))
    }
}
RunLoop.main.run()
