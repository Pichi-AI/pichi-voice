import Foundation

/// Names for the preference domains a native probe creates in the user's real
/// preferences folder. Run the probe through Tests/Support/synthetic_preferences.py:
/// it gives each run a unique namespace and, after the probe exits, also after a
/// failure, removes every domain under that namespace or listed by `record`.
nonisolated enum SyntheticPreferences {
    /// This run's namespace, unique per run.
    static let namespace = environment("PICHI_SYNTHETIC_PREFERENCES_NAMESPACE")

    /// A suite name inside this run's namespace.
    static func suiteName(_ component: String) -> String {
        namespace + "." + component
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [String] = []

    /// Lists a domain outside the namespace for removal. Call it before the
    /// probe first writes the domain, so a crash cannot leave it unlisted.
    static func record(_ domain: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !recorded.contains(domain) else { return }
        recorded.append(domain)
        let manifest = URL(fileURLWithPath: environment("PICHI_SYNTHETIC_PREFERENCES_MANIFEST"))
        try JSONEncoder().encode(recorded).write(to: manifest, options: .atomic)
    }

    private static func environment(_ name: String) -> String {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
            fatalError("\(name) is not set: run this probe through Tests/Support/synthetic_preferences.py")
        }
        return value
    }
}
