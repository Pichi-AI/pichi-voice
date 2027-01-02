extension SettingsSection {
    func preparationDelay(reduceMotion: Bool) -> UInt64? {
        self == .audio ? nil : (reduceMotion ? 120_000_000 : 240_000_000)
    }
}
