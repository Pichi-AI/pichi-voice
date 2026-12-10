import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class SettingsBackupRoundTripTests: XCTestCase {
    func testMeetingLocationOnboardingStepResumesWithoutResettingCompletedSetup() throws {
        let suite = "MeetingLocationOnboarding-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "OnboardingCompleted")
        defaults.set(5, forKey: "OnboardingCurrentStep")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertTrue(settings.onboardingCompleted, "Adding an optional step must preserve completed onboarding")
        XCTAssertEqual(settings.onboardingCurrentStep, 5, "The existing AI step keeps its persisted index")

        settings.onboardingCompleted = false
        settings.onboardingCurrentStep = 6
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.onboardingCurrentStep, 6, "The optional location step must survive relaunch")
        XCTAssertFalse(reloaded.onboardingCompleted)
        reloaded.onboardingCurrentStep = 7
        XCTAssertEqual(reloaded.onboardingCurrentStep, 7, "The optional account step must survive relaunch")
        reloaded.onboardingCurrentStep = 8
        XCTAssertEqual(reloaded.onboardingCurrentStep, 8, "The current final setup step must survive relaunch")
        reloaded.onboardingCurrentStep = Int.max
        XCTAssertEqual(reloaded.onboardingCurrentStep, 8)
        defaults.set(Int.max, forKey: "OnboardingCurrentStep")
        XCTAssertEqual(reloaded.onboardingCurrentStep, 8)
        reloaded.onboardingCurrentStep = -1
        XCTAssertEqual(reloaded.onboardingCurrentStep, 0)
    }

    func testHoldSpaceMuteRoundTripsAndLegacyBackupDefaultsOff() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let meeting = self.meetingDefaults()
            settings.meetingRecordingDefaults = meeting
            settings.holdSpaceToMute = true
            let encoded = try JSONEncoder().encode(settings.makeBackupPayload())
            let decoded = try JSONDecoder().decode(SettingsBackupPayload.self, from: encoded)
            XCTAssertEqual(decoded.holdSpaceToMute, true)
            settings.holdSpaceToMute = false
            settings.restore(from: decoded)
            XCTAssertTrue(settings.holdSpaceToMute)
            XCTAssertEqual(settings.meetingRecordingDefaults, meeting)

            let legacy = try self.payload(removing: ["holdSpaceToMute"])
            XCTAssertNil(legacy.holdSpaceToMute)
            settings.restore(from: legacy)
            XCTAssertFalse(settings.holdSpaceToMute)
            XCTAssertEqual(settings.meetingRecordingDefaults, meeting)
        }
    }

    func testProviderConnectionMetadataRoundTripsWithoutSecretsAndLegacyPreservesValues() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let metadata = ["yandex": ["project": "synthetic-folder"], "gigachat": ["scope": "GIGACHAT_API_B2B"]]
            settings.providerConnectionOptions = metadata.merging(["unknown": ["apiKey": "must-not-export"]]) { old, _ in old }
            XCTAssertEqual(settings.providerConnectionOptions, metadata)
            let encoded = try JSONEncoder().encode(settings.makeBackupPayload())
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("must-not-export"))
            let decoded = try JSONDecoder().decode(SettingsBackupPayload.self, from: encoded)
            XCTAssertEqual(decoded.providerConnectionOptions, metadata)
            settings.providerConnectionOptions = [:]
            settings.restore(from: decoded)
            XCTAssertEqual(settings.providerConnectionOptions, metadata)
            let legacy = try self.payload(removing: ["providerConnectionOptions"])
            settings.restore(from: legacy)
            XCTAssertEqual(settings.providerConnectionOptions, metadata)
            var cleared = decoded
            cleared.providerConnectionOptions = [:]
            settings.restore(from: cleared)
            XCTAssertTrue(settings.providerConnectionOptions.isEmpty)
        }
    }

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

    func testDetailedAnalyticsDefaultsOffWithoutWritingConsent() throws {
        let suite = "AnalyticsConsentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(defaults.object(forKey: "ShareAnonymousAnalytics"))
        XCTAssertFalse(SettingsStore.detailedAnalyticsEnabled(in: defaults))
        XCTAssertNil(defaults.object(forKey: "ShareAnonymousAnalytics"))
    }

    func testDetailedAnalyticsPreservesExplicitLegacyChoicesAcrossReload() throws {
        let suite = "AnalyticsConsentTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for consent in [true, false] {
            defaults.set(consent, forKey: "ShareAnonymousAnalytics")
            let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(SettingsStore.detailedAnalyticsEnabled(in: reloaded), consent)
            XCTAssertEqual(reloaded.object(forKey: "ShareAnonymousAnalytics") as? Bool, consent)
        }
    }

    func testSettingsRestoreNotifiesAnalyticsOfEffectiveConsentChanges() throws {
        let suite = "AnalyticsRestoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var changes: [Bool] = []
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false, updateDetailedAnalytics: { enabled, persist in
            XCTAssertNotEqual(SettingsStore.detailedAnalyticsEnabled(in: defaults), enabled)
            persist()
            XCTAssertEqual(SettingsStore.detailedAnalyticsEnabled(in: defaults), enabled)
            changes.append(enabled)
        })
        let disabled = settings.makeBackupPayload()
        settings.shareDetailedAnalytics = true
        let enabled = settings.makeBackupPayload()
        XCTAssertEqual(changes, [true])
        changes.removeAll()

        settings.restore(from: disabled)
        settings.restore(from: disabled)
        settings.restore(from: enabled)

        XCTAssertEqual(changes, [false, true])
    }

    func testModernBackupExportsAndRestoresMeetingIdleAndPromptConfiguration() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let profile = self.profile(id: "backup-dictation")
            let meeting = self.meetingDefaults()
            let configurations = self.configurations(profileID: profile.id)
            settings.dictationPromptProfiles = [profile]
            settings.meetingRecordingDefaults = meeting
            settings.privateAIIdleUnload = .oneHour
            settings.dictationPromptConfigurations = configurations
            let payload = settings.makeBackupPayload()
            let encoded = try JSONEncoder().encode(payload)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertNotNil(json["meetingRecordingDefaults"])
            XCTAssertEqual(json["privateAIIdleUnload"] as? Int, 60)
            XCTAssertNotNil(json["dictationPromptConfigurations"])

            settings.meetingRecordingDefaults = .unconfigured
            settings.privateAIIdleUnload = .never
            settings.dictationPromptConfigurations = [:]
            settings.dictationPromptProfiles = []
            try settings.restore(
                from: JSONDecoder().decode(SettingsBackupPayload.self, from: encoded),
                promptProfiles: [profile],
                appPromptBindings: []
            )
            XCTAssertEqual(settings.meetingRecordingDefaults, meeting)
            XCTAssertEqual(settings.privateAIIdleUnload, .oneHour)
            XCTAssertEqual(settings.dictationPromptConfigurations, configurations)
            XCTAssertEqual(settings.dictationPromptShortcutAssignments().count, 3)
            XCTAssertEqual(settings.selectedProviderID, payload.selectedProviderID)
            XCTAssertEqual(settings.primaryDictationShortcuts, payload.primaryDictationShortcuts)
        }
    }

    func testLegacyAbsentFieldsPreserveCurrentPreferences() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let profile = self.profile(id: "legacy-survivor")
            settings.dictationPromptProfiles = [profile]
            let payload = try self.payload(removing: [
                "meetingRecordingDefaults", "privateAIIdleUnload", "dictationPromptConfigurations",
            ])
            let meeting = self.meetingDefaults()
            let configurations = self.configurations(profileID: profile.id)
            settings.meetingRecordingDefaults = meeting
            let recentApplication = MeetingApplicationIdentity(bundleIdentifier: "fixture.recent", processID: 55, displayName: "Recent")
            settings.meetingRecentApplication = recentApplication
            settings.privateAIIdleUnload = .thirtyMinutes
            settings.dictationPromptConfigurations = configurations
            settings.restore(from: payload, promptProfiles: [profile], appPromptBindings: [])
            XCTAssertEqual(settings.meetingRecordingDefaults, meeting)
            XCTAssertEqual(settings.meetingRecentApplication, recentApplication)
            XCTAssertEqual(settings.privateAIIdleUnload, .thirtyMinutes)
            XCTAssertEqual(settings.dictationPromptConfigurations, configurations)
        }
    }

    func testRestoredMeetingSourceSupersedesPreviousAppChoice() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            var meeting = self.meetingDefaults()
            meeting.mode = .onlineCall
            settings.meetingRecordingDefaults = meeting
            let payload = settings.makeBackupPayload()
            settings.meetingRecentApplication = MeetingApplicationIdentity(bundleIdentifier: "fixture.stale", processID: 55, displayName: "Old app")
            settings.restore(from: payload)
            XCTAssertNil(settings.meetingRecentApplication)
            XCTAssertEqual(settings.meetingRecordingDefaults, meeting)
            let effective = settings.meetingRecordingDefaults.preferringLastPickedApplication(settings.meetingRecentApplication)
            XCTAssertEqual(effective.applicationBundleIdentifier, meeting.applicationBundleIdentifier)
            XCTAssertEqual(effective.microphoneCaptureDeviceID, meeting.microphoneCaptureDeviceID)
            XCTAssertEqual(effective.languageCode, meeting.languageCode)
        }
    }

    func testCustomAccentRendersWithDefaultBrandPresetInBothThemes() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            settings.accentColorOption = .brand
            settings.customAccentColorHex = "#FF2D55"
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let host = NSHostingView(rootView: AdaptiveAppTheme(accent: settings.accentColor) {
                    ThemeAccentFixture().frame(width: 32, height: 32)
                })
                host.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
                host.appearance = NSAppearance(named: appearance)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let pixel = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                XCTAssertEqual(pixel.redComponent, 1, accuracy: 0.015)
                XCTAssertEqual(pixel.greenComponent, 45.0 / 255, accuracy: 0.015)
                XCTAssertEqual(pixel.blueComponent, 85.0 / 255, accuracy: 0.015)
            }
        }
    }

    func testCustomAccentColorRoundTripsAndPresetClearsIt() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            XCTAssertEqual(Color(hex: "#3AC8C6")?.hexString, "#3AC8C6")

            settings.accentColorOption = .purple
            settings.customAccentColorHex = "#FF2D55"
            XCTAssertEqual(settings.accentColor.hexString, "#FF2D55")
            let encoded = try JSONEncoder().encode(settings.makeBackupPayload())

            settings.accentColorOption = .green
            XCTAssertNil(settings.customAccentColorHex)
            try settings.restore(
                from: JSONDecoder().decode(SettingsBackupPayload.self, from: encoded),
                promptProfiles: settings.dictationPromptProfiles,
                appPromptBindings: []
            )
            XCTAssertEqual(settings.accentColorOption, .purple)
            XCTAssertEqual(settings.customAccentColorHex, "#FF2D55")

            settings.restore(
                from: try self.payload(removing: ["customAccentColorHex"]),
                promptProfiles: settings.dictationPromptProfiles,
                appPromptBindings: []
            )
            XCTAssertNil(settings.customAccentColorHex)
        }
    }

    func testExplicitEmptyPromptConfigurationsClearPreviousMappings() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            settings.dictationPromptConfigurations = [:]
            let payload = settings.makeBackupPayload()
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
            XCTAssertEqual((json["dictationPromptConfigurations"] as? [String: Any])?.count, 0)
            settings.dictationPromptConfigurations = self.configurations(profileID: "previous")
            settings.restore(from: payload, promptProfiles: [], appPromptBindings: [])
            XCTAssertTrue(settings.dictationPromptConfigurations.isEmpty)
            XCTAssertTrue(settings.dictationPromptShortcutAssignments().isEmpty)
        }
    }

    func testImportedPromptConfigurationsUseRestoredProfilesAndCannotActivateInvalidReferences() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let valid = self.profile(id: "imported")
            let edit = self.profile(id: "edit-only", mode: .edit)
            let shortcut = HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .option])
            let imported: [String: SettingsStore.DictationPromptConfiguration] = [
                "profile:imported": .init(shortcut: shortcut, providerID: "openai", modelName: "imported-model"),
                "profile:missing": .init(shortcut: shortcut, providerID: "openai", modelName: "missing-model"),
                "profile:edit-only": .init(shortcut: shortcut, providerID: "openai", modelName: "edit-model"),
                "unknown": .init(shortcut: shortcut),
                "__default__": .init(shortcut: HotkeyShortcut(keyCode: 2, modifierFlags: []), providerID: "openai", modelName: "default-model"),
                "__privateAI__": .init(shortcut: shortcut, providerID: "apple-intelligence", modelName: "retired-model"),
            ]
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings.makeBackupPayload())) as? [String: Any])
            json["dictationPromptConfigurations"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(imported))
            let payload = try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: json))
            settings.dictationPromptProfiles = [self.profile(id: "previous")]
            settings.dictationPromptConfigurations = ["profile:previous": .init(shortcut: shortcut)]
            settings.restore(from: payload, promptProfiles: [valid, edit], appPromptBindings: [])

            XCTAssertEqual(settings.dictationPromptConfigurations["profile:imported"], imported["profile:imported"])
            XCTAssertNil(settings.dictationPromptConfigurations["profile:missing"])
            XCTAssertNil(settings.dictationPromptConfigurations["profile:edit-only"])
            XCTAssertNil(settings.dictationPromptConfigurations["profile:previous"])
            XCTAssertNil(settings.dictationPromptConfigurations["unknown"])
            XCTAssertNil(settings.dictationPromptConfiguration(for: .default).shortcut)
            XCTAssertEqual(settings.dictationPromptConfiguration(for: .default).modelName, "default-model")
            XCTAssertEqual(settings.dictationPromptConfigurations["__privateAI__"], .init(shortcut: shortcut))
            XCTAssertEqual(settings.dictationPromptShortcutAssignments().count, 2)
            XCTAssertEqual(settings.selectedProviderID, payload.selectedProviderID)
            XCTAssertEqual(settings.primaryDictationShortcuts, payload.primaryDictationShortcuts)
        }
    }

    func testLegacyLinkedEditUsesRestoredPromptProvider() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            settings.selectedProviderID = "openai"
            settings.rewriteModeLinkedToGlobal = true
            settings.setDictationPromptSelection(.default, for: .primary)
            settings.dictationPromptConfigurations = ["__default__": .init(providerID: "openai", modelName: "gpt-4o-mini")]
            let payload = settings.makeBackupPayload()
            settings.dictationPromptConfigurations = ["__default__": .init(providerID: "anthropic", modelName: "claude-haiku")]

            settings.restore(from: payload, promptProfiles: [], appPromptBindings: [])

            XCTAssertEqual(settings.rewriteModeSelectedProviderID, "openai")
            XCTAssertFalse(settings.rewriteModeLinkedToGlobal)
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .default)
            XCTAssertEqual(settings.selectedProviderID, payload.selectedProviderID)
            XCTAssertEqual(settings.primaryDictationShortcuts, payload.primaryDictationShortcuts)
        }
    }

    func testIndependentEditBackupKeepsItsOwnProvider() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            settings.rewriteModeLinkedToGlobal = false
            settings.rewriteModeSelectedProviderID = "anthropic"
            settings.rewriteModeSelectedModel = "saved-edit-model"
            let payload = settings.makeBackupPayload()
            settings.rewriteModeSelectedProviderID = "openai"
            settings.restore(from: payload, promptProfiles: [], appPromptBindings: [])
            XCTAssertEqual(settings.rewriteModeSelectedProviderID, "anthropic")
            XCTAssertEqual(settings.rewriteModeSelectedModel, "saved-edit-model")
            XCTAssertFalse(settings.rewriteModeLinkedToGlobal)
        }
    }

    func testDictionaryPromptDelayDefaultsAndRejectsUnknownStoredValues() throws {
        try self.withSavedDefaults {
            let defaults = UserDefaults.standard
            let settings = SettingsStore.shared
            defaults.removeObject(forKey: "AutomaticDictionaryPromptDelay")
            XCTAssertEqual(settings.automaticDictionaryPromptDelay, .three)
            for invalid in [-1, 0, 999, 4000] {
                defaults.set(invalid, forKey: "AutomaticDictionaryPromptDelay")
                XCTAssertEqual(settings.automaticDictionaryPromptDelay, .three)
            }
        }
    }

    func testDictionaryPromptDelayBackupRoundTripAndLegacyPreservation() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let enabled = settings.automaticDictionaryLearningEnabled
            let frequency = settings.automaticDictionarySuggestionFrequency
            for delay in SettingsStore.AutomaticDictionaryPromptDelay.allCases {
                settings.automaticDictionaryPromptDelay = delay
                let data = try JSONEncoder().encode(settings.makeBackupPayload())
                let payload = try JSONDecoder().decode(SettingsBackupPayload.self, from: data)
                settings.automaticDictionaryPromptDelay = .three
                settings.restore(from: payload, promptProfiles: [], appPromptBindings: [])
                XCTAssertEqual(settings.automaticDictionaryPromptDelay, delay)
                XCTAssertEqual(settings.automaticDictionaryLearningEnabled, enabled)
                XCTAssertEqual(settings.automaticDictionarySuggestionFrequency, frequency)
            }
            let legacy = try self.payload(removing: ["automaticDictionaryPromptDelay"])
            settings.automaticDictionaryPromptDelay = .threeQuarters
            settings.restore(from: legacy, promptProfiles: [], appPromptBindings: [])
            XCTAssertEqual(settings.automaticDictionaryPromptDelay, .threeQuarters)
        }
    }

    private func payload(removing keys: [String]) throws -> SettingsBackupPayload {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsStore.shared.makeBackupPayload())) as? [String: Any])
        for key in keys {
            json.removeValue(forKey: key)
        }
        return try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func profile(id: String, mode: SettingsStore.PromptMode = .dictate) -> SettingsStore.DictationPromptProfile {
        .init(id: id, name: "Backup fixture", prompt: "Keep these words", mode: mode)
    }

    private func configurations(profileID: String) -> [String: SettingsStore.DictationPromptConfiguration] {
        [
            "__default__": .init(shortcut: HotkeyShortcut(keyCode: 2, modifierFlags: .control), providerID: "openai", modelName: "default-model"),
            "__privateAI__": .init(shortcut: HotkeyShortcut(keyCode: 3, modifierFlags: .control), providerID: "fluid-fixture", modelName: "private-model"),
            "profile:\(profileID)": .init(shortcut: HotkeyShortcut(keyCode: 5, modifierFlags: .control), providerID: "custom:fixture", modelName: "profile-model"),
        ]
    }

    private func meetingDefaults() -> MeetingRecordingDefaults {
        .init(
            isConfigured: true,
            mode: .inRoom,
            applicationBundleIdentifier: "fixture.meeting",
            applicationDisplayName: "Fixture Meeting",
            microphoneCaptureDeviceID: "fixture-capture",
            microphoneCoreAudioUID: "fixture-core-audio",
            microphoneRole: .shared,
            languageCode: "fr"
        )
    }

    private func withSavedDefaults(_ body: () throws -> Void) throws {
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let original = defaults.persistentDomain(forName: domain)
        defer {
            if let original {
                defaults.setPersistentDomain(original, forName: domain)
            } else {
                defaults.removePersistentDomain(forName: domain)
            }
        }
        try body()
    }
}

extension SettingsBackupRoundTripTests {
    func testMeetingShortcutRestoreAssignedUnassignedAndLegacyBackups() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let assigned = HotkeyShortcut(keyCode: 46, modifierFlags: [.control, .option, .command])
            let replacement = HotkeyShortcut(keyCode: 46, modifierFlags: [.command, .shift])
            let primary = settings.primaryDictationShortcuts
            let meetingDefaults = settings.meetingRecordingDefaults
            settings.meetingRecordingHotkeyShortcut = assigned
            let assignedPayload = try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONEncoder().encode(settings.makeBackupPayload()))
            settings.meetingRecordingHotkeyShortcut = nil
            let unassignedPayload = try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONEncoder().encode(settings.makeBackupPayload()))
            let legacyPayload = try self.payload(removing: ["meetingRecordingHotkeyShortcut", "meetingRecordingShortcutEnabled"])

            settings.meetingRecordingHotkeyShortcut = replacement
            settings.restore(from: assignedPayload)
            XCTAssertEqual(settings.meetingRecordingHotkeyShortcut, assigned)
            settings.restore(from: unassignedPayload)
            XCTAssertNil(settings.meetingRecordingHotkeyShortcut)
            settings.meetingRecordingHotkeyShortcut = replacement
            settings.restore(from: legacyPayload)
            XCTAssertEqual(settings.meetingRecordingHotkeyShortcut, replacement)
            XCTAssertEqual(settings.primaryDictationShortcuts, primary)
            XCTAssertEqual(settings.meetingRecordingDefaults, meetingDefaults)
        }
    }
}

private struct ThemeAccentFixture: View {
    @Environment(\.theme) private var theme
    var body: some View { self.theme.palette.accent }
}
