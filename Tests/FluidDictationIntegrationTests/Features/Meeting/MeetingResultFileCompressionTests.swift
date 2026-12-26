@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Recognition results are compressed by the file system and look the same to every reader.
@MainActor
final class MeetingResultFileCompressionTests: XCTestCase {
    private var root = FileManager.default.temporaryDirectory

    override func setUp() async throws {
        try await super.setUp()
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("ResultFiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.root)
        try await super.tearDown()
    }

    private func result(_ name: String = "result-\(UUID().uuidString).sidecar.json", bytes: Int = 4_000_000, in folder: URL? = nil) throws -> (url: URL, data: Data) {
        let url = (folder ?? self.root).appendingPathComponent(name)
        let line = Data(#"{"unit":"synthetic","start":1.25,"end":1.5}"#.utf8)
        var data = Data()
        while data.count < bytes { data.append(line) }
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        return (url, data)
    }

    private func allocated(_ url: URL) throws -> Int {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return Int(status.st_blocks) * 512
    }

    func testAResultTakesLessSpaceAndReadsTheSame() async throws {
        let file = try self.result()
        await MeetingResultFileCompression.compressResults(in: self.root)
        try XCTSkipUnless(MeetingResultFileCompression.isCompressed(file.url), "This volume has no file compression")
        XCTAssertEqual(try Data(contentsOf: file.url), file.data)
        XCTAssertLessThan(try self.allocated(file.url) * 5, file.data.count)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.intValue, file.data.count, "The recorded size stays true")
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.int16Value, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.root.path), [file.url.lastPathComponent])
        XCTAssertFalse(try MeetingResultFileCompression.compress(file.url), "Done once")
    }

    func testOtherAndSmallFilesAreNotTouched() async throws {
        let manifest = try self.result("session.json"), small = try self.result(bytes: 20_000)
        await MeetingResultFileCompression.compressResults(in: self.root)
        XCTAssertFalse(MeetingResultFileCompression.isCompressed(manifest.url))
        XCTAssertFalse(MeetingResultFileCompression.isCompressed(small.url))
    }

    /// What a stopped app left behind does not stay and is never taken for the result.
    func testTheRestOfAnInterruptedRunIsReplaced() async throws {
        let file = try self.result()
        try Data("half".utf8).write(to: self.root.appendingPathComponent(".\(file.url.lastPathComponent).compress-tmp"))
        await MeetingResultFileCompression.compressResults(in: self.root)
        XCTAssertEqual(try Data(contentsOf: file.url), file.data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.root.path), [file.url.lastPathComponent])
    }

    /// A deletion or the end of the app waits for this work, so a tool that hangs must not hold it.
    func testStoppingEndsTheToolAndLeavesTheFileAsItWas() async throws {
        let file = try self.result("stopped")
        let tool = self.root.appendingPathComponent("tool.sh")
        try Data("#!/bin/sh\necho half > \"$4\"\nexec sleep 60\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: tool.path)
        let working = self.root.appendingPathComponent(".\(file.url.lastPathComponent).compress-tmp")
        let work = Task.detached { try MeetingResultFileCompression.compress(file.url, tool: tool) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: working.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: working.path))
        let started = ContinuousClock.now
        work.cancel()
        do { _ = try await work.value; XCTFail("The work was stopped") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(started.duration(to: .now), .seconds(10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.path))
        XCTAssertEqual(try Data(contentsOf: file.url), file.data)
        XCTAssertFalse(MeetingResultFileCompression.isCompressed(file.url))
    }

    func testALinkIsLeftAlone() throws {
        let target = try self.result("elsewhere")
        let link = self.root.appendingPathComponent("result-link.sidecar.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target.url)
        XCTAssertFalse(try MeetingResultFileCompression.compress(link))
        XCTAssertFalse(MeetingResultFileCompression.isCompressed(target.url))
    }

    /// The results of finished meetings are looked at once, also where no sound is left, and only when it is allowed.
    func testFinishedMeetingsHaveTheirResultsCompressedAfterTheSound() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root)
        var sessions: [MeetingSession] = []
        for state in [MeetingSessionState.completed, .completed, .failed] { sessions.append(try await self.meeting(state, in: store)) }
        let seen = Seen()
        let compaction = MeetingAudioCompaction(store: store, isAllowed: { seen.isAllowed }, isFree: { _ in true }, saved: { _ in },
                                                retryDelay: .milliseconds(20), includesEarlier: true,
                                                compressResults: { directory in await MainActor.run { seen.folders.append(directory.lastPathComponent) } })
        compaction.consider(sessions)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(seen.folders, [])
        seen.isAllowed = true
        try await self.untilIdle(compaction)
        XCTAssertEqual(Set(seen.folders.map { $0.lowercased() }), Set(sessions.prefix(2).map { $0.id.uuidString.lowercased() }))
        compaction.consider(sessions)
        try await self.untilIdle(compaction)
        XCTAssertEqual(seen.folders.count, 2)
        await compaction.forget()
    }

    /// A maintenance list already has the encoding of every chunk, even without the transcript.
    func testStreamedSoundSkipsTheSecondReadButKeepsResultCompression() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root, keepsTranscripts: false)
        var session = try await self.meeting(.completed, in: store)
        session.retention.compactsAudio = true
        session.transcriptIsComplete = true
        let start = MeetingMediaTime(value: 0, timescale: 1), end = MeetingMediaTime(value: 1, timescale: 1)
        let hash = String(repeating: "a", count: 64), path = MeetingRecordingStreamSink.relativePath
        let sound = MeetingAudioAsset(
            role: .captureAnalysis,
            encoding: .aacLCRecordingV1,
            presence: .ready,
            relativeFilePath: path,
            byteCount: 100,
            sha256: hash,
            sampleRate: 48_000,
            channelCount: 1,
            frameCount: 48_000,
            recordingTrack: 2,
            startFrame: 0
        )
        session.audioTracks[0].chunks = [.init(
            id: UUID(),
            sequence: 0,
            relativeFilePath: path,
            presentationStart: start,
            presentationEnd: end,
            discontinuities: [],
            sha256: hash,
            byteCount: 100,
            finalizationState: .finalized,
            audioSchemaVersion: 2,
            captureAnalysisAsset: sound
        )]
        session.transcriptSegments = [.init(
            id: UUID(),
            start: start,
            end: end,
            sourceTrackID: session.audioTracks[0].id,
            speakerID: nil,
            text: "Synthetic",
            revision: 0,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        try await store.save(session)
        let history = try await store.loadHistoryForMaintenance()
        let listed = try XCTUnwrap(history.first)
        XCTAssertTrue(listed.needsTranscript)
        XCTAssertFalse(MeetingAudioCompaction.wants(listed))
        XCTAssertFalse(MeetingAudioCompaction.wants(session, includesEarlier: true))

        let seen = Seen()
        let compaction = MeetingAudioCompaction(
            store: store,
            isAllowed: { true },
            isFree: { _ in true },
            saved: { _ in XCTFail("No audio copy is needed") },
            includesEarlier: true,
            compressResults: { folder in await MainActor.run { seen.folders.append(folder.lastPathComponent) } }
        )
        #if DEBUG
        let reads = await store.parsedFilesForTesting
        #endif
        compaction.consider(history)
        try await self.untilIdle(compaction)
        await compaction.forget()
        XCTAssertEqual(seen.folders.map { UUID(uuidString: $0) }, [session.id])
        #if DEBUG
        let after = await store.parsedFilesForTesting
        XCTAssertEqual(after, reads, "A finished AAC recording needs no second transcript read")
        #endif

        var changed = listed
        changed.audioTracks[0].chunks[0].finalizationState = .writing
        XCTAssertTrue(MeetingAudioCompaction.wants(changed))
        changed = listed
        changed.audioTracks[0].chunks[0].captureAnalysisAsset?.presence = .partial
        XCTAssertTrue(MeetingAudioCompaction.wants(changed))
        changed.audioTracks[0].chunks[0].captureAnalysisAsset = nil
        XCTAssertTrue(MeetingAudioCompaction.wants(changed), "Legacy recording")
        var fallback = try XCTUnwrap(listed.audioTracks[0].chunks.first)
        fallback.id = UUID()
        fallback.sequence = 1
        fallback.captureAnalysisAsset?.encoding = .linearPCMFloat32CAFV1
        changed = listed
        changed.audioTracks[0].chunks.append(fallback)
        XCTAssertTrue(MeetingAudioCompaction.wants(changed), "One CAF fallback still needs compression")
        changed = listed
        var other = listed.audioTracks[0]
        other.id = UUID()
        other.kind = .applicationAudio
        other.chunks = [fallback]
        changed.audioTracks.append(other)
        XCTAssertTrue(MeetingAudioCompaction.wants(changed), "Check all sources")
    }

    /// A recording that starts stops the work, which begins again after it; a deletion stops it for good.
    func testARecordingOrADeletionStopsTheWorkOnResults() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root)
        let session = try await self.meeting(.completed, in: store)
        let seen = Seen()
        seen.isAllowed = true
        let compaction = MeetingAudioCompaction(store: store, isAllowed: { seen.isAllowed }, isFree: { _ in true }, saved: { _ in },
                                                retryDelay: .milliseconds(20), includesEarlier: true, compressResults: { directory in
            await MainActor.run { seen.folders.append(directory.lastPathComponent) }
            try? await Task.sleep(for: .seconds(60))
        })
        compaction.consider([session])
        try await self.until { seen.folders.count == 1 }
        seen.isAllowed = false
        compaction.interrupt()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(seen.folders.count, 1, "Nothing goes on while something records")
        seen.isAllowed = true
        try await self.until { seen.folders.count == 2 }
        let started = ContinuousClock.now
        await compaction.remove(session.id)
        XCTAssertLessThan(started.duration(to: .now), .seconds(10))
        try await self.untilIdle(compaction)
        XCTAssertEqual(seen.folders.count, 2)
    }

    /// A recording whose player stays open is looked at again later, and the results of the others do not wait for it.
    func testABusyRecordingDoesNotHoldUpTheResults() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root)
        let other = try await self.meeting(.completed, in: store)
        var busy = try await self.meeting(.completed, in: store)
        let seen = Seen()
        seen.isAllowed = true
        let start = MeetingMediaTime(value: 0, timescale: 1)
        busy.audioTracks[0].chunks = [.init(id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/000000.caf", presentationStart: start,
                                            presentationEnd: start, discontinuities: [], sha256: "", byteCount: 0, finalizationState: .finalized)]
        let busyID = busy.id
        let compaction = MeetingAudioCompaction(store: store, isAllowed: { true }, isFree: { $0 != busyID }, saved: { _ in },
                                                retryDelay: .milliseconds(20), includesEarlier: true,
                                                compressResults: { directory in await MainActor.run { seen.folders.append(directory.lastPathComponent) } })
        compaction.consider([busy, other])
        try await self.until { seen.folders.count == 1 }
        XCTAssertEqual(seen.folders.map { $0.lowercased() }, [other.id.uuidString.lowercased()])
        XCTAssertTrue(compaction.isWorking, "The busy one is still wanted")
        await compaction.forget()
        XCTAssertFalse(compaction.isWorking)
    }

    func testMaintenanceDrainsNewestFirstAfterARefreshDuringAnActiveRead() async throws {
        let store = MeetingSessionStore(rootDirectory: self.root, keepsTranscripts: false)
        var sessions: [MeetingSession] = []
        for index in 0..<32 {
            var meeting = try await self.meeting(.completed, in: store)
            meeting.startedAt = Date(timeIntervalSince1970: Double(index))
            sessions.append(meeting)
        }
        let seen = Seen()
        let compaction = MeetingAudioCompaction(
            store: store,
            isAllowed: { true },
            isFree: { _ in true },
            saved: { _ in XCTFail("There is no audio to compress") },
            compressResults: { directory in
                await MainActor.run {
                    seen.folders.append(directory.lastPathComponent)
                    let refresh = seen.refresh
                    seen.refresh = nil
                    refresh?()
                }
            }
        )
        defer { seen.refresh = nil }
        let initial = Array(sessions.prefix(15))
        let refreshed = Array(sessions.reversed()) + [sessions[1]]
        seen.refresh = { [weak compaction] in compaction?.consider(refreshed) }
        compaction.consider(initial)
        try await self.untilIdle(compaction)
        let active = sessions[14].id
        let expected = [active] + sessions.reversed().map(\.id).filter { $0 != active }
        XCTAssertEqual(seen.folders.compactMap { UUID(uuidString: $0) }, expected)
        compaction.consider(sessions)
        XCTAssertFalse(compaction.isWorking)
        await compaction.forget()
    }

    func testTheWorkWaitsForTheChargerAndACoolMac() {
        XCTAssertTrue(MeetingAudioCompaction.hasPower(.nominal, onBattery: false))
        XCTAssertTrue(MeetingAudioCompaction.hasPower(.fair, onBattery: false))
        XCTAssertFalse(MeetingAudioCompaction.hasPower(.nominal, onBattery: true))
        XCTAssertFalse(MeetingAudioCompaction.hasPower(.serious, onBattery: false))
    }

    private func meeting(_ state: MeetingSessionState, in store: MeetingSessionStore) async throws -> MeetingSession {
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        session.audioTracks = [.init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                                     timebase: session.timebase, health: .waiting, chunks: [])]
        session.state = state
        session.resultSidecarReference = .init(formatVersion: 1, fileName: "result.sidecar.json", sha256: "", byteCount: 1)
        try await store.create(session)
        return session
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func untilIdle(_ compaction: MeetingAudioCompaction) async throws {
        for _ in 0..<1_000 where compaction.isWorking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(compaction.isWorking)
    }

    @MainActor private final class Seen {
        var isAllowed = false
        var folders: [String] = []
        var refresh: (() -> Void)?
    }
}
