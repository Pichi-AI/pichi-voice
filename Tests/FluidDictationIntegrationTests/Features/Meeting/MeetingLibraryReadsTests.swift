@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Every launch looks for interrupted recordings, sweeps expired audio and shows the history. All
/// three read the whole library, so a long history was parsed three times before the page opened.
final class MeetingLibraryReadsTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingLibraryReadsTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    @MainActor
    func testSameStartTimeKeepsTheSameOrderAcrossSavesAndReopening() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let snapshot = MeetingHistorySnapshot(store: writer)
        let tied = (0..<8).map { self.meeting("Synthetic \($0)") }.sorted { $0.id.uuidString < $1.id.uuidString }
        let newest = self.meeting("Newer", hoursLater: 1), oldest = self.meeting("Earlier", hoursLater: -1)
        let expected = ([newest] + tied + [oldest]).map(\.id)
        for meeting in [oldest] + Array(tied.reversed()) + [newest] {
            try await writer.create(meeting)
            snapshot.applyCommitted(meeting)
        }
        XCTAssertEqual(snapshot.sessions.map(\.id), expected)
        await snapshot.refresh()
        XCTAssertEqual(snapshot.sessions.map(\.id), expected)
        let reopened = MeetingSessionStore(rootDirectory: self.directory)
        let full = try await reopened.loadHistory(), list = try await reopened.loadHistoryList()
        XCTAssertEqual(full.map(\.id), expected)
        XCTAssertEqual(list.map(\.id), expected)
    }

    @MainActor
    func testEqualStartsUseTheSameOrderWhenTheAccountAlsoShowsGuestRecordings() async throws {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory)
        let account = try PrivateProfileStorage.proposed(
            context: .init(
                identity: .init(issuer: "https://identity.invalid/history", subject: "test", internalUserID: "test"),
                organizationID: "organization",
                workspaceID: "workspace",
                generation: UUID()
            ),
            generation: UUID(),
            legacyRootDirectory: self.directory
        )
        var first = self.meeting("Guest"), second = self.meeting("Account")
        first.id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        second.id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
        second.profileOwnership = .init(profile: account)
        try await MeetingSessionStore(rootDirectory: guest.directory("Meetings")).create(first)
        try await MeetingSessionStore(rootDirectory: account.directory("Meetings")).create(second)
        PrivateProfileStorage.select(account)
        let facade = PrivateProfileMeetingStore()
        let visible = try await facade.loadHistoryList()
        await facade.finishProfileTransition()
        XCTAssertEqual(visible.map(\.id), [first.id, second.id])
        XCTAssertEqual(visible.map(\.profileOwnership), [.guest, second.profileOwnership])
    }

    func testRecoveryReadsOnlyMetadataAroundTheCompleteTopLevelArray() throws {
        let before = #"{"state":"interrupted","transcriptSegments":["#
        let after = #"],"retention":{"audioDeletedAt":null},"requiresEncryptedPersistence":true}"#
        let segment = #"{"text":"🎙️ Ёж \"]},\\ \u0410","nested":[1.3e-8,{"x":false},null]}"#
        let words = Array(repeating: segment, count: 1_500).joined(separator: ",")
        let input = Data(("pad" + before + words + after).utf8).dropFirst(3)
        let result = try XCTUnwrap(MeetingRecoveryManifest.removingScannedSegments(input))
        XCTAssertEqual(result, Data((before + after).utf8))
        XCTAssertEqual(input, Data((before + words + after).utf8))

        let lastKey = Data((before + words + "]}").utf8)
        XCTAssertEqual(try MeetingRecoveryManifest.removingScannedSegments(lastKey), Data((before + "]}").utf8))
    }

    func testRecoveryUsesOriginalDataForUnusualOrDamagedSegments() throws {
        let before = #"{"transcriptSegments":["#
        let words = String(repeating: #"{"text":"synthetic"},"#, count: 4_000)
        let tail = #"{"text":"last"}]}"#
        for value in [
            before + tail, before + words, before + words + "]}",
            before + words + "{}" + tail, before + words + "null]}",
            before + words + #"{"text":"unfinished}]}"#, before + words + #"{"v":1e}]}"#,
            #"{"nested":"# + before + words + tail + "}",
            #"{"transcriptSegments": ["# + words + tail,
            #"{"transcriptSegments":[],"text":""# + String(repeating: "x", count: 70_000) + #""}"#
        ] {
            XCTAssertNil(try MeetingRecoveryManifest.removingScannedSegments(Data(value.utf8)))
        }
    }

    func testRecoveryKeepsAnUnusualTailForTheDecoderWithoutRescanningEarlierSegments() throws {
        struct Metadata: Decodable { let number: Int }
        let before = #"{"transcriptSegments":["#
        let words = String(repeating: #"{"text":"synthetic"},"#, count: 4_000)
        let after = #",{"text":"last"}],"number":42}"#
        let nested = String(repeating: "[", count: 400) + "1" + String(repeating: "]", count: 400)
        let oversized = String(repeating: "x", count: 70_000)
        let decoder = JSONDecoder()
        for unusual in [#"{"v":\#(nested)}"#, #"{"v":"\#(oversized)"}"#] {
            let full = Data((before + words + unusual + after).utf8)
            let reduced = try XCTUnwrap(MeetingRecoveryManifest.removingScannedSegments(full))
            XCTAssertEqual(reduced, Data((before + unusual + after).utf8))
            XCTAssertEqual(try decoder.decode(Metadata.self, from: reduced).number, 42)
            XCTAssertEqual(try decoder.decode(Metadata.self, from: full).number, 42)
            XCTAssertNil(try MeetingRecoveryManifest.removingScannedSegments(Data((before + unusual + after).utf8)))
        }
        let damaged = #"{"v":"\#(oversized)", "other":}"#
        let corrupt = Data((before + words + damaged + after).utf8)
        let reduced = try XCTUnwrap(MeetingRecoveryManifest.removingScannedSegments(corrupt))
        XCTAssertThrowsError(try decoder.decode(Metadata.self, from: corrupt))
        XCTAssertThrowsError(try decoder.decode(Metadata.self, from: reduced))
        let huge = #"{"v":"\#(oversized)\#(oversized)"}"#
        XCTAssertNil(try MeetingRecoveryManifest.removingScannedSegments(Data((before + words + huge + after).utf8)))
    }

    func testLongRecordingRecoveryOrderingAndOpeningPreserveOriginalWords() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var interrupted = self.meeting("Interrupted", hoursLater: 1)
        let track = interrupted.audioTracks[0].id
        interrupted.state = .interrupted
        for index in 0..<320 {
            let start = Int64(index) * 100
            interrupted.transcriptSegments.append(MeetingTranscriptSegment(
                id: UUID(),
                start: .init(value: start, timescale: 1_000),
                end: .init(value: start + 90, timescale: 1_000),
                sourceTrackID: track,
                speakerID: nil,
                text: "Synthetic Ёж \(index)",
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete
            ))
        }
        let completed = self.meeting("Completed")
        for value in [completed, interrupted] { try await writer.create(value) }
        let url = self.directory.appendingPathComponent(interrupted.id.uuidString).appendingPathComponent("session.json")
        let original = try Data(contentsOf: url)
        XCTAssertNotNil(try MeetingRecoveryManifest.removingScannedSegments(original))

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recovered = try await store.loadRecoverable()
        XCTAssertEqual(recovered.map(\.id), [interrupted.id])
        XCTAssertEqual(recovered.first?.transcriptSegments, interrupted.transcriptSegments)
        let recent = try await store.loadRecentHistory(limit: 1)
        XCTAssertEqual(recent.map(\.id), [interrupted.id])
        let all = try await store.loadHistoryList()
        XCTAssertEqual(all.map(\.id), [interrupted.id, completed.id])
        XCTAssertTrue(all.allSatisfy { $0.transcriptSegments.isEmpty })
        let opened = try await store.loadTranscript(id: interrupted.id)
        XCTAssertEqual(opened?.transcriptSegments, interrupted.transcriptSegments)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    private func longRecording() -> MeetingSession {
        var session = self.meeting("Long")
        let track = session.audioTracks[0].id
        let speaker = UUID()
        session.speakers = [MeetingSessionSpeaker(
            id: speaker,
            displayName: "Synthetic",
            diarizationClusterID: nil,
            trackKind: .microphone,
            isLocalUser: false,
            identityCandidates: []
        )]
        let epoch = MeetingAnalysisEpochID(trackID: track, ordinal: 0)
        let first = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "a")
        let second = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "b")
        for index in 0..<560 {
            let tick = Int64(index) * 100
            var row = MeetingTranscriptSegment(
                id: UUID(),
                start: .init(value: tick, timescale: 1_000),
                end: .init(value: tick + 90, timescale: 1_000),
                sourceTrackID: track,
                speakerID: speaker,
                text: "Съешь ещё 🎙️ e\u{301} ]}, \"строка\" \u{0} \(index)",
                revision: index,
                status: .final,
                overlap: .none,
                completeness: .complete
            )
            row.nativeSpeakerAssignment = .assigned(first)
            row.nativePrecision = .word
            row.nativeTiming = .init(start: row.start.seconds, end: row.end.seconds)
            row.nativeWordTimingProvenance = .init(basis: .tokenEmission, sourceWindowID: "source", sourceWordIndex: index)
            // Arrays use the ordinary decoder, including a run longer than the batch size.
            if index == 0 || (180..<300).contains(index) || index == 559 {
                row.nativeSpeakerAssignment = .ambiguous([first, second])
            }
            session.transcriptSegments.append(row)
        }
        session.transcriptSegments[1].text = "ещ<unk>"
        session.transcriptSegments[2].text = "ещ<unk>"
        session.transcriptSegments[2].heardText = "ещё"
        session.transcriptSegments[3].isUserTextEdited = true
        session.transcriptSegments[3].originalText = "old"
        session.transcriptSegments[4].isLikelyEcho = true
        session.transcriptSegments[4].text = "excluded echo"
        session.transcriptSegments[5].nativeSpeakerAssignment = .unassigned
        session.transcriptSegments[6].nativeSpeakerAssignment = nil
        session.transcriptSegments[7].revision = 9_007_199_254_740_993
        return session
    }

    /// Confined to one synchronous decoding call, just like the store's own decoder.
    private nonisolated final class CountingDecoder: JSONDecoder, @unchecked Sendable {
        var ordinaryRows = 0
        var cancelAfterBatch = false

        override func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
            let result = try super.decode(type, from: data)
            if let rows = result as? [MeetingTranscriptSegment] {
                self.ordinaryRows += rows.count
                if self.cancelAfterBatch { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return result
        }
    }

    func testHistoryDecodesLongMixedSegmentsExactlyAndKeepsOnlyTheDigest() async throws {
        let session = self.longRecording()
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        try await writer.create(session)
        let file = self.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent("session.json")
        let original = try Data(contentsOf: file)
        let decoder = CountingDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        let expected = try decoder.decode(MeetingSession.self, from: original)
        let slice = (Data([0, 0]) + original).dropFirst(2)
        let decoded = try XCTUnwrap(MeetingHistoryManifest.decode(slice, with: decoder))
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.asSaved, expected.asSaved)
        XCTAssertEqual(decoder.ordinaryRows, 122)
        XCTAssertEqual(decoded.transcriptSegments[1].text, "ещё")
        XCTAssertEqual(decoded.transcriptSegments[2].text, "ещ<unk>")
        XCTAssertEqual(decoded.transcriptSegments[7].revision, 9_007_199_254_740_993)
        XCTAssertEqual(slice, original)

        let reader = MeetingSessionStore(rootDirectory: self.directory)
        let row = try await reader.loadListed(id: session.id)
        XCTAssertEqual(row, expected.listed)
        XCTAssertEqual(row?.transcriptDigest?.heardSpeakerIDs, Set(session.speakers.map(\.id)))
        XCTAssertFalse(try XCTUnwrap(row?.transcriptDigest).text.contains("excluded echo"))
        let held = await reader.keptSegmentsForTesting
        XCTAssertEqual(held, 0)
        let opened = try await reader.loadTranscript(id: session.id)
        XCTAssertEqual(opened, expected)
        XCTAssertEqual(try Data(contentsOf: file), original)

        var edited = try XCTUnwrap(opened)
        edited.transcriptSegments[2].text = "C# и C++"
        edited.transcriptSegments[2].isUserTextEdited = true
        try await reader.save(edited)
        let cold = MeetingSessionStore(rootDirectory: self.directory)
        let updatedRow = try await cold.loadListed(id: session.id)
        let reopened = try await cold.loadTranscript(id: session.id)
        XCTAssertEqual(updatedRow, edited.listed)
        XCTAssertEqual(reopened, edited)
        XCTAssertEqual(reopened?.asSaved, edited.asSaved)
    }

    func testHistoryOnlySubstitutesACompleteUnambiguousArrayAndPreservesFallbacks() throws {
        let session = self.longRecording()
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let original = try encoder.encode(session)
        let marker = #""transcriptSegments":["#
        let text = try XCTUnwrap(String(data: original, encoding: .utf8))
        let start = try XCTUnwrap(text.range(of: marker)).upperBound
        let prefix = String(text[..<start]), remainder = String(text[start...])
        XCTAssertNotNil(try MeetingHistoryManifest.decode(original, with: decoder))
        XCTAssertNil(try MeetingHistoryManifest.decode(try encoder.encode(self.meeting("Short")), with: decoder))
        for extra in ["0,", "{}", "{},", #"{"id":1},"#, String(repeating: "[", count: 400) + String(repeating: "]", count: 400) + ","] {
            XCTAssertNil(try MeetingHistoryManifest.decode(Data((prefix + extra + remainder).utf8), with: decoder))
        }
        for extra in [#","transcriptSegments":[]}"#, #","transcript\u0053egments":[]}"#, #","other":1"#] {
            XCTAssertNil(try MeetingHistoryManifest.decode(Data((text.dropLast() + extra).utf8), with: decoder))
        }
        let duplicate = text.replacingOccurrences(of: marker, with: #""transcriptSegments":[],"transcriptSegments":["#)
        XCTAssertNil(try MeetingHistoryManifest.decode(Data(duplicate.utf8), with: decoder))

        var changed = session
        changed.transcriptSegments[559].text = String(repeating: "x", count: 5_000)
        let late = try encoder.encode(changed)
        XCTAssertEqual(try MeetingHistoryManifest.decode(late, with: decoder), try decoder.decode(MeetingSession.self, from: late))
        changed.transcriptSegments[20].text = String(repeating: "x", count: 5_000)
        XCTAssertNil(try MeetingHistoryManifest.decode(try encoder.encode(changed), with: decoder))
        changed = session
        changed.requiresEncryptedPersistence = true
        XCTAssertNil(try MeetingHistoryManifest.decode(try encoder.encode(changed), with: decoder))
        changed = session
        changed.defaultTitleBase = "Meeting"
        changed.endedAt = changed.startedAt.addingTimeInterval(3_600)
        let migration = CountingDecoder()
        XCTAssertNil(try MeetingHistoryManifest.decode(try encoder.encode(changed), with: migration))
        XCTAssertEqual(migration.ordinaryRows, 0)
        changed = session
        changed.transcriptTimeDomain = nil
        changed.resultSidecarReference = .init(formatVersion: 1, fileName: "result", sha256: "fixture", byteCount: 1)
        XCTAssertNil(try MeetingHistoryManifest.decode(try encoder.encode(changed), with: decoder))
    }

    func testHistoryReadsMediumRecordingsAndKeepsIdentifierSemantics() throws {
        var session = self.longRecording()
        session.transcriptSegments = Array(session.transcriptSegments.prefix(100))
        let spelling = "01234567-89Ab-cDeF-fedC-ba9876543210"
        let identifier = try XCTUnwrap(UUID(uuidString: spelling))
        session.transcriptSegments[1].id = identifier
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(session)
        XCTAssertTrue((64 * 1024 ..< 128 * 1024).contains(data.count))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains(identifier.uuidString))

        for value in [spelling, spelling.lowercased(), spelling.replacingOccurrences(of: "-", with: #"\u002D"#)] {
            let variant = Data(text.replacingOccurrences(of: identifier.uuidString, with: value).utf8)
            let decoder = CountingDecoder()
            let expected = try decoder.decode(MeetingSession.self, from: variant)
            let listing = try XCTUnwrap(MeetingHistoryManifest.decode(variant, with: decoder))
            XCTAssertEqual(listing, expected)
            XCTAssertEqual(listing.asSaved, expected.asSaved)
            XCTAssertEqual(listing.listed, expected.listed)
            XCTAssertEqual(listing.transcriptSegments[1].id, identifier)
            XCTAssertEqual(decoder.ordinaryRows, 1, "Only the ambiguous speaker needs the array decoder")
        }
        let decoder = JSONDecoder()
        let invalid = [
            String(spelling.dropLast()), spelling + "0", spelling.replacingOccurrences(of: "-", with: "_"),
            "G" + spelling.dropFirst(), spelling.dropLast() + "g", "ё" + spelling.dropFirst(2),
            #"\u0000"# + spelling.dropFirst(), "null"
        ]
        for value in invalid {
            let variant = Data(text.replacingOccurrences(of: identifier.uuidString, with: value).utf8)
            XCTAssertThrowsError(try decoder.decode(MeetingSession.self, from: variant))
            XCTAssertNil(try MeetingHistoryManifest.decode(variant, with: decoder))
        }
    }

    func testHistoryFallbackKeepsFoundationNumberAndDuplicateKeySemantics() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self.longRecording())
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let decoder = JSONDecoder()
        let marker = #""revision":17,"#
        XCTAssertTrue(text.contains(marker))
        for replacement in [#""revision":17.0,"#, #""revision":17,"revision":18,"#, #""revision":17,"unknown\u0000":null,"#] {
            let variant = Data(text.replacingOccurrences(of: marker, with: replacement).utf8)
            let expected = try decoder.decode(MeetingSession.self, from: variant)
            XCTAssertEqual(try MeetingHistoryManifest.decode(variant, with: decoder), expected)
        }
    }

    func testHistoryKeepsStructuralValidationAndCancellationOnTheLongPath() async throws {
        var session = self.longRecording()
        let original = try JSONEncoder().encode(session)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MeetingHistoryManifest.decode(original, with: JSONDecoder())
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled list cannot publish")
        } catch is CancellationError {}

        let interrupted = Task {
            let decoder = CountingDecoder()
            decoder.cancelAfterBatch = true
            return try MeetingHistoryManifest.decode(original, with: decoder)
        }
        do {
            _ = try await interrupted.value
            XCTFail("Cancellation during a batch must discard the partial transcript")
        } catch is CancellationError {}

        try FileManager.default.createDirectory(at: self.directory.appendingPathComponent(session.id.uuidString),
                                                withIntermediateDirectories: true)
        let file = self.directory.appendingPathComponent(session.id.uuidString).appendingPathComponent("session.json")
        session.transcriptSegments[1].id = session.transcriptSegments[0].id
        try JSONEncoder().encode(session).write(to: file)
        let reader = MeetingSessionStore(rootDirectory: self.directory)
        do {
            _ = try await reader.loadListed(id: session.id)
            XCTFail("The list must check every segment ID")
        } catch MeetingModelValidationError.duplicateSegmentID {}
        try original.write(to: file, options: .atomic)
        let corrected = try await reader.loadListed(id: session.id)
        XCTAssertEqual(corrected?.segmentCount, session.transcriptSegments.count)
    }

    func testRecentRowsReadOnlyTheFirstScreenAndReuseRecoveryOrder() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let values = (0..<40).map { self.meeting("Date \($0)", hoursLater: Double($0 / 2)) }
        for session in values.reversed() { try await writer.create(session) }
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadRecoverable()
        let page = try await store.loadRecentHistory(limit: 16)
        XCTAssertEqual(page, Array(values.sorted(by: MeetingSession.historyPrecedes).prefix(16)))
        let earlyReads = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(earlyReads.count, 16)
        let all = try await store.loadHistoryList()
        XCTAssertEqual(Array(all.prefix(16)), page)
        let swept = try await store.loadHistoryForMaintenance()
        XCTAssertEqual(swept, all)
        let after = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(after.count, values.count, "No row is parsed twice, even for the full search")
        let kept = await store.keptSegmentsForTesting
        XCTAssertEqual(kept, 0)
    }

    func testRecentRowsAccountForFilesAddedReplacedOrDamagedSinceRecovery() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var changed = self.meeting("Earlier")
        let damaged = self.meeting("Damaged", hoursLater: 3)
        let removed = self.meeting("Gone", hoursLater: 4)
        let older = self.meeting("Old", hoursLater: 1)
        for item in [changed, damaged, removed, older] { try await writer.create(item) }
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadRecoverable()
        try await writer.delete(id: removed.id)
        let added = self.meeting("Just added", hoursLater: 6)
        try await writer.create(added)
        changed.startedAt = added.startedAt.addingTimeInterval(60)
        changed.endedAt = changed.startedAt.addingTimeInterval(60)
        changed.updatedAt = changed.startedAt
        try await writer.save(changed)
        let file = self.directory.appendingPathComponent(damaged.id.uuidString).appendingPathComponent("session.json")
        try Data("[".utf8).write(to: file, options: .atomic)
        let page = try await store.loadRecentHistory(limit: 3)
        let all = try await store.loadHistoryList()
        XCTAssertEqual(page, [changed, added, older])
        XCTAssertEqual(page, all)
    }

    @MainActor
    func testAnUnreadableAccountDirectoryNeverExposesItsGuestOnTheFirstScreen() async throws {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory)
        let account = try PrivateProfileStorage.proposed(
            context: .init(
                identity: .init(issuer: "https://identity.invalid/history", subject: "test", internalUserID: "test"),
                organizationID: "organization",
                workspaceID: "workspace",
                generation: UUID()
            ),
            generation: UUID(),
            legacyRootDirectory: self.directory
        )
        let primary = MeetingSessionStore(rootDirectory: account.directory("Meetings"))
        var own = self.meeting("Account", hoursLater: 5)
        own.profileOwnership = .init(profile: account)
        try await primary.create(own)
        let other = MeetingSessionStore(rootDirectory: guest.directory("Meetings"))
        var visible = self.meeting("Shared", hoursLater: 6)
        visible.profileOwnership = nil
        let blocked = self.meeting("Hidden", hoursLater: 7)
        let old = self.meeting("Older", hoursLater: 3)
        for row in [blocked, old, visible] { try await other.create(row) }
        _ = try await primary.sessionDirectory(for: blocked.id)
        PrivateProfileStorage.select(account)
        let facade = PrivateProfileMeetingStore()
        let page = try await facade.loadRecentHistory(limit: 2)
        let all = try await facade.loadHistoryList()
        XCTAssertEqual(page.map(\.id), [visible.id, own.id])
        XCTAssertEqual(page.map(\.profileOwnership), [.guest, .init(profile: account)])
        XCTAssertEqual(page, Array(all.prefix(2)))
        await facade.finishProfileTransition()
    }

    func testUnreadableEncryptedOrDamagedRowsDoNotBecomePreviewContent() async throws {
        let cipher = try MeetingRecordingCipher(profileID: "guest", key: Data(repeating: 0x33, count: 32))
        let writer = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var secret = self.meeting("Encrypted", hoursLater: 10)
        secret.requiresEncryptedPersistence = true
        try await writer.create(secret)
        let plain = self.meeting("Visible")
        try await writer.create(plain)
        let locked = MeetingSessionStore(rootDirectory: self.directory)
        let first = try await locked.loadRecentHistory(limit: 1)
        XCTAssertEqual(first, [plain])
        let open = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        _ = try await open.loadRecoverable()
        let page = try await open.loadRecentHistory(limit: 1)
        XCTAssertEqual(page, [secret])
        _ = try await open.loadHistoryList()
        let encryptedReads = await open.parsedFilesForTesting.filter { $0 == secret.id.uuidString }
        XCTAssertEqual(encryptedReads.count, 2, "Never reuse decrypted transcripts across reads")
    }

    @MainActor
    func testConcurrentVisitsWaitForOneFirstPageAndOneCompleteCatalog() async {
        let rows = (0..<17).map { self.meeting("Visit \($0)", hoursLater: -Double($0)) }
        let preview = Array(rows.prefix(16))
        let page = AsyncStream.makeStream(of: Void.self)
        let catalog = AsyncStream.makeStream(of: Void.self)
        let readingPage = expectation(description: "First page requested")
        let readingCatalog = expectation(description: "Complete catalog requested")
        var pages = 0, catalogs = 0
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                catalogs += 1
                if catalogs == 1 {
                    readingCatalog.fulfill()
                    for await _ in catalog.stream {}
                }
                return rows
            },
            recent: { @MainActor in
                pages += 1
                if pages == 1 {
                    readingPage.fulfill()
                    for await _ in page.stream {}
                }
                return preview
            }
        )
        let initial = Task { await snapshot.refreshIfStale() }
        await fulfillment(of: [readingPage], timeout: 5)
        let entering = expectation(description: "Return during the preview")
        let duringPage = Task {
            entering.fulfill()
            await snapshot.refreshIfStale()
            XCTAssertEqual(snapshot.sessions, rows, "A returning window must wait before checking its open route")
        }
        await fulfillment(of: [entering], timeout: 5)
        page.continuation.finish()
        await fulfillment(of: [readingCatalog], timeout: 5)
        XCTAssertEqual(snapshot.sessions, preview)
        XCTAssertFalse(snapshot.hasLoaded)
        let returning = expectation(description: "Return during the complete read")
        let duringCatalog = Task {
            returning.fulfill()
            await snapshot.refreshIfStale()
            XCTAssertTrue(snapshot.hasLoaded)
        }
        await fulfillment(of: [returning], timeout: 5)
        catalog.continuation.finish()
        await initial.value
        await duringPage.value
        await duringCatalog.value
        XCTAssertEqual(pages, 1)
        XCTAssertEqual(catalogs, 1)
        XCTAssertEqual(snapshot.sessions, rows)
    }

    @MainActor
    func testExplicitRefreshDiscardsAnOlderFirstPageEvenWithAnotherVisitWaiting() async {
        let deleted = self.meeting("Deleted")
        let current = self.meeting("Current")
        let gate = AsyncStream.makeStream(of: Void.self)
        let reading = expectation(description: "Reading a page that will become stale")
        var pages = 0
        var catalogs = 0
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                catalogs += 1
                if catalogs == 1 { throw MeetingSessionStoreError.historyUnavailable }
                return [current]
            },
            recent: { @MainActor in
                pages += 1
                if pages == 1 {
                    reading.fulfill()
                    for await _ in gate.stream {}
                    return [deleted]
                }
                return [current]
            }
        )
        let initial = Task { await snapshot.refreshIfStale() }
        await fulfillment(of: [reading], timeout: 5)
        let requested = expectation(description: "Explicit refresh and passive return")
        requested.expectedFulfillmentCount = 2
        let refresh = Task { requested.fulfill(); await snapshot.refresh() }
        let visit = Task { requested.fulfill(); await snapshot.refreshIfStale() }
        await fulfillment(of: [requested], timeout: 5)
        gate.continuation.finish()
        await initial.value
        await refresh.value
        await visit.value
        XCTAssertEqual(pages, 2, "The explicit request still invalidates the first read")
        XCTAssertNotNil(snapshot.errorMessage)
        XCTAssertEqual(snapshot.sessions, [current], "A failed catalog leaves only the new preview")
        await snapshot.refresh()
        XCTAssertNil(snapshot.errorMessage)
        XCTAssertEqual(snapshot.sessions, [current])
    }

    @MainActor
    func testVisitAfterAnEditInAnotherWindowCannotJoinTheOlderCatalog() async {
        await self.checkVisitWhileAnotherWindowEdits(afterJoin: false)
    }

    @MainActor
    func testAnEditAfterJoiningAReadStillInvalidatesTheResult() async {
        await self.checkVisitWhileAnotherWindowEdits(afterJoin: true)
    }

    @MainActor
    private func checkVisitWhileAnotherWindowEdits(afterJoin: Bool) async {
        let original = self.meeting("Before")
        var edited = original
        edited.title = "Another window saved this"
        let saved = edited
        let gate = AsyncStream.makeStream(of: Void.self)
        let reading = expectation(description: "First window is reading the original catalog")
        var catalogs = 0
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                catalogs += 1
                if catalogs == 1 {
                    reading.fulfill()
                    for await _ in gate.stream {}
                    return [original]
                }
                return [saved]
            },
            recent: { [original] }
        )
        let first = Task { await snapshot.refreshIfStale() }
        await fulfillment(of: [reading], timeout: 5)
        let otherWindow = MeetingHistorySnapshot(load: { [original] }, recent: { [original] })
        if !afterJoin { otherWindow.applyCommitted(saved) }
        XCTAssertEqual(snapshot.sessions, [original], "Windows have separate projections")
        let entering = expectation(description: "Returning while the catalog is being read")
        let visit = Task { entering.fulfill(); await snapshot.refreshIfStale() }
        await fulfillment(of: [entering], timeout: 5)
        if afterJoin { otherWindow.applyCommitted(saved) }
        gate.continuation.finish()
        await first.value
        await visit.value
        XCTAssertEqual(catalogs, 2)
        XCTAssertEqual(snapshot.sessions, [saved])
    }

    @MainActor
    func testProfileTransitionCancelsTheInitialReadAndItsWaitingVisit() async throws {
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory))
        let old = self.meeting("Previous profile")
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish() }
        let reading = expectation(description: "The old profile shows a preview")
        let snapshot = MeetingHistorySnapshot(
            load: {
                reading.fulfill()
                for await _ in gate.stream {}
                return [old]
            },
            recent: { [old] }
        )
        let initial = Task { await snapshot.refreshIfStale() }
        await fulfillment(of: [reading], timeout: 5)
        XCTAssertEqual(snapshot.sessions, [old])
        let joining = expectation(description: "Another visit waits for the same profile")
        let visit = Task { joining.fulfill(); await snapshot.refreshIfStale() }
        await fulfillment(of: [joining], timeout: 5)
        try await snapshot.prepareForPrivateProfileTransition()
        await initial.value
        await visit.value
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory))
        await snapshot.refreshIfStale()
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertFalse(snapshot.hasLoaded)
        XCTAssertNil(snapshot.errorMessage)
        let current = self.meeting("Next profile")
        let next = MeetingHistorySnapshot(load: { [current] }, recent: { [current] })
        await next.refreshIfStale()
        XCTAssertEqual(next.sessions, [current])
    }

    @MainActor
    func testLocalRenameCannotHideFailureToReadTheWholeList() async {
        let first = self.meeting("Preview")
        var succeeds = false
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                guard succeeds else { throw MeetingSessionStoreError.historyUnavailable }
                return [first]
            },
            recent: { [first] }
        )
        await snapshot.refresh()
        XCTAssertNotNil(snapshot.errorMessage)
        var saved = first
        saved.title = "Saved"
        snapshot.applyCommitted(saved)
        XCTAssertEqual(snapshot.sessions, [saved])
        XCTAssertNotNil(snapshot.errorMessage)
        succeeds = true
        await snapshot.refresh()
        XCTAssertNil(snapshot.errorMessage)
    }

    @MainActor
    func testFirstPagePreservesEditsBeforeTheCompleteCatalogAndClearsOnTransition() async throws {
        var latest = self.meeting("On disk")
        let stale = latest, more = self.meeting("Earlier", hoursLater: -1)
        let gate = AsyncStream.makeStream(of: Void.self)
        let read = expectation(description: "First page visible while full read is blocked")
        var count = 0
        latest.title = "Saved"
        let updated = latest
        let snapshot = MeetingHistorySnapshot(
            load: { @MainActor in
                count += 1
                if count == 1 {
                    read.fulfill()
                    for await _ in gate.stream {}
                    return [stale, more]
                }
                return [updated, more]
            },
            recent: { [stale] }
        )
        let work = Task { await snapshot.refresh() }
        await fulfillment(of: [read], timeout: 5)
        XCTAssertEqual(snapshot.sessions, [stale])
        XCTAssertFalse(snapshot.hasLoaded)
        snapshot.applyCommitted(updated)
        XCTAssertFalse(snapshot.hasLoaded, "One successful edit cannot finish the older pages")
        gate.continuation.finish()
        await work.value
        XCTAssertTrue(snapshot.hasLoaded)
        XCTAssertEqual(snapshot.sessions, [updated, more])
        XCTAssertEqual(count, 2)
        try await snapshot.prepareForPrivateProfileTransition()
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertFalse(snapshot.hasLoaded)
    }

    func testLaunchParsesEveryMeetingAndTheIndexOnce() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let meetings = (0..<4).map { self.meeting("Synthetic \($0)", hoursLater: Double($0)) }
        for meeting in meetings { try await writer.create(meeting) }

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recoverable = try await store.loadRecoverable()
        XCTAssertTrue(recoverable.isEmpty)
        let first = try await store.loadHistoryList()
        let swept = try await store.loadHistoryForMaintenance()
        let shown = try await store.loadHistoryList()
        XCTAssertEqual(Set(shown.map(\.id)), Set(meetings.map(\.id)))
        XCTAssertEqual(first, shown)
        XCTAssertEqual(swept, shown)
        let parsed = await store.parsedFilesForTesting
        XCTAssertEqual(parsed.filter { $0 == "index" }.count, 1, "The index is not parsed again for every meeting")
        XCTAssertEqual(parsed.filter { $0 != "index" }.sorted(), meetings.map(\.id.uuidString).sorted())
    }

    /// iPhone and iPad show whole meetings, so their store keeps them as before.
    @MainActor
    func testAStoreThatKeepsTranscriptsParsesEveryMeetingOnceForWholeReads() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let meetings = (0..<3).map { PichiMeetingUIFixtures.withTranscript(self.meeting("Synthetic \($0)", hoursLater: Double($0))) }
        for meeting in meetings { try await writer.create(meeting) }
        let store = MeetingSessionStore(rootDirectory: self.directory, keepsTranscripts: true)
        _ = try await store.loadRecoverable()
        let first = try await store.loadHistory()
        let swept = try await store.loadHistoryForMaintenance()
        let shown = try await store.loadHistory()
        XCTAssertEqual(first.map(\.transcriptSegments.count), [3, 3, 3])
        XCTAssertEqual(swept, first)
        XCTAssertEqual(shown, first)
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed.sorted(), meetings.map(\.id.uuidString).sorted())
        let kept = await store.keptSegmentsForTesting
        XCTAssertEqual(kept, 9)
    }

    func testCancelledCatalogDoesNotReadTheNextManifestOrReplaceTheOpenMeeting() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let open = self.meeting("Open")
        let other = self.meeting("Other", hoursLater: 1)
        for item in [open, other] { try await writer.create(item) }
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadTranscript(id: open.id)
        let abandoned = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.loadHistoryList()
        }
        do {
            _ = try await abandoned.value
            XCTFail("The list was no longer wanted")
        } catch is CancellationError {}
        let reads = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(reads, [open.id.uuidString])
        // Visit a different row first, regardless of the file system's enumeration order.
        _ = try await store.loadListed(id: other.id)
        let rows = try await store.loadHistoryList()
        XCTAssertEqual(rows.map(\.id), [other.id, open.id])
        _ = try await store.loadTranscript(id: open.id)
        let after = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(after, [open.id.uuidString, other.id.uuidString])
    }

    @MainActor
    func testCancellationWhileOpeningFirstManifestSkipsEveryRemainingRow() async throws {
        final class CancellingReader: FileManager, @unchecked Sendable {
            override func fileExists(atPath path: String) -> Bool {
                let exists = super.fileExists(atPath: path)
                if exists, path.hasSuffix("/session.json") {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return exists
            }
        }
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var originals: [URL: Data] = [:]
        for title in ["First", "Second", "Third"] {
            var meeting = self.meeting(title)
            meeting.defaultTitleBase = title
            meeting.endedAt = meeting.startedAt.addingTimeInterval(MeetingAutomaticNaming.minimumDuration)
            let text = String(repeating: "We discussed the budget and next steps for the project. ", count: 40)
            meeting = PichiMeetingUIFixtures.withTranscript(meeting, texts: [text])
            XCTAssertNotNil(MeetingAutomaticNaming.applying(to: meeting).automaticTitle)
            try await writer.create(meeting)
            let url = try await writer.sessionDirectory(for: meeting.id).appendingPathComponent("session.json")
            originals[url] = try Data(contentsOf: url)
        }
        let store = MeetingSessionStore(rootDirectory: self.directory, fileManager: CancellingReader())
        let abandoned = Task { try await store.loadHistoryList() }
        do {
            _ = try await abandoned.value
            XCTFail("A partial list cannot replace the current library")
        } catch is CancellationError {}
        let reads = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(reads.count, 1)
        for (url, original) in originals {
            XCTAssertEqual(try Data(contentsOf: url), original, "A cancelled read must not migrate the title")
        }
        let fresh = try await writer.loadHistoryList()
        XCTAssertEqual(fresh.count, 3)
        XCTAssertTrue(fresh.allSatisfy { $0.automaticTitle != nil })
    }

    func testCancelledRecoveryDoesNotInspectOrDismissInterruptedMeetings() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var interrupted = self.meeting("Try again")
        interrupted.state = .interrupted
        try await writer.create(interrupted)
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let abandoned = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.loadRecoverable()
        }
        do {
            _ = try await abandoned.value
            XCTFail("A cancelled recovery scan is not an empty library")
        } catch is CancellationError {}
        let reads = await store.parsedFilesForTesting
        XCTAssertTrue(reads.isEmpty)
        let resumed = try await store.loadRecoverable()
        XCTAssertEqual(resumed.map(\.id), [interrupted.id])
    }

    func testAChangedFileIsParsedAgainAndADeletedMeetingIsGone() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var changed = self.meeting("Before")
        let kept = self.meeting("Kept")
        try await writer.create(changed)
        try await writer.create(kept)
        let store = MeetingSessionStore(rootDirectory: self.directory)
        _ = try await store.loadHistoryList()
        let before = await store.parsedFilesForTesting.count

        // Another process, such as the command line tool, replaces one file behind this store.
        changed.title = "Behind"
        try await writer.save(changed)
        let titles = try await store.loadHistoryList().map(\.title)
        XCTAssertEqual(Set(titles), ["Behind", "Kept"], "The new file is read, not the remembered meeting")
        let parsed = await store.parsedFilesForTesting.dropFirst(before)
        XCTAssertEqual(Array(parsed), [changed.id.uuidString], "The untouched meeting is not parsed again")

        changed.title = "Own save"
        try await store.save(changed)
        let own = try await store.loadTranscript(id: changed.id)
        XCTAssertEqual(own?.title, "Own save")
        try await store.delete(id: changed.id)
        let remaining = try await store.loadHistoryList().map(\.id)
        XCTAssertEqual(remaining, [kept.id])
    }

    func testADecryptedMeetingIsNeverKept() async throws {
        let cipher = try MeetingRecordingCipher(profileID: MeetingProfileOwnership.guest.profileID, key: Data(repeating: 0x31, count: 32))
        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var secret = self.meeting("Encrypted")
        secret.requiresEncryptedPersistence = true
        try await store.create(secret)
        for _ in 0..<2 {
            let history = try await store.loadHistoryList()
            XCTAssertEqual(history.map(\.id), [secret.id])
        }
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed, [secret.id.uuidString, secret.id.uuidString], "Each read opens the encrypted file again")
    }

    func testLookingForInterruptedRecordingsLoadsOnlyThoseThatMayResume() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        let completed = self.meeting("Completed")
        var interrupted = self.meeting("Interrupted", hoursLater: 1)
        interrupted.state = .interrupted
        var silent = self.failed("Failed without audio", hoursLater: 2)
        var sound = self.failed("Failed with audio", hoursLater: 3)
        silent.audioStorageMode = .retainedFiles
        sound.audioStorageMode = .retainedFiles
        sound.audioTracks[0].chunks = [MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/0.m4a",
            presentationStart: .init(value: 0, timescale: 1000), presentationEnd: .init(value: 1000, timescale: 1000),
            discontinuities: [], sha256: "synthetic", byteCount: 1, finalizationState: .finalized
        )]
        for meeting in [completed, interrupted, silent, sound] { try await writer.create(meeting) }
        // A piece of audio counts only while its file is on disk.
        let file = self.directory.appendingPathComponent(sound.id.uuidString).appendingPathComponent("tracks/microphone/0.m4a")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: file)

        let store = MeetingSessionStore(rootDirectory: self.directory)
        let recoverable = try await store.loadRecoverable()
        XCTAssertEqual(recoverable.map(\.id), [sound.id, interrupted.id])
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertFalse(parsed.contains(completed.id.uuidString), "A finished recording is not parsed whole")
        XCTAssertEqual(Set(parsed), Set([interrupted, silent, sound].map(\.id.uuidString)))
    }

    func testLookingForInterruptedRecordingsOpensEncryptedOnesWithTheKey() async throws {
        let cipher = try MeetingRecordingCipher(profileID: MeetingProfileOwnership.guest.profileID, key: Data(repeating: 0x31, count: 32))
        let writer = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        var finished = self.meeting("Encrypted and finished")
        finished.requiresEncryptedPersistence = true
        var interrupted = self.meeting("Encrypted and interrupted", hoursLater: 1)
        interrupted.requiresEncryptedPersistence = true
        interrupted.state = .interrupted
        for meeting in [finished, interrupted] { try await writer.create(meeting) }

        let store = MeetingSessionStore(rootDirectory: self.directory, encryptionCipher: cipher)
        let recoverable = try await store.loadRecoverable()
        XCTAssertEqual(recoverable.map(\.id), [interrupted.id])
        let parsed = await store.parsedFilesForTesting.filter { $0 != "index" }
        XCTAssertEqual(parsed, [interrupted.id.uuidString])

        // Without the key nothing can be read, which is not the same as nothing to recover.
        let locked = MeetingSessionStore(rootDirectory: self.directory)
        do {
            _ = try await locked.loadRecoverable()
            XCTFail("An unreadable history must not look empty")
        } catch MeetingSessionStoreError.historyUnavailable {}
    }

    func testADamagedRecordIsSkippedAndOnlyDamagedRecordsAreAFailure() async throws {
        let writer = MeetingSessionStore(rootDirectory: self.directory)
        var interrupted = self.meeting("Interrupted")
        interrupted.state = .interrupted
        let damaged = self.meeting("Damaged", hoursLater: 1)
        for meeting in [interrupted, damaged] { try await writer.create(meeting) }
        try Data("{ not a record".utf8).write(to: self.directory
            .appendingPathComponent(damaged.id.uuidString).appendingPathComponent("session.json"))

        let first = try await MeetingSessionStore(rootDirectory: self.directory).loadRecoverable()
        XCTAssertEqual(first.map(\.id), [interrupted.id])

        try await writer.delete(id: interrupted.id)
        do {
            _ = try await MeetingSessionStore(rootDirectory: self.directory).loadRecoverable()
            XCTFail("An unreadable history must not look empty")
        } catch MeetingSessionStoreError.historyUnavailable {}
    }

    private func failed(_ title: String, hoursLater: Double) -> MeetingSession {
        var session = self.meeting(title, hoursLater: hoursLater)
        session.state = .failed
        session.failures = [MeetingSessionFailure(id: UUID(), occurredAt: session.startedAt, domain: .capture,
                                                  code: "synthetic", message: "synthetic", recoverable: true)]
        return session
    }

    private func meeting(_ title: String, hoursLater: Double = 0) -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
                                               machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: title, microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000 + hoursLater * 3600), timebase: timebase
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.transcriptTimeDomain = .meetingRelative
        session.audioStorageMode = .memoryOnly
        session.profileOwnership = .guest
        session.audioTracks = [MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic",
                                                 format: nil, timebase: timebase, health: .waiting, chunks: [])]
        return session
    }
}
