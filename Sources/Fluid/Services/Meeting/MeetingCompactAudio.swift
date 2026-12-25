// Pichi: how a recording takes over the small copies of its sound.
import Foundation

nonisolated extension MeetingAudioChunk {
    /// The same chunk with its sound in `copy`. It keeps the identity of the captured file, which
    /// saved results are bound to. Nil when the copy was not made from this capture.
    func replacingCapture(with copy: MeetingAudioAsset) -> Self? {
        guard self.captureAnalysisAsset?.presence == .ready else { return nil }
        var chunk = self
        chunk.captureAnalysisAsset?.presence = .evicted
        chunk.playbackArchiveAsset = copy
        return chunk.compactAudio == nil ? nil : chunk
    }
}

nonisolated extension MeetingAudioTrack {
    /// True when anything changed.
    mutating func replaceCaptures(with copies: [MeetingAudioChunkID: MeetingAudioAsset]) -> Bool {
        var changed = false
        for index in self.chunks.indices {
            guard let copy = copies[self.chunks[index].id], let chunk = self.chunks[index].replacingCapture(with: copy) else { continue }
            self.chunks[index] = chunk
            changed = true
        }
        return changed
    }
}

nonisolated extension MeetingSession {
    /// True when anything changed.
    mutating func keepCompactAudio(_ copies: [MeetingAudioChunkID: MeetingAudioAsset]) -> Bool {
        var changed = false
        for index in self.audioTracks.indices where self.audioTracks[index].replaceCaptures(with: copies) { changed = true }
        return changed
    }
}
