@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi backup document check: export and import keep every document field and
/// remove only provider keys. Kept apart from the parent's SettingsBackupRoundTripTests.
@MainActor
final class SettingsBackupDocumentRoundTripTests: XCTestCase {
    func testBackupFileKeepsEveryDocumentFieldAndRemovesOnlyProviderKeys() throws {
        let suite = "BackupDocumentRoundTrip-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = SettingsStore(defaults: defaults, initializeDesktop: false).makeBackupPayload()
        let provider = SettingsStore.SavedProvider(id: "synthetic", name: "Synthetic", baseURL: "https://synthetic.invalid/v1",
                                                   apiKey: "sk-synthetic-secret", models: ["synthetic-model"])
        settings.savedProviders = [provider]
        // The file stores whole-second ISO 8601 dates.
        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
        var prompt = SettingsStore.DictationPromptProfile(name: "Synthetic", prompt: "Synthetic prompt", mode: .dictate)
        prompt.createdAt = fixedDate
        prompt.updatedAt = fixedDate
        var binding = SettingsStore.AppPromptBinding(mode: .dictate, appBundleID: "com.example.synthetic",
                                                     appName: "Synthetic", promptID: prompt.id)
        binding.createdAt = fixedDate
        binding.updatedAt = fixedDate
        let enrollment = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 2, modelKey: "parakeet-v2",
                                                        inspectionID: UUID())
        let document = AppBackupDocument(
            schemaVersion: .current,
            appVersion: "fixture",
            exportedAt: fixedDate,
            settings: settings,
            promptProfiles: [prompt],
            appPromptBindings: [binding],
            transcriptionHistory: [TranscriptionHistoryEntry(timestamp: fixedDate,
                                                             rawText: "raw", processedText: "processed", appName: "Synthetic",
                                                             windowTitle: "Synthetic", wasAIProcessed: false)],
            pronunciationProfiles: [PronunciationDictionaryProfile(dictionaryEntryID: UUID(), label: "Word", modelKey: "parakeet-v2",
                                                                   hiddenSize: 2, enrollments: [enrollment])]
        )

        let encoded = try BackupService.shared.encode(document)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("sk-synthetic-secret"))
        let decoded = try BackupService.shared.decode(encoded)
        // Every field survives export and import; only the provider key is removed.
        var expected = document
        expected.settings.savedProviders = [provider.redactingAPIKey()]
        // Some settings values encode lossily on their own; compare settings by their encoding.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(decoded.settings), try encoder.encode(expected.settings))
        expected.settings = decoded.settings
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.settings.savedProviders.map(\.apiKey), [""])
    }
}
