@testable import FluidVoice_Debug
import Foundation
import XCTest

/// macOS can answer a running app with empty settings while their file is intact. A list read as empty and saved with
/// one more entry would then replace the whole list.
@MainActor
final class PichiUnreadSettingsTests: XCTestCase {
    /// What macOS answers: only what was saved since it stopped reading the file.
    private nonisolated final class Answers: UserDefaults, @unchecked Sendable {
        var values: [String: Any] = [:]
        override func object(forKey key: String) -> Any? { self.values[key] }
        override func set(_ value: Any?, forKey key: String) { self.values[key] = value }
    }

    private let answers = Answers(suiteName: nil)!
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("PichiUnreadSettings-\(UUID().uuidString).plist")
    private let priority: [SettingsStore.MicrophonePriorityEntry] = [.init(uid: "desk", name: "Desk"), .init(uid: "headset", name: "Headset")]

    override func setUp() async throws {
        try await super.setUp()
        self.addTeardownBlock { [file] in try? FileManager.default.removeItem(at: file) }
    }

    private func store(_ answers: Answers) -> SettingsStore {
        SettingsStore(defaults: PrivateProfileDefaults(guestDefaults: answers, guestFile: self.file), initializeDesktop: false)
    }

    /// Two words and two microphones saved while macOS still read the settings.
    private func saveSettings() throws {
        let earlier = Answers(suiteName: nil)!
        let store = self.store(earlier)
        store.customDictionaryEntries = ["Ada", "Grace"].map { .init(triggers: [], replacement: $0) }
        store.microphonePriority = self.priority
        XCTAssertTrue((earlier.values as NSDictionary).write(to: self.file, atomically: true))
    }

    private func words(_ store: SettingsStore) -> [String] { store.customDictionaryEntries.map(\.replacement) }

    func testANewWordJoinsTheSavedDictionary() throws {
        try self.saveSettings()
        let store = self.store(self.answers)
        XCTAssertEqual(self.words(store), ["Ada", "Grace"], "The file answers for macOS")

        store.customDictionaryEntries.append(.init(triggers: [], replacement: "Alan"))
        XCTAssertEqual(self.words(store), ["Ada", "Grace", "Alan"])
        let sent = try JSONDecoder().decode([SettingsStore.CustomDictionaryEntry].self,
                                            from: XCTUnwrap(self.answers.values["CustomDictionaryEntries"] as? Data))
        XCTAssertEqual(sent.map(\.replacement), ["Ada", "Grace", "Alan"], "macOS saves the whole list")
        XCTAssertEqual(store.microphonePriority, self.priority, "Settings that were not saved again still come from the file")
        XCTAssertNil(self.answers.values[PrivateProfileDefaults.savedMark], "The settings stay recognised as unread")
    }

    func testASettingRemovedWhileMacOSDoesNotReadStaysRemoved() throws {
        try self.saveSettings()
        let defaults = PrivateProfileDefaults(guestDefaults: self.answers, guestFile: self.file)
        XCTAssertNotNil(defaults.data(forKey: "CustomDictionaryEntries"))
        defaults.removeObject(forKey: "CustomDictionaryEntries")
        XCTAssertNil(defaults.data(forKey: "CustomDictionaryEntries"), "The file still has it until macOS writes the change")
        XCTAssertNotNil(defaults.data(forKey: "MicrophonePriority"), "Other settings still come from the file")

        defaults.set(Data("[]".utf8), forKey: "CustomDictionaryEntries")
        self.answers.values = [:]
        XCTAssertNotNil(defaults.data(forKey: "CustomDictionaryEntries"), "Saved again, it is no longer removed")
    }

    func testASettingRemovedFromReadSettingsStaysRemoved() throws {
        try self.saveSettings()
        self.answers.values = [PrivateProfileDefaults.savedMark: true]
        let store = self.store(self.answers)
        XCTAssertEqual(self.words(store), [])
        XCTAssertEqual(store.microphonePriority, [])
    }

    func testSettingsOfAnEarlierVersionAreMarkedWithTheFirstChange() throws {
        XCTAssertTrue((["FluidMeetEnabled": false] as NSDictionary).write(to: self.file, atomically: true))
        let store = self.store(self.answers)
        XCTAssertEqual(self.words(store), [], "A file without the mark does not answer")
        XCTAssertTrue(self.answers.values.isEmpty, "Reading saves nothing")

        store.customDictionaryEntries = [.init(triggers: [], replacement: "Ada")]
        XCTAssertEqual(self.answers.values[PrivateProfileDefaults.savedMark] as? Bool, true)
        XCTAssertEqual(self.words(store), ["Ada"])
    }

    func testSettingsWithoutAKnownFileKeepTheirExactContent() {
        let store = SettingsStore(defaults: PrivateProfileDefaults(guestDefaults: self.answers), initializeDesktop: false)
        store.customDictionaryEntries = []
        XCTAssertEqual(Array(self.answers.values.keys), ["CustomDictionaryEntries"])
    }

    /// The app's own settings and those of a signed-in profile, as macOS keeps them.
    func testSavedSettingsOfEveryProfileCarryTheMark() throws {
        let original = PrivateProfileStorage.current
        let profile = try PrivateProfileStorage.proposed(
            context: .init(identity: .init(issuer: "https://synthetic.invalid", subject: "unread", internalUserID: "unread"),
                           organizationID: nil, workspaceID: nil, generation: UUID()),
            generation: UUID()
        )
        let domain = AppBrand.storageNamespace + ".private-profile." + profile.id
        PrivateProfileStorage.select(profile)
        defer {
            PrivateProfileStorage.select(original)
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        let defaults = PrivateProfileDefaults()
        defaults.set("private", forKey: "PichiUnreadSettingsProbe")
        XCTAssertEqual(defaults.string(forKey: "PichiUnreadSettingsProbe"), "private")
        XCTAssertEqual(UserDefaults.standard.persistentDomain(forName: domain)?[PrivateProfileDefaults.savedMark] as? Bool, true)

        // A setting of the device goes to the app's own settings, whatever profile is selected.
        defaults.set(defaults.object(forKey: "SnoozedUpdateVersion"), forKey: "SnoozedUpdateVersion")
        let own = try UserDefaults.standard.persistentDomain(forName: XCTUnwrap(Bundle.main.bundleIdentifier))
        XCTAssertEqual(own?[PrivateProfileDefaults.savedMark] as? Bool, true)
    }
}
