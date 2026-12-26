@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class IndicAdmissionTests: XCTestCase {
    private func settings() throws -> SettingsStore {
        let suite = "IndicAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return SettingsStore(defaults: defaults, initializeDesktop: false)
    }

    func testDictationAndFileChunksKeepBothOptionsUntilTheirOwnLeaseEnds() async throws {
        let settings = try self.settings()
        let provider = IndicProvider(modelsDirectory: nil, settings: settings)
        let admitted: any TranscriptionProvider = provider
        let first = UUID()
        let next = UUID()
        settings.selectedIndicLanguage = .tamil
        settings.selectedIndicScript = .romanized
        try admitted.beginAdmittedTranscription(leaseID: first)
        settings.selectedIndicLanguage = .hindi
        settings.selectedIndicScript = .mixed
        try admitted.beginAdmittedTranscription(leaseID: first)
        XCTAssertThrowsError(try admitted.beginAdmittedTranscription(leaseID: next)) {
            XCTAssertTrue($0 is CancellationError)
        }
        await admitted.endAdmittedTranscription(leaseID: next)
        XCTAssertEqual(provider.selection.language, .tamil)
        XCTAssertEqual(provider.selection.script, .romanized)

        await admitted.endAdmittedTranscription(leaseID: first)
        try admitted.beginAdmittedTranscription(leaseID: next)
        settings.selectedIndicScript = .native
        await admitted.endAdmittedTranscription(leaseID: first)
        XCTAssertEqual(provider.selection.language, .hindi)
        XCTAssertEqual(provider.selection.script, .mixed)
        await admitted.endAdmittedTranscription(leaseID: next)
        XCTAssertEqual(provider.selection.script, .native)
    }

    func testReplayingSetupChangesTheLanguageWithoutResettingTheWritingSystem() throws {
        let settings = try self.settings()
        let route = try XCTUnwrap(VoiceEngineLanguageCatalog.routes(forLanguageID: "ta", availableModels: [.indic]).first)
        XCTAssertEqual(settings.selectedIndicScript, .native)
        for script in IndicScript.allCases {
            VoiceEngineLanguageCatalog.apply(.indic(.hindi, script), to: settings)
            VoiceEngineLanguageCatalog.apply(route, to: settings)
            XCTAssertEqual(settings.selectedIndicLanguage, .tamil)
            XCTAssertEqual(settings.selectedIndicScript, script)
            XCTAssertEqual(settings.onboardingSelectedLanguageID, "ta")
        }
    }

    func testDashboardUsesTheSpokenLanguageForEveryScriptAndSettingsSurviveBackup() throws {
        guard SettingsStore.SpeechModel.availableModels.contains(.indic) else { throw XCTSkip("Apple silicon required") }
        let settings = try self.settings()
        settings.selectedSpeechModel = .indic
        settings.selectedIndicLanguage = .tamil
        for script in IndicScript.allCases {
            settings.selectedIndicScript = script
            XCTAssertEqual(VoiceEngineLanguageCatalog.currentLanguage(settings: settings)?.id, "ta")
            XCTAssertEqual(VoiceEngineLanguageCatalog.preferredLanguageID(settings: settings), "ta")
        }
        settings.selectedIndicScript = .romanized
        let encoded = try JSONEncoder().encode(settings.makeBackupPayload())
        var backup = try JSONDecoder().decode(SettingsBackupPayload.self, from: encoded)
        settings.selectedIndicLanguage = .hindi
        settings.selectedIndicScript = .native
        settings.restore(from: backup)
        XCTAssertEqual(settings.selectedIndicLanguage, .tamil)
        XCTAssertEqual(settings.selectedIndicScript, .romanized)

        backup.selectedIndicLanguage = nil
        backup.selectedIndicScript = nil
        settings.selectedIndicLanguage = .marathi
        settings.selectedIndicScript = .mixed
        settings.restore(from: backup)
        XCTAssertEqual(settings.selectedIndicLanguage, .marathi)
        XCTAssertEqual(settings.selectedIndicScript, .mixed)
    }

    func testReleasingRuntimeDoesNotRemoveIncompleteFilesAndStaleDeltaRequestsFullAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = IndicArchive.shared.cacheDirectory(in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = directory.appendingPathComponent("manifest.json")
        try Data("partial".utf8).write(to: marker)
        let provider = IndicProvider(modelsDirectory: root, settings: try self.settings())
        let probe = SpeechModelInstallationSnapshot.Probe(modelID: SettingsStore.SpeechModel.indic.id, kind: .indic)
        let installed = try await SpeechModelInstallationSnapshot.scan([probe], modelsDirectory: root)
        XCTAssertTrue(installed.isEmpty)
        await provider.releaseResidency()
        XCTAssertFalse(provider.isReady)
        XCTAssertNil(provider.incrementalPreviewDeltaStart(totalSampleCount: 2))
        do {
            _ = try await provider.transcribeStreamingDelta([0], totalSampleCount: 2)
            XCTFail("A stale delta must request the full audio prefix")
        } catch IncrementalPreviewRequest.needsFullAudio {}
        XCTAssertEqual(try Data(contentsOf: marker), Data("partial".utf8))
    }

    func testScriptNamesAndModelErrorsUseTheInterfaceLanguage() {
        let errors: [IndicTranscriber.Failure] = [
            .missingOutput("output"), .unsupportedLanguage("ta"), .unsupportedScript("mixed"), .unexpectedLayout("tokens"),
        ]
        let russian = PichiInterfaceLanguageOverride.run(.russian) {
            IndicScript.allCases.map(\.title) + errors.compactMap(\.errorDescription)
        }
        XCTAssertEqual(russian.count, 7)
        XCTAssertTrue(russian.allSatisfy { $0.range(of: "[а-яё]", options: .regularExpression) != nil })
        XCTAssertTrue(russian.contains { $0.contains("tokens") })
    }
}
