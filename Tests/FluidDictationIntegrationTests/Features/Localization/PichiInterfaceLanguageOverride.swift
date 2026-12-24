@testable import FluidVoice_Debug
import Foundation

/// Runs a test's body in the given interface language and puts the host's own language back.
@MainActor
enum PichiInterfaceLanguageOverride {
    static func run<Result>(_ language: PichiInterfaceLanguage, _ body: () throws -> Result) rethrows -> Result {
        let original = self.select(language)
        defer { self.restore(original) }
        return try body()
    }

    static func run<Result>(_ language: PichiInterfaceLanguage, _ body: () async throws -> Result) async rethrows -> Result {
        let original = self.select(language)
        defer { self.restore(original) }
        return try await body()
    }

    private static func select(_ language: PichiInterfaceLanguage) -> String? {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        return original
    }

    private static func restore(_ original: String?) {
        if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
    }
}
