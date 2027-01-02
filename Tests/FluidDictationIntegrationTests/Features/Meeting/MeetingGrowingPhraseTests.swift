import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Drafts of a long phrase hear only its end. The words around every seam, the order of the last
/// words and the finished text are checked against a recognizer with a known script.
@MainActor
final class MeetingGrowingPhraseTests: XCTestCase {
    private static let twoSentences = "раз два три четыре пять шесть семь восемь. Девять десять одиннадцать двенадцать "
        + "тринадцать четырнадцать"

    // MARK: - How often a phrase is recognized

    func testAReadingAppGetsNewWordsSoonerButNeverWithoutARestForTheDevice() async throws {
        var phrase = MeetingGrowingPhrase()
        XCTAssertEqual(phrase.samplesBeforeNextPass(.wholePhrase), 48_000)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.calm), 48_000)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.reader), 12_000)

        let script = Script("раз два три четыре пять шесть", secondsPerWord: 0.5)
        script.secondsPerSpokenSecond = 0.3
        _ = try await script.pass(over: 3, of: &phrase, policy: .reader)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.reader), Int(2 * 0.9 * 16_000), "Twice the time of the last pass")
        script.secondsPerSpokenSecond = 1
        _ = try await script.pass(over: 3, of: &phrase, policy: .reader)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.reader), 48_000, "A slow device never waits longer than before")
    }

    func testAHotDeviceAnUnprovenModelOrLowPowerModeStopsHurrying() {
        for savesPower in [true, false] {
            for state in [ProcessInfo.ThermalState.nominal, .fair] {
                for keepsUp in [true, false] {
                    XCTAssertEqual(MeetingGrowingPhrasePolicy.forDevice(isRead: true, keepsUp: keepsUp, savesPower: savesPower, thermalState: state), .reader)
                }
                XCTAssertEqual(MeetingGrowingPhrasePolicy.forDevice(isRead: false, keepsUp: true, savesPower: savesPower, thermalState: state),
                               savesPower ? .calm : .screen)
                XCTAssertEqual(MeetingGrowingPhrasePolicy.forDevice(isRead: false, keepsUp: false, savesPower: savesPower, thermalState: state), .calm)
            }
            for state in [ProcessInfo.ThermalState.serious, .critical] {
                for isRead in [true, false] {
                    XCTAssertEqual(MeetingGrowingPhrasePolicy.forDevice(isRead: isRead, keepsUp: true, savesPower: savesPower, thermalState: state), .calm)
                }
            }
        }
    }

    func testTheScreenGetsNewWordsSoonAndTheDeviceRestsTwiceAsLongAsItWorks() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 0.5)
        var phrase = MeetingGrowingPhrase()
        XCTAssertEqual(phrase.samplesBeforeNextPass(.screen), 24_000)
        script.secondsPerSpokenSecond = 0.1
        _ = try await script.pass(over: 3, of: &phrase, policy: .screen)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.screen), 24_000, "A quick device rests too: the energy is the same for every pass")
        script.secondsPerSpokenSecond = 0.25
        _ = try await script.pass(over: 4, of: &phrase, policy: .screen)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.screen), 2 * 16_000, "Twice the time of the last pass")
        script.secondsPerSpokenSecond = 2
        _ = try await script.pass(over: 5, of: &phrase, policy: .screen)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.screen), 48_000)
        XCTAssertFalse(phrase.allowsDraft(.screen, endingRecording: false, isRead: false), "The model fell behind")
    }

    func testAModelProvesItsSpeedByItsOwnPasses() throws {
        let name = "recognizer-speed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let speed = MeetingRecognizerSpeed(defaults: defaults)
        XCTAssertNil(speed.speed(of: "heavy"))
        speed.measured(9, heard: 3, by: "heavy")
        XCTAssertNil(speed.speed(of: "heavy"), "One slow pass can come from other work of the device")
        speed.measured(10, heard: 20, by: "heavy")
        XCTAssertEqual(speed.speed(of: "heavy"), .slow)
        speed.measured(2.6, heard: 20, by: "light")
        XCTAssertEqual(speed.speed(of: "light"), .quick)
        speed.measured(0.9, heard: 0.5, by: "light")
        speed.measured(4, heard: 3, by: "light")
        speed.measured(0.5, heard: 4, by: "light")
        speed.measured(4, heard: 3, by: "light")
        XCTAssertEqual(speed.speed(of: "light"), .quick, "Two slow passes that do not follow each other")
        speed.measured(.nan, heard: 3, by: "light")
        speed.measured(4, heard: 0, by: "light")
        XCTAssertEqual(speed.speed(of: "light"), .quick)
        XCTAssertEqual(MeetingRecognizerSpeed(defaults: defaults).speed(of: "heavy"), .slow, "The next launch knows it")
        speed.measured(0.4, heard: 3, by: "heavy")
        XCTAssertEqual(speed.speed(of: "heavy"), .quick, "An update can make a model quick")
    }

    func testOnlyAScreenPassSlowerThanItsActualInputDefersDrafts() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        for cost in [0.999, 1.0, 1.001] {
            var phrase = MeetingGrowingPhrase()
            XCTAssertTrue(phrase.allowsDraft(.calm, endingRecording: false, isRead: false))
            script.secondsPerSpokenSecond = cost
            _ = try await script.pass(over: 3, of: &phrase, policy: .calm)
            XCTAssertEqual(phrase.allowsDraft(.calm, endingRecording: false, isRead: false), cost <= 1)
            XCTAssertFalse(phrase.allowsDraft(.calm, endingRecording: true, isRead: false))
            XCTAssertEqual(phrase.allowsDraft(.screen, endingRecording: true, isRead: false), cost <= 1,
                           "after Stop only a device that keeps up shows the last words before the definitive text")
            XCTAssertTrue(phrase.allowsDraft(.wholePhrase, endingRecording: false, isRead: false))
            XCTAssertTrue(phrase.allowsDraft(.reader, endingRecording: false, isRead: true))
        }

        var phrase = MeetingGrowingPhrase()
        script.secondsPerSpokenSecond = 0.2
        _ = try await script.pass(over: 4, of: &phrase, policy: .calm)
        script.secondsPerSpokenSecond = 1.01
        _ = try await script.pass(over: 7, of: &phrase, policy: .calm)
        XCTAssertGreaterThan(phrase.heardFrom, 0)
        XCTAssertLessThan(phrase.lastPassSeconds, 7)
        XCTAssertFalse(phrase.allowsDraft(.calm, endingRecording: false, isRead: false), "Only the tail was decoded")
    }

    func testAHotReaderCanJoinAndLeaveDuringASlowScreenWindow() async throws {
        let audience = MeetingLiveTextAudience()
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        script.secondsPerSpokenSecond = 3
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 3, of: &phrase, policy: .calm)
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            let policy = MeetingGrowingPhrasePolicy.forDevice(isRead: true, keepsUp: true, savesPower: false, thermalState: state)
            audience.isReading(now: 100)
            XCTAssertTrue(phrase.allowsDraft(policy, endingRecording: false, isRead: audience.isPresent(now: 101)))
            XCTAssertTrue(phrase.allowsDraft(policy, endingRecording: true, isRead: audience.isPresent(now: 129)))
            XCTAssertFalse(phrase.allowsDraft(policy, endingRecording: false, isRead: audience.isPresent(now: 130)))
        }
    }

    func testDeferredScreenPassKeepsOnlyTheFirstDueWholePrefix() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 3, of: &phrase, policy: .calm)
        XCTAssertTrue(phrase.deferScreenPass(at: 160_000))
        XCTAssertTrue(phrase.deferScreenPass(at: 164_000))
        let speech = script.speech
        let sound = speech.samples(12)
        var samples = sound
        let superseded = try await phrase.recoverPrefix(in: &samples, after: 164_000) { _ in
            XCTFail("A newer accepted observation must win")
            return (.init(text: ""), [])
        }
        XCTAssertNil(superseded)
        XCTAssertEqual(samples.count, sound.count)
        let recovered = try await phrase.recoverPrefix(in: &samples, after: 48_000) { prefix in
            XCTAssertTrue(prefix.elementsEqual(sound.prefix(160_000)))
            return speech.recognized(from: 0, until: 10)
        }
        XCTAssertEqual(recovered?.result.text, script.text(until: 10))
        XCTAssertEqual(samples.count, 160_000)
    }

    func testScreenKeepsTailDraftsToDiscoverAndFinishSentences() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        script.secondsPerSpokenSecond = 2
        _ = try await script.pass(over: 4, of: &phrase, policy: .calm)
        XCTAssertFalse(phrase.allowsDraft(.calm, endingRecording: false, isRead: false))
        XCTAssertFalse(phrase.deferScreenPass(at: 112_000), "The next draft may reveal a new sentence boundary")
        var samples = script.speech.samples(12)
        let recovered = try await phrase.recoverPrefix(in: &samples, after: 64_000) { _ in
            XCTFail("A tail draft cannot stand in for the whole phrase")
            return (.init(text: ""), [])
        }
        XCTAssertNil(recovered)
        _ = try await script.pass(over: 10, of: &phrase, policy: .calm)
        XCTAssertFalse(phrase.deferScreenPass(at: 176_000), "The next pass must finish the first sentence")
    }

    func testDeferredPrefixFailureKeepsAcceptedSamplesAndCancellationPropagates() async throws {
        var phrase = MeetingGrowingPhrase()
        XCTAssertTrue(phrase.deferScreenPass(at: 4))
        var samples: [Float] = [1, 2, 3, 4, 5]
        let failed = try await phrase.recoverPrefix(in: &samples, after: 2) { _ in
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        XCTAssertNil(failed)
        XCTAssertEqual(Array(samples.prefix(2)), [1, 2])
        samples.append(5)
        do {
            _ = try await phrase.recoverPrefix(in: &samples, after: 2) { _ in throw CancellationError() }
            XCTFail("Provider cancellation must leave the recognition loop")
        } catch is CancellationError {}
    }

    func testCancellationBeforeOrDuringDeferredRecoveryNeverReturnsText() async throws {
        for beforeCall in [true, false] {
            let recovery = Task {
                var phrase = MeetingGrowingPhrase()
                var samples: [Float] = [1, 2, 3, 4, 5]
                XCTAssertTrue(phrase.deferScreenPass(at: 4))
                if beforeCall { withUnsafeCurrentTask { $0?.cancel() } }
                _ = try await phrase.recoverPrefix(in: &samples, after: 2) { _ in
                    XCTAssertFalse(beforeCall, "Do not begin inference on a cancelled window")
                    withUnsafeCurrentTask { $0?.cancel() }
                    return (.init(text: "late"), [])
                }
            }
            do {
                try await recovery.value
                XCTFail("A cancelled window cannot publish a recovered prefix")
            } catch is CancellationError {}
        }
    }

    func testAReaderIsPresentForHalfAMinuteAfterItsLastSign() {
        let audience = MeetingLiveTextAudience()
        XCTAssertFalse(audience.isPresent(now: 100))
        audience.isReading(now: 100)
        XCTAssertTrue(audience.isPresent(now: 100))
        XCTAssertTrue(audience.isPresent(now: 129))
        XCTAssertFalse(audience.isPresent(now: 130))
        audience.isReading(now: 131)
        XCTAssertTrue(audience.isPresent(now: 140))
    }

    func testDraftsGoOnInTheBackgroundOnlyForAReader() async {
        let audience = MeetingLiveTextAudience()
        for isOnScreen in [true, false] {
            let wanted = await audience.wantsDrafts(now: 100) { isOnScreen }
            XCTAssertEqual(wanted, isOnScreen)
        }
        audience.isReading(now: 100)
        let forReader = await audience.wantsDrafts(now: 101) { XCTFail("A reader needs no screen"); return false }
        XCTAssertTrue(forReader)
        let afterReader = await audience.wantsDrafts(now: 130) { false }
        XCTAssertFalse(afterReader)
    }

    func testAnOlderDeviceInLowPowerModeWaitsForThePhraseUnlessAnotherAppReads() async {
        let audience = MeetingLiveTextAudience()
        XCTAssertTrue(audience.waitsForPhrases(now: 100, savesPower: true, isOlderDevice: true))
        XCTAssertFalse(audience.waitsForPhrases(now: 100, savesPower: false, isOlderDevice: true))
        XCTAssertFalse(audience.waitsForPhrases(now: 100, savesPower: true, isOlderDevice: false), "A newer chip has cheap drafts")
        let onScreen = await audience.wantsDrafts(now: 100, savesPower: true) { true }
        XCTAssertEqual(onScreen, !MeetingLiveTextAudience.isOlderDevice)
        audience.isReading(now: 100)
        XCTAssertFalse(audience.waitsForPhrases(now: 101, savesPower: true, isOlderDevice: true))
        let read = await audience.wantsDrafts(now: 101, savesPower: true) { false }
        XCTAssertTrue(read)
        XCTAssertTrue(audience.waitsForPhrases(now: 130, savesPower: true, isOlderDevice: true), "The reader has gone")
    }

    // MARK: - What a draft hears

    func testAQuickDeviceAlwaysHearsTheWholePhrase() async throws {
        let script = Script("раз два три четыре пять шесть семь восемь девять десять", secondsPerWord: 1)
        script.secondsPerSpokenSecond = 0.03
        var phrase = MeetingGrowingPhrase()
        for seconds in [4.0, 7, 10] {
            let text = try await script.pass(over: seconds, of: &phrase, policy: .reader)
            XCTAssertEqual(text, script.text(until: seconds))
        }
        XCTAssertEqual(script.heardSeconds, [4, 7, 10])
        XCTAssertEqual(phrase.heardFrom, 0)
    }

    func testAWholePhrasePolicyNeverHearsOnlyTheEnd() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in [4.0, 7, 10, 13] { _ = try await script.pass(over: seconds, of: &phrase, policy: .wholePhrase) }
        let text = try await script.pass(over: 14, of: &phrase, policy: .wholePhrase, isFinal: true)
        XCTAssertEqual(script.heardSeconds, [4, 7, 10, 13, 14])
        XCTAssertEqual(text, script.text(until: 14))
    }

    func testDraftsOfALongPhraseHearOnlyItsEndAndKeepEveryWordOnce() async throws {
        let script = Script("Сегодня мы говорим про эффективность, безопасность и дозировку. Потом про цену и про то, "
            + "как часто пациенты забывают принять таблетку утром", secondsPerWord: 0.8)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 16, by: 1) {
            let pass = try await script.pass(over: seconds, of: &phrase, policy: .reader)
            XCTAssertEqual(pass, script.text(until: seconds), "after \(seconds) s")
        }
        XCTAssertEqual(script.heardSeconds.first, 4)
        XCTAssertTrue(script.heardSeconds.dropFirst().allSatisfy { $0 <= 4 }, "three seconds of known speech and one new: \(script.heardSeconds)")
        XCTAssertGreaterThan(phrase.heardFrom, 12 * 16_000)
    }

    func testAWordCutByTheStartOfADraftKeepsItsKnownForm() async throws {
        // No pause anywhere: the draft must begin inside a word, which the recognizer mishears.
        let script = Script("параллелепипедами неэффективность противопоказания взаимодействия", secondsPerWord: 1.6, gap: 0)
        script.speech.mishearsCutWords = true
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 4.8, of: &phrase, policy: .reader)
        let text = try await script.pass(over: 6.4, of: &phrase, policy: .reader)
        XCTAssertGreaterThan(phrase.heardFrom, 0)
        XCTAssertEqual(text, "параллелепипедами неэффективность противопоказания взаимодействия")
    }

    func testTimesOfJoinedWordsCountFromTheBeginningOfThePhrase() async throws {
        let script = Script("раз два три четыре пять шесть семь восемь", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.words(over: 5, of: &phrase, policy: .reader)
        let words = try await script.words(over: 8, of: &phrase, policy: .reader)
        XCTAssertEqual(words.map(\.text), ["раз", "два", "три", "четыре", "пять", "шесть", "семь", "восемь"])
        for (index, word) in words.enumerated() {
            XCTAssertEqual(word.start, Double(index), accuracy: 0.001)
            XCTAssertEqual(word.end, Double(index) + 0.8, accuracy: 0.001)
        }
        XCTAssertEqual(words.first?.timingProvenance?.sourceWindowID, "script")
        let scoped = try XCTUnwrap(words.last?.timingProvenance?.sourceWindowID)
        XCTAssertTrue(scoped.hasPrefix("from:") && scoped.hasSuffix("/script"), "two passes must not claim the same native word: \(scoped)")
    }

    func testADraftThatHearsNothingKeepsTheKnownText() async throws {
        let script = Script("раз два три четыре пять шесть", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 5, of: &phrase, policy: .reader)
        script.speech.isDeaf = true
        let text = try await script.pass(over: 6, of: &phrase, policy: .reader)
        XCTAssertGreaterThan(phrase.heardFrom, 0)
        XCTAssertEqual(text, "раз два три четыре пять")
    }

    func testTextsWithoutACommonWordMeetAtTheQuietPlace() async throws {
        let script = Script("раз два три четыре пять шесть", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 5, of: &phrase, policy: .reader)
        script.speech.hears = ["четыре": "сорок", "пять": "опять", "шесть": "шерсть"]
        let text = try await script.pass(over: 6, of: &phrase, policy: .reader)
        XCTAssertTrue((44_800...48_000).contains(phrase.heardFrom), "the pause after the third word: \(phrase.heardFrom)")
        XCTAssertEqual(text, "раз два три сорок опять шерсть")
    }

    func testTheSameWordSaidQuicklyIsNeitherDoubledNorLost() async throws {
        for period in [0.2, 0.25, 0.28] {
            let script = Script(Array(repeating: "да", count: Int(10 / period)).joined(separator: " "), secondsPerWord: period, gap: 0.05)
            var phrase = MeetingGrowingPhrase()
            for seconds in stride(from: 4.0, through: 9, by: 1) {
                let text = try await script.pass(over: seconds, of: &phrase, policy: .reader)
                XCTAssertEqual(text, script.text(until: seconds), "every \(period) s, after \(seconds) s")
            }
            XCTAssertGreaterThan(phrase.heardFrom, 0)
        }
    }

    func testAProviderWhoseWordsDoNotSpellItsTextIsNeverJoined() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        script.speech.textHasNoSpaces = true
        var phrase = MeetingGrowingPhrase()
        for seconds in [4.0, 7, 10, 13] { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        XCTAssertEqual(script.heardSeconds, [4, 7, 10, 13])
    }

    // MARK: - Finished sentences

    func testAFinishedSentenceIsNotHeardAgain() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase(), drafts: [String] = []
        for seconds in stride(from: 4.0, through: 12, by: 1) {
            let text = try await script.pass(over: seconds, of: &phrase, policy: .reader)
            XCTAssertEqual(text, script.text(until: seconds), "after \(seconds) s")
        }
        XCTAssertEqual(script.heardSeconds.filter { $0 > 4 }, [11], "once from its beginning, two seconds after its end")
        let text = try await script.pass(over: 14, of: &phrase, policy: .reader, isFinal: true) { drafts.append($0) }
        XCTAssertEqual(text, script.text(until: 14))
        XCTAssertEqual(drafts, [script.text(until: 14)], "a draft contains the finished sentence as well")
        let last = try XCTUnwrap(script.heardSeconds.last)
        XCTAssertTrue((10.1...11.2).contains(last), "the second sentence and four or five seconds before it: \(last)")
        XCTAssertFalse(phrase.isDrafted)
    }

    /// The passes of the screen follow each other so closely that two seconds would be all it ever hears.
    func testTheQuickScreenHearsMoreSpeechBeforeItSettlesASentence() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        for (policy, settled) in [(MeetingGrowingPhrasePolicy.reader, 11.0), (.screen, 14)] {
            var phrase = MeetingGrowingPhrase(), before = script.heardSeconds.count, whole: [Double] = []
            for seconds in stride(from: 4.0, through: 14, by: 1) {
                _ = try await script.pass(over: seconds, of: &phrase, policy: policy)
                if seconds > 4, script.heardSeconds[before...].contains(seconds) { whole.append(seconds) }
                before = script.heardSeconds.count
            }
            XCTAssertEqual(whole, [settled])
        }
    }

    func testAFinishedSentenceHasNoMistakesOfDraftsAndDoesNotChangeLater() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        script.speech.hears = ["семь": "семья"]
        for seconds in stride(from: 4.0, through: 10, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        script.speech.hears = [:]
        _ = try await script.pass(over: 11, of: &phrase, policy: .reader)
        // The last pass hears these two words once more, only to understand the next ones.
        script.speech.hears = ["семь": "семью", "восемь.": "восьмой", "десять": "десятка"]
        let text = try await script.pass(over: 14, of: &phrase, policy: .reader, isFinal: true)
        XCTAssertEqual(text, script.text(until: 14).replacingOccurrences(of: "десять", with: "десятка"))
    }

    func testAShortSentenceOrOneWithoutSpeechAfterItIsNotFinished() async throws {
        for (words, length) in [("раз два три четыре. Пять шесть семь восемь девять десять", 10.0), (Self.twoSentences, 9)] {
            let script = Script(words, secondsPerWord: 1)
            var phrase = MeetingGrowingPhrase()
            for seconds in stride(from: 4.0, to: length, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
            let text = try await script.pass(over: length, of: &phrase, policy: .reader, isFinal: true)
            XCTAssertEqual(text, script.text(until: length))
            XCTAssertEqual(script.heardSeconds.last, length, words)
        }
    }

    func testNewWordsDoNotWaitForTheLongPassOverAFinishedSentence() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 10, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        let usual = phrase.samplesBeforeNextPass(.reader)
        _ = try await script.pass(over: 11, of: &phrase, policy: .reader)
        XCTAssertEqual(phrase.lastPassSeconds, 2.2, accuracy: 0.001)
        XCTAssertEqual(phrase.samplesBeforeNextPass(.reader), usual)
    }

    func testWordsAfterAFinishedSentenceKeepTheirTimesAndIdentities() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 13, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        let words = try await script.words(over: 14, of: &phrase, policy: .reader, isFinal: true)
        XCTAssertEqual(words.count, 14)
        for (index, word) in words.enumerated() {
            XCTAssertEqual(word.start, Double(index), accuracy: 0.001)
            XCTAssertEqual(word.end, Double(index) + 0.8, accuracy: 0.001)
        }
        let identities = Set(words.map { "\($0.timingProvenance?.sourceWindowID ?? "")#\($0.timingProvenance?.sourceWordIndex ?? -1)" })
        XCTAssertEqual(identities.count, words.count)
        XCTAssertEqual(Set(words.compactMap(\.timingProvenance?.sourceWindowID)).count, 2, "one pass for each sentence")
    }

    func testAPartWithoutUsableWordsIsHeardOnceMoreInTheWholePhrase() async throws {
        // Whisper and Parakeet return a text without word times when one time is invalid, and
        // Whisper returns nothing at all for a text that it does not trust.
        for part in [Speech.Part.withoutTimes, .silent] {
            let script = Script(Self.twoSentences, secondsPerWord: 1)
            var phrase = MeetingGrowingPhrase(), drafts: [String] = []
            for seconds in stride(from: 4.0, through: 12, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
            script.speech.part = part
            let text = try await script.pass(over: 14, of: &phrase, policy: .reader, isFinal: true) { drafts.append($0) }
            XCTAssertEqual(text, script.text(until: 14), "\(part): no word may be lost after a finished sentence")
            XCTAssertEqual(script.heardSeconds.last, 14)
            XCTAssertEqual(script.heardSeconds.filter { $0 == 14 }.count, 1, "the whole phrase is heard once: \(script.heardSeconds)")
        }
    }

    func testAShortWordRightAfterAFinishedSentenceIsNeitherLostNorDoubled() async throws {
        // Quick talk without a pause between two sentences, and a pass that hears its words a little
        // earlier or later than the pass before: the quiet place alone would cut a word.
        let words = (1...28).map { "слово\($0)" } + ["конец.", "И"] + (1...16).map { "дальше\($0)" }
        for shift in [-0.25, -0.15, 0, 0.15, 0.25] {
            let script = Script(words.joined(separator: " "), secondsPerWord: 0.3, gap: 0.04)
            var phrase = MeetingGrowingPhrase()
            for seconds in stride(from: 4.0, through: 13, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
            script.speech.part = .shifted(shift)
            let text = try await script.pass(over: 14, of: &phrase, policy: .reader, isFinal: true)
            XCTAssertEqual(text, script.text(until: 14), "words move by \(shift) s")
            XCTAssertLessThan(try XCTUnwrap(script.heardSeconds.last), 14, "the finished sentence is not heard again")
        }
    }

    func testAPartThatMissesTheWordsAfterAFinishedSentenceIsHeardOnceMoreInTheWholePhrase() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 13, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        script.speech.part = .until(8)
        let text = try await script.pass(over: 13.5, of: &phrase, policy: .reader, isFinal: true)
        XCTAssertEqual(text, script.text(until: 13.5), "words that were already shown do not disappear")
        XCTAssertEqual(script.heardSeconds.last, 13.5)
    }

    func testADraftWithoutWordTimesEndsTheDraftsOfThisPhrase() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 11, by: 1) { _ = try await script.pass(over: seconds, of: &phrase, policy: .reader) }
        script.speech.part = .withoutTimes
        for seconds in [12.0, 13] {
            let text = try await script.pass(over: seconds, of: &phrase, policy: .reader)
            XCTAssertEqual(text, script.text(until: seconds))
            XCTAssertEqual(script.heardSeconds.last, seconds)
        }
        XCTAssertFalse(phrase.isDrafted)
    }

    // MARK: - The finished phrase

    func testTheFinishedPhraseIsHeardWholeAndItsLastWordsComeFirst() async throws {
        let script = Script("раз два три четыре пять шесть семь восемь", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase(), drafts: [String] = []
        _ = try await script.pass(over: 6, of: &phrase, policy: .reader)
        let text = try await script.pass(over: 8, of: &phrase, policy: .reader, isFinal: true) { drafts.append($0) }
        XCTAssertEqual(drafts, ["раз два три четыре пять шесть семь восемь"])
        XCTAssertEqual(text, "раз два три четыре пять шесть семь восемь")
        XCTAssertEqual(script.heardSeconds.count, 3)
        XCTAssertLessThan(script.heardSeconds[1], 6, "the last words do not wait for the whole phrase")
        XCTAssertEqual(script.heardSeconds[2], 8)
        XCTAssertEqual(phrase.heardFrom, 0)
    }

    /// Stop can cut a word, so also less new sound than a pause is heard before the whole phrase.
    func testAfterStopEveryLastWordComesBeforeTheWholePass() async throws {
        for (last, passes) in [(6.4, 3), (6.0, 2)] {
            let script = Script("раз два три четыре пять шесть семь восемь", secondsPerWord: 1)
            var phrase = MeetingGrowingPhrase(), drafts: [String] = []
            _ = try await script.pass(over: 4, of: &phrase, policy: .screen)
            _ = try await script.pass(over: 6, of: &phrase, policy: .screen)
            XCTAssertTrue(phrase.isDrafted)
            let text = try await script.pass(over: last, of: &phrase, policy: .screen, isFinal: true, endsRecording: true) {
                drafts.append($0)
            }
            XCTAssertEqual(drafts, [script.text(until: last)], "\(last)")
            XCTAssertEqual(text, script.text(until: last))
            XCTAssertEqual(script.heardSeconds.count, passes + 1, "nothing is heard twice only to be shown: \(script.heardSeconds)")
            XCTAssertEqual(script.heardSeconds.last, last, "the saved text still comes from the whole phrase")
            XCTAssertFalse(phrase.isDrafted)
        }
    }

    func testTheFinishedPhraseHasNoExtraDraftAfterOnlyAPause() async throws {
        let script = Script("раз два три четыре пять шесть", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase(), drafts = 0
        _ = try await script.pass(over: 6, of: &phrase, policy: .reader)
        _ = try await script.pass(over: 6.768, of: &phrase, policy: .reader, isFinal: true) { _ in drafts += 1 }
        XCTAssertEqual(drafts, 0)
        XCTAssertEqual(script.heardSeconds, [6, 6.768])
    }

    func testAnUnobservedTailGoesStraightToTheWholePass() async throws {
        let script = Script("раз два три четыре пять шесть семь восемь", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 6, of: &phrase, policy: .calm)
        let final = try await script.pass(over: 8, of: &phrase, policy: .calm, isFinal: true, wantsDraft: false) { _ in
            XCTFail("There is no listener for a draft")
        }
        XCTAssertEqual(script.heardSeconds, [6, 8])
        XCTAssertEqual(final, script.text(until: 8))
        XCTAssertFalse(phrase.isDrafted)
    }

    func testLosingTheListenerPreservesTheJoinAfterAFinishedSentence() async throws {
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        for seconds in stride(from: 4.0, through: 12, by: 1) {
            _ = try await script.pass(over: seconds, of: &phrase, policy: .reader)
        }
        let before = script.heardSeconds.count
        let final = try await script.pass(over: 14, of: &phrase, policy: .calm, isFinal: true, wantsDraft: false) { _ in
            XCTFail("The join does not publish an intermediate result")
        }
        XCTAssertEqual(script.heardSeconds.count - before, 2)
        XCTAssertLessThan(try XCTUnwrap(script.heardSeconds.last), 14)
        XCTAssertEqual(final, script.text(until: 14))
    }

    func testMistakesOfDraftsDoNotReachTheFinishedPhrase() async throws {
        let script = Script("раз два три четыре пять шесть семь восемь девять десять", secondsPerWord: 1)
        var phrase = MeetingGrowingPhrase()
        _ = try await script.pass(over: 5, of: &phrase, policy: .reader)
        script.speech.hears = ["шесть": "шерсть", "семь": "семья"]
        let draft = try await script.pass(over: 7, of: &phrase, policy: .reader)
        XCTAssertTrue(draft.contains("шерсть семья"), draft)
        script.speech.hears = [:]
        let text = try await script.pass(over: 10, of: &phrase, policy: .reader, isFinal: true)
        XCTAssertEqual(text, script.text(until: 10))
    }

    // MARK: - The recognition loop

    func testSlowScreenSkipsTheCoalescedDraftAndChargesBothRemainingPasses() async throws {
        let slow = try await self.replayWindow(frames: 276_800)
        XCTAssertEqual(slow.inputs, [48_000, 276_800])
        XCTAssertEqual(slow.cost, 2 * 10.08, accuracy: 0.001)
        let mac = try await self.replayWindow(frames: 276_800, policy: .wholePhrase)
        XCTAssertEqual(mac.inputs, [48_000, 208_000, 276_800])
        XCTAssertEqual(mac.cost, 3 * 10.08, accuracy: 0.001)
        let fast = try await self.replayWindow(frames: 276_800, secondsPerPass: 0.2)
        XCTAssertEqual(fast.inputs, mac.inputs, "An expensive previous window cannot slow a new recognizer")
        XCTAssertEqual(fast.cost, 0.6, accuracy: 0.001)
        let again = try await self.replayWindow(frames: 276_800)
        XCTAssertEqual(again.inputs, slow.inputs)
    }

    func testSlowScreenKeepsTheSentencePassAcrossSeveralUpdatesWhenTheFinalIsEmpty() async throws {
        // The first sentence ends at 7.8 s. A tail draft discovers it, then a whole
        // pass can back up the rejected final. A later draft alone must never win.
        let text = Self.twoSentences + " пятнадцать шестнадцать семнадцать восемнадцать девятнадцать двадцать"
        let speech = Speech(text, secondsPerWord: 1, gap: 0.2)
        for first in [3.25, 3.0] {
            let clock = Clock(secondsPerPass: 3.5)
            let recognizer = SlowRecognizer(speech, policy: .calm, longestPassWithSpeech: 13.75, clock: clock)
            let result = try await self.recognize(seconds: [first, 3.5, 3.5, 3.5, 3.5, 6 - first],
                with: recognizer,
                timing: MeetingPCMWindowComputeTiming(now: { clock.now }),
                waitsForLast: false)
            let inputs = await recognizer.heardFrames
            let accepted = Int((first + 10.5) * 16_000)
            XCTAssertTrue(inputs.contains(accepted), "\(inputs)")
            XCTAssertEqual(inputs.last, 320_000)
            XCTAssertTrue(result.previews.contains(speech.words.prefix(17).map(\.text).joined(separator: " ")))
            XCTAssertEqual(result.saved, [speech.words.prefix(13).map(\.text).joined(separator: " ")])
            XCTAssertEqual(result.coveredFrames, [accepted])
        }
    }

    func testSlowScreenDefersOnlyWhenTheLastPassCostCoversTheRemainingWindow() async throws {
        // At 13 s the window can still grow by 7 s. Keep the same 13 s of speech
        // whether recognized live or recovered after rejection of the final pass.
        let live = try await self.replayWindow(frames: 276_800, secondsPerPass: 6.999, acceptedFrames: 208_000)
        let deferred = try await self.replayWindow(frames: 276_800, secondsPerPass: 7, acceptedFrames: 208_000)
        XCTAssertEqual(live.inputs, [48_000, 208_000, 276_800])
        XCTAssertEqual(deferred.inputs, [48_000, 276_800, 208_000])
    }

    func testSlowScreenStillFinalizesEverySampleAcrossTheFifteenSecondBoundary() async throws {
        for frames in [239_999, 240_000, 240_001, 320_000] {
            let replay = try await self.replayWindow(frames: frames)
            XCTAssertEqual(replay.inputs, [48_000, frames])
        }
    }

    func testStopBeforeTheNextPreviewOrAtADeferredPrefixStillHearsTheEntireTail() async throws {
        let short = try await self.replayWindow(frames: 160_000)
        XCTAssertEqual(short.inputs, [48_000, 160_000])
        let marker = try await self.replayWindow(frames: 208_000)
        XCTAssertEqual(marker.inputs, [48_000, 208_000], "Stop added no PCM after the deferred prefix")
    }

    func testSlowScreenKeepsTheAcceptedPrefixAtItsOwnLengthWhenTheFinalIsEmpty() async throws {
        let replay = try await self.replayWindow(frames: 276_800, acceptedFrames: 48_000)
        XCTAssertEqual(replay.inputs, [48_000, 276_800, 208_000])
        XCTAssertEqual(replay.cost, 3 * 10.08, accuracy: 0.001)
        let marker = try await self.replayWindow(frames: 208_000, acceptedFrames: 48_000)
        XCTAssertEqual(marker.inputs, [48_000, 208_000], "Never repeat the rejected final itself")
        XCTAssertEqual(marker.cost, 2 * 10.08, accuracy: 0.001)
    }

    func testSlowNonemptyFirstPassKeepsLongerAcceptedPrefixWhenFinalIsEmpty() async throws {
        for frames in [239_999, 240_000, 240_001, 276_800] {
            let replay = try await self.replayWindow(frames: frames, acceptedFrames: 208_000)
            XCTAssertEqual(replay.inputs, [48_000, frames, 208_000])
            XCTAssertEqual(replay.cost, 3 * 10.08, accuracy: 0.001)
        }
    }

    func testDeferredPrefixDoesNotCarryIntoTheNextWindowOfTheSameSession() async throws {
        // Two nine-second windows. Only the first has a visible six-second preview.
        let speech = Speech((1...18).map { "word\($0)" }.joined(separator: " "), secondsPerWord: 1, gap: 0.25)
        let delivered = (0..<6).map { self.expectation(description: "PCM packet \($0)") }
        // At 6 s this cost covers the rest of even the maximum 20 s ASR window.
        let clock = Clock(secondsPerPass: 14)
        let recognizer = SlowRecognizer(speech,
            policy: .calm,
            longestPassWithSpeech: 6,
            clock: clock,
            visibleThrough: 12,
            expectedPrefixSource: speech.samples(9))
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("The test supplies ASR") },
            modelLocator: NoSpeakerModel(),
            ownerVoiceProfileSnapshot: nil)
        let track = UUID(), attempt = UUID()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 9,
            recognize: { window, offset in
                let epoch = MeetingAnalysisEpochID(trackID: track, ordinal: Int(offset * 16_000))
                let timing = MeetingPCMWindowComputeTiming(now: { clock.now })
                let phase = try await runtime.recognizeProgressivePCMPhase(
                    session: recognizer,
                    window: window,
                    offset: offset,
                    epoch: epoch,
                    attemptID: attempt,
                    timing: timing,
                    permitsIntermediateObservations: true,
                    preview: nil,
                    consumePCM: { samples, start in
                        XCTAssertEqual(samples.count, 48_000)
                        await recognizer.speak(Double(samples.count) / 16_000)
                        delivered[start / 48_000].fulfill()
                    })
                let output = try XCTUnwrap(phase.outputs.first)
                XCTAssertEqual(phase.boundedPCMSourceSampleCount, 144_000)
                XCTAssertEqual(output.sampleCount, offset == 0 ? 96_000 : 48_000)
                XCTAssertEqual(timing.computeSeconds, offset == 0 ? 42 : 28)
                return try runtime.pcmSpeechObservation(output: output,
                    epoch: epoch,
                    offset: offset,
                    duration: Double(output.sampleCount) / 16_000,
                    attemptID: attempt)
            },
            checkpoint: { _ in },
            failure: { XCTFail("Unexpected failure \($0)") })
        for (index, packet) in delivered.enumerated() {
            XCTAssertTrue(consumer.enqueue(try self.packet(of: speech, frames: 48_000, start: index * 48_000)))
            await fulfillment(of: [packet], timeout: 5)
        }
        try await consumer.finish()
        let inputs = await recognizer.heardFrames
        XCTAssertEqual(inputs, [48_000, 144_000, 96_000, 48_000, 144_000])
    }

    func testSlowEmptyFirstPassStillLetsTheNextPrefixBackUpARejectedFinal() async throws {
        // No word ends in the first three seconds. Only the thirteen-second pass hears speech.
        let replay = try await self.replayWindow(frames: 276_800, acceptedFrames: 208_000, secondsPerWord: 4)
        XCTAssertEqual(replay.inputs, [48_000, 208_000, 276_800])
    }

    func testSlowScreenSealsOnMeasuredSilenceWithoutAnExtraTailDraft() async throws {
        let replay = try await self.replayWindow(frames: 224_000, endsInPause: true)
        XCTAssertEqual(replay.inputs, [64_000, 224_000])
    }

    func testTheLoopPublishesJoinedDraftsAndSavesTheWholePass() async throws {
        let recognizer = SlowRecognizer(Speech("раз два три четыре пять шесть семь восемь", secondsPerWord: 1, gap: 0.2))
        let result = try await self.recognize(seconds: [4, 2, 2], with: recognizer)
        XCTAssertEqual(result.saved, ["раз два три четыре пять шесть семь восемь"])
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 4)
        XCTAssertEqual(heard.first, 4)
        XCTAssertEqual(heard.last, 8, "the saved text comes from the whole phrase")
        XCTAssertTrue(heard.dropFirst().dropLast().allSatisfy { $0 < 5 }, "drafts hear only the end: \(heard)")
        XCTAssertTrue(result.previews.contains("раз два три четыре пять шесть"), "\(result.previews)")
    }

    func testTheLoopHearsTheWholePhraseEvenWhenTheLastDraftCoveredAllOfIt() async throws {
        let recognizer = SlowRecognizer(Speech("раз два три четыре пять шесть", secondsPerWord: 1, gap: 0.2))
        // Everything was heard by the last draft, then the recording ends without new speech.
        let result = try await self.recognize(seconds: [4, 2], with: recognizer)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 3)
        XCTAssertEqual(heard.first, 4)
        XCTAssertLessThan(try XCTUnwrap(heard.dropFirst().first), 5)
        XCTAssertEqual(heard.last, 6)
        XCTAssertEqual(result.saved, ["раз два три четыре пять шесть"])
    }

    func testTheLoopSavesFinishedSentencesWithTheWordsAfterThem() async throws {
        let recognizer = SlowRecognizer(Speech(Self.twoSentences, secondsPerWord: 1, gap: 0.2))
        let result = try await self.recognize(seconds: [4, 2, 2, 2, 1, 1], with: recognizer)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 7, "\(heard)")
        XCTAssertEqual(heard.firstIndex(of: 11), 4, "the first sentence is over")
        XCTAssertLessThan(try XCTUnwrap(heard.last), 10, "its beginning is not heard again at the end")
        XCTAssertEqual(result.saved, ["раз два три четыре пять шесть семь восемь. Девять десять одиннадцать двенадцать"])
        XCTAssertEqual(result.coveredFrames, [192_000])
    }

    func testTextThatOnlyDraftsHeardIsNotSaved() async throws {
        // Everything longer than five seconds is refused: the last pass over the whole phrase too.
        let recognizer = SlowRecognizer(Speech("раз два три четыре пять шесть семь восемь", secondsPerWord: 1, gap: 0.2), longestPassWithSpeech: 5)
        let result = try await self.recognize(seconds: [4, 2, 2], with: recognizer)
        XCTAssertTrue(result.previews.contains("раз два три четыре пять шесть семь восемь"), "\(result.previews)")
        XCTAssertEqual(result.saved.last, "раз два три четыре", "the last text that comes from a pass over the whole phrase")
        XCTAssertEqual(result.coveredFrames, [64_000], "the rest is marked as not heard")
    }

    func testTheLastWordsOfALongPhraseAreShownBeforeItsWholePass() async throws {
        // The whole phrase of 5.5 s is refused, so its text can only come from the draft before it.
        // A pass that takes 0.7 s for 4 s of speech is slow enough for that draft.
        let recognizer = SlowRecognizer(Speech("раз два три четыре пять", secondsPerWord: 1, gap: 0.2),
            policy: .init(wait: 2...2, rest: 1, hearsOnlyTheEnd: true), longestPassWithSpeech: 5, passMilliseconds: 700)
        let result = try await self.recognize(seconds: [4, 1.5], with: recognizer, waitsForLast: false)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 3, "\(heard)")
        XCTAssertEqual(heard.last, 5.5)
        XCTAssertTrue(result.previews.contains("раз два три четыре пять"), "\(result.previews)")
        XCTAssertEqual(result.untilTheEnd.first, "раз два три четыре пять", "the screen learns that this is all the text")
        XCTAssertEqual(result.saved.last, "раз два три четыре")
    }

    func testStopJustAfterAWholeScreenPassSavesEvenTheWordInTheLastHundredMilliseconds() async throws {
        // The two lengths and the first pass cost were observed on a tablet.
        // The fourth word ends at 3.1 s, after the visible text and before Stop.
        let speech = Speech("one two three four", secondsPerWord: 0.8, gap: 0.1)
        let first = 48_421, last = 50_027
        for policy in [MeetingGrowingPhrasePolicy.screen, .reader] {
            let clock = Clock(secondsPerPass: 0.759)
            let timing = MeetingPCMWindowComputeTiming(now: { clock.now })
            let recognizer = SlowRecognizer(speech, policy: policy, clock: clock)
            let result = try await self.recognize(
                seconds: [Double(first) / 16_000, Double(last - first) / 16_000],
                with: recognizer,
                timing: timing,
                waitsForLast: false
            )
            let heard = await recognizer.heardFrames
            XCTAssertEqual(heard.first, first)
            XCTAssertEqual(heard.last, last)
            XCTAssertEqual(heard.count, policy == .screen ? 2 : 3, "Input lengths \(heard)")
            XCTAssertTrue(result.previews.contains("one two three"))
            XCTAssertEqual(result.saved, ["one two three four"])
            XCTAssertEqual(result.coveredFrames, [last])
        }
    }

    func testShortStopTailKeepsReadersDraftsAndTheNormalScreenCadence() async throws {
        var phrase = MeetingGrowingPhrase()
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        let samples = script.speech.samples(6.5)
        XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: [0], isRead: false))
        _ = try await script.pass(over: 4, of: &phrase, policy: .screen)
        for added in [0, 1, 7_999, 8_000] {
            let input = Array(samples.prefix(64_000 + added))
            XCTAssertEqual(phrase.allowsDraft(.screen, endingRecording: true, samples: input, isRead: false),
                           added == 0 || added >= 8_000)
            XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: input, isRead: true))
            XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: false, samples: input, isRead: false))
        }
        _ = try await script.pass(over: 6, of: &phrase, policy: .screen)
        XCTAssertTrue(phrase.isDrafted)
        for added in [0, 1, 7_999, 8_000] {
            let input = Array(samples.prefix(96_000 + added))
            XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: input, isRead: false))
            XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: input, isRead: true))
            XCTAssertTrue(phrase.allowsDraft(.reader, endingRecording: true, samples: input, isRead: false))
            XCTAssertFalse(phrase.allowsDraft(.calm, endingRecording: true, samples: input, isRead: false))
        }
    }

    func testShortStopStillDraftsAcrossAFinishedSentence() async throws {
        var phrase = MeetingGrowingPhrase()
        let script = Script(Self.twoSentences, secondsPerWord: 1)
        for seconds in stride(from: 4.0, through: 12, by: 1) {
            _ = try await script.pass(over: seconds, of: &phrase, policy: .reader)
        }
        XCTAssertTrue(phrase.isDrafted)
        var quiet = script.speech.samples(12.1)
        quiet.replaceSubrange((quiet.count - 8_000)..., with: repeatElement(Float.zero, count: 8_000))
        XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: quiet, isRead: false))
        let allowed = phrase.allowsDraft(.screen, endingRecording: true, samples: script.speech.samples(12.1), isRead: false)
        var drafts: [String] = []
        let final = try await script.pass(
            over: 12.1,
            of: &phrase,
            policy: .screen,
            isFinal: true,
            wantsDraft: allowed,
            endsRecording: true
        ) { drafts.append($0) }
        XCTAssertEqual(drafts, [script.text(until: 12.1)])
        XCTAssertEqual(final, script.text(until: 12.1))
        XCTAssertGreaterThan(phrase.heardFrom, 0)
    }

    func testShortStopAfterALongDraftShowsTheLastWordBeforeTheWholePass() async throws {
        let text = (1...19).map { "слово\($0)" }.joined(separator: " ")
        var phrase = MeetingGrowingPhrase()
        let script = Script(text, secondsPerWord: 1)
        for seconds in [4.0, 6, 10, 14, 18.7] {
            _ = try await script.pass(over: seconds, of: &phrase, policy: .screen)
        }
        XCTAssertTrue(phrase.isDrafted)
        XCTAssertNotEqual(script.text(until: 18.7), text)
        let stop = script.clock
        var firstSeen: Double?
        let allowed = phrase.allowsDraft(.screen, endingRecording: true, samples: script.speech.samples(18.8), isRead: false)
        let final = try await script.pass(
            over: 18.8,
            of: &phrase,
            policy: .screen,
            isFinal: true,
            wantsDraft: allowed,
            endsRecording: true
        ) { draft in
            XCTAssertEqual(draft, text)
            firstSeen = script.clock - stop
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(firstSeen), 2 * MeetingGrowingPhrase.quickPass)
        XCTAssertEqual(final, text)
        XCTAssertEqual(phrase.heardFrom, 0)
        XCTAssertEqual(script.heardSeconds.last, 18.8)
    }

    func testShortStopAfterAQuietDraftKeepsListenersAndChecksTheEntireInterval() async throws {
        let text = "one two three four five six"
        for reader in [false, true] {
            var phrase = MeetingGrowingPhrase()
            let script = Script(text, secondsPerWord: 0.9)
            for seconds in [4.0, 6] {
                _ = try await script.pass(over: seconds, of: &phrase, policy: .screen)
            }
            XCTAssertTrue(phrase.isDrafted)
            let samples = script.speech.samples(6.5)
            for added in [0, 1, 7_999, 8_000] {
                let input = Array(samples.prefix(96_000 + added))
                XCTAssertEqual(phrase.allowsDraft(.screen, endingRecording: true, samples: input, isRead: reader),
                               reader || added == 0 || added >= 8_000)
                XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: false, samples: input, isRead: false))
            }
            let quiet = script.speech.samples(6.1)
            let peaks: [(Int, Float)] = [(quiet.count - 8_000, 0.012), (quiet.count - 1, 0.012), (96_001, .nan)]
            for (index, level) in peaks {
                var speech = quiet
                speech[index] = level
                XCTAssertTrue(phrase.allowsDraft(.screen, endingRecording: true, samples: speech, isRead: false))
            }
            let allowed = phrase.allowsDraft(.screen, endingRecording: true, samples: quiet, isRead: reader)
            var drafts: [String] = []
            let final = try await script.pass(
                over: 6.1,
                of: &phrase,
                policy: .screen,
                isFinal: true,
                wantsDraft: allowed,
                endsRecording: true
            ) { drafts.append($0) }
            XCTAssertEqual(final, text)
            XCTAssertEqual(script.heardSeconds.count, reader ? 4 : 3)
            XCTAssertEqual(drafts, reader ? [text] : [])
            XCTAssertEqual(phrase.heardFrom, 0)
            XCTAssertEqual(script.heardSeconds.last, 6.1)
        }
    }

    func testShortStopWithoutTailTimingsRunsTheWholePassOnlyOnce() async throws {
        for reader in [false, true] {
            var phrase = MeetingGrowingPhrase()
            let script = Script("one two three four five six", secondsPerWord: 0.9)
            for seconds in [4.0, 6] {
                _ = try await script.pass(over: seconds, of: &phrase, policy: .screen)
            }
            script.speech.part = .withoutTimes
            let allowed = phrase.allowsDraft(.screen, endingRecording: true, samples: script.speech.samples(6.1), isRead: reader)
            let final = try await script.pass(
                over: 6.1,
                of: &phrase,
                policy: .screen,
                isFinal: true,
                wantsDraft: allowed,
                endsRecording: true
            ) { _ in
                XCTFail("A tail without timings falls back to the definitive pass")
            }
            XCTAssertEqual(final, script.text(until: 6.1))
            XCTAssertEqual(script.heardSeconds.count, reader ? 4 : 3)
            XCTAssertEqual(script.heardSeconds.filter { $0 == 6.1 }.count, 1)
        }
    }

    func testShortStopAfterADraftHearsTheLastSyllableAndKeepsOnlyAcceptedSpeechOnRejection() async throws {
        // The last word starts at 5.4 s and ends at 6.1 s.
        let text = "one two three four five six seven"
        let speech = Speech(text, secondsPerWord: 0.9, gap: 0.2)
        for (added, rejectsFinal) in [(1_600, false), (7_984, false), (1_600, true)] {
            let clock = Clock(secondsPerPass: 0.8)
            let recognizer = SlowRecognizer(
                speech,
                policy: .screen,
                longestPassWithSpeech: rejectsFinal ? 6 : .infinity,
                clock: clock
            )
            let result = try await self.recognize(
                seconds: [4, 2, Double(added) / 16_000],
                with: recognizer,
                timing: .init(now: { clock.now }),
                waitsForLast: false
            )
            let heard = await recognizer.heardFrames
            XCTAssertEqual(heard.count, 4)
            XCTAssertEqual(heard.first, 64_000)
            XCTAssertLessThan(try XCTUnwrap(heard.dropFirst().first), 96_000)
            XCTAssertEqual(heard.last, 96_000 + added)
            XCTAssertTrue(result.previews.contains("one two three four five six"))
            XCTAssertEqual(result.saved, [rejectsFinal ? "one two three four" : text])
            XCTAssertEqual(result.coveredFrames, [rejectsFinal ? 64_000 : 96_000 + added])
        }
    }

    func testShortStopWithQuietTailAtTabletCadenceFinalizesOnceAndPreservesCoverage() async throws {
        for rejectsFinal in [false, true] {
            let clock = Clock(secondsPerPass: 0.5)
            let speech = Speech("one two three four five six seven eight", secondsPerWord: 1, gap: 0.2)
            let recognizer = SlowRecognizer(
                speech,
                policy: .screen,
                longestPassWithSpeech: rejectsFinal ? 9.2 : .infinity,
                clock: clock
            )
            let result = try await self.recognize(
                seconds: [4, 3, 2.156, 0.144],
                with: recognizer,
                timing: .init(now: { clock.now }),
                waitsForLast: false
            )
            let heard = await recognizer.heardFrames
            XCTAssertEqual(heard.count, 4)
            XCTAssertEqual(heard.first, 64_000)
            XCTAssertEqual(heard.last, 148_800)
            XCTAssertEqual(result.saved, [rejectsFinal ? "one two three four" : "one two three four five six seven eight"])
            XCTAssertEqual(result.coveredFrames, [rejectsFinal ? 64_000 : 148_800])
        }
    }

    func testStopOnTheVisibleScreenGoesStraightToTheFinalPass() async throws {
        let text = (1...22).map { "слово\($0)" }.joined(separator: " ")
        let speech = Speech(text, secondsPerWord: 0.5, gap: 0.1)
        let recognizer = SlowRecognizer(speech, policy: .calm, passMilliseconds: 500)
        let result = try await self.recognize(seconds: [3, 3, 3, 2.3], with: recognizer, waitsForLast: false)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 4, "Three live passes and one definitive pass: \(heard)")
        XCTAssertEqual(heard.last, 11.3)
        XCTAssertTrue(result.previews.contains(text.split(separator: " ").prefix(18).joined(separator: " ")))
        XCTAssertEqual(result.saved, [text])
        XCTAssertEqual(result.coveredFrames, [180_800])
    }

    func testLeavingTheScreenAfterADraftStillRecognizesTheLastWordsOnce() async throws {
        let text = (1...22).map { "слово\($0)" }.joined(separator: " ")
        let speech = Speech(text, secondsPerWord: 0.5, gap: 0.1)
        let recognizer = SlowRecognizer(speech, policy: .calm, passMilliseconds: 500, visibleThrough: 9)
        let result = try await self.recognize(seconds: [3, 3, 3, 2.3], with: recognizer, waitsForLast: false)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard.count, 4, "\(heard)")
        XCTAssertLessThan(try XCTUnwrap(heard.dropFirst(2).first), 9, "the last visible draft heard only the tail")
        XCTAssertEqual(heard.last, 11.3)
        XCTAssertTrue(result.previews.contains(text.split(separator: " ").prefix(18).joined(separator: " ")))
        XCTAssertEqual(result.saved, [text])
        XCTAssertEqual(result.coveredFrames, [180_800])
    }

    func testWithoutPreviewDeliveryARejectedFinalStillKeepsOnlyTheAcceptedPrefix() async throws {
        let speech = Speech("раз два три четыре пять", secondsPerWord: 1, gap: 0.2)
        let recognizer = SlowRecognizer(speech, policy: .calm, longestPassWithSpeech: 4, passMilliseconds: 700)
        let result = try await self.recognize(seconds: [4, 1.5], with: recognizer, waitsForLast: false, deliversPreviews: false)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard, [4, 5.5])
        XCTAssertTrue(result.previews.isEmpty)
        XCTAssertEqual(result.saved, ["раз два три четыре"])
        XCTAssertEqual(result.coveredFrames, [64_000])
    }

    func testDraftsThatRestForTheirOwnCostDoNotCountAsWorkOfThePhrase() async throws {
        // Every pass takes ten seconds of this clock. Work that is counted switches drafts off.
        for (rest, counted) in [(2.0, 10.0), (0, 30)] {
            let clock = Clock()
            let recognizer = SlowRecognizer(Speech("раз два три четыре", secondsPerWord: 1, gap: 0.2),
                policy: .init(wait: 1...1, rest: rest, hearsOnlyTheEnd: false), clock: clock)
            let timing = MeetingPCMWindowComputeTiming(now: { clock.now })
            _ = try await self.recognize(seconds: [1, 1.5, 0.5], with: recognizer, timing: timing, waitsForLast: false)
            XCTAssertEqual(timing.computeSeconds, counted, "rest \(rest)")
        }
    }

    func testAModelThatFallsBehindPaysForItsDraftsAtTheQuickPaceToo() async throws {
        // The first pass takes ten seconds for one second of speech. It counts, so drafts switch themselves off.
        let clock = Clock()
        let recognizer = SlowRecognizer(Speech("раз два три четыре", secondsPerWord: 1, gap: 0.2), policy: .screen, clock: clock)
        let timing = MeetingPCMWindowComputeTiming(now: { clock.now })
        _ = try await self.recognize(seconds: [1, 1.5, 0.5], with: recognizer, timing: timing, waitsForLast: false)
        let passes = await recognizer.heardSeconds.count
        XCTAssertEqual(timing.computeSeconds, Double(passes) * 10)
    }

    func testTheScreenShowsNewWordsEveryOneAndAHalfSeconds() async throws {
        let text = "раз два три четыре пять шесть семь восемь"
        let recognizer = SlowRecognizer(Speech(text, secondsPerWord: 0.5, gap: 0.1), policy: .screen, passMilliseconds: 0)
        let result = try await self.recognize(seconds: Array(repeating: 0.5, count: 8), with: recognizer)
        let words = text.split(separator: " ")
        let shown = [3, 6, 8].map { words.prefix($0).joined(separator: " ") }
        XCTAssertEqual(result.previews.filter { !$0.isEmpty }, shown, "Each pass costs energy, so none comes sooner")
        XCTAssertEqual(result.saved, [text])
    }

    func testANoiseThatOnlyAQuickDraftHeardIsNotSaved() async throws {
        // The first second sounds like a letter, the finished phrase has no speech.
        let recognizer = SlowRecognizer(Speech("а", secondsPerWord: 1, gap: 0.2), policy: .reader, longestPassWithSpeech: 1)
        let result = try await self.recognize(seconds: [1, 1.2], with: recognizer)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard, [1, 2.2])
        XCTAssertEqual(result.previews.first, "а", "a reader sees the draft at once")
        XCTAssertEqual(result.previews.last, "", "and the correction as well")
        XCTAssertEqual(result.saved.filter { !$0.isEmpty }, [])
        XCTAssertEqual(result.coveredFrames, [35_200], "the whole phrase counts as heard")
    }

    func testAnOrdinaryDraftStillStandsInForALastPassThatHearsNothing() async throws {
        let recognizer = SlowRecognizer(Speech("раз два три", secondsPerWord: 1, gap: 0.2), policy: .reader, longestPassWithSpeech: 3)
        let result = try await self.recognize(seconds: [3, 0.9], with: recognizer)
        XCTAssertEqual(result.saved.last, "раз два три")
        XCTAssertEqual(result.coveredFrames, [48_000], "the rest of the phrase stays marked as not heard")
    }

    func testALastDraftOfTheWholePhraseIsItsLastPass() async throws {
        // Nothing new after the draft, so the phrase is not recognized again.
        let recognizer = SlowRecognizer(Speech("раз", secondsPerWord: 1, gap: 0.2), policy: .reader, longestPassWithSpeech: 1)
        let result = try await self.recognize(seconds: [1], with: recognizer)
        let heard = await recognizer.heardSeconds
        XCTAssertEqual(heard, [1])
        XCTAssertEqual(result.saved.last, "раз")
        XCTAssertEqual(result.coveredFrames, [16_000])
    }

    func testOnlyOneQuickDraftInThreeSecondsMayBeSaved() {
        for quick in [MeetingGrowingPhrasePolicy.reader, .screen] {
            XCTAssertFalse(quick.mayBeSaved(draftOf: 47_999, after: 0))
            XCTAssertTrue(quick.mayBeSaved(draftOf: 48_000, after: 0))
            XCTAssertFalse(quick.mayBeSaved(draftOf: 90_000, after: 48_000))
            XCTAssertTrue(quick.mayBeSaved(draftOf: 96_000, after: 48_000))
        }
        for policy in [MeetingGrowingPhrasePolicy.wholePhrase, .calm] {
            XCTAssertTrue(policy.mayBeSaved(draftOf: 8_000, after: 0), "every draft counts without a reader, as before")
        }
    }

    func testStopKeepsTheLastWordWhenTheOptionalOwnerEncoderCannotOpen() async throws {
        // A changing signal in every 500 ms quality block, with different first and last halves.
        let text = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen last"
        let speech = Speech(text, secondsPerWord: 0.475, gap: 0.09)
        let recognizer = SlowRecognizer(speech, policy: .calm, passMilliseconds: 0, visibleThrough: 0)
        let model = VoiceAtEnd()
        let saved = Texts()
        let track = UUID()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vector = [Float(1)] + [Float](repeating: 0, count: 255)
        let snapshot = MeetingOwnerVoiceProfileSnapshot(
            metadata: .init(generation: UUID(), enrolledAt: Date()),
            encoderFingerprint: MeetingOwnerVoiceProfileStore.encoderFingerprint,
            embeddings: [vector, vector]
        )
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("The prepared session supplies ASR") },
            modelLocator: NoSpeakerModel(),
            voiceModelDirectory: missing,
            ownerVoiceProfileSnapshot: snapshot
        )
        let configuration = MeetingFinalProcessingConfiguration(
            asrModel: PichiMeetingProviderFactory.gigaamModelID,
            asrArtifactFingerprint: "synthetic",
            languageCode: "en",
            diarizationFingerprint: MeetingNemotronModelProfile.experimentalFast128FP16CPU.streamingImplementationFingerprint,
            speakerProcessingMode: .streaming
        )
        let session = MeetingPreparedStreamingRuntime(
            runtime: runtime,
            asr: recognizer,
            diarizer: MeetingDiarizerBesideRecognition(model),
            trackID: track,
            attemptID: UUID(),
            configuration: configuration,
            speakerNameFormat: "Speaker %lld",
            collectOwnerEvidence: true,
            useAdaptiveOwnerEvidence: true,
            verifyOwnerDuringCapture: true,
            ownerVerificationPolicy: .streamingV4,
            preserveOwnerCadenceAtEOF: true,
            preserveOwnerEvidenceOnInconclusiveRefresh: true,
            allowShortOwnerAtEOF: true,
            onProgress: { progress in
                XCTAssertFalse(progress.isFinal)
                XCTAssertEqual(progress.confirmedLocalUserTokens, [])
            }
        )
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20,
            initialPreviewSeconds: 3,
            previewIntervalSeconds: 3,
            confidentlyNonSpeech: { _, _ in false },
            pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, offset in
                let value = try await session.recognize(window: window, offset: offset, preview: nil)
                XCTAssertFalse(value.isFinal)
                XCTAssertEqual(value.asrStableThroughSample, 124_800)
                return value.batch
            },
            checkpoint: { batch in await saved.add(batch.segments.map(\.text).joined(separator: " ")) },
            didProcessWindow: { try await session.recordWindowProcessing($0) },
            finalize: {
                let final = try await session.finishStreaming()
                XCTAssertTrue(final.isFinal)
                XCTAssertEqual(final.acceptedThroughSample, 124_800)
                XCTAssertEqual(final.processedThroughSample, final.acceptedThroughSample)
                XCTAssertEqual(final.asrStableThroughSample, final.acceptedThroughSample)
                XCTAssertEqual(final.activity.count, 1)
                XCTAssertEqual(final.confirmedLocalUserTokens, [])
                return final.batch
            },
            failure: { XCTFail("Unexpected failure \($0)") }
        )
        do {
            await recognizer.speak(7.8)
            for offset in [0, 62_400] {
                XCTAssertTrue(consumer.enqueue(try self.packet(of: speech, frames: 62_400, start: offset)))
            }
            let pipeline = UUID().uuidString
            try await DebugLogger.$pipelineID.withValue(pipeline) { try await consumer.finish() }
            try session.requireFinished()
            let words = await saved.all
            XCTAssertEqual(words, [text])
            let log = await MeetingDiagnosticsLog.lines(containing: "pipelineID=" + pipeline)
            let attempts = log.filter { $0.contains("phase=voice.encode ") && $0.contains("event=begin") }
            XCTAssertEqual(attempts.count, 1, "The missing model must actually be opened for verification")
            let evidence = try XCTUnwrap(session.ownerEvidence())
            XCTAssertEqual(MeetingOwnerVoiceVerifier.Policy.streamingV4.forSingleVoiceAtEOF(evidence.samples), .streamingV5Short)
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
            await session.cleanup()
        } catch {
            await session.cleanup()
            throw error
        }
        let calls = await model.completions
        XCTAssertEqual(calls, 1)
    }

    /// Deliver ten seconds coalesced behind the first pass as one delta. Synchronize on
    /// PCM consumption so the test can advance even when the next draft is deferred.
    private func replayWindow(
        frames: Int, policy: MeetingGrowingPhrasePolicy = .calm, secondsPerPass: Double = 10.08,
        acceptedFrames: Int? = nil, secondsPerWord: Double = 1, endsInPause: Bool = false
    ) async throws -> (inputs: [Int], cost: Double) {
        let first = endsInPause ? 64_000 : 48_000
        let second = first + 160_000
        let text = (1...(endsInPause ? 13 : 20)).map { "слово\($0)" }.joined(separator: " ")
        let speech = Speech(text, secondsPerWord: secondsPerWord, gap: 0.2)
        let sound = speech.samples(Double(frames) / 16_000)
        let clock = Clock(secondsPerPass: secondsPerPass)
        let timing = MeetingPCMWindowComputeTiming(now: { clock.now })
        let recognizer = SlowRecognizer(speech,
            policy: policy,
            longestPassWithSpeech: acceptedFrames.map { Double($0) / 16_000 } ?? .infinity,
            clock: clock,
            expectedPrefixSource: sound)
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("The test supplies ASR") },
            modelLocator: NoSpeakerModel(),
            ownerVoiceProfileSnapshot: nil)
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0), attempt = UUID()
        let initial = expectation(description: "First prefix reached the loop")
        let coalesced = frames >= second ? expectation(description: "Second prefix reached the loop before Stop") : nil
        let sealed = endsInPause ? expectation(description: "The measured pause sealed the window before Stop") : nil
        let previews = Texts(), saved = Texts(), endings = Texts()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20,
            initialPreviewSeconds: Double(first) / 16_000,
            previewIntervalSeconds: 10,
            confidentlyNonSpeech: { start, end in endsInPause && start >= 13 && end == 14 },
            pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, offset in
                let result = try await runtime.recognizeProgressivePCMPhase(
                    session: recognizer,
                    window: window,
                    offset: offset,
                    epoch: epoch,
                    attemptID: attempt,
                    timing: timing,
                    permitsIntermediateObservations: true,
                    preview: { batch in await previews.add(batch.segments.map(\.text).joined(separator: " ")) },
                    endOfRecording: { await endings.add(String($0)) },
                    consumePCM: { samples, start in
                        XCTAssertTrue(samples.elementsEqual(sound.dropFirst(start).prefix(samples.count)))
                        await recognizer.speak(Double(samples.count) / 16_000)
                        if start == 0 { initial.fulfill() }
                        if start == first { coalesced?.fulfill() }
                    })
                let output = try XCTUnwrap(result.outputs.first)
                let accepted = acceptedFrames ?? frames
                XCTAssertEqual(result.boundedPCMSourceSampleCount, frames)
                XCTAssertEqual(output.sampleCount, accepted)
                XCTAssertTrue(result.boundedPCMSamples.elementsEqual(sound.prefix(accepted)))
                let expected = speech.words.filter { $0.end <= Double(accepted) / 16_000 }
                XCTAssertEqual(output.text, expected.map(\.text).joined(separator: " "))
                XCTAssertEqual(output.words.map(\.text), expected.map(\.text))
                XCTAssertEqual(output.words.map(\.start), expected.map(\.start))
                XCTAssertEqual(output.words.map(\.end), expected.map(\.end))
                return try runtime.pcmSpeechObservation(
                    output: output,
                    epoch: epoch,
                    offset: offset,
                    duration: Double(accepted) / 16_000,
                    attemptID: attempt)
            },
            checkpoint: { batch in
                await saved.add(batch.segments.map(\.text).joined(separator: " "))
                sealed?.fulfill()
            },
            failure: { XCTFail("Unexpected failure \($0)") })
        var start = 0
        for limit in [first, second, frames] where limit > start && limit <= frames {
            while start < limit {
                let count = min(64_000, limit - start)
                XCTAssertTrue(consumer.enqueue(try self.packet(of: speech, frames: count, start: start)))
                start += count
            }
            if limit == first { await fulfillment(of: [initial], timeout: 5) }
            if limit == second, let coalesced { await fulfillment(of: [coalesced], timeout: 5) }
        }
        if let sealed { await fulfillment(of: [sealed], timeout: 5) }
        try await consumer.finish()
        let spoken = await recognizer.spoken
        XCTAssertEqual(spoken, Double(frames) / 16_000, accuracy: 0.000_001)
        let stops = await endings.all, drafts = await previews.all, final = await saved.all
        XCTAssertEqual(stops, endsInPause || frames == 320_000 ? [] : [String(frames)])
        let firstWords = speech.words.filter { $0.end <= Double(first) / 16_000 }
        XCTAssertEqual(drafts.first, firstWords.map(\.text).joined(separator: " "))
        XCTAssertEqual(final, [try XCTUnwrap(drafts.last)])
        return (await recognizer.heardFrames, timing.computeSeconds)
    }

    /// Real transport and loop; only the recognizer is a double. A capture packet holds up to four seconds.
    private func recognize(
        seconds: [Double], with recognizer: SlowRecognizer, timing: MeetingPCMWindowComputeTiming = .init(),
        waitsForLast: Bool = true, deliversPreviews: Bool = true
    ) async throws -> (previews: [String], untilTheEnd: [String], saved: [String], coveredFrames: [Int]) {
        let runtime = MeetingParakeetNemotronRuntime(asrServiceProvider: { fatalError("No speech model in this test") },
            modelLocator: NoSpeakerModel(), ownerVoiceProfileSnapshot: nil)
        let previews = Texts(), untilTheEnd = Texts(), saved = Texts(), covered = Texts(), track = UUID(), attempt = UUID()
        let preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
        if deliversPreviews {
            preview = { batch in
                let text = batch.segments.map(\.text).joined(separator: " ")
                await previews.add(text)
                if batch.speechObservationEndsRecording { await untilTheEnd.add(text) }
            }
        } else { preview = nil }
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20, initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { _, _ in false }, pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, offset in
                let epoch = MeetingAnalysisEpochID(trackID: track, ordinal: 0)
                let result = try await runtime.recognizeProgressivePCMPhase(session: recognizer,
                    window: window,
                    offset: offset,
                    epoch: epoch,
                    attemptID: attempt,
                    timing: timing,
                    permitsIntermediateObservations: true,
                    preview: preview)
                let output = try XCTUnwrap(result.outputs.first)
                await covered.add(String(output.sampleCount))
                return try runtime.pcmSpeechObservation(output: output, epoch: epoch, offset: offset,
                    duration: Double(output.sampleCount) / 16_000, attemptID: attempt)
            },
            checkpoint: { batch in await saved.add(batch.segments.map(\.text).joined(separator: " ")) },
            failure: { XCTFail("\($0)") })
        var start = 0
        for (index, length) in seconds.enumerated() {
            let frames = Int(length * 16_000)
            await recognizer.speak(length)
            XCTAssertTrue(consumer.enqueue(try self.packet(of: recognizer.speech, frames: frames, start: start)))
            start += frames
            // The next piece is spoken after the recognizer has heard this one.
            for _ in 0..<400 where waitsForLast || index < seconds.count - 1 {
                if await recognizer.heardSeconds.count > index { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await consumer.finish()
        return (await previews.all, await untilTheEnd.all, await saved.all, await covered.all.compactMap(Int.init))
    }

    private func packet(of speech: Speech, frames: Int, start: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        pcm.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(pcm.floatChannelData?[0])
        for (index, sample) in speech.samples(Double(start + frames) / 16_000)[start...].enumerated() { data[index] = sample }
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm, presentationTime: CMTime(value: Int64(start), timescale: 16_000))
    }
}

/// Speech with known words: what an ideal recognizer finds in any part of it.
private nonisolated struct Speech: Sendable {
    /// What the recognizer returns for a part that does not begin with the phrase.
    enum Part: Equatable { case words, withoutTimes, silent, shifted(Double), until(Double) }

    let words: [(text: String, start: Double, end: Double)]
    let gap: Double
    var part = Part.words
    var hears: [String: String] = [:]
    var mishearsCutWords = false
    var isDeaf = false
    var textHasNoSpaces = false

    init(_ text: String, secondsPerWord: Double, gap: Double) {
        self.gap = gap
        self.words = text.split(separator: " ").enumerated().map { index, word in
            (String(word), Double(index) * secondsPerWord, Double(index + 1) * secondsPerWord - gap)
        }
    }

    /// Loud words and quiet gaps between them.
    func samples(_ seconds: Double) -> [Float] {
        var samples = [Float](repeating: 0.001, count: Int((seconds * 16_000).rounded()))
        for word in self.words {
            let first = Int(word.start * 16_000), last = min(samples.count, Int(word.end * 16_000))
            for index in stride(from: first, to: last, by: 1) { samples[index] = 0.1 }
        }
        return samples
    }

    func recognized(from start: Double, until end: Double) -> MeetingGrowingPhrase.Pass {
        guard !self.isDeaf, start < 0.001 || self.part != .silent else { return (.init(text: ""), []) }
        var result: [ASRWordTiming] = [], end = end, shift = 0.0
        if start >= 0.001 {
            if case .until(let last) = self.part { end = min(end, last) }
            if case .shifted(let seconds) = self.part { shift = seconds }
        }
        for (index, word) in self.words.enumerated() where word.end <= end + 0.001 && word.end > start + 0.05 {
            let isCut = word.start < start - 0.001
            if isCut, !self.mishearsCutWords { continue }
            result.append(.init(text: isCut ? String(word.text.suffix(5)) : self.hears[word.text] ?? word.text,
                                start: max(0, word.start - start + shift), end: max(0, word.end - start + shift),
                                timingProvenance: .init(basis: .tokenEmission, sourceWindowID: "script", sourceWordIndex: index)))
        }
        let text = ASRTranscriptionResult(text: result.map(\.text).joined(separator: self.textHasNoSpaces ? "" : " "))
        return (text, start >= 0.001 && self.part == .withoutTimes ? [] : result)
    }
}

/// Speaks its text into a phrase and keeps the time that a device would need for it.
@MainActor
private final class Script {
    var speech: Speech
    var secondsPerSpokenSecond = 0.2
    private(set) var heardSeconds: [Double] = []
    private(set) var clock = 0.0

    init(_ text: String, secondsPerWord: Double, gap: Double = 0.2) {
        self.speech = Speech(text, secondsPerWord: secondsPerWord, gap: gap)
    }

    func text(until seconds: Double) -> String {
        self.speech.words.filter { $0.end <= seconds + 0.001 }.map(\.text).joined(separator: " ")
    }

    func words(over seconds: Double, of phrase: inout MeetingGrowingPhrase, policy: MeetingGrowingPhrasePolicy,
               isFinal: Bool = false, draft: (String) -> Void = { _ in }) async throws -> [ASRWordTiming] {
        try await self.recognize(seconds, of: &phrase, policy: policy, isFinal: isFinal, draft: draft).words
    }

    func pass(over seconds: Double, of phrase: inout MeetingGrowingPhrase, policy: MeetingGrowingPhrasePolicy,
              isFinal: Bool = false, wantsDraft: Bool = true, endsRecording: Bool = false,
              draft: (String) -> Void = { _ in }) async throws -> String {
        try await self.recognize(seconds, of: &phrase, policy: policy, isFinal: isFinal, wantsDraft: wantsDraft,
                                 endsRecording: endsRecording, draft: draft).result.text
    }

    private func recognize(_ seconds: Double, of phrase: inout MeetingGrowingPhrase, policy: MeetingGrowingPhrasePolicy,
                           isFinal: Bool, wantsDraft: Bool = true, endsRecording: Bool = false,
                           draft: (String) -> Void) async throws -> MeetingGrowingPhrase.Pass {
        try await phrase.recognize(self.speech.samples(seconds),
            isFinal: isFinal,
            policy: policy,
            wantsDraft: wantsDraft,
            endsRecording: endsRecording,
            now: { self.clock },
            draft: { draft($0.result.text) },
            with: { samples in
                let length = Double(samples.count) / 16_000
                self.heardSeconds.append((length * 1_000).rounded() / 1_000)
                self.clock += length * self.secondsPerSpokenSecond
                return self.speech.recognized(from: seconds - length, until: seconds)
            })
    }
}

/// A recognizer that needs a while for every pass, as a slow device does for a long phrase.
private actor SlowRecognizer: MeetingParakeetASRSession {
    let speech: Speech
    private let policy: MeetingGrowingPhrasePolicy
    private let longestPassWithSpeech: Double
    private let passMilliseconds: Int
    private let visibleThrough: Double
    private let clock: Clock?
    private let expectedPrefixSource: [Float]
    private(set) var spoken = 0.0
    private(set) var heardFrames: [Int] = []
    private(set) var heardSeconds: [Double] = []

    init(_ speech: Speech, policy: MeetingGrowingPhrasePolicy = .init(wait: 1...1, rest: 0, hearsOnlyTheEnd: true),
         longestPassWithSpeech: Double = .infinity, passMilliseconds: Int = 400, clock: Clock? = nil,
         visibleThrough: Double = .infinity, expectedPrefixSource: [Float] = []) {
        self.speech = speech
        self.policy = policy
        self.longestPassWithSpeech = longestPassWithSpeech
        self.passMilliseconds = passMilliseconds
        self.visibleThrough = visibleThrough
        self.clock = clock
        self.expectedPrefixSource = expectedPrefixSource
    }

    func speak(_ seconds: Double) { self.spoken += seconds }

    func allowsIntermediatePCMObservations() async -> Bool { self.spoken <= self.visibleThrough }

    func growingPhrasePolicy() async -> MeetingGrowingPhrasePolicy { self.policy }

    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let length = Double(samples.count) / 16_000
        if let clock { clock.advancePass() } else { try await Task.sleep(for: .milliseconds(self.passMilliseconds)) }
        self.heardFrames.append(samples.count)
        self.heardSeconds.append((length * 1_000).rounded() / 1_000)
        let end: Double
        if self.expectedPrefixSource.isEmpty {
            end = self.spoken
        } else {
            // A deferred prefix ends before the last spoken word, unlike a tail draft.
            XCTAssertTrue(samples.elementsEqual(self.expectedPrefixSource.prefix(samples.count)))
            end = length
        }
        guard length <= self.longestPassWithSpeech else { return (.init(text: ""), []) }
        return self.speech.recognized(from: end - length, until: end)
    }
}

private final nonisolated class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    private let secondsPerPass: Double
    init(secondsPerPass: Double = 10) { self.secondsPerPass = secondsPerPass }
    var now: Double { self.lock.withLock { self.seconds } }
    func advancePass() { self.lock.withLock { self.seconds += self.secondsPerPass } }
}

private actor Texts {
    private(set) var all: [String] = []
    func add(_ text: String) { self.all.append(text) }
}

private nonisolated struct NoSpeakerModel: MeetingNemotronModelLocating {
    func locate() throws -> MeetingNemotronModelArtifact { throw MeetingNemotronModelReadinessError.modelNotInstalled(path: "test") }
    func recheck(_ artifact: MeetingNemotronModelArtifact) throws -> MeetingNemotronModelArtifact {
        throw MeetingNemotronModelReadinessError.modelNotInstalled(path: "test")
    }
}

/// A native clock which has scored no voices until its right context is flushed.
private actor VoiceAtEnd: MeetingIncrementalNemotronDiarizerSession {
    private(set) var completions = 0
    private var accepted = 0

    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        XCTAssertEqual(sourceStartSample, self.accepted)
        self.accepted += samples.count
        return .init(
            activity: [],
            acceptedThroughSample: self.accepted,
            processedThroughSample: 0,
            retainedFromSample: 0,
            isFinal: false
        )
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        self.completions += 1
        XCTAssertEqual(totalSamples, self.accepted)
        let voice = MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: Double(totalSamples) / 16_000)
        return .init(
            activity: [voice],
            acceptedThroughSample: self.accepted,
            processedThroughSample: totalSamples,
            retainedFromSample: 0,
            isFinal: true
        )
    }

    func discardActivity(beforeSample: Int) async throws { XCTAssertEqual(beforeSample, 0) }
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] {
        XCTFail("A live session must never replay the full recording")
        return []
    }
}
