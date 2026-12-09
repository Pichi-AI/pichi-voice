import AudioToolbox
import Darwin
import Foundation

nonisolated extension MeetingAudioFilePCMChunkSink {
    static func readRecoveryCapsules(in directory: URL, trackID: MeetingAudioTrackID?,
                                     kind: MeetingAudioTrackKind) throws -> [MeetingAudioRecoveryCapsule] {
        let folder = directory.appendingPathComponent("tracks/\(kind.rawValue)")
        try Self.rejectSymlink(directory); try Self.rejectSymlink(folder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard names.count <= 20_000 else { throw MeetingPCMSinkError.finalizationVerificationFailed("capture count limit") }
        var chunks: [MeetingAudioRecoveryCapsule] = []
        for name in names where name.hasSuffix(".caf") {
            let url = folder.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            var optionalFile: AudioFileID?
            guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &optionalFile) == noErr, let file = optionalFile else { continue }
            defer { AudioFileClose(file) }
            var size: UInt32 = 0
            guard AudioFileGetUserDataSize(file, Self.recoveryUserData, 0, &size) == noErr,
                  size > 0, size <= 2 * 1024 * 1024 else { continue }
            var data = Data(count: Int(size))
            let status = data.withUnsafeMutableBytes { bytes -> OSStatus in
                guard let base = bytes.baseAddress else { return kAudioFileUnspecifiedError }
                return AudioFileGetUserData(file, Self.recoveryUserData, 0, &size, base)
            }
            guard status == noErr, let capsule = try? JSONDecoder().decode(MeetingAudioRecoveryCapsule.self, from: data),
                  (trackID == nil || capsule.trackID == trackID), capsule.kind == kind,
                  capsule.sessionID == UUID(uuidString: directory.lastPathComponent),
                  capsule.chunk.relativeFilePath == "tracks/\(kind.rawValue)/\(String(format: "%06d", capsule.chunk.sequence)).caf",
                  let asset = capsule.chunk.captureAnalysisAsset,
                  asset.relativeFilePath == "tracks/\(kind.rawValue)/\(name)" || capsule.chunk.relativeFilePath == "tracks/\(kind.rawValue)/\(name)",
                  capsule.chunk.clockMapping.map({ (try? $0.validated(expectedFrameCount: asset.frameCount)) != nil }) ?? true
            else { continue }
            chunks.append(capsule)
        }
        return chunks
    }
}
