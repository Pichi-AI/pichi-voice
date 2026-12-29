@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import XCTest

/// Call videos as the recorder leaves them: `tracks/video.mp4` with its times in `tracks/video.json`.
/// Every picture has a brightness of its own, so a decoded one tells which it was.
@MainActor
enum MeetingVideoFixture {
    private typealias Container = MeetingRecordingContainer
    private static let timescale: Int32 = 90_000
    private static let width = 320, height = 192

    /// The brightness of the picture with this number, up to 6.
    static func brightness(_ picture: Int) -> Int { 40 + 30 * picture }

    /// `pictures`, `pausedAt` and `length` count from the first picture, which must be at 0. `hostSeconds` is when it was taken.
    /// A video that is not closed has the layout of an interrupted recording: fragments without an index, times without an end.
    static func write(
        in directory: URL,
        hostSeconds: Double,
        pictures: [Double] = [0, 1, 2, 3],
        pausedAt: Double? = nil,
        length: Double = 4,
        isClosed: Bool = true
    ) async throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks"), withIntermediateDirectories: true)
        let url = MeetingVideoPlaybackSource.callVideo(in: directory)
        try await self.encode(pictures, length: length, to: url)
        let fragments = self.fragments(of: pictures, pausedAt: pausedAt)
        if !isClosed { try await self.reopen(url, pictures, fragments, pausedAt: pausedAt, length: length) }

        let origin = self.ticks(hostSeconds)
        var events = fragments.map { (at: pictures[$0.lowerBound], json: #""frames":\#($0.count),"kind":"fragment""#) }
        if let pausedAt { events.append((pausedAt, #""kind":"gap","reason":"paused""#)) }
        events.sort { $0.at < $1.at }
        if isClosed { events.append((length, #""kind":"end""#)) }
        let lines = events.map { #"{"at":\#(origin + self.ticks($0.at)),\#($0.json)}"# }.joined(separator: ",\n")
        try self.writeTimeline(#"{"version":1,"timescale":\#(self.timescale),"origin":\#(origin),"events":["# + "\n\(lines)\n]}", in: directory)
    }

    static func writeTimeline(_ text: String, in directory: URL) throws {
        try Data(text.utf8).write(to: MeetingVideoPlaybackSource.callTimeline(in: directory))
    }

    /// What is shown at this second of a file or a composition. Compare with `brightness(_:)`, accuracy 10.
    static func brightness(of asset: AVAsset, at second: Double) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: second, preferredTimescale: self.timescale)).image
        // The picture's own color space leaves its values as they were decoded.
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: try XCTUnwrap(image.colorSpace),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(try XCTUnwrap(context.data).load(as: UInt8.self))
    }

    private static func ticks(_ seconds: Double) -> Int64 { Int64((seconds * Double(self.timescale)).rounded()) }

    /// The recorder closes a fragment after two seconds and at a pause.
    private static func fragments(of pictures: [Double], pausedAt: Double?) -> [Range<Int>] {
        pictures.indices.reduce(into: []) { fragments, index in
            guard let last = fragments.last else { return fragments.append(index..<(index + 1)) }
            let isAfterPause = pausedAt.map { pictures[index - 1] < $0 && $0 <= pictures[index] } ?? false
            if isAfterPause || pictures[index] - pictures[last.lowerBound] >= 2 {
                fragments.append(index..<(index + 1))
            } else {
                fragments[fragments.count - 1] = last.lowerBound..<(index + 1)
            }
        }
    }

    private static func encode(_ pictures: [Double], length: Double, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: self.width, AVVideoHeightKey: self.height,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 1, AVVideoAllowFrameReorderingKey: false] as [String: Any],
        ])
        input.mediaTimeScale = self.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (index, second) in pictures.enumerated() {
            while !input.isReadyForMoreMediaData, writer.status == .writing { await Task.yield() }
            let time = CMTime(value: self.ticks(second), timescale: self.timescale)
            guard adaptor.append(try self.picture(index), withPresentationTime: time) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        writer.endSession(atSourceTime: CMTime(value: self.ticks(length), timescale: self.timescale))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func picture(_ index: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, self.width, self.height, kCVPixelFormatType_32BGRA, attributes, &created), kCVReturnSuccess)
        let pixels = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)), Int32(self.brightness(index)), CVPixelBufferGetDataSize(pixels))
        return pixels
    }

    /// Puts the same compressed pictures into the fragments that the recorder writes before it closes the file.
    private static func reopen(_ url: URL, _ pictures: [Double], _ fragments: [Range<Int>], pausedAt: Double?, length: Double) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let atoms = CMFormatDescriptionGetExtension(
            try XCTUnwrap(formats.first),
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any]
        let configuration = try XCTUnwrap(atoms?["hvcC"] as? Data)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames: [Data] = []
        while let samples = output.copyNextSampleBuffer() {
            guard samples.numSamples > 0 else { continue }
            for sample in try samples.singleSampleBuffers() { frames.append(try XCTUnwrap(sample.dataBuffer).dataBytes()) }
        }
        guard frames.count == pictures.count else { throw CocoaError(.fileReadCorruptFile) }

        var file = self.head(configuration)
        for (number, fragment) in fragments.enumerated() {
            let next = number + 1 < fragments.count ? pictures[fragment.upperBound] : length
            let end = pausedAt.map { $0 > pictures[fragment.upperBound - 1] ? min($0, next) : next } ?? next
            let times = (Array(pictures[fragment]) + [end]).map { self.ticks($0) }
            self.add(Array(frames[fragment]), at: times, number: number + 1, to: &file)
        }
        try file.data.write(to: url, options: .atomic)
    }

    private static func head(_ configuration: Data) -> Container.Bytes {
        var out = Container.Bytes()
        out.box("ftyp") { $0.text("mp42"); $0.u32(1); $0.text("isom"); $0.text("iso6"); $0.text("mp42") }
        out.data.append(Container.openHeader())
        out.box("moov") { moov in
            moov.fullBox("mvhd", version: 1) {
                $0.zeros(16); $0.u32(UInt32(self.timescale)); $0.u64(0)
                $0.u32(0x10000); $0.u16(0x100); $0.zeros(10); $0.matrix(); $0.zeros(24); $0.u32(2)
            }
            moov.box("trak") { trak in
                trak.fullBox("tkhd", version: 1, flags: 3) {
                    $0.zeros(16); $0.u32(1); $0.u32(0); $0.u64(0); $0.zeros(16); $0.matrix()
                    $0.u32(UInt32(self.width) << 16); $0.u32(UInt32(self.height) << 16)
                }
                trak.box("mdia") { mdia in
                    mdia.fullBox("mdhd", version: 1) { $0.zeros(16); $0.u32(UInt32(self.timescale)); $0.u64(0); $0.u16(0x55C4); $0.u16(0) }
                    mdia.fullBox("hdlr") { $0.u32(0); $0.text("vide"); $0.zeros(12); $0.text("Video"); $0.u8(0) }
                    mdia.box("minf") { minf in
                        minf.fullBox("vmhd", flags: 1) { $0.zeros(8) }
                        minf.box("dinf") { $0.fullBox("dref") { $0.u32(1); $0.fullBox("url ", flags: 1) { _ in } } }
                        minf.box("stbl") { self.emptySamples(&$0, configuration) }
                    }
                }
            }
            moov.box("mvex") { $0.fullBox("trex") { $0.u32(1); $0.u32(1); $0.zeros(12) } }
        }
        return out
    }

    private static func emptySamples(_ out: inout Container.Bytes, _ configuration: Data) {
        out.fullBox("stsd") { entries in
            entries.u32(1)
            entries.box("hvc1") { entry in
                entry.zeros(6); entry.u16(1); entry.zeros(16)
                entry.u16(UInt16(self.width)); entry.u16(UInt16(self.height))
                entry.u32(0x48_0000); entry.u32(0x48_0000); entry.u32(0); entry.u16(1); entry.zeros(32); entry.u16(24); entry.u16(0xFFFF)
                entry.box("hvcC") { $0.data.append(configuration) }
            }
        }
        for table in ["stts", "stsc"] { out.fullBox(table) { $0.u32(0) } }
        out.fullBox("stsz") { $0.u32(0); $0.u32(0) }
        out.fullBox("stco") { $0.u32(0) }
    }

    /// `times` holds one more than `frames`, the end of the last one.
    private static func add(_ frames: [Data], at times: [Int64], number: Int, to out: inout Container.Bytes) {
        let start = out.data.count, dataOffset = 88 + 12 * frames.count + 8 + 4 * frames.count + 8
        out.box("moof") { moof in
            moof.fullBox("mfhd") { $0.u32(UInt32(number)) }
            moof.box("traf") { traf in
                traf.fullBox("tfhd", flags: 0x020000) { $0.u32(1) }
                traf.fullBox("tfdt", version: 1) { $0.u64(UInt64(times[0])) }
                traf.fullBox("trun", flags: 0x000701) { run in
                    run.u32(UInt32(frames.count))
                    run.u32(UInt32(dataOffset))
                    for (index, frame) in frames.enumerated() {
                        run.u32(UInt32(times[index + 1] - times[index]))
                        run.u32(UInt32(frame.count))
                        run.u32(0x0200_0000)
                    }
                }
            }
            moof.box("free") { free in
                for frame in frames { free.u32(Container.checksum(frame)) }
            }
        }
        XCTAssertEqual(out.data.count - start + 8, dataOffset)
        out.box("mdat") { media in
            for frame in frames { media.data.append(frame) }
        }
    }
}
