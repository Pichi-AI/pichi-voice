@preconcurrency import AVFoundation
@testable import FluidVoice_Debug
import XCTest

/// Exercises the actual exporter and the storage policy, without the microphone,
/// a browser, a real account or a model.
@MainActor final class RecordingShareSourceTests: XCTestCase {
    func testOnlyCompletedAndVisibleStoredSourcesOfferAnExport() async throws {
        let folder = try RecordingShare.Files()
        defer { folder.remove() }
        var session = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Test", state: .completed))
        )
        session.piiRedactionEnabled = true
        session.audioStorageMode = .retainedFiles
        func check(_ expected: RecordingShare.Content, line: UInt = #line) async {
            let actual = await RecordingShareSource(session: session, directory: folder.directory).options()
            XCTAssertEqual(actual, expected, line: line)
        }
        await check(.init(transcript: true, audio: true))
        session.audioStorageMode = .memoryOnly
        await check(.init(transcript: true))
        session.audioStorageMode = .retainedFiles
        session.retention.audioDeletedAt = Date()
        await check(.init(transcript: true))
        session.transcriptSegments[0].originalText = "Synthetic original"
        await check(.init())
        session.transcriptSegments[0].originalText = nil
        session.transcriptSegments[0].heardText = "Synthetic original"
        await check(.init())
        session.transcriptSegments[0].heardText = nil
        session.requiresEncryptedPersistence = true
        await check(.init())
        session.requiresEncryptedPersistence = false
        session.state = .recording
        await check(.init())
        session.state = .completed
        session.endedAt = nil
        await check(.init())
    }

    func testAudioUsesFreshMixAndProtectedTextUsesOnlyThePortableExport() async throws {
        let folder = try RecordingShare.Files()
        let previous = PrivateProfileStorage.current
        defer { folder.remove(); PrivateProfileStorage.select(previous) }
        let identity = AccountIdentity.legacy(origin: URL(string: "https://example.invalid")!, internalUserID: "9")
        let context = AccountContext(identity: identity, organizationID: "4", workspaceID: "6", generation: UUID())
        let profile = try PrivateProfileStorage.proposed(context: context, generation: context.generation, legacyRootDirectory: folder.directory)
        PrivateProfileStorage.select(profile)
        var session = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Test", state: .completed))
        )
        session.profileOwnership = .init(profile: profile)
        session.piiRedactionEnabled = true
        session.audioStorageMode = .retainedFiles
        let source = RecordingShareSource(session: session, directory: folder.directory)
        let path = folder.directory.appendingPathComponent(session.audioTracks[0].chunks[0].relativeFilePath)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let buffer = try PichiMeetingUIFixtures.quietBuffer(seconds: 1)
        try AVAudioFile(forWriting: path, settings: buffer.format.settings).write(from: buffer)
        let profileText = try await source.prepare(.init(transcript: true), profile: profile)
        XCTAssertEqual(profileText.transcript, try MeetingTranscriptExporter.protectedTranscriptJSON(for: session))
        XCTAssertNil(profileText.files)
        let audio = try await source.prepare(.init(audio: true), profile: profile)
        defer { audio.files?.remove() }
        XCTAssertNil(audio.transcript)
        let url = try XCTUnwrap(audio.mediaURL)
        XCTAssertNotEqual(url, path)
        XCTAssertEqual(url.pathExtension, "m4a")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), [url.lastPathComponent])
        let tracks = try await AVURLAsset(url: url).load(.tracks)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks.first?.mediaType, .audio)
        PrivateProfileStorage.conceal(generation: UUID())
        do {
            _ = try await source.prepare(.init(transcript: true), profile: profile)
            XCTFail("Concealed profile exported a transcript")
        } catch { XCTAssertEqual(error as? RecordingShare.Failure, .access) }
    }
}
