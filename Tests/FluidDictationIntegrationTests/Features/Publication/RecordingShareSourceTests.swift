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

    func testProtectedCopyAndCloudDraftKeepDirectCalendarMetadataLocal() async throws {
        let folder = try RecordingShare.Files()
        let previous = PrivateProfileStorage.current
        defer { folder.remove(); PrivateProfileStorage.select(previous) }
        let profile = try accountProfile(folder)
        PrivateProfileStorage.select(profile)
        var session = PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.session("Meeting", state: .completed, mode: .onlineCall)
        )
        session.profileOwnership = .init(profile: profile)
        session.piiRedactionEnabled = true
        session.transcriptIsComplete = true
        session.defaultTitleBase = "Meeting"
        let event = MeetingCalendarEvent(
            id: "opaque-event-71",
            calendarID: "direct.opaque-source-71",
            title: "Private invite 71",
            start: session.startedAt,
            end: try XCTUnwrap(session.endedAt),
            callLinks: [.init(service: .googleMeet, room: "abc-defg-hij")],
            attendees: []
        )
        session.linkCalendarEvent(event, source: .automatic)
        let source = RecordingShareSource(session: session, directory: folder.directory)
        let copy = try await source.prepare(.init(transcript: true), profile: profile)
        let bytes = try XCTUnwrap(copy.transcript)
        XCTAssertEqual(bytes, try PichiProtectedPublicationSource.prepare(for: session).transcriptBytes)
        let sent = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        for value in [event.title, event.calendarID, event.id, "abc-defg-hij"] { XCTAssertFalse(sent.contains(value)) }
        XCTAssertTrue(sent.contains("Hello there."))
        XCTAssertEqual(session.displayTitle, event.title)
        XCTAssertEqual(session.calendarLink?.event, event)
        session.title = "Approved heading"
        let renamed = try PichiProtectedPublicationSource.prepare(for: session)
        let renamedText = try XCTUnwrap(String(data: renamed.transcriptBytes, encoding: .utf8))
        XCTAssertTrue(renamedText.contains("Approved heading"))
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

extension RecordingShareSourceTests {
    private actor Redactor: TranscriptTextRedacting {
        var fail = false
        var cancelled = false
        var calls = 0
        var releases = 0
        func failInference() { fail = true }
        func cancelInference() { cancelled = true }
        func release() { releases += 1 }
        func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
            calls += 1
            if cancelled { throw CancellationError() }
            if fail { throw RecordingShare.Failure.invalid }
            let input = text as NSString
            let range = input.range(of: "SyntheticPrivate")
            guard range.location != NSNotFound else { return .init(text: text, spans: []) }
            return .init(
                text: input.replacingCharacters(in: range, with: "[PERSON]"),
                spans: [.init(range: range, replacement: "[PERSON]")]
            )
        }
    }

    /// The capture stored speech without PII processing while recording a window.
    /// Only the in-memory manual copy may be marked as redacted.
    func testOrdinaryWindowMeetingPreviewsAndStagesProtectedCopyWithMixedAudioAndVideo() async throws {
        try await verifyCombinedPreview(status: "completed")
    }

    func testPreviewShowsWhenVideoStoppedOnPauseWithoutDroppingTheAudioMix() async throws {
        try await verifyCombinedPreview(status: "paused")
    }

    func testVideoThatWasCutOffIsNeitherOfferedNorSent() async throws {
        let folder = try RecordingShare.Files()
        let previous = PrivateProfileStorage.current
        defer { folder.remove(); PrivateProfileStorage.select(previous) }
        let profile = try accountProfile(folder)
        PrivateProfileStorage.select(profile)
        let session = try ordinaryMeeting(profile, in: folder)
        try await RecordingShareTests.writeSyntheticMovie(to: MeetingWindowMovie.url(in: folder.directory))
        let source = RecordingShareSource(session: session, directory: folder.directory)
        try MeetingWindowMovie(startSeconds: 0.1, endSeconds: 1, status: .completed).save(in: folder.directory)
        let offered = await source.options()
        XCTAssertEqual(offered, .init(transcript: true, audio: true, video: true))

        let cutOff: [MeetingWindowMovie.Status] = [
            .permission, .storage, .profile, .codec, .interrupted, .unavailable, .limitReached, .storageUnavailable, .restricted
        ]
        let movies = cutOff.map { MeetingWindowMovie(startSeconds: 0.1, endSeconds: 1, status: $0) }
            + [MeetingWindowMovie(startSeconds: 0.1, endSeconds: nil, status: .recording)]
        for movie in movies {
            try movie.save(in: folder.directory)
            XCTAssertEqual(MeetingWindowMovie.read(in: folder.directory), movie)
            let choices = await source.options()
            XCTAssertEqual(choices, .init(transcript: true, audio: true), movie.status.rawValue)
            do {
                let sent = try await source.prepare(.init(audio: true, video: true), profile: profile)
                sent.files?.remove()
                XCTFail("Prepared a video that was cut off: \(movie.status.rawValue)")
            } catch { XCTAssertEqual(error as? RecordingShare.Failure, .changed, movie.status.rawValue) }
        }
    }

    private func verifyCombinedPreview(status: String) async throws {
        let folder = try RecordingShare.Files()
        let previous = PrivateProfileStorage.current
        defer { folder.remove(); PrivateProfileStorage.select(previous) }
        let profile = try accountProfile(folder)
        PrivateProfileStorage.select(profile)
        let session = try ordinaryMeeting(profile, in: folder)
        let movie = folder.directory.appendingPathComponent("tracks/window.mov")
        try await RecordingShareTests.writeSyntheticMovie(to: movie)
        let index = folder.directory.appendingPathComponent("tracks/window.json")
        try JSONSerialization.data(withJSONObject: ["version": 1, "status": status, "startSeconds": 0.1, "endSeconds": 1]).write(to: index)
        let source = RecordingShareSource(session: session, directory: folder.directory)
        let all = RecordingShare.Content(transcript: true, audio: true, video: true)
        let choices = await source.options()
        XCTAssertEqual(choices, all)
        let base = Redactor()
        let rules = try TranscriptSensitiveDictionarySnapshot(entries: [.init(phrase: "SyntheticPolicy", matchMode: .exact)])
        let protection = RecordingShareProtection(
            redactor: TranscriptDictionaryRedactor(wrapped: base, dictionary: rules),
            loadInstalled: { true },
            release: { await base.release() }
        )
        let prepared = try await source.prepare(all, profile: profile, protection: protection)
        XCTAssertEqual(prepared.earlyVideoEnd, status == "paused" ? 1 : nil)
        defer { prepared.files?.remove() }
        let releases = await base.releases
        XCTAssertEqual(releases, 1)
        XCTAssertNotNil(prepared.sourceFingerprint)
        try await source.verifyText(of: prepared)
        var changed = session
        changed.transcriptSegments[0].text = "Different words"
        do {
            try await RecordingShareSource(session: changed, directory: folder.directory).verifyText(of: prepared)
            XCTFail("Changed input passed the preview check")
        } catch { XCTAssertEqual(error as? RecordingShare.Failure, .changed) }
        let scope = RecordingShare.Scope(origin: URL(string: "https://example.invalid")!, owner: 9, workspace: 6, sessionID: session.id)
        let preview = try await RecordingShare.Preview.make(scope: scope, selection: all, export: prepared)
        let copy = try XCTUnwrap(preview.text)
        XCTAssertTrue(copy.contains("[PERSON]"))
        XCTAssertTrue(copy.contains(TranscriptSensitiveDictionarySnapshot.replacement))
        XCTAssertTrue(copy.contains("ordinary"))
        let media = try XCTUnwrap(prepared.mediaURL)
        XCTAssertNotEqual(media, movie)
        XCTAssertEqual(media.pathExtension, "mp4")
        guard case let .save(_, .multipartFile(body, bytes)) = preview.request else { return XCTFail("Missing combined file") }
        let payload = try Data(contentsOf: body)
        XCTAssertEqual(payload.count, bytes)
        for forbidden in ["SyntheticPrivate", "SyntheticPolicy", "HiddenOriginal", "HiddenHeard", "window.mov", "chunk_0.caf"] {
            XCTAssertFalse(copy.contains(forbidden))
            XCTAssertNil(payload.range(of: Data(forbidden.utf8)))
        }
        XCTAssertEqual(source.session.piiRedactionEnabled, false)
        XCTAssertEqual(source.session.transcriptSegments[0].originalText, "HiddenOriginal")
        XCTAssertEqual(source.session.transcriptSegments[0].heardText, "HiddenHeard")
        XCTAssertFalse(MeetingTranscriptExporter.canExportProtectedTranscript(source.session))
        XCTAssertThrowsError(try PichiProtectedPublicationSource.prepare(for: source.session))
    }

    func testMissingLocalModelDoesNotStartADownload() async throws {
        let folder = try RecordingShare.Files()
        defer { folder.remove() }
        let store = PichiTranscriptPrivacyModelStore(directory: folder.directory) { _, _, _ in
            XCTFail("Installed-only preview attempted a download")
            throw RecordingShare.Failure.privacy
        }
        let service = PichiTranscriptPrivacyService(modelStore: store)
        let ready = try await RecordingShareProtection.installedOnly(service)
        XCTAssertFalse(ready)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.directory.path), [])
    }

    func testManualProtectionFailsClosedWhileAudioRemainsIndependent() async throws {
        let folder = try RecordingShare.Files()
        let previous = PrivateProfileStorage.current
        defer { folder.remove(); PrivateProfileStorage.select(previous) }
        let profile = try accountProfile(folder)
        PrivateProfileStorage.select(profile)
        let session = try ordinaryMeeting(profile, in: folder)
        let source = RecordingShareSource(session: session, directory: folder.directory)
        let base = Redactor()
        let missing = RecordingShareProtection(redactor: base, loadInstalled: { false }, release: { await base.release() })
        do {
            _ = try await source.prepare(.init(transcript: true), profile: profile, protection: missing)
            XCTFail("Missing model admitted raw text")
        } catch { XCTAssertEqual(error as? RecordingShare.Failure, .needsModel) }
        let calls = await base.calls
        XCTAssertEqual(calls, 0)
        await base.failInference()
        let broken = RecordingShareProtection(redactor: base, loadInstalled: { true }, release: { await base.release() })
        do {
            _ = try await source.prepare(.init(transcript: true, audio: true), profile: profile, protection: broken)
            XCTFail("Failure leaked raw speech")
        } catch { XCTAssertEqual(error as? RecordingShare.Failure, .privacy) }
        await base.cancelInference()
        do {
            _ = try await source.prepare(.init(transcript: true), profile: profile, protection: broken)
            XCTFail("Cancelled redactor admitted raw speech")
        } catch { XCTAssertTrue(error is CancellationError) }
        let releases = await base.releases
        XCTAssertEqual(releases, 3)
        let audio = try await source.prepare(.init(audio: true), profile: profile, protection: broken)
        defer { audio.files?.remove() }
        XCTAssertNil(audio.transcript)
        XCTAssertNil(audio.sourceFingerprint)
        XCTAssertEqual(audio.mediaURL?.pathExtension, "m4a")
    }

    private func accountProfile(_ folder: RecordingShare.Files) throws -> PrivateProfileSnapshot {
        let identity = AccountIdentity.legacy(origin: URL(string: "https://example.invalid")!, internalUserID: "9")
        let context = AccountContext(identity: identity, organizationID: "4", workspaceID: "6", generation: UUID())
        return try PrivateProfileStorage.proposed(context: context, generation: context.generation, legacyRootDirectory: folder.directory)
    }

    private func ordinaryMeeting(_ profile: PrivateProfileSnapshot, in folder: RecordingShare.Files) throws -> MeetingSession {
        var session = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.session("Window", state: .completed, mode: .onlineCall),
            texts: ["SyntheticPrivate ordinary SyntheticPolicy"]
        ))
        session.profileOwnership = .init(profile: profile)
        session.piiRedactionEnabled = false
        session.audioStorageMode = .retainedFiles
        session.transcriptSegments[0].originalText = "HiddenOriginal"
        session.transcriptSegments[0].heardText = "HiddenHeard"
        let path = folder.directory.appendingPathComponent(session.audioTracks[0].chunks[0].relativeFilePath)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let buffer = try PichiMeetingUIFixtures.quietBuffer(seconds: 1)
        try AVAudioFile(forWriting: path, settings: buffer.format.settings).write(from: buffer)
        return session
    }
}
