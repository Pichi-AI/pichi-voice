import AVFoundation
import CryptoKit
import Foundation
import os
@testable import PichiVoiceMobile
import XCTest

/// A corrected word is known by its sound in the next recording. The sound is generated: every word is a few vowels of its own.
@MainActor
final class MobileWordSoundsTests: XCTestCase {
    func testACorrectedWordIsRecognizedByItsSoundInTheNextRecording() async throws {
        let fixture = try await MobileSoundFixture(for: self)
        let first = try await fixture.record([("вот", .other), ("брелм", .name), ("тут", .third)])
        let words = try await fixture.page(of: first)
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        XCTAssertEqual(words.paragraphs.map(\.text), ["вот GigaAM тут"])
        XCTAssertEqual(words.notice?.hasSound, true)
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["GigaAM"])
        let samples = await fixture.samples()
        XCTAssertEqual(samples, ["GigaAM": 1])

        // Said a little higher and slower, and written in a way that shares nothing with the first one.
        let second = try await fixture.record([("шуфц", .other), ("вымпрс", .nameAgain), ("тут", .third)])
        let corrected = try await fixture.finish(second)
        XCTAssertEqual(corrected, ["шуфц", "GigaAM", "тут"], "Another unknown word stays as it was heard")

        // One undo step, as if the person had corrected it.
        _ = try await fixture.services.meetingSessionCoordinator.undoTranscriptCorrection(sessionID: second.id)
        let restored = try await fixture.texts(of: second.id)
        XCTAssertEqual(restored, ["шуфц", "вымпрс", "тут"])
    }

    func testAnOrdinaryWordThatSoundsTheSameIsNeverReplaced() async throws {
        let fixture = try await MobileSoundFixture(for: self)
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        let next = try await fixture.record([("молоко", .name), ("Молоко", .nameAgain), ("milk", .name), ("брелмк", .third)])
        let texts = try await fixture.finish(next)
        XCTAssertEqual(texts, ["молоко", "Молоко", "milk", "брелмк"])
    }

    /// There is a list of existing words for Russian alone. Of other languages the spelling checker of the device knows some.
    func testOrdinaryWordsOfOtherLanguagesAreNeverReplaced() async throws {
        let fixture = try await MobileSoundFixture(for: self)
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        for (text, said, languageCode) in [
            ("Мені сьогодні лікар виписав новий рецепт і краватка тут", "краватка", "auto"),
            ("Мені сьогодні лікар виписав новий рецепт і краватка тут", "краватка", "uk"),
            ("Здравейте аз търся една синя вратовръзка за моя баща", "вратовръзка", "auto"),
            ("Ich möchte heute gerne eine neue Kartoffel für meine Mutter kaufen", "Kartoffel", "auto"),
            ("Ich möchte heute gerne eine neue Kartoffel für meine Mutter kaufen", "kaufen", "auto"),
        ] {
            let heard = text.split(separator: " ").map(String.init)
            let session = try await fixture.record(heard.map { ($0, $0 == said ? .name : .third) }, languageCode: languageCode)
            let texts = try await fixture.finish(session)
            XCTAssertEqual(texts, heard, languageCode)
        }
    }

    func testCorrectionsOfOneWordAddUpAndUndoTakesBackOnlyItsOwnSample() async throws {
        let fixture = try await MobileSoundFixture(for: self)
        let first = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: first)
        await first.settle()
        let second = try await fixture.page(of: fixture.record([("вымпрс", .nameAgain)]))
        try fixture.correct("вымпрс", to: "GigaAM", on: second)
        await second.settle()
        XCTAssertEqual(fixture.dictionary.words.count, 1, "One word with two samples")
        var samples = await fixture.samples()
        XCTAssertEqual(samples, ["GigaAM": 2])

        second.undoNotice()
        await second.settle()
        XCTAssertEqual(second.paragraphs.map(\.text), ["вымпрс"])
        samples = await fixture.samples()
        XCTAssertEqual(samples, ["GigaAM": 1])
        XCTAssertEqual(fixture.dictionary.words.map(\.replacement), ["GigaAM"])

        first.undoNotice()
        await first.settle()
        samples = await fixture.samples()
        XCTAssertEqual(samples, [:], "Text, spelling and sound are gone together")
        XCTAssertTrue(fixture.dictionary.words.isEmpty)
    }

    func testNoSoundIsKeptWhenItMayNotBeSaved() async throws {
        let cases: [(name: String, isKept: Bool, change: (MobileSoundFixture, inout MeetingSession) -> Void)] = [
            ("Nothing forbids it", true, { _, _ in }),
            ("Saving sound is off", false, { fixture, _ in fixture.settings.meetingSaveAudio = false }),
            ("The recording keeps no sound", false, { _, session in session.audioStorageMode = .memoryOnly }),
            ("The sound was deleted", false, { _, session in session.retention.audioDeletedAt = Date() }),
            ("Private words are hidden", false, { _, session in session.piiRedactionEnabled = true }),
            ("Voices are masked", false, { _, session in session.maskSavedVoices = true }),
        ]
        for (name, isKept, change) in cases {
            let fixture = try await MobileSoundFixture(for: self)
            var session = try await fixture.record([("брелм", .name)])
            let directory = try await fixture.store.existingSessionDirectory(for: session.id)
            change(fixture, &session)
            let sample = try await fixture.dictionary.keepSound(
                fixture.lesson(heard: "брелм", written: "GigaAM"), of: session.transcriptSegments, in: session, directory: directory
            )
            XCTAssertEqual(sample != nil, isKept, name)
            let samples = await fixture.samples()
            XCTAssertEqual(samples, isKept ? ["GigaAM": 1] : [:], name)
        }
    }

    func testTheSoundFollowsTheWordInTheDictionary() async throws {
        let fixture = try await MobileSoundFixture(for: self)
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        let word = try XCTUnwrap(fixture.dictionary.words.first)
        try fixture.dictionary.change(word.id, to: "GigaAM Pro")
        var samples = await fixture.samples()
        XCTAssertEqual(samples, ["GigaAM Pro": 1])
        try fixture.dictionary.remove(word.id)
        samples = await fixture.samples()
        XCTAssertEqual(samples, [:])
    }

    /// iPadOS ends an app in the background when one thread is busy for more than 9 of 15 seconds.
    func testLongWorkRestsLongerThanItWorks() async {
        let rests = Rests(), time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        var work = MobileWorkPortions(length: .milliseconds(10), now: { time.withLock { $0 } }) { delay in
            await rests.add(delay)
            time.withLock { $0 = $0.advanced(by: delay) }
        }
        var goesOn = await work.next { true }
        var all = await rests.all
        XCTAssertTrue(goesOn)
        XCTAssertTrue(all.isEmpty, "Short work needs no rest")
        time.withLock { $0 = $0.advanced(by: .milliseconds(20)) }
        goesOn = await work.next { true }
        all = await rests.all
        XCTAssertTrue(goesOn)
        XCTAssertEqual(all, [.milliseconds(40)])
        time.withLock { $0 = $0.advanced(by: .milliseconds(9)) }
        goesOn = await work.next { true }
        all = await rests.all
        XCTAssertTrue(goesOn)
        XCTAssertEqual(all, [.milliseconds(40)], "Each portion is counted anew")
        time.withLock { $0 = $0.advanced(by: .milliseconds(1)) }
        goesOn = await work.next { false }
        all = await rests.all
        XCTAssertFalse(goesOn)
        XCTAssertEqual(all, [.milliseconds(40), .milliseconds(20)])
    }

    func testTheSearchStopsForANewRecordingAndIsDoneAfterIt() async throws {
        let fixture = try await MobileSoundFixture(for: self, portions: { .init(length: .zero) { _ in } })
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        let next = try await fixture.record([("вымпрс", .nameAgain), ("тут", .third)])
        var isBusy = true
        let dictionary = fixture.dictionary
        let corrections = MobileSoundCorrections(
            coordinator: fixture.services.meetingSessionCoordinator, store: fixture.store, dictionary: { dictionary }, isBusy: { isBusy }
        )
        corrections.resume(with: next.id)
        await corrections.settle()
        var texts = try await fixture.texts(of: next.id)
        XCTAssertEqual(texts, ["вымпрс", "тут"])
        isBusy = false
        corrections.resume()
        await corrections.settle()
        texts = try await fixture.texts(of: next.id)
        XCTAssertEqual(texts, ["GigaAM", "тут"])
    }

    func testAWordThePersonCorrectsDuringTheSearchLosesNoneOfTheOthers() async throws {
        let meanwhile = Meanwhile()
        let fixture = try await MobileSoundFixture(for: self, portions: { .init(length: .zero) { _ in await meanwhile.happen() } })
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        let next = try await fixture.record([("вымпрс", .nameAgain), ("шуфц", .nameAgain), ("тут", .third)])
        let coordinator = fixture.services.meetingSessionCoordinator, row = next.transcriptSegments[0]
        var failure: Error?
        meanwhile.event = {
            do {
                _ = try await coordinator.correctTranscriptWords(
                    sessionID: next.id, edits: [.init(segmentID: row.id, expectedText: row.text, text: "вымпел")], expectedOwnership: .guest
                )
            } catch { failure = error }
        }
        let texts = try await fixture.finish(next)
        XCTAssertNil(failure)
        XCTAssertNil(meanwhile.event, "The person was quicker than the search")
        XCTAssertEqual(texts, ["вымпел", "GigaAM", "тут"])
    }

    func testOnlyARecordingThatHasJustEndedIsSearched() {
        let id = UUID()
        XCTAssertNil(MobileSoundCorrections.finished(from: .idle, to: .completed(id)), "Read again at launch")
        XCTAssertNil(MobileSoundCorrections.finished(from: .completed(id), to: .completed(id)))
        XCTAssertNil(MobileSoundCorrections.finished(from: .stopping(id), to: .idle))
        XCTAssertEqual(MobileSoundCorrections.finished(from: .stopping(id), to: .completed(id)), id)
    }

    /// The cost behind the text of a long recording, printed for the report. It depends on the device, so no limit is asserted.
    func testAHundredUnknownWordsTakeMeasurableTime() async throws {
        // Only the work counts here, not its rests.
        let fixture = try await MobileSoundFixture(for: self, portions: { .init { _ in } })
        let words = try await fixture.page(of: fixture.record([("брелм", .name)]))
        try fixture.correct("брелм", to: "GigaAM", on: words)
        await words.settle()
        let long = try await fixture.record((0..<100).map { ("брелмк", $0 == 50 ? .nameAgain : .third) })
        let start = ContinuousClock.now
        let texts = try await fixture.finish(long)
        print("MobileWordSounds: 100 unknown words in \(ContinuousClock.now - start)")
        XCTAssertEqual(texts.filter { $0 == "GigaAM" }.count, 1)
        XCTAssertEqual(texts[50], "GigaAM")
    }
}

private actor Rests {
    private(set) var all: [Duration] = []

    func add(_ rest: Duration) { self.all.append(rest) }
}

/// Something that happens once, while the search rests for the first time.
@MainActor
private final class Meanwhile {
    var event: (() async -> Void)?

    func happen() async {
        let event = self.event
        self.event = nil
        await event?()
    }
}

@MainActor
private final class MobileSoundFixture {
    enum Sound {
        case name, nameAgain, other, third

        /// Two resonances for each of the vowels, the pitch of the voice and the length of a vowel.
        var voice: (vowels: [(Double, Double)], pitch: Double, length: Double) {
            let name: [(Double, Double)] = [(300, 2300), (700, 1200), (300, 800), (600, 1800)]
            return switch self {
            case .name: (name, 120, 0.15)
            case .nameAgain: (name, 128, 0.165)
            case .other: ([(700, 1100), (300, 700), (650, 1700), (280, 2400)], 120, 0.15)
            case .third: ([(450, 900), (450, 2000), (750, 1300)], 120, 0.2)
            }
        }

        var samples: [Float] {
            let voice = self.voice, rate = 16_000.0
            return voice.vowels.flatMap { first, second -> [Float] in
                (0..<Int(voice.length * rate)).map { index in
                    let time = Double(index) / rate
                    var value = 0.0, harmonic = voice.pitch
                    while harmonic < 7000 {
                        let level = exp(-pow((harmonic - first) / 120, 2)) + 0.6 * exp(-pow((harmonic - second) / 180, 2)) + 0.01
                        value += level * sin(2 * .pi * harmonic * time)
                        harmonic += voice.pitch
                    }
                    return Float(value * 0.08)
                }
            }
        }
    }

    let services: AppServices
    let settings: SettingsStore
    let dictionary: MobileWordDictionary
    let store: MeetingSessionStore
    let folder: URL
    private let pronunciations: PronunciationDictionaryStore

    init(for test: XCTestCase, portions: @escaping @Sendable () -> MobileWorkPortions = { .init() }) async throws {
        let name = "MobileSoundFixture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        test.addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let settings = SettingsStore(defaults: defaults)
        settings.meetingSaveAudio = true
        let pronunciations = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("pronunciations.json"))
        let dictionary = MobileWordDictionary(
            folder: root.appendingPathComponent("Dictionaries"), settings: settings, sounds: MobileWordSounds(store: pronunciations, portions: portions)
        )
        let store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        self.services = AppServices(store: store, settings: settings, wordDictionary: { dictionary })
        self.folder = root
        self.settings = settings
        self.dictionary = dictionary
        self.store = store
        self.pronunciations = pronunciations
    }

    /// How many samples each word has.
    func samples() async -> [String: Int] {
        await self.dictionary.sounds.settle()
        let profiles = await self.pronunciations.profiles(modelKey: MobileWordSounds.modelKey)
        return Dictionary(uniqueKeysWithValues: profiles.map { ($0.label, $0.enrollments.count) })
    }

    func lesson(heard: String, written: String) async throws -> MobileWordDictionary.Lesson {
        let lesson = try await self.dictionary.learn(
            .init(heard: heard, shown: heard, written: written), in: nil, languageCode: "ru", isRussian: true
        )
        return try XCTUnwrap(lesson)
    }

    /// Every word has a second, with silence around it.
    private func session(_ words: [(String, Sound)], languageCode: String) -> MeetingSession {
        var session = MeetingSession(
            configuration: .init(
                mode: .inRoom, title: "Synthetic sound", languageCode: languageCode,
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"), audioStorageMode: .retainedFiles, speakerLabelsEnabled: false
            ),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        let chunk = MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: "tracks/synthetic.caf", presentationStart: .init(value: 0, timescale: 16_000),
            presentationEnd: .init(value: Int64(words.count * 16_000), timescale: 16_000), discontinuities: [], sha256: "", byteCount: 0,
            finalizationState: .finalized
        )
        let track = MeetingAudioTrack(
            id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
            timebase: session.timebase, health: .waiting, chunks: [chunk]
        )
        session.audioTracks = [track]
        session.transcriptSegments = words.enumerated().map { index, word in
            let start = Int64(index * 1000 + 200), length = Int64(word.1.samples.count / 16)
            var row = MeetingTranscriptSegment(
                id: UUID(), start: .init(value: start, timescale: 1000), end: .init(value: start + length, timescale: 1000),
                sourceTrackID: track.id, speakerID: nil, text: word.0, revision: 0, status: .final, overlap: .none, completeness: .complete
            )
            row.nativePrecision = .word
            return row
        }
        session.state = .completed
        session.transcriptIsComplete = true
        session.endedAt = session.startedAt.addingTimeInterval(Double(words.count))
        return session
    }

    func record(_ words: [(String, Sound)], languageCode: String = "ru") async throws -> MeetingSession {
        var session = self.session(words, languageCode: languageCode)
        let file = self.folder.appendingPathComponent("\(session.id).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(words.count * 16_000)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<(words.count * 16_000) { channel[index] = 0 }
        for (index, word) in words.enumerated() {
            for (offset, sample) in word.1.samples.enumerated() { channel[index * 16_000 + 3200 + offset] = sample }
        }
        try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        let data = try Data(contentsOf: file)
        session.audioTracks[0].chunks[0].sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        session.audioTracks[0].chunks[0].byteCount = Int64(data.count)
        try await self.store.create(session)
        let place = try await self.store.sessionDirectory(for: session.id).appendingPathComponent("tracks/synthetic.caf")
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: file, to: place)
        let saved = try await self.store.load(id: session.id)
        return try XCTUnwrap(saved)
    }

    func page(of session: MeetingSession) async throws -> MobileTranscriptWords {
        let store = self.store
        return try await MobileTranscriptWords(
            MeetingTranscriptExporter.readingParagraphs(for: session), of: session,
            coordinator: self.services.meetingSessionCoordinator, dictionary: self.dictionary,
            directory: { try? await store.existingSessionDirectory(for: $0) }
        ) { _ in }
    }

    func correct(_ word: String, to text: String, on words: MobileTranscriptWords) throws {
        let paragraph = try XCTUnwrap(words.paragraphs.first { $0.text.contains(word) })
        words.correct(word, at: (paragraph.text as NSString).range(of: word), of: paragraph.id, to: text)
    }

    /// What happens once the text of a recording is ready.
    func finish(_ session: MeetingSession) async throws -> [String] {
        let corrections = try XCTUnwrap(self.services.soundCorrections)
        corrections.resume(with: session.id)
        await corrections.settle()
        return try await self.texts(of: session.id)
    }

    func texts(of id: MeetingSessionID) async throws -> [String] {
        let saved = try await self.store.load(id: id)
        return try XCTUnwrap(saved).transcriptSegments.map(\.text)
    }
}
