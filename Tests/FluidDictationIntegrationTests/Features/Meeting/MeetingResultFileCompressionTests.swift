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
        for state in [MeetingSessionState.completed, .completed, .failed] {
            var session = MeetingSession(
                configuration: .init(mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            session.audioTracks = [.init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                                         timebase: session.timebase, health: .waiting, chunks: [])]
            session.state = state
            session.resultSidecarReference = .init(formatVersion: 1, fileName: "result.sidecar.json", sha256: "", byteCount: 1)
            try await store.create(session)
            sessions.append(session)
        }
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

    func testTheWorkWaitsForTheChargerAndACoolMac() {
        XCTAssertTrue(MeetingAudioCompaction.hasPower(.nominal, onBattery: false))
        XCTAssertTrue(MeetingAudioCompaction.hasPower(.fair, onBattery: false))
        XCTAssertFalse(MeetingAudioCompaction.hasPower(.nominal, onBattery: true))
        XCTAssertFalse(MeetingAudioCompaction.hasPower(.serious, onBattery: false))
    }

    private func untilIdle(_ compaction: MeetingAudioCompaction) async throws {
        for _ in 0..<1_000 where compaction.isWorking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(compaction.isWorking)
    }

    @MainActor private final class Seen { var isAllowed = false; var folders: [String] = [] }
}
