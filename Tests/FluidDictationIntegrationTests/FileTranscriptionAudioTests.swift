import AVFoundation
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class FileTranscriptionAudioTests: XCTestCase {
    private final class RecordingProvider: TranscriptionProvider {
        let name = "Buffered file test provider"
        let isAvailable = true
        let isReady = true
        private(set) var inputs: [[Float]] = []
        var recognized = ""
        var words: [ASRWordTiming] = []

        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
            XCTFail("An already-ready provider must not prepare models")
        }

        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            self.inputs.append(samples)
            // Observe the real file path without adding synthetic text to shared history.
            return ASRTranscriptionResult(text: self.recognized, confidence: 0, wordTimings: self.words)
        }
    }

    func testSubsecondFilesPreserveSamplesAndAddOnlyTrailingSilence() async throws {
        for frameCount in [1, 8000, 15_999] {
            try await self.withTranscription(frameCount: frameCount) { result, provider in
                XCTAssertEqual(provider.inputs.count, 1, "Source frames: \(frameCount)")
                let input = try XCTUnwrap(provider.inputs.first)
                XCTAssertEqual(input.count, 16_000)
                XCTAssertEqual(Array(input.prefix(frameCount)), Array(repeating: 0.25, count: frameCount))
                XCTAssertEqual(Array(input.dropFirst(frameCount)), Array(repeating: 0, count: 16_000 - frameCount))
                XCTAssertEqual(result.duration, Double(frameCount) / 16_000, accuracy: 0.0001)
            }
        }
    }

    /// The Local API cleans filler words; a file transcribed in the app keeps every
    /// recognized word, and the settings and file screens say so.
    func testFileTextKeepsEveryRecognizedWordWhileFillerRemovalIsOn() async throws {
        let spoken = "um so, uh, comma we agreed"
        let original = SettingsStore.shared.removeFillerWordsEnabled
        SettingsStore.shared.removeFillerWordsEnabled = true
        defer { SettingsStore.shared.removeFillerWordsEnabled = original }
        XCTAssertNotEqual(ASRService.removeFillerWords(spoken), spoken, "The fixture must be cleanable")
        let suite = "FileTranscriptionText.\(UUID().uuidString)"
        let backing = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { backing.removePersistentDomain(forName: suite) }
        let history = FileTranscriptionHistoryStore(defaults: PrivateProfileDefaults(guestDefaults: backing))
        try await self.withTranscription(frameCount: 16_000, recognized: spoken, history: history) { result, _ in
            XCTAssertEqual(result.text, spoken)
            XCTAssertEqual(history.entries.map(\.text), [spoken])
        }
    }

    func testFilesAtOrAboveOneSecondAreNotPadded() async throws {
        for frameCount in [16_000, 16_001] {
            try await self.withTranscription(frameCount: frameCount) { result, provider in
                XCTAssertEqual(provider.inputs.count, 1, "Source frames: \(frameCount)")
                let input = try XCTUnwrap(provider.inputs.first)
                XCTAssertEqual(input, Array(repeating: 0.25, count: frameCount))
                XCTAssertEqual(result.duration, Double(frameCount) / 16_000, accuracy: 0.0001)
            }
        }
    }

    func testSubsecondTailAfterFullChunkStillReachesProvider() async throws {
        let fullChunkFrames = 20 * 60 * 16_000
        try await self.withTranscription(frameCount: fullChunkFrames + 4000) { result, provider in
            XCTAssertEqual(provider.inputs.count, 2)
            guard provider.inputs.count == 2 else { return }
            XCTAssertEqual(provider.inputs[0].count, fullChunkFrames)
            XCTAssertTrue(provider.inputs[0].allSatisfy { $0 == 0.25 })
            XCTAssertEqual(
                provider.inputs[1],
                Array(repeating: 0.25, count: 4000) + Array(repeating: 0, count: 12_000)
            )
            XCTAssertEqual(result.duration, 1200.25, accuracy: 0.0001)
        }
    }

    /// Pichi: a long file reaches the model in pieces, and the times of its words count from its beginning. The transcript
    /// also finds its file again, to play it from a word.
    func testTheWordsOfALongFileKeepTheirTimes() async throws {
        let history = FileTranscriptionHistoryStore(defaults: PrivateProfileDefaults(guestDefaults: InMemoryTranscriptHistoryDefaults()))
        let words = [("please", 0.1), ("ask", 0.6), ("Vera", 1.1)].map { ASRWordTiming(text: $0, start: $1, end: $1 + 0.4) }
        try await self.withTranscription(
            frameCount: 20 * 60 * 16_000 + 32_000, recognized: "Please ask Vera.", words: words, history: history
        ) { result, provider in
            XCTAssertEqual(provider.inputs.count, 2)
            XCTAssertEqual(result.wordTimes, ["10 50 50 119900 50 50"])
            let entry = try XCTUnwrap(history.entries.first)
            XCTAssertEqual(entry.wordTimes, result.wordTimes)
            let last = (entry.text as NSString).range(of: "Vera", options: .backwards)
            let place = try XCTUnwrap(entry.times(ofSegment: nil).place(of: last))
            XCTAssertEqual(place.seconds, 1200.9, accuracy: 0.001)
            XCTAssertTrue(place.isExact)
            var isStale = false
            let bookmark = try XCTUnwrap(entry.sourceBookmark)
            let file = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, bookmarkDataIsStale: &isStale)
            XCTAssertEqual(file.lastPathComponent, "synthetic.wav")
            XCTAssertEqual(URL.resourceValues(forKeys: [.fileSizeKey], fromBookmarkData: bookmark)?.fileSize,
                           try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, "It knows its file from another one of this name")
        }
    }

    /// Pichi: of a model without times only the piece of the file is known. Both pieces say the same words here.
    func testAFileOfAModelWithoutTimesKeepsItsPiecesApart() async throws {
        let history = FileTranscriptionHistoryStore(defaults: PrivateProfileDefaults(guestDefaults: InMemoryTranscriptHistoryDefaults()))
        let frames = 20 * 60 * 16_000 + 32_000
        try await self.withTranscription(frameCount: frames, recognized: "Please ask Vera.", history: history) { result, provider in
            XCTAssertEqual(provider.inputs.count, 2)
            XCTAssertEqual(result.wordTimes, ["- - - 120000 - -"])
            XCTAssertEqual(history.entries.map(\.wordTimes), [result.wordTimes])
            let times = TranscriptWordTimes(result.text, stored: result.wordTimes.first, for: result.text, during: 0...result.duration)
            let first = try XCTUnwrap(times.place(of: NSRange(location: 0, length: 6)))
            XCTAssertEqual(first, .init(seconds: 0, isExact: false))
            let last = try XCTUnwrap(times.place(of: (result.text as NSString).range(of: "Vera", options: .backwards)))
            XCTAssertGreaterThan(last.seconds, 1199)
        }
    }

    /// Pichi: the times of the words come first. A model that has none can still tell when its phrases began.
    func testAModelTellsWhatItKnowsAboutTheTimes() {
        let phrases = [ASRSegmentTiming(text: "Let us start.", start: 0.5, end: 2), .init(text: "Please ask Vera.", start: 3, end: 5)]
        let words = [ASRWordTiming(text: "Let", start: 0.5, end: 0.7)]
        let result = ASRTranscriptionResult(text: "Let us start. Please ask Vera.", segmentTimings: phrases)
        XCTAssertEqual(result.heard(from: 10), [.init(text: "Let us start.", start: 10.5), .init(text: "Please ask Vera.", start: 13)])
        XCTAssertEqual(ASRTranscriptionResult(text: result.text, segmentTimings: phrases, wordTimings: words).heard(from: 10),
                       [.init(text: "Let", start: 10.5)])
        let silent = ASRTranscriptionResult(text: "Let us start.")
        XCTAssertEqual(silent.heard(), [.init(text: "Let us start.", start: nil)])
        XCTAssertNil(TranscriptWordTimes.stored(for: silent.text, heard: silent.heard()), "Nothing to keep beside a dictation")
        XCTAssertEqual(silent.heard(from: 1200), [.init(text: "Let us start.", start: 1200)], "A later piece of a long file begins there")
        XCTAssertEqual(TranscriptWordTimes.stored(for: result.text, heard: result.heard()), "50 - - 250 - -")
    }

    func testEmptyFileDoesNotCreatePaddedInference() async throws {
        try await self.withTranscription(frameCount: 0) { result, provider in
            XCTAssertTrue(provider.inputs.isEmpty)
            XCTAssertTrue(result.text.isEmpty)
            XCTAssertEqual(result.duration, 0)
        }
    }

    func testSubsecondSilenceIsPassedThroughWithoutChangingDuration() async throws {
        try await self.withTranscription(frameCount: 8000, sample: 0) { result, provider in
            XCTAssertEqual(provider.inputs.count, 1)
            let input = try XCTUnwrap(provider.inputs.first)
            XCTAssertEqual(input, Array(repeating: 0, count: 16_000))
            XCTAssertEqual(result.duration, 0.5, accuracy: 0.0001)
        }
    }

    #if arch(arm64)
    func testNemotronNativeFilePadsSubsecondInput() async throws {
        for mode in [NemotronProvider.Mode.offline, .streaming, .streaming320] {
            for frameCount in [1, 8000, 15_999] {
                try await self.withNemotronFile(mode: mode, frameCount: frameCount) { result, inputs in
                    XCTAssertEqual(inputs.count, 1, "Mode: \(mode), frames: \(frameCount)")
                    let input = try XCTUnwrap(inputs.first)
                    XCTAssertEqual(input, Array(repeating: 0.25, count: frameCount) + Array(repeating: 0, count: 16_000 - frameCount))
                    XCTAssertEqual(result.text, "chunk-1")
                }
            }
        }
    }

    func testNemotronNativeFileHandlesEmptyAndBoundaryInputs() async throws {
        for mode in [NemotronProvider.Mode.offline, .streaming, .streaming320] {
            for frameCount in [0, 16_000, 16_001] {
                try await self.withNemotronFile(mode: mode, frameCount: frameCount) { result, inputs in
                    XCTAssertEqual(inputs.count, frameCount == 0 ? 0 : 1)
                    XCTAssertEqual(inputs.flatMap { $0 }, Array(repeating: 0.25, count: frameCount))
                    XCTAssertEqual(result.text, frameCount == 0 ? "" : "chunk-1")
                }
            }
        }
    }

    func testNemotronNativeFileKeepsAudioAcrossBatches() async throws {
        for mode in [NemotronProvider.Mode.offline, .streaming, .streaming320] {
            try await self.withNemotronFile(mode: mode, frameCount: 244_000) { result, inputs in
                XCTAssertGreaterThan(inputs.count, 1)
                XCTAssertTrue(inputs.allSatisfy { $0.count >= 16_000 && $0.count <= 240_000 })
                XCTAssertEqual(inputs.flatMap { $0 }, Array(repeating: 0.25, count: 244_000))
                XCTAssertEqual(result.text, inputs.indices.map { "chunk-\($0 + 1)" }.joined(separator: " "))
            }
        }
    }

    func testNemotronNativeFileRequiresReadyProvider() async throws {
        for mode in [NemotronProvider.Mode.offline, .streaming, .streaming320] {
            let provider = NemotronProvider(mode: mode)
            do {
                _ = try await provider.transcribeFile(at: URL(fileURLWithPath: "/unused.wav"))
                XCTFail("A provider without loaded models must not transcribe")
            } catch {
                XCTAssertEqual((error as NSError).domain, "NemotronProvider")
                XCTAssertEqual(error.localizedDescription, "Nemotron provider is not ready.")
            }
        }
    }

    func testCancelledNemotronFileStopsAfterTheCurrentChunk() async throws {
        var chunks = 0
        do {
            try await self.withNemotronFile(mode: .offline, frameCount: 16_000 * 90, eachChunk: {
                chunks += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }) { _, _ in XCTFail("A cancelled file has no transcript") }
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(chunks, 1)
    }

    private func withNemotronFile(
        mode: NemotronProvider.Mode,
        frameCount: Int,
        eachChunk: () -> Void = {},
        check: (ASRTranscriptionResult, [[Float]]) throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NemotronFileAudio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("synthetic.wav")
        try Self.writeAudio(to: fileURL, frameCount: frameCount, sample: 0.25)
        var inputs: [[Float]] = []
        let result = try await NemotronProvider(mode: mode).transcribeFile(at: fileURL) { samples in
            inputs.append(samples)
            eachChunk()
            return "chunk-\(inputs.count)"
        }
        try check(result, inputs)
    }
    #endif

    private func withTranscription(
        frameCount: Int,
        sample: Float = 0.25,
        recognized: String = "",
        words: [ASRWordTiming] = [],
        history: FileTranscriptionHistoryStore? = nil,
        check: (TranscriptionResult, RecordingProvider) throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let keys = ["SelectedSpeechModel", "FileTranscriptionSpeakerLabelsEnabled"]
        let savedValues = keys.map { defaults.object(forKey: $0) }
        let settings = SettingsStore.shared
        settings.selectedSpeechModel = .whisperTiny
        settings.fileTranscriptionSpeakerLabelsEnabled = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileTranscriptionAudio-\(UUID().uuidString)", isDirectory: true)
        defer {
            for (key, value) in zip(keys, savedValues) {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("synthetic.wav")
        try Self.writeAudio(to: fileURL, frameCount: frameCount, sample: sample)

        let provider = RecordingProvider()
        provider.recognized = recognized
        provider.words = words
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.modelProvidersForTesting[.whisperTiny] = provider
        asr.isAsrReady = true
        let service = FileTranscriptionService(asrService: asr, historyStore: history)
        do {
            let result = try await service.transcribeFile(fileURL)
            // An empty transcript is still a result for the Local API; the page has to name it.
            XCTAssertEqual(service.error, recognized.isEmpty ? AppLocalization.text("No speech was recognized in this file.") : nil)
            XCTAssertEqual(service.currentFileURL, fileURL)
            XCTAssertFalse(service.isTranscribing)
            XCTAssertNil(asr.activeExclusiveActivity)
            try check(result, provider)
            await asr.shutdownForTermination()
        } catch {
            await asr.shutdownForTermination()
            throw error
        }
    }

    private static func writeAudio(to url: URL, frameCount: Int, sample: Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        let capacity: AVAudioFrameCount = 16_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity))
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: sample, count: Int(capacity))
        var remaining = frameCount
        while remaining > 0 {
            let count = min(Int(capacity), remaining)
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            remaining -= count
        }
    }
}
