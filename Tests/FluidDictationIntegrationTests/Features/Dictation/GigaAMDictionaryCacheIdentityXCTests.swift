import Foundation
import PichiGigaAM
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class GigaAMDictionaryCacheIdentityXCTests: XCTestCase {
    private func withProfile(_ body: (URL, PrivateProfileSnapshot) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-cache-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let guest = try TemporaryGuestProfile(root: root)
        let profile = guest.profile
        defer {
            guest.restore()
            try? FileManager.default.removeItem(at: root)
        }
        try body(root, profile)
    }

    private func key(_ read: DictionaryNegativeExampleStore.CaptureRead) -> String {
        GigaAMDictionaryAcoustics.referenceCacheKey(.init(modelKey: "test-model", generation: "settings-v1",
            enabled: true, entries: [], pronunciation: nil, negatives: read), stableNegativeEvidence: true)
    }

    func testUnchangedNegativeEvidenceKeepsCacheIdentityAcrossAdmissions() throws {
        try self.withProfile { root, profile in
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("negative.plist"), profile: profile)
            let firstLease = UUID(), secondLease = UUID()
            let first = try store.admitCaptureRead(leaseID: firstLease, modelKey: "test-model", entryIDs: [])
            defer { first.close(leaseID: firstLease) }
            let second = try store.admitCaptureRead(leaseID: secondLease, modelKey: "test-model", entryIDs: [])
            defer { second.close(leaseID: secondLease) }
            XCTAssertNotEqual(first.revision, second.revision, "Read authority still belongs to a distinct admission")
            XCTAssertEqual(first.contentFingerprint, second.contentFingerprint)
            XCTAssertEqual(self.key(first), self.key(second), "Starting another dictation must not recalibrate unchanged pronunciation references")
            let firstLegacy = GigaAMDictionaryAcoustics.referenceCacheKey(.init(modelKey: "test-model", generation: "settings-v1",
                enabled: true, entries: [], pronunciation: nil, negatives: first))
            let secondLegacy = GigaAMDictionaryAcoustics.referenceCacheKey(.init(modelKey: "test-model", generation: "settings-v1",
                enabled: true, entries: [], pronunciation: nil, negatives: second))
            XCTAssertNotEqual(firstLegacy, secondLegacy, "Legacy file-error retry must retain its per-admission identity")
        }
    }

    func testRelevantEvidenceChangesInvalidateThePreparedReferenceCache() throws {
        try self.withProfile { root, profile in
            let file = root.appendingPathComponent("negative.plist")
            let store = DictionaryNegativeExampleStore(url: file, profile: profile)
            let entry = UUID(), example = UUID(), firstLease = UUID(), secondLease = UUID()
            func save(_ values: [Float]) throws {
                let rows = [DictionaryNegativeExampleStore.Example(id: example, entryID: entry,
                    profileKey: "fixture-profile", modelKey: "test-model", frames: .init(hiddenSize: 2, values: values))]
                try PropertyListEncoder().encode(rows).write(to: file)
            }
            try save([1, 0, 0, 1])
            let first = try store.admitCaptureRead(leaseID: firstLease, modelKey: "test-model", entryIDs: [entry])
            defer { first.close(leaseID: firstLease) }
            try save([0, 1, 0, 1])
            let second = try store.admitCaptureRead(leaseID: secondLease, modelKey: "test-model", entryIDs: [entry])
            defer { second.close(leaseID: secondLease) }
            XCTAssertNotEqual(first.contentFingerprint, second.contentFingerprint)
            XCTAssertNotEqual(self.key(first), self.key(second))
        }
    }

    func testUnselectedEvidenceDoesNotInvalidateTheAdmittedSubset() throws {
        try self.withProfile { root, profile in
            let file = root.appendingPathComponent("negative.plist")
            let store = DictionaryNegativeExampleStore(url: file, profile: profile)
            let selected = UUID(), other = UUID(), firstLease = UUID(), secondLease = UUID()
            let row = DictionaryNegativeExampleStore.Example(id: UUID(), entryID: other,
                profileKey: "fixture-profile", modelKey: "test-model", frames: .init(hiddenSize: 2, values: [1, 0]))
            let first = try store.admitCaptureRead(leaseID: firstLease, modelKey: "test-model", entryIDs: [selected])
            defer { first.close(leaseID: firstLease) }
            try PropertyListEncoder().encode([row]).write(to: file)
            let second = try store.admitCaptureRead(leaseID: secondLease, modelKey: "test-model", entryIDs: [selected])
            defer { second.close(leaseID: secondLease) }
            XCTAssertEqual(self.key(first), self.key(second))
        }
    }

    func testProfileGenerationCannotReuseAnOlderProfilesEvidenceIdentity() throws {
        try self.withProfile { root, profile in
            let file = root.appendingPathComponent("negative.plist"), lease = UUID()
            let firstStore = DictionaryNegativeExampleStore(url: file, profile: profile)
            let first = try firstStore.admitCaptureRead(leaseID: lease, modelKey: "test-model", entryIDs: [])
            defer { first.close(leaseID: lease) }
            let next = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
            PrivateProfileStorage.select(next)
            let secondStore = DictionaryNegativeExampleStore(url: file, profile: next)
            let second = try secondStore.admitCaptureRead(leaseID: lease, modelKey: "test-model", entryIDs: [])
            defer { second.close(leaseID: lease) }
            XCTAssertNotEqual(self.key(first), self.key(second))
        }
    }

    func testSharedTokenPatternsKeepCamelCaseAcronymsUnicodeAndApostrophes() {
        XCTAssertEqual(GigaAMDictionaryLexicalEvidence.componentKeys("PichiVoice"), ["pichi", "voice"])
        XCTAssertEqual(GigaAMDictionaryLexicalEvidence.componentKeys("XMLParser"), ["xml", "parser"])
        XCTAssertEqual(GigaAMDictionaryLexicalEvidence.componentKeys("Model2Beta"), ["model2", "beta"])
        XCTAssertEqual(GigaAMDictionaryLexicalEvidence.componentKeys("O'Connor"),
                       GigaAMDictionaryLexicalEvidence.componentKeys("O’Connor"))
        XCTAssertEqual(GigaAMDictionaryLexicalEvidence.componentKeys("Ёжик"),
                       GigaAMDictionaryLexicalEvidence.componentKeys("Ежик"))
        XCTAssertNil(GigaAMDictionaryLexicalEvidence.componentKeys("One\nTwo"))
        XCTAssertNil(GigaAMDictionaryLexicalEvidence.componentKeys(String(repeating: "а", count: 81)))
    }

    func testSharedTokenPatternsRemainDeterministicAcrossConcurrentMatchingRequests() async {
        let inputs = ["PichiVoice", "XMLParser", "Model2Beta", "Ёжик", "O’Connor"]
        let expected = inputs.map { GigaAMDictionaryLexicalEvidence.componentKeys($0) }
        await withTaskGroup(of: (Int, [String]?).self) { group in
            for index in 0..<100 {
                let slot = index % inputs.count, input = inputs[index % inputs.count]
                group.addTask { (slot, GigaAMDictionaryLexicalEvidence.componentKeys(input)) }
            }
            for await (index, actual) in group { XCTAssertEqual(actual, expected[index]) }
        }
    }

    func testLexicalComparisonKeysSimilarityAndBounds() throws {
        func comparison(_ heard: String, _ canonical: String, _ variants: [String]) throws -> GigaAMDictionaryLexicalEvidence.Comparison {
            try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: heard, canonical: canonical, observedVariants: variants))
        }
        let unchanged = try comparison("Xyqra Voice", "XyqroVoice", ["Xyqra Voice"])
        XCTAssertTrue(unchanged.changedSourceComponents == ["Xyqra"])
        XCTAssertTrue(unchanged.changedTargetComponents == ["XyqroVoice"])
        XCTAssertTrue(unchanged.matchesObservedVariant && unchanged.observedSimilarity == 1)
        XCTAssertTrue(try comparison("clod", "Claude", ["clod"]).canonicalSimilarity == 1)
        XCTAssertTrue(try comparison("клод", "Claude", ["clod"]).canonicalSimilarity == 1)
        XCTAssertTrue(try comparison("CatGPT", "ChatGPT", ["Cat GPT"]).canonicalSimilarity >= 0.8)
        XCTAssertTrue(try comparison("Pichivoice", "PichiVoice", []).changedSourceComponents.isEmpty)
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.compare(heard: String(repeating: "x", count: 81), canonical: "Example", observedVariants: []) == nil)
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.compare(heard: "one two three four five", canonical: "Example", observedVariants: []) == nil)
    }

    func testLexicalObservedStemSupportAndBoundedEndings() {
        func stem(_ heard: String, _ canonical: String, _ variants: [String]) -> Bool {
            GigaAMDictionaryLexicalEvidence.observedStemSupport(heard: heard, canonical: canonical, observedVariants: variants)
        }
        for ending in ["", "е", "а", "у", "ом", "ем"] {
            XCTAssertTrue(stem("Клод" + ending, "Claude", ["Clod"]))
        }
        XCTAssertTrue(stem("альфау", "Alfa", ["альфа"])) // No vowel contraction across the stem/ending boundary.
        XCTAssertTrue(stem("клодкоде", "ClaudeCode", ["клодкод"])) // Fused recorded ASR spelling.
        XCTAssertTrue(stem("Clod Codee", "Claude Code", ["Clod Code"]))
        XCTAssertTrue(!stem("Clod Codeem", "Claude Code", ["Clod Code"])) // Existing compound proof stays conservative.
        for heard in ["кладе", "кледе", "клооде", "клдо", "клодай", "клодAI", "клодкод", "клоджж", "клодами"] {
            XCTAssertTrue(!stem(heard, "Claude", ["клод"]))
        }
        XCTAssertTrue(!stem("код", "Code", ["код"])) // A short ordinary stem is insufficient.
        XCTAssertTrue(!stem("печи", "Pichi", ["пичи"])) // Internal vowel substitution is not an ending.
        XCTAssertTrue(!stem("clud", "Claude", ["clood"])) // No internal vowel deletion or contraction.
        XCTAssertTrue(!stem("Clod", "Claude", [])) // Canonical spelling cannot manufacture observed evidence.
        XCTAssertTrue(!stem("Clod", "Claude AI", ["Clod"]))
        XCTAssertTrue(!stem("Clod", "Claude Code", ["Clod"]))
        XCTAssertTrue(!stem("Clod AI", "Claude AI", ["Clod"]))
        XCTAssertTrue(!stem("Clod A", "Claude", ["Clod"])) // A separate token is never a suffix.
        XCTAssertTrue(!stem("Clod e", "Claude", ["Clod"]))
        XCTAssertTrue(!stem("Clod to", "Claude", ["Clod"]))
        XCTAssertTrue(!stem("не Clod", "Claude", ["не Clod"]))
        XCTAssertTrue(!stem("Clod 5", "Claude 4", ["Clod 5"]))
        XCTAssertTrue(!stem("Clod", "Claude", Array(repeating: "Clod", count: 21)))
        XCTAssertTrue(!stem(String(repeating: "x", count: 81), "Claude", ["Clod"]))
        XCTAssertTrue(!stem("one two three four five", "Claude", ["one two three four five"]))
    }

    func testLexicalSourceComponentDropsAndProtectedContent() throws {
        func comparison(_ heard: String, _ canonical: String, _ variants: [String]) throws -> GigaAMDictionaryLexicalEvidence.Comparison {
            try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: heard, canonical: canonical, observedVariants: variants))
        }
        for heard in ["Alfadesk", "Alfa Desktop", "AlfaAI", "alfaai", "Alphabet", "клоткот", "Clod a"] {
            let canonical = heard.hasPrefix("Al") || heard.hasPrefix("al") ? "Alpha" : "Claude"
            XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: heard, canonical: canonical))
        }
        for heard in ["Clod", "клод", "клода", "клоду", "клоде", "клодом", "клодем"] {
            XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: heard, canonical: "Claude"))
        }
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "Alfa Desk", canonical: "Alpha Desktop"))
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "клодкот", canonical: "Claude Code"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "Alfa e", canonical: "Alpha"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "clodx", canonical: "Claude"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "chatgptx", canonical: "ChatGPT"))
        for heard in ["Clod DiscTop", "Clod Disc Top", "Alfa DeskTop", "Alfa Desk Top"] {
            let canonical = heard.hasPrefix("Alfa") ? "Alpha Desktop" : "Claude Desktop"
            XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: heard, canonical: canonical))
        }
        for heard in ["Clod a", "Clod om", "Clodo m", "Clod e", "Clod em"] {
            XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: heard, canonical: "Claude"))
        }
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "AlfaA", canonical: "Alpha"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "ClodOm", canonical: "Claude"))
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "Clodom", canonical: "Claude"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.dropsSourceComponents(heard: "Alfa Desktop Pro", canonical: "Alpha Desktop"))
        for pair in [("не зови", "зови"), ("мне", "тебе"), ("Call model 4", "Call model 5"), ("don't call", "call"),
                     ("you help me", "me help you"), ("couldn't call", "call")] {
            XCTAssertTrue(try comparison(pair.0, pair.1, [pair.0]).protectsContent)
        }
    }

    func testLexicalRecordedTerminalLetterI() {
        func terminal(_ heard: String, _ canonical: String, _ variants: [String]) -> Bool {
            GigaAMDictionaryLexicalEvidence.recordedTerminalLetterI(heard: heard, canonical: canonical, observedVariants: variants)
        }
        XCTAssertTrue(terminal("Nova и Ай", "Nova AI", ["Nova и Ай"]))
        XCTAssertTrue(!terminal("Nova и Ай", "Nova AI", []))
        XCTAssertTrue(!terminal("Nova и Ай", "Nova AI", ["Novaи Ай"]))
        XCTAssertTrue(!terminal("не Nova и Ай", "Nova AI", ["не Nova и Ай"]))
        XCTAssertTrue(!terminal("и Nova и Ай", "Nova AI", ["и Nova и Ай"]))
        XCTAssertTrue(!terminal("Nova 2 и Ай", "Nova AI", ["Nova 2 и Ай"]))
        XCTAssertTrue(!terminal("Nova и ой", "Nova AI", ["Nova и ой"]))
        XCTAssertTrue(!terminal("Nova и Ай", "Nova Voice", ["Nova и Ай"]))
        XCTAssertTrue(terminal("PC I", "Nova AI", ["PCI"])) // Preserve established ASCII alias semantics.
    }

    func testLexicalAssessmentVetoesRecordedVariantsAndMissingLexicons() {
        let unknown = GigaAMDictionaryLexicalEvidence.assess(heard: "Xyqra Voice", canonical: "Xyqro Voice", observedVariants: ["Xyqra Voice"], requiredLanguages: ["ru"])
        if DictionaryLexicalEvidence.hasRequiredLexicons(["ru"]) {
            XCTAssertTrue(unknown.allowsWeakCorrection && unknown.reason == .unknownChangedComponents)
            let identifier = GigaAMDictionaryLexicalEvidence.assess(heard: "CatGPT", canonical: "ChatGPT", observedVariants: ["CatGPT"], requiredLanguages: ["ru"])
            XCTAssertTrue(identifier.allowsWeakCorrection && identifier.comparison?.changedSourceComponents == ["CatGPT"])
            let ordinaryToken = GigaAMDictionaryLexicalEvidence.assess(heard: "Cat GPT", canonical: "Chat GPT", observedVariants: ["Cat GPT"], requiredLanguages: ["ru"])
            XCTAssertTrue(!ordinaryToken.allowsWeakCorrection && ordinaryToken.requiresStrictAcousticEvidence)
            for pair in [("Peach Voice", "Pitch Voice"), ("clod", "Claude"), ("печи", "Xyqro")] {
                let known = GigaAMDictionaryLexicalEvidence.assess(heard: pair.0, canonical: pair.1, observedVariants: [pair.0], requiredLanguages: ["ru"])
                XCTAssertTrue(!known.allowsWeakCorrection && known.requiresStrictAcousticEvidence)
            }
        } else { XCTAssertTrue(!unknown.allowsWeakCorrection && unknown.reason == .lexiconUnavailable) }
        let missing = GigaAMDictionaryLexicalEvidence.assess(heard: "Xyqra Voice", canonical: "Xyqro Voice", observedVariants: ["Xyqra Voice"], requiredLanguages: ["zz"])
        XCTAssertTrue(!missing.allowsWeakCorrection && missing.reason == .lexiconUnavailable)
        let noReference = GigaAMDictionaryLexicalEvidence.assess(heard: "Xyqra Voice", canonical: "Xyqro Voice", observedVariants: [], requiredLanguages: ["ru"])
        XCTAssertTrue(!noReference.allowsWeakCorrection && noReference.reason == .noObservedVariant)
    }

    private func features(_ indices: [Int]) throws -> GigaAMEncoderFeatures {
        var values = [Float](repeating: 0, count: indices.count * GigaAMEncoderFeatures.dimension)
        for (row, index) in indices.enumerated() { values[row * GigaAMEncoderFeatures.dimension + index] = 1 }
        return try GigaAMEncoderFeatures(values: values)
    }

    private func transcript(_ text: String, _ words: [(String, Double, Double)], confidence: Float = 0) -> GigaAMTranscript {
        GigaAMTranscript(text: text, confidence: confidence,
            words: words.map { GigaAMWordTiming(text: $0.0, start: $0.1, end: $0.2, confidence: confidence) },
            endOfUtteranceProbability: nil, processingDuration: 0)
    }

    func testTextOnlyRulesLeaveEveryWindowAndItsDiagnosticsIntact() async throws {
        let features = try self.features([0, 1, 2, 3, 4, 5])
        let source = self.transcript("Alfa, ещё Alfa!", [("Alfa,", 0, 0.24), ("ещё", 1, 1.2), ("Alfa!", 20, 20.24)])
        let windows = try [0.0, 20.0].map { offset in
            try GigaAMEncoderWindow(offset: offset, ownership: offset..<(offset + 0.24), features: features)
        }
        let entries = [SettingsStore.CustomDictionaryEntry(triggers: ["ещё Alfa"], replacement: "Alpha")]
        let output = try await GigaAMEncoderDictionary.correct(
            transcript: source, windows: windows, modelKey: "synthetic", words: [], entries: entries
        )
        XCTAssertEqual(output.text, source.text)
        XCTAssertTrue(output.accepted.isEmpty)
        XCTAssertEqual(output.diagnostics.map(\.reason), [.noSearchHits, .noSearchHits])
        let invalid = try await GigaAMEncoderDictionary.correct(
            transcript: source, windows: windows.reversed(), modelKey: "synthetic", words: [], entries: entries
        )
        XCTAssertEqual(invalid.diagnostics.map(\.reason), [.invalidWindows])
    }

    func testCohortDistancesStayWithinEachWordCutAndVetoSet() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let other = try self.features([20, 21, 22, 23, 24, 25])
        let model = "synthetic-checkpoint"
        let term = GigaAMEncoderDictionary.Term(
            entryID: UUID(),
            label: "Alpha",
            modelKey: model,
            references: Array(repeating: reference, count: 10),
            observedVariants: ["Alfa"]
        )
        let prepared = try GigaAMEncoderDictionary.prepare(terms: [term], modelKey: model)
        let word = try XCTUnwrap(prepared.words.first)
        XCTAssertEqual(word.cohorts.count, 120)
        let source = self.transcript("Alfa.", [("Alfa.", 0, 0.24)])
        func replay(_ features: GigaAMEncoderFeatures, veto: GigaAMEncoderFeatures) async throws -> String {
            var adjusted = term
            adjusted.negatives = [veto]
            let result = try await GigaAMEncoderDictionary.correct(
                transcript: source,
                features: features,
                modelKey: model,
                words: [.init(term: adjusted, cohorts: word.cohorts)],
                entries: []
            )
            return result.text
        }
        let matched = try await replay(reference, veto: other)
        let vetoed = try await replay(reference, veto: reference)
        let unrelated = try await replay(other, veto: reference)
        let repeated = try await replay(reference, veto: other)
        XCTAssertEqual(matched, "Alpha.")
        XCTAssertEqual(vetoed, source.text)
        XCTAssertEqual(unrelated, source.text)
        XCTAssertEqual(repeated, matched)
    }

    func testOneTokenCannotChooseAnUnconfirmedEndingBetweenCompoundNames() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let distant = try self.features([20, 21, 22, 23, 24, 25])
        let model = "synthetic-checkpoint"
        func term(_ label: String, _ sound: GigaAMEncoderFeatures, variants: [String] = []) -> GigaAMEncoderDictionary.Term {
            .init(entryID: UUID(), label: label, modelKey: model, references: [sound, sound, sound], observedVariants: variants)
        }
        let short = term("Nova AI", reference)
        let rival = term("Nova Voice", distant)
        func replay(_ terms: [GigaAMEncoderDictionary.Term], _ token: String) async throws -> GigaAMEncoderDictionary.Output {
            let prepared = try GigaAMEncoderDictionary.prepare(terms: terms, modelKey: model)
            XCTAssertEqual(prepared.words.count, terms.count)
            let input = self.transcript(token + " next", [(token, 0, 0.24), ("next", 0.32, 0.48)])
            let audio = try self.features([0, 1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15])
            return try await GigaAMEncoderDictionary.correct(
                transcript: input, features: audio, modelKey: model, words: prepared.words, entries: [])
        }
        for terms in [[short, rival], [rival, short]] {
            let blocked = try await replay(terms, "Nava")
            XCTAssertTrue(blocked.accepted.isEmpty)
            XCTAssertEqual(blocked.text, "Nava next")
            XCTAssertTrue(blocked.diagnostics.contains { $0.reason == .unconfirmedCompound })
            let complete = try await replay(terms, "NovaAI")
            XCTAssertEqual(complete.text, "Nova AI next")
        }
        let recorded = try await replay([term("Nova AI", reference, variants: ["Novaii"]), rival], "Novaii")
        XCTAssertEqual(recorded.text, "Nova AI next")
        for terms in [[short], [short, term("Other Voice", distant)], [short, term("Nova AI Desktop", distant)]] {
            let alone = try await replay(terms, "Nava")
            XCTAssertEqual(alone.text, "Nova AI next")
        }
        let named = term("Nova AI", reference, variants: ["Nava"])
        let exact = try await replay([named, rival], "Nava")
        XCTAssertEqual(exact.text, "Nova AI next")
        let single = try await replay([term("NovaAI", reference), rival], "Nava")
        XCTAssertEqual(single.text, "NovaAI next")
    }

    func testTwoWordsDoNotProveWhichCompoundEndingWasSpoken() async throws {
        let model = "synthetic-checkpoint"
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let other = try self.features([20, 21, 22, 23, 24, 25])
        func term(_ label: String, _ audio: GigaAMEncoderFeatures, variants: [String] = []) -> GigaAMEncoderDictionary.Term {
            .init(entryID: UUID(), label: label, modelKey: model, references: [audio, audio, audio], observedVariants: variants)
        }
        let voice = term("Nova Voice", reference)
        let rival = term("Nova Studio", other)
        func replay(
            _ terms: [GigaAMEncoderDictionary.Term], _ ending: String, beginning: String = "Nava", windowed: Bool = false
        ) async throws -> GigaAMEncoderDictionary.Output {
            let prepared = try GigaAMEncoderDictionary.prepare(terms: terms, modelKey: model)
            XCTAssertEqual(prepared.words.count, terms.count)
            let words = [beginning] + ending.split(separator: " ").map(String.init)
            let step = 0.24 / Double(words.count)
            let input = self.transcript(words.joined(separator: " "), words.enumerated().map { index, word in
                (word, Double(index) * step, Double(index + 1) * step)
            })
            if windowed {
                let window = try GigaAMEncoderWindow(offset: 0, ownership: 0..<0.24, features: reference)
                return try await GigaAMEncoderDictionary.correct(
                    transcript: input, windows: [window], modelKey: model, words: prepared.words, entries: [])
            }
            return try await GigaAMEncoderDictionary.correct(
                transcript: input, features: reference, modelKey: model, words: prepared.words, entries: [])
        }
        let longer = term("Nova Voice Pro", reference)
        let recorded = term("Nova Voice", reference, variants: ["Nava here"])
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Nero Voice", canonical: voice.label))
        for windowed in [false, true] {
            let blocked = try await replay(windowed ? [rival, voice] : [voice, rival], "here", windowed: windowed)
            XCTAssertEqual(blocked.text, "Nava here")
            XCTAssertTrue(blocked.accepted.isEmpty)
            XCTAssertTrue(blocked.diagnostics.contains { $0.entryID == voice.entryID && $0.reason == .unconfirmedCompound })
            let exact = try await replay([recorded, rival], "here", windowed: windowed)
            XCTAssertEqual(exact.text, "Nova Voice")
            XCTAssertEqual(exact.accepted.map(\.entryID), [recorded.entryID])
            let split = try await replay([rival, voice], "Voice", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(split.text, "Nova Voice")
            XCTAssertEqual(split.accepted.map(\.entryID), [voice.entryID])
            let joined = try await replay([longer, rival], "VoicePro", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(joined.text, longer.label)
            let divided = try await replay([voice, rival], "Vo ice", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(divided.text, voice.label)
            let adjacent = try await replay([voice, rival], "Voice go", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(adjacent.text, "Nero Voice go")
            let missing = try await replay([longer, rival], "Voice", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(missing.text, "Nero Voice")
            let wrong = try await replay([rival, voice], "Studio", beginning: "Nero", windowed: windowed)
            XCTAssertEqual(wrong.text, "Nero Studio")
            XCTAssertTrue(wrong.accepted.isEmpty)
            let complete = try await replay([voice, rival], "Voice", windowed: windowed)
            XCTAssertEqual(complete.text, "Nova Voice")
            XCTAssertEqual(complete.accepted.map(\.entryID), [voice.entryID])
        }
        let alone = try await replay([voice], "here")
        XCTAssertEqual(alone.text, "Nova Voice")
    }

    func testRecordedSuffixCannotEraseAnAdjacentWordInsideOneToken() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let model = "synthetic-checkpoint"
        let term = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "NovaTek", modelKey: model,
            references: [reference, reference, reference], observedVariants: ["новатик"])
        let prepared = try GigaAMEncoderDictionary.prepare(terms: [term], modelKey: model)
        let input = self.transcript("Нуженноватик.", [("Нуженноватик.", 0, 0.24)])
        let result = try await GigaAMEncoderDictionary.correct(
            transcript: input, features: reference, modelKey: model, words: prepared.words, entries: [])
        XCTAssertEqual(result.text, input.text)
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertTrue(result.diagnostics.contains { $0.reason == .sourceTruncation })
        let drops = GigaAMDictionaryLexicalEvidence.wouldDiscardPrefix
        XCTAssertFalse(drops("Нуженноватик.", "NovaTek", ["новатик", "нуженноватик"]))
        XCTAssertFalse(drops("OrbiTex", "OrbiTex", ["itex"]))
        XCTAssertFalse(drops("Новатик", "NovaTek", ["тик"]))
    }

    func testConfidentMisspellingStillNeedsExactTextAndMatchingAudio() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let unrelated = try self.features([7, 8, 9, 10, 11, 12])
        let model = "synthetic-checkpoint"
        let term = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "OrbiTex", modelKey: model,
            references: [reference, reference, reference], observedVariants: ["орбитикс"], confirmedSpellings: ["орбитикс"])
        let prepared = try GigaAMEncoderDictionary.prepare(terms: [term], modelKey: model)
        func read(_ word: String, features: GigaAMEncoderFeatures,
                  entries: [SettingsStore.CustomDictionaryEntry] = []) async throws -> String {
            try await GigaAMEncoderDictionary.correct(
                transcript: self.transcript("🙂 " + word, [(word, 0, 0.24)], confidence: 0.97),
                features: features, modelKey: model, words: prepared.words, entries: entries
            ).text
        }
        let known = try await read("Орбитикс!", features: reference)
        XCTAssertEqual(known, "🙂 OrbiTex!")
        for neighbor in ["орбита", "орбитекс", "орбитикс2", "орбитикс+", "орбитикс#"] {
            let result = try await read(neighbor, features: reference)
            XCTAssertEqual(result, "🙂 " + neighbor)
        }
        let mismatch = try await read("орбитикс", features: unrelated)
        XCTAssertEqual(mismatch, "🙂 орбитикс")
        let claimed = try await read("орбитикс", features: reference,
            entries: [.init(triggers: ["орбитикс"], replacement: "Manual")])
        XCTAssertEqual(claimed, "🙂 орбитикс")
    }

    func testFallbackDoesNotCountDistinctOffsetsInOneRecordingTwice() {
        func sample(_ id: UUID, _ offset: Int) -> PronunciationEnrollmentCapture {
            PronunciationEnrollmentCapture(
                values: [1, 0],
                sourceFrameCount: 1,
                modelKey: "synthetic",
                observedText: "Alfa",
                sourceRecordingID: id,
                sourceFocalRange: offset..<(offset + 1)
            )
        }
        let recording = UUID(), other = sample(UUID(), 0), third = sample(UUID(), 0)
        let first = sample(recording, 0), last = sample(recording, 100)
        XCTAssertEqual(GigaAMDictionaryAcoustics.activeCaptures([other, first, last]), [last, other])
        XCTAssertEqual(GigaAMDictionaryAcoustics.activeCaptures([third, other, first, last]), [last, third, other])
    }

    func testAnAutomaticallyLearnedWordNeedsTextSupportEvenAfterAVoiceHit() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let term = GigaAMEncoderDictionary.Term(
            entryID: UUID(),
            label: "Alpha",
            modelKey: "synthetic",
            references: [reference, reference, reference],
            observedVariants: ["Alfa"],
            needsSpellingSupport: true
        )
        let prepared = try GigaAMEncoderDictionary.prepare(terms: [term], modelKey: term.modelKey)
        for (input, expected) in [("Alfa", "Alpha"), ("Alphaa", "Alpha"), ("Studio", "Studio")] {
            let result = try await GigaAMEncoderDictionary.correct(
                transcript: self.transcript(input, [(input, 0, 0.24)]),
                features: reference,
                modelKey: term.modelKey,
                words: prepared.words,
                entries: []
            )
            XCTAssertEqual(result.text, expected)
        }
    }

    func testEncoderDictionaryCorrectionArbitrationWindowsBudgetsAndCancellation() async throws {
        let reference = try self.features([0, 1, 2, 3, 4, 5])
        let model = "synthetic-encoder-checkpoint-v1"
        let term = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "Alpha", modelKey: model,
            references: [reference, reference, reference], observedVariants: ["Alfa"])
        let prepared = try GigaAMEncoderDictionary.prepare(terms: [term], modelKey: model)
        XCTAssertTrue(prepared.words.count == 1)
        let result = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("🙂 Alfa!", [("Alfa!", 0, 0.24)]),
            features: reference, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(result.text == "🙂 Alpha!" && result.accepted.count == 1, "Actual native encoder search and UTF16 replacement")
        let acronym = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "Nova AI", modelKey: model,
            references: [reference, reference, reference], observedVariants: ["Nova и Ай"])
        let acronymPrepared = try GigaAMEncoderDictionary.prepare(terms: [acronym], modelKey: model)
        let acronymAudio = try self.features([0, 1, 2, 3, 4, 5, 20, 21, 22])
        let acronymSource = self.transcript("Nova и Ай есть", [("Nova", 0, 0.08), ("и", 0.08, 0.16),
            ("Ай", 0.16, 0.24), ("есть", 0.24, 0.36)])
        let acronymResult = try await GigaAMEncoderDictionary.correct(transcript: acronymSource,
            features: acronymAudio, modelKey: model, words: acronymPrepared.words, entries: [])
        XCTAssertTrue(acronymResult.text == "Nova AI есть", "Recorded acronym and strong audio preserve the following word")
        let unrecorded = GigaAMEncoderDictionary.Term(entryID: acronym.entryID, label: acronym.label, modelKey: model,
            references: acronym.references, observedVariants: [])
        let noEvidence = try GigaAMEncoderDictionary.prepare(terms: [unrecorded], modelKey: model)
        let protectedAcronym = try await GigaAMEncoderDictionary.correct(transcript: acronymSource,
            features: acronymAudio, modelKey: model, words: noEvidence.words, entries: [])
        XCTAssertTrue(protectedAcronym.text == acronymSource.text, "Audio without the recorded spelling cannot remove a conjunction")
        var vetoTerm = acronym; vetoTerm.negatives = [reference]
        let vetoPrepared = try GigaAMEncoderDictionary.PreparedTerm(term: vetoTerm, cohorts: XCTUnwrap(acronymPrepared.words.first).cohorts)
        let vetoResult = try await GigaAMEncoderDictionary.correct(transcript: acronymSource,
            features: acronymAudio, modelKey: model, words: [vetoPrepared], entries: [])
        XCTAssertTrue(vetoResult.text == acronymSource.text, "A matching negative still vetoes a recorded acronym")
        let slow = try self.features(Array(repeating: 50, count: 18))
        let distractor = try self.features(Array(repeating: 100, count: 6))
        let before = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "Stable", modelKey: model,
            references: [slow, slow, slow, reference, reference, reference], observedVariants: [])
        let beforePrepared = try GigaAMEncoderDictionary.prepare(terms: [before], modelKey: model)
        XCTAssertTrue(beforePrepared.words.first?.cohorts.contains { $0.references == [reference, reference, reference] } == true)
        let after = GigaAMEncoderDictionary.Term(entryID: before.entryID, label: before.label, modelKey: model,
            references: [slow, slow, slow, distractor, reference, reference, reference], observedVariants: [])
        let afterPrepared = try GigaAMEncoderDictionary.prepare(terms: [after], modelKey: model)
        let stable = try XCTUnwrap(afterPrepared.words.first?.cohorts.first { $0.references == [reference, reference, reference] },
            "A newly retained reference cannot displace an unchanged compatible triple")
        let stabilitySource = self.transcript("Sable", [("Sable", 0, 0.24)])
        let priorResult = try await GigaAMEncoderDictionary.correct(transcript: stabilitySource,
            features: reference, modelKey: model, words: beforePrepared.words, entries: [])
        let laterResult = try await GigaAMEncoderDictionary.correct(transcript: stabilitySource,
            features: reference, modelKey: model, words: afterPrepared.words, entries: [])
        XCTAssertTrue(priorResult.text == "Stable" && laterResult.text == "Stable",
            "A new unrelated reference cannot regress an existing valid acoustic correction")
        let safeMatch = try GigaAMAcousticMatcher.matchEncoder(query: reference, references: stable.references,
            calibration: stable.calibration, negativeReferences: [reference])
        XCTAssertTrue(safeMatch?.accepted == false, "Stable cohorts still obey the negative veto")
        let prefixOnlyAudio = try self.features([0, 1, 2, 3, 4, 5, 20, 21, 22, 23])
        let truncatedSource = try await GigaAMEncoderDictionary.correct(
            transcript: self.transcript("🙂 Alfadesk!", [("Alfadesk!", 0, 0.4)]),
            features: prefixOnlyAudio, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(truncatedSource.text == "🙂 Alfadesk!" && truncatedSource.accepted.isEmpty &&
            truncatedSource.diagnostics.contains { $0.reason == .sourceTruncation },
            "A perfect sound prefix must not erase the material remainder of a whole CTC word")
        let protected = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            features: reference, modelKey: model, words: prepared.words,
            entries: [.init(id: UUID(), triggers: ["Alfa"], replacement: "UserChoice")])
        XCTAssertTrue(protected.text == "Alfa" && protected.accepted.isEmpty)
        let confident = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)], confidence: 0.9),
            features: reference, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(confident.accepted.isEmpty)
        let wrong = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            features: reference, modelKey: "other", words: prepared.words, entries: [])
        XCTAssertTrue(wrong.accepted.isEmpty && wrong.diagnostics.contains { $0.reason == .wrongModel })
        var negative = term; negative.negatives = [reference]
        let rejected = try GigaAMEncoderDictionary.prepare(terms: [negative], modelKey: model)
        XCTAssertTrue(rejected.words.isEmpty, "Contradictory enrolled negatives cannot produce a calibrated model")
        var recipe = term; recipe.extractorVersion = "different-recipe"
        let wrongRecipe = try GigaAMEncoderDictionary.prepare(terms: [recipe], modelKey: model)
        XCTAssertTrue(wrongRecipe.words.isEmpty)
        let duplicate = try GigaAMEncoderDictionary.prepare(terms: [term, term], modelKey: model)
        XCTAssertTrue(duplicate.diagnostics.contains { $0.reason == .duplicateEntryID })
        let excessCount = try GigaAMEncoderDictionary.prepare(terms: Array(repeating: term, count: 129), modelKey: model)
        XCTAssertTrue(excessCount.words.isEmpty && excessCount.diagnostics.contains { $0.reason == .capacityExceeded })
        let long = try self.features(Array(repeating: 0, count: 375))
        let excessBytes = try GigaAMEncoderDictionary.prepare(terms: (0..<3).map {
            GigaAMEncoderDictionary.Term(entryID: UUID(), label: "Synthetic\($0)", modelKey: model,
                references: Array(repeating: long, count: 10), observedVariants: [])
        }, modelKey: model)
        XCTAssertTrue(excessBytes.words.isEmpty && excessBytes.diagnostics.contains { $0.reason == .capacityExceeded })
        let compoundTerm = GigaAMEncoderDictionary.Term(entryID: UUID(), label: "Alpha Desktop", modelKey: model,
            references: [reference, reference, reference], observedVariants: ["Alfa Desk"])
        let compoundPrepared = try GigaAMEncoderDictionary.prepare(terms: [compoundTerm], modelKey: model)
        let splitSpelling = try await GigaAMEncoderDictionary.correct(
            transcript: self.transcript("Alfa DeskTop!", [("Alfa", 0, 0.08), ("DeskTop!", 0.08, 0.24)]),
            features: reference, modelKey: model, words: compoundPrepared.words, entries: [])
        XCTAssertTrue(splitSpelling.text == "Alpha Desktop!" && splitSpelling.accepted.count == 1,
            "A fully covered CamelCase ASR component does not count as a material extra component")
        let sentence = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa. Desk", [("Alfa.", 0, 0.12), ("Desk", 0.12, 0.24)]),
            features: reference, modelKey: model, words: compoundPrepared.words, entries: [])
        XCTAssertTrue(sentence.accepted.isEmpty && sentence.text == "Alfa. Desk", "Never join a compound across sentence punctuation")
        let role = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("to Alfa", [("to", 0, 0.04), ("Alfa", 0.04, 0.24)]),
            features: reference, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(role.accepted.isEmpty && role.text == "to Alfa", "Do not consume an adjacent preposition")
        let prefixID = UUID(), fullID = UUID()
        let prefix = GigaAMEncoderDictionary.AcceptedSpan(entryID: prefixID, label: "Alpha", wordRange: 0...0,
            frameRange: 0..<6, distance: 0.146, acceptanceDistance: 0.3, spellingSupport: 1)
        let full = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 0...0,
            frameRange: 0..<10, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 0.8, canonicalSupport: 1, additionalComponentSupport: true)
        let compound = GigaAMEncoderDictionary.arbitrate([prefix, full])
        XCTAssertTrue(compound.accepted.count == 1 && compound.accepted[0].entryID == fullID,
            "Complete accepted compound defeats prefix even when prefix quality is slightly better")
        let scalarPrefix = GigaAMEncoderDictionary.AcceptedSpan(entryID: UUID(), label: "Alphabet", wordRange: 0...0,
            frameRange: 0..<10, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1, additionalComponentSupport: true)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, scalarPrefix]).accepted.isEmpty,
            "A scalar spelling prefix does not authorize compound dominance")
        let truncated = try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: "Alpha", canonical: "Alpha Desktop", observedVariants: ["Alpha"]))
        XCTAssertTrue(truncated.phoneticSimilarity == 1 && truncated.canonicalSimilarity < 0.8)
        let aliasExpansion = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 0...0,
            frameRange: 0..<10, distance: 0.001, acceptanceDistance: 0.3, spellingSupport: truncated.phoneticSimilarity,
            canonicalSupport: truncated.canonicalSimilarity)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, aliasExpansion]).accepted.map(\.entryID) == [prefixID],
            "A truncated observed alias and lower distance cannot authorize an extra component")
        var destructivePrefix = prefix
        destructivePrefix.sourceTruncation = true
        let blockedFallback = GigaAMEncoderDictionary.arbitrate([destructivePrefix, aliasExpansion])
        XCTAssertTrue(blockedFallback.accepted.isEmpty &&
            blockedFallback.diagnostics.contains { $0.reason == .sourceTruncation } &&
            blockedFallback.diagnostics.contains { $0.reason == .unconfirmedCompound },
            "A failed full compound cannot fall back to erasing its suffix, or gain admission when the prefix is vetoed")
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([destructivePrefix, full]).accepted.map(\.entryID) == [fullID],
            "A proven full compound remains eligible when the destructive short candidate is retained as evidence")
        let incompleteFull = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 0...2,
            frameRange: 0..<14, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1,
            additionalComponentSupport: true, sourceTruncation: true)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, incompleteFull]).accepted.map(\.entryID) == [prefixID],
            "A full candidate erasing Pro from Alfa Desktop Pro cannot remove a clean short candidate before its own veto")
        for base in ["Alpha", "Claude"] {
            let expanded = base + " AI"
            let spelling = try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: base, canonical: expanded, observedVariants: [base]))
            XCTAssertTrue(spelling.canonicalSimilarity == 1, "Reproduce the unsafe consonant-only score")
            let componentProof = GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: base, canonical: expanded)
            XCTAssertTrue(!componentProof, "A vowel-only component still needs actual source text")
            let shortID = UUID()
            let short = GigaAMEncoderDictionary.AcceptedSpan(entryID: shortID, label: base, wordRange: 0...0,
                frameRange: 0..<6, distance: 0.146, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1)
            let unsupported = GigaAMEncoderDictionary.AcceptedSpan(entryID: UUID(), label: expanded, wordRange: 0...0,
                frameRange: 0..<7, distance: 0.001, acceptanceDistance: 0.3, spellingSupport: 1,
                canonicalSupport: spelling.canonicalSimilarity, additionalComponentSupport: componentProof)
            XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([short, unsupported]).accepted.map(\.entryID) == [shortID],
                "One extra frame and a better distance cannot invent an unspoken AI suffix")
            let actualProof = GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: expanded, canonical: expanded)
            XCTAssertTrue(actualProof)
            let supportedID = UUID()
            let supported = GigaAMEncoderDictionary.AcceptedSpan(entryID: supportedID, label: expanded, wordRange: 0...1,
                frameRange: 0..<10, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1,
                additionalComponentSupport: actualProof)
            XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([short, supported]).accepted.map(\.entryID) == [supportedID])
        }
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "клодкот", canonical: "Claude Code"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Clд-кода", canonical: "Claude Code"))
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Claude A", canonical: "Claude AI"))
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Claude I", canonical: "Claude AI"))
        XCTAssertTrue(!GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Alpha AI", canonical: "Alpha AI Desktop"))
        XCTAssertTrue(GigaAMDictionaryLexicalEvidence.supportsCanonicalComponents(heard: "Alpha AI Desktop", canonical: "Alpha AI Desktop"))
        let noExtraAudio = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 0...0,
            frameRange: 0..<6, distance: 0.001, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, noExtraAudio]).accepted.map(\.entryID) == [prefixID],
            "An extra component needs an extra matched word or trailing audio")
        let twoWordPrefix = GigaAMEncoderDictionary.AcceptedSpan(entryID: prefixID, label: "Alpha", wordRange: 0...1,
            frameRange: 0..<10, distance: 0.146, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 0.5)
        let twoWordFull = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 0...1,
            frameRange: 0..<10, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 1, canonicalSupport: 1, additionalComponentSupport: true)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([twoWordPrefix, twoWordFull]).accepted.map(\.entryID) == [fullID],
            "Two actual matched words can prove the complete compound even if the prefix hit consumed both")
        let other = GigaAMEncoderDictionary.AcceptedSpan(entryID: UUID(), label: "Beta", wordRange: 0...0,
            frameRange: 0..<6, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 1)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, other]).accepted.isEmpty, "Unrelated near-equal labels stay ambiguous")
        let disjoint = GigaAMEncoderDictionary.AcceptedSpan(entryID: UUID(), label: "Beta", wordRange: 0...0,
            frameRange: 10..<16, distance: 0.01, acceptanceDistance: 0.3, spellingSupport: 1)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([prefix, disjoint]).accepted.isEmpty,
            "One merged ASR word cannot be overwritten by one of two disjoint spoken dictionary terms")
        XCTAssertTrue(try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: "в Alfa", canonical: "Alpha", observedVariants: [])).protectsContent)
        XCTAssertTrue(try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: "Alfa to", canonical: "Alpha", observedVariants: [])).protectsContent)
        let laterWindow = try GigaAMEncoderWindow(offset: 20, ownership: 20..<20.24, features: reference)
        let repeated = try await GigaAMEncoderDictionary.correct(
            transcript: self.transcript("Alfa Alfa", [("Alfa", 0, 0.24), ("Alfa", 20, 20.24)]),
            windows: [laterWindow], modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(repeated.text == "Alfa Alpha" && repeated.accepted.count == 1 && repeated.accepted[0].wordRange == 1...1)
        let repeatedSpan = try XCTUnwrap(repeated.accepted.first)
        XCTAssertTrue(repeatedSpan.frameOffset == 500 && repeatedSpan.absoluteFrameRange.lowerBound >= 500)
        XCTAssertTrue(repeatedSpan.canonicalSupport > 0, "Current-source canonical evidence survives window mapping")
        XCTAssertTrue(repeatedSpan.additionalComponentSupport, "Direct component proof survives window mapping")
        let claimedAcrossWindow = try await GigaAMEncoderDictionary.correct(
            transcript: self.transcript("Do Alfa", [("Do", 19.8, 19.96), ("Alfa", 20, 20.24)]),
            windows: [laterWindow], modelKey: model, words: prepared.words,
            entries: [.init(id: UUID(), triggers: ["Do Alfa"], replacement: "UserChoice")])
        XCTAssertTrue(claimedAcrossWindow.text == "Do Alfa" && claimedAcrossWindow.accepted.isEmpty,
            "Global text rules protect phrases partially outside a feature window")
        let ownershipWindows = try [
            GigaAMEncoderWindow(offset: 0, ownership: 0..<0.12, features: reference),
            GigaAMEncoderWindow(offset: 0, ownership: 0.12..<0.24, features: reference),
        ]
        let deduplicated = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            windows: ownershipWindows, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(deduplicated.text == "Alpha" && deduplicated.accepted.count == 1, "Half-open ownership assigns boundary occurrence once")
        let window0 = try GigaAMEncoderWindow(offset: 0, ownership: 0..<0.24, features: reference)
        let same = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("🙂 Alfa!", [("Alfa!", 0, 0.24)]),
            windows: [window0], modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(same.text == result.text && same.accepted.count == result.accepted.count)
        XCTAssertEqual(try XCTUnwrap(same.accepted.first).distance, try XCTUnwrap(result.accepted.first).distance)
        let crossPrefix = GigaAMEncoderDictionary.AcceptedSpan(entryID: prefixID, label: "Alpha", wordRange: 5...5,
            frameRange: 250..<260, distance: 0.146, acceptanceDistance: 0.3, spellingSupport: 1)
        let crossFull = GigaAMEncoderDictionary.AcceptedSpan(entryID: fullID, label: "Alpha Desktop", wordRange: 5...5,
            frameRange: 0..<20, distance: 0.147, acceptanceDistance: 0.3, spellingSupport: 0.8, frameOffset: 250, canonicalSupport: 1, additionalComponentSupport: true)
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([crossPrefix, crossFull]).accepted.first?.entryID == fullID,
            "Cross-window compounds compare absolute audio frames")
        let misaligned = try GigaAMEncoderWindow(offset: 0.01, ownership: 0.01..<0.25, features: reference)
        let invalidWindow = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            windows: [misaligned], modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(invalidWindow.accepted.isEmpty && invalidWindow.diagnostics.contains { $0.reason == .invalidWindows })
        let unsorted = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            windows: [laterWindow, window0], modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(unsorted.accepted.isEmpty && unsorted.diagnostics.contains { $0.reason == .invalidWindows })
        let budgetWindows = try (0..<117).map { i in
            try GigaAMEncoderWindow(offset: 0, ownership: (Double(i) * 15 / 117)..<(Double(i + 1) * 15 / 117), features: long)
        }
        let overBudget = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
            windows: budgetWindows, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(overBudget.accepted.isEmpty && overBudget.diagnostics.contains { $0.reason == .capacityExceeded })
        var overflow = crossPrefix; overflow.frameOffset = Int.max
        XCTAssertTrue(GigaAMEncoderDictionary.arbitrate([overflow]).accepted.isEmpty)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GigaAMEncoderDictionary.correct(transcript: self.transcript("Alfa", [("Alfa", 0, 0.24)]),
                windows: [window0], modelKey: model, words: prepared.words, entries: [])
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled window work must not return accepted output") }
        catch is CancellationError {}
        for mark in [".", ",", "?"] {
            let separated = try await GigaAMEncoderDictionary.correct(
                transcript: self.transcript("🙂 , Alfa" + mark, [(",", 0, 0.04), ("Alfa", 0.04, 0.20), (mark, 0.20, 0.24)]),
                features: reference, modelKey: model, words: prepared.words, entries: [])
            XCTAssertTrue(separated.text == "🙂 , Alpha" + mark && separated.accepted.first?.wordRange == 1...1,
                "Separate leading/trailing punctuation must survive lexical replacement")
        }
        let punctuationOnly = try await GigaAMEncoderDictionary.correct(transcript: self.transcript("?", [("?", 0, 0.24)]),
            features: reference, modelKey: model, words: prepared.words, entries: [])
        XCTAssertTrue(punctuationOnly.accepted.isEmpty && punctuationOnly.text == "?")
        let compoundPunctuation = try await GigaAMEncoderDictionary.correct(
            transcript: self.transcript("Alfa Desk?", [("Alfa", 0, 0.08), ("Desk", 0.08, 0.20), ("?", 0.20, 0.24)]),
            features: reference, modelKey: model, words: compoundPrepared.words, entries: [])
        XCTAssertTrue(compoundPunctuation.text == "Alpha Desktop?" && compoundPunctuation.accepted.first?.wordRange == 0...1)
    }
}
