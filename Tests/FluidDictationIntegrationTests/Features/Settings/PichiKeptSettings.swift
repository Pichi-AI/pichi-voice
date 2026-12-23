@testable import FluidVoice_Debug

/// The values of some settings before a test, and the way back to them. The settings of the test program outlive it.
@MainActor
struct PichiKeptSettings {
    private var restores: [() -> Void] = []

    init<each Value>(_ settings: repeat ReferenceWritableKeyPath<SettingsStore, each Value>) {
        repeat self.keep(each settings)
    }

    func restore() {
        self.restores.reversed().forEach { $0() }
    }

    private mutating func keep<Value>(_ setting: ReferenceWritableKeyPath<SettingsStore, Value>) {
        let value = SettingsStore.shared[keyPath: setting]
        self.restores.append { SettingsStore.shared[keyPath: setting] = value }
    }
}
