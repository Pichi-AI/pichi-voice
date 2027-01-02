import Foundation

/// Takes the sound of one voice out of a recording's file as it was compressed. Nothing is encoded a second
/// time, so an hour takes a moment and not a sample is lost at the beginning. The recorder's marks stay out.
nonisolated enum MeetingRecordingCopy {
    private typealias Container = MeetingRecordingContainer
    /// A shift nobody hears. With more the sound has to be moved, and that takes the encoder.
    private static let tolerance = 0.02

    /// - Returns: false if the sound has to be mixed or moved. Nothing is written then.
    static func write(_ session: MeetingSession, from directory: URL, origin: Double, to url: URL) throws -> Bool {
        let tracks = MeetingAudioExporter.audibleTracks(of: session)
        guard let chunks = tracks.first?.chunks.sorted(by: { $0.presentationStart < $1.presentationStart }), tracks.count == 1,
              let path = chunks.first?.storedSound.path, let first = chunks.first?.storedSound.place,
              chunks.allSatisfy({ $0.finalizationState == .finalized && $0.byteCount > 0 && $0.storedSound.path == path })
        else { return false }
        let source = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: path)
        // The open file is the private snapshot: it stays whole if the recording is deleted meanwhile.
        let (file, contents) = try MeetingRecordingLibrary.open(source)
        defer { close(file) }
        guard var track = contents.tracks.first(where: { $0.number == first.track }), let runs = contents.runs[track.number],
              first.frames.lowerBound >= -track.leadIn,
              let end = self.end(of: chunks, in: track, from: first.frames.lowerBound, origin: origin),
              contents.lastFrame(of: track.number) >= end else { return false }
        // Sound that the recording no longer knows must not come back with the copy.
        let known = Set(chunks.map(\.id))
        let parts = contents.marks.compactMap { MeetingRecordingPart.decode($0.json) }.filter { $0.track == first.track }
        guard parts.allSatisfy({ part in part.intent.map { known.contains($0.chunkID) } ?? false }) else { return false }

        // The decoder needs the packets before the first sound.
        let begin = first.frames.lowerBound, size = Container.framesPerPacket
        let packets = max(0, (track.leadIn + begin) / size - 2)..<(track.leadIn + end + size - 1) / size
        let taken = runs.compactMap { self.part(of: $0, in: packets) }
        guard taken.reduce(0, { $0 + $1.sizes.count }) == packets.count else { return false }
        track.number = 1
        track.leadIn -= packets.lowerBound * size
        func index(from place: Int64) -> Data {
            var place = place
            let placed = taken.map { run -> Container.Run in
                defer { place += self.length(run) }
                return .init(offset: place, firstPacket: run.firstPacket - packets.lowerBound, sizes: run.sizes)
            }
            return Container.index(tracks: [(track, placed, end)], start: Double(begin) / track.sampleRate)
        }
        let bytes = taken.reduce(Int64(0)) { $0 + self.length($1) }
        let head = Container.head(tracks: [track]).prefix(Int(Container.reservedOffset))
        // The index goes first, so that a player can begin before it has the whole file.
        let sound = Int64(head.count + index(from: 0).count) + 8
        guard sound + bytes < Int64(UInt32.max) else { return false }
        var header = Container.Bytes()
        header.data.append(head); header.data.append(index(from: sound))
        header.u32(UInt32(bytes + 8)); header.text("mdat")
        try header.data.write(to: url, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.seekToEnd()
        var waiting = Data()
        for run in taken {
            guard let data = MeetingRecordingContents.bytes(file, run.offset, Int(self.length(run))) else { throw CocoaError(.fileReadCorruptFile) }
            waiting.append(data)
            if waiting.count > 1 << 20 {
                try Task.checkCancellation()
                try output.write(contentsOf: waiting)
                waiting.removeAll(keepingCapacity: true)
            }
        }
        try output.write(contentsOf: waiting)
        return true
    }

    /// The last frame, if every chunk lies in the file where it lies on the recording's clock.
    private static func end(of chunks: [MeetingAudioChunk], in track: MeetingRecordingContainer.Track, from first: Int64, origin: Double) -> Int64? {
        var end = first
        for chunk in chunks {
            guard let place = chunk.storedSound.place, place.track == track.number, place.frames.lowerBound >= end else { return nil }
            let start = Double(place.frames.lowerBound)
            var moments = [(start, chunk.presentationStart.seconds), (Double(place.frames.upperBound), chunk.presentationEnd.seconds)]
            for span in chunk.clockMapping?.spans ?? [] {
                moments.append((start + Double(span.frameStart), span.hostStart.seconds))
                moments.append((start + Double(span.frameEnd), span.hostEnd.seconds))
            }
            guard moments.allSatisfy({ abs($0.1 - origin - ($0.0 - Double(first)) / track.sampleRate) < self.tolerance }) else { return nil }
            end = place.frames.upperBound
        }
        return end
    }

    private static func length(_ run: MeetingRecordingContainer.Run) -> Int64 { run.sizes.reduce(0) { $0 + Int64($1) } }

    private static func part(of run: MeetingRecordingContainer.Run, in packets: Range<Int64>) -> MeetingRecordingContainer.Run? {
        let wanted = packets.clamped(to: run.firstPacket..<run.firstPacket + Int64(run.sizes.count))
        guard !wanted.isEmpty else { return nil }
        let before = Int(wanted.lowerBound - run.firstPacket)
        return .init(offset: run.offset + run.sizes.prefix(before).reduce(0) { $0 + Int64($1) }, firstPacket: wanted.lowerBound,
                     sizes: Array(run.sizes[before..<before + wanted.count]))
    }
}
