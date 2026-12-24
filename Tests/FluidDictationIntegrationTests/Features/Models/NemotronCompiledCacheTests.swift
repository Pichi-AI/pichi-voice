import CoreML
import FluidAudio
@testable import FluidVoice_Debug
import XCTest

#if arch(arm64)
/// The FluidAudio library keeps the compiled Nemotron models of every app in one folder.
@MainActor
@available(macOS 14.0, *)
final class NemotronCompiledCacheTests: XCTestCase {
    private let files = FileManager.default

    func testTheRetryClearsOnlyTheModelsOfThisApp() async throws {
        let root = self.files.temporaryDirectory.appendingPathComponent("NemotronCompiledCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? self.files.removeItem(at: root) }
        let cache = root.appendingPathComponent("CompiledNemotronModels", isDirectory: true)
        let model = root.appendingPathComponent("Pichi/nemotron", isDirectory: true)
        let own = NemotronProvider.compiledCacheEntries(in: cache, of: model)
        let foreign = NemotronProvider.compiledCacheEntries(in: cache, of: root.appendingPathComponent("FluidVoice/nemotron", isDirectory: true))
        XCTAssertEqual(own.count, 5, "One entry per model package")
        XCTAssertTrue(Set(own).isDisjoint(with: foreign))
        for entry in own + foreign {
            try self.files.createDirectory(at: entry, withIntermediateDirectories: true)
        }

        var left: [URL] = []
        let result = try await NemotronProvider.loadRecoveringCompiledCache(compiledCacheDirectory: cache, modelDirectory: model) { units in
            guard units == .cpuAndGPU else { throw NSError(domain: "CoreML", code: -14) }
            left = (own + foreign).filter { self.files.fileExists(atPath: $0.path) }
            return "loaded"
        }

        XCTAssertEqual(result, "loaded")
        XCTAssertEqual(left, foreign, "Own entries are gone before the retry, the other app keeps all of its entries")
    }

    /// The library names an entry before it compiles, so an empty package shows the name without a model.
    func testTheEntryNameIsTheOneTheLibraryUses() async throws {
        let model = self.files.temporaryDirectory.appendingPathComponent("Nemotron compiled cache \(UUID().uuidString)", isDirectory: true)
        try self.files.createDirectory(at: model.appendingPathComponent("preprocessor.mlpackage"), withIntermediateDirectories: true)
        let entry = try XCTUnwrap(NemotronProvider.compiledCacheEntries(in: NemotronProvider.compiledModelCacheDirectory, of: model).first)
        defer {
            try? self.files.removeItem(at: model)
            try? self.files.removeItem(at: entry)
        }

        do {
            try await NemotronStreamingAsrManager().loadModels(modelDir: model)
            XCTFail("An empty package must not load")
        } catch {
            XCTAssertTrue(self.files.fileExists(atPath: entry.path), "The library names its entries differently now: \(error)")
        }
    }
}
#endif
