import CoreML
import Foundation
@testable import PichiGigaAM
import XCTest

/// The persistent compiled-graph cache, with a deterministic compiler at the Core ML boundary.
final class GigaAMCompiledModelCacheTests: XCTestCase {
    private var root: URL!
    private var temporary: URL { self.root.appendingPathComponent("tmp", isDirectory: true) }
    private var cache: URL { self.root.appendingPathComponent("cache", isDirectory: true) }
    private let key = GigaAMCompiledModelStore.CacheKey(fingerprint: "gigaam-coreml-v1/model/aaaa", derivation: "recipes-1", graph: "2499")

    override func setUpWithError() throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: self.temporary, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.root)
    }

    /// Counts compilations and writes a minimal compiled layout into the temporary directory,
    /// copying the package weights unchanged like the real compiler is expected to.
    private final class FakeCompiler: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var compilations: Int { self.lock.withLock { self.count } }
        var beforeReturning: () -> Void = {}

        func compile(_ package: URL, into directory: URL) throws -> URL {
            self.lock.withLock { self.count += 1 }
            let output = directory.appendingPathComponent("compiler-\(UUID().uuidString).mlmodelc", isDirectory: true)
            try FileManager.default.createDirectory(at: output.appendingPathComponent("weights"), withIntermediateDirectories: true)
            try Data("compiled".utf8).write(to: output.appendingPathComponent("coremldata.bin"))
            try FileManager.default.copyItem(at: package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin"),
                                             to: output.appendingPathComponent("weights/weight.bin"))
            self.beforeReturning()
            return output
        }
    }

    private func store(pid: Int32 = 100, alive: Set<Int32> = [100], compiler: FakeCompiler) -> GigaAMCompiledModelStore {
        var store = GigaAMCompiledModelStore(directory: self.temporary, pid: pid, isProcessAlive: { alive.contains($0) })
        store.cacheDirectory = self.cache
        let temporary = self.temporary
        store.compile = { try compiler.compile($0, into: temporary) }
        return store
    }

    private static func stage(weights: String = "weights") -> (URL) throws -> Void {
        { package in
            let file = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(weights.utf8).write(to: file)
        }
    }

    private func names(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    // MARK: - Publication and reuse

    func testFirstLoadCompilesAndPublishesAtStableNameLeavingNothingInTemp() throws {
        let compiler = FakeCompiler()
        let graph = try self.store(compiler: compiler).compiledGraph(for: self.key, stage: Self.stage())

        XCTAssertEqual(compiler.compilations, 1)
        XCTAssertFalse(graph.reused)
        XCTAssertFalse(graph.isPrivate)
        XCTAssertEqual(graph.url.lastPathComponent, self.key.entryName)
        XCTAssertEqual(graph.url.deletingLastPathComponent().standardizedFileURL, self.cache.standardizedFileURL)
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(graph.url, for: self.key))
        XCTAssertEqual(self.names(self.cache), [self.key.entryName], "staging package and graph are gone")
        XCTAssertEqual(self.names(self.temporary), [], "the compiler's output left the temporary directory")
    }

    func testSecondLoadReusesWithoutCompiling() throws {
        let compiler = FakeCompiler()
        let first = try self.store(compiler: compiler).compiledGraph(for: self.key, stage: Self.stage())
        // A later launch is another process with the same cache.
        let second = try self.store(pid: 200, alive: [200], compiler: compiler)
            .compiledGraph(for: self.key, stage: { _ in XCTFail("a reused graph is not staged") })

        XCTAssertEqual(compiler.compilations, 1)
        XCTAssertTrue(second.reused)
        XCTAssertEqual(second.url, first.url)
    }

    func testLongAndShortGraphsOfOneSourceCoexist() throws {
        let compiler = FakeCompiler()
        let store = self.store(compiler: compiler)
        var short = self.key
        short.graph = "599"
        _ = try store.compiledGraph(for: self.key, stage: Self.stage())
        _ = try store.compiledGraph(for: short, stage: Self.stage())
        XCTAssertEqual(self.names(self.cache), [self.key.entryName, short.entryName].sorted())
    }

    func testChangedFingerprintRecompilesAndEvictsOtherSourcesAndFormats() throws {
        let compiler = FakeCompiler()
        let store = self.store(compiler: compiler)
        let old = try store.compiledGraph(for: self.key, stage: Self.stage())
        let olderFormat = self.cache.appendingPathComponent("gigaam-v0-0123456789abcdef-2499.mlmodelc")
        try FileManager.default.createDirectory(at: olderFormat, withIntermediateDirectories: true)
        let unrelated = self.cache.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelated)

        var changed = self.key
        changed.fingerprint = "gigaam-coreml-v1/model/bbbb"
        let fresh = try store.compiledGraph(for: changed, stage: Self.stage())

        XCTAssertEqual(compiler.compilations, 2)
        XCTAssertFalse(fresh.reused)
        XCTAssertNotEqual(fresh.url, old.url)
        XCTAssertEqual(self.names(self.cache), [changed.entryName, "notes.txt"].sorted())

        var changedRecipes = changed
        changedRecipes.derivation = "recipes-2"
        XCTAssertNotEqual(changedRecipes.group, changed.group, "a new graph recipe is a new entry")
    }

    func testEntryOfAnotherFingerprintIsNeverReused() throws {
        let compiler = FakeCompiler()
        let store = self.store(compiler: compiler)
        let published = try store.compiledGraph(for: self.key, stage: Self.stage())
        var other = self.key
        other.fingerprint = "gigaam-coreml-v1/model/cccc"
        // Even placed under the requested name, an entry with a foreign key is rebuilt.
        try FileManager.default.moveItem(at: published.url, to: self.cache.appendingPathComponent(other.entryName))

        let graph = try store.compiledGraph(for: other, stage: Self.stage())
        XCTAssertFalse(graph.reused)
        XCTAssertEqual(compiler.compilations, 2)
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(graph.url, for: other))
    }

    // MARK: - Self-healing

    func testPartialOrDamagedEntriesAreRebuilt() throws {
        let damage: [(String, (URL) throws -> Void)] = [
            ("missing key", { try FileManager.default.removeItem(at: $0.appendingPathComponent(GigaAMCompiledModelStore.cacheKeyFile)) }),
            ("missing compiled data", { try FileManager.default.removeItem(at: $0.appendingPathComponent("coremldata.bin")) }),
            ("other key", { try Data("format=1\n".utf8).write(to: $0.appendingPathComponent(GigaAMCompiledModelStore.cacheKeyFile)) }),
            ("plain file", { try FileManager.default.removeItem(at: $0); try Data("x".utf8).write(to: $0) }),
        ]
        for (label, apply) in damage {
            let compiler = FakeCompiler()
            let store = self.store(compiler: compiler)
            let entry = try store.compiledGraph(for: self.key, stage: Self.stage()).url
            try apply(entry)

            let rebuilt = try store.compiledGraph(for: self.key, stage: Self.stage())
            XCTAssertEqual(compiler.compilations, 2, label)
            XCTAssertFalse(rebuilt.reused, label)
            XCTAssertFalse(rebuilt.isPrivate, label)
            XCTAssertTrue(GigaAMCompiledModelStore.isComplete(rebuilt.url, for: self.key), label)
            XCTAssertEqual(self.names(self.cache), [self.key.entryName], label)
            try FileManager.default.removeItem(at: self.cache)
        }
    }

    func testStagingLeftoversOfFinishedProcessesAreSweptFromCacheAndTemp() throws {
        let uuid = UUID().uuidString
        try FileManager.default.createDirectory(at: self.cache, withIntermediateDirectories: true)
        let leftovers = [
            self.cache.appendingPathComponent("pichi-gigaam-300-\(uuid).mlpackage"),
            self.cache.appendingPathComponent("pichi-gigaam-300-\(uuid).mlmodelc"),
            self.temporary.appendingPathComponent("pichi-gigaam-300-\(uuid).mlmodelc"),
        ]
        let running = self.cache.appendingPathComponent("pichi-gigaam-400-\(uuid).mlmodelc")
        for url in leftovers + [running] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

        _ = try self.store(alive: [100, 400], compiler: FakeCompiler()).compiledGraph(for: self.key, stage: Self.stage())
        for url in leftovers { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: running.path), "a running process keeps its staging")
    }

    func testUnremovableOccupantFallsBackToPrivateGraph() throws {
        try FileManager.default.createDirectory(at: self.cache, withIntermediateDirectories: true)
        // A broken occupant this process can neither rename nor remove.
        let occupant = self.cache.appendingPathComponent(self.key.entryName)
        try FileManager.default.createDirectory(at: occupant, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: occupant.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: occupant.path) }

        let graph = try self.store(compiler: FakeCompiler()).compiledGraph(for: self.key, stage: Self.stage())
        XCTAssertTrue(graph.isPrivate)
        XCTAssertFalse(graph.reused)
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(graph.url, for: self.key))
        let owner = GigaAMCompiledModelStore.ownerPID(ofEntryNamed: graph.url.lastPathComponent)
        XCTAssertEqual(owner, 100, "an owner-tagged graph is swept after this process even if its load never ends")
    }

    func testUnusableCacheDirectoryCompilesPrivatelyInsteadOfFailingTheLoad() throws {
        // A plain file where the cache directory belongs, as after a broken restore.
        try Data("x".utf8).write(to: self.cache)
        let compiler = FakeCompiler()
        let graph = try self.store(compiler: compiler).compiledGraph(for: self.key, stage: Self.stage())

        XCTAssertEqual(compiler.compilations, 1)
        XCTAssertTrue(graph.isPrivate)
        XCTAssertFalse(graph.reused)
        XCTAssertEqual(graph.url.deletingLastPathComponent().standardizedFileURL, self.temporary.standardizedFileURL)
        XCTAssertEqual(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: graph.url.lastPathComponent), 100)
        XCTAssertTrue(FileManager.default.fileExists(atPath: graph.url.appendingPathComponent("coremldata.bin").path))
        XCTAssertEqual(self.names(self.temporary), [graph.url.lastPathComponent], "the staging package is gone")
    }

    func testFailedStagingOrCompileLeavesNoStagingBehind() throws {
        struct Failure: Error {}
        let compiler = FakeCompiler()
        var store = self.store(compiler: compiler)
        XCTAssertThrowsError(try store.compiledGraph(for: self.key, stage: { _ in throw Failure() }))
        store.compile = { _ in throw Failure() }
        XCTAssertThrowsError(try store.compiledGraph(for: self.key, stage: Self.stage()))
        XCTAssertEqual(self.names(self.cache), [])
        XCTAssertEqual(self.names(self.temporary), [])
    }

    func testCancellationDuringCompileStillPublishesTheGraph() async throws {
        let compiler = FakeCompiler()
        // The provider cancels a prepare while the uncancellable compile runs.
        compiler.beforeReturning = { withUnsafeCurrentTask { $0?.cancel() } }
        let store = self.store(compiler: compiler)
        let key = self.key
        let outcome = await Task { () -> (GigaAMCompiledModelStore.CompiledGraph, Bool) in
            let inference = try GigaAMCoreMLInference(cachedGraph: key, featureFrameCount: 2_499, store: store, stage: Self.stage())
            var cancelled = false
            do { try inference.load(gpu: false) } catch is CancellationError { cancelled = true }
            return (try store.compiledGraph(for: key, stage: Self.stage()), cancelled)
        }.result

        let (graph, cancelled) = try outcome.get()
        XCTAssertTrue(cancelled, "the load still ends with the cancellation")
        XCTAssertTrue(graph.reused, "the next prepare reuses the graph the cancelled one paid for")
        XCTAssertEqual(compiler.compilations, 1)
        XCTAssertEqual(self.names(self.cache), [self.key.entryName])
    }

    func testDiscardRemovesOnlyTheEntryItWasGiven() throws {
        let compiler = FakeCompiler()
        let store = self.store(compiler: compiler)
        let stale = try store.compiledGraph(for: self.key, stage: Self.stage())
        let staleNumber = try XCTUnwrap(stale.fileNumber)
        // Another loader replaced the entry since this one was handed out.
        try FileManager.default.removeItem(at: stale.url)
        let fresh = try store.compiledGraph(for: self.key, stage: Self.stage())
        XCTAssertNotEqual(fresh.fileNumber, staleNumber)

        store.discard(stale.url, ifFileNumber: staleNumber)
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(fresh.url, for: self.key), "a newer entry survives a stale discard")
        store.discard(fresh.url, ifFileNumber: fresh.fileNumber)
        XCTAssertEqual(self.names(self.cache), [], "the entry that failed is removed")
    }

    // MARK: - Concurrency

    func testTwoConcurrentPublishersLeaveOneValidEntry() throws {
        let compiler = FakeCompiler()
        // Both processes finish compiling before either publishes.
        let arrivals = DispatchGroup()
        arrivals.enter()
        arrivals.enter()
        compiler.beforeReturning = {
            arrivals.leave()
            _ = arrivals.wait(timeout: .now() + 10)
        }
        let stores = [self.store(pid: 100, alive: [100, 101], compiler: compiler),
                      self.store(pid: 101, alive: [100, 101], compiler: compiler)]
        let results = UnsafeResults()
        let finished = DispatchGroup()
        let key = self.key
        for index in stores.indices {
            finished.enter()
            Thread {
                results.set(index, Result { try stores[index].compiledGraph(for: key, stage: Self.stage()) })
                finished.leave()
            }.start()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)

        let graphs = try results.values.map { try $0.get() }
        XCTAssertEqual(compiler.compilations, 2)
        XCTAssertEqual(Set(graphs.map(\.url)).count, 1)
        XCTAssertEqual(graphs.filter(\.reused).count, 1, "the second publisher uses the first one's entry")
        XCTAssertFalse(graphs.contains(where: \.isPrivate))
        XCTAssertEqual(self.names(self.cache), [self.key.entryName])
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(graphs[0].url, for: self.key))
        XCTAssertEqual(self.names(self.temporary), [])
    }

    private final class UnsafeResults: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int: Result<GigaAMCompiledModelStore.CompiledGraph, Error>] = [:]
        func set(_ index: Int, _ value: Result<GigaAMCompiledModelStore.CompiledGraph, Error>) {
            self.lock.withLock { self.storage[index] = value }
        }
        var values: [Result<GigaAMCompiledModelStore.CompiledGraph, Error>] {
            self.lock.withLock { self.storage.keys.sorted().compactMap { self.storage[$0] } }
        }
    }

    // MARK: - Shared weight blocks

    func testIdenticalCompiledWeightsAreReplacedByTheStagedWeights() throws {
        let graph = try self.store(compiler: FakeCompiler()).compiledGraph(for: self.key, stage: Self.stage(weights: "same weights"))
        XCTAssertEqual(try Data(contentsOf: graph.url.appendingPathComponent("weights/weight.bin")), Data("same weights".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: graph.url.appendingPathComponent("weights/.weight.bin.shared").path))

        let compiled = self.root.appendingPathComponent("compiled.mlmodelc")
        let package = self.root.appendingPathComponent("package.mlpackage")
        try Self.stage(weights: "same weights")(package)
        try FileManager.default.createDirectory(at: compiled.appendingPathComponent("weights"), withIntermediateDirectories: true)
        try Data("same weights".utf8).write(to: compiled.appendingPathComponent("weights/weight.bin"))
        XCTAssertTrue(GigaAMCompiledModelStore.shareWeightBlocks(of: compiled, withPackage: package))
        XCTAssertEqual(try Data(contentsOf: compiled.appendingPathComponent("weights/weight.bin")), Data("same weights".utf8))
    }

    func testDifferentOrMissingCompiledWeightsAreKept() throws {
        let package = self.root.appendingPathComponent("package.mlpackage")
        try Self.stage(weights: "source weights")(package)
        let compiled = self.root.appendingPathComponent("compiled.mlmodelc")
        XCTAssertFalse(GigaAMCompiledModelStore.shareWeightBlocks(of: compiled, withPackage: package), "no compiled weights")

        try FileManager.default.createDirectory(at: compiled.appendingPathComponent("weights"), withIntermediateDirectories: true)
        for weights in ["source weightz", "rewritten weights of another size"] {
            try Data(weights.utf8).write(to: compiled.appendingPathComponent("weights/weight.bin"))
            XCTAssertFalse(GigaAMCompiledModelStore.shareWeightBlocks(of: compiled, withPackage: package), weights)
            XCTAssertEqual(try Data(contentsOf: compiled.appendingPathComponent("weights/weight.bin")), Data(weights.utf8))
        }
    }

    // MARK: - Loading through Core ML with a tiny synthetic model

    /// Compiles the tiny synthetic specification for any package, counting compilations.
    private func tinyModelStore(compilations: Counter) throws -> GigaAMCompiledModelStore {
        let source = self.root.appendingPathComponent("tiny.mlmodel")
        if !FileManager.default.fileExists(atPath: source.path) {
            try GigaAMCompiledModelOwnershipTests.tinyModelData().write(to: source)
        }
        var store = GigaAMCompiledModelStore(directory: self.temporary, pid: 100, isProcessAlive: { $0 == 100 })
        store.cacheDirectory = self.cache
        store.compile = { _ in
            compilations.increment()
            return try MLModel.compileModel(at: source)
        }
        return store
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { self.lock.withLock { self.count } }
        func increment() { self.lock.withLock { self.count += 1 } }
    }

    private func assertOpensUpToShapeCheck(_ inference: GigaAMCoreMLInference, file: StaticString = #filePath, line: UInt = #line) {
        // Only the shape check after MLModel(contentsOf:) throws this for the tiny model.
        XCTAssertThrowsError(try inference.load(gpu: false), file: file, line: line) { error in
            guard case GigaAMError.incompatibleModel = error else { return XCTFail("unexpected \(error)", file: file, line: line) }
        }
    }

    func testCachedGraphOpensIsReusedByTheNextLoadAndOutlivesItsLoad() throws {
        let compilations = Counter()
        let store = try self.tinyModelStore(compilations: compilations)
        var first: GigaAMCoreMLInference? = try GigaAMCoreMLInference(
            cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage()
        )
        self.assertOpensUpToShapeCheck(try XCTUnwrap(first))
        first = nil
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(self.cache.appendingPathComponent(self.key.entryName), for: self.key),
                      "unloading keeps the cached graph")

        let second = try GigaAMCoreMLInference(cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage())
        self.assertOpensUpToShapeCheck(second)
        XCTAssertEqual(compilations.value, 1, "the second load compiled nothing")
        XCTAssertEqual(self.names(self.temporary), [])
    }

    func testReusedGraphThatCoreMLCannotOpenIsRebuiltInsteadOfFailingTheLoad() throws {
        let compilations = Counter()
        let store = try self.tinyModelStore(compilations: compilations)
        _ = try GigaAMCoreMLInference(cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage())
        let entry = self.cache.appendingPathComponent(self.key.entryName)
        // The key file is intact, so only opening the model reveals the damage.
        try Data(repeating: 0xA5, count: 64).write(to: entry.appendingPathComponent("coremldata.bin"))

        let inference = try GigaAMCoreMLInference(cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage())
        XCTAssertEqual(compilations.value, 1, "the damaged entry looked complete")
        self.assertOpensUpToShapeCheck(inference)
        XCTAssertEqual(compilations.value, 2)
        XCTAssertNotEqual(try Data(contentsOf: entry.appendingPathComponent("coremldata.bin")), Data(repeating: 0xA5, count: 64))
        XCTAssertEqual(self.names(self.cache), [self.key.entryName])
    }

    func testFreshGraphIsNotCompiledTwiceWhenItFailsToOpen() throws {
        let compilations = Counter()
        var store = try self.tinyModelStore(compilations: compilations)
        let temporary = self.temporary
        store.compile = { _ in
            compilations.increment()
            let output = temporary.appendingPathComponent("broken-\(UUID().uuidString).mlmodelc")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Data(repeating: 0xA5, count: 64).write(to: output.appendingPathComponent("coremldata.bin"))
            return output
        }
        let inference = try GigaAMCoreMLInference(cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage())
        XCTAssertThrowsError(try inference.load(gpu: false))
        XCTAssertEqual(compilations.value, 1, "a device that cannot run a fresh graph does not pay a second compile")
    }

    func testFreshGraphRemovedFromTheCacheIsCompiledAgainOnReload() throws {
        let compilations = Counter()
        let store = try self.tinyModelStore(compilations: compilations)
        let inference = try GigaAMCoreMLInference(cachedGraph: self.key, featureFrameCount: 2_499, store: store, stage: Self.stage())
        self.assertOpensUpToShapeCheck(inference)
        // A cache cleaner or another provider's delete empties the directory while the runtime lives.
        try FileManager.default.removeItem(at: self.cache)

        self.assertOpensUpToShapeCheck(inference)
        XCTAssertEqual(compilations.value, 2, "a missing entry is compiled again, never a load failure")
        XCTAssertTrue(GigaAMCompiledModelStore.isComplete(self.cache.appendingPathComponent(self.key.entryName), for: self.key))
    }

    // MARK: - Runtime configuration

    func testRuntimeUsesTheCacheDirectoryItIsGiven() async throws {
        let configured = try GigaAMRuntime(compiledModelCacheDirectory: self.cache)
        let cacheDirectory = await configured.compiledModelCacheDirectory
        XCTAssertEqual(cacheDirectory, self.cache)
        let unconfigured = try GigaAMRuntime()
        let none = await unconfigured.compiledModelCacheDirectory
        XCTAssertNil(none, "without a directory each load compiles privately into the temporary directory")
    }

    #if os(macOS) && arch(arm64)
    func testPreviewBeforeAndDuringCompilationUsesCanonicalWithoutWaiting() async throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_GIGAAM_COMPILE_TEST_MODEL_DIR"] else {
            throw XCTSkip("Requires the verified Core ML fixture")
        }
        let installed = try XCTUnwrap(GigaAMModelCatalog.discover(in: URL(fileURLWithPath: path, isDirectory: true)))
        let runtime = try GigaAMRuntime()
        try await runtime.load(descriptor: installed.descriptor, directory: installed.directory)
        let pcm = [Float](repeating: 0, count: 8_000)
        let canonical = try await runtime.recognizePreview(pcm, longContext: true)
        let started = expectation(description: "short compiler entered")
        let release = DispatchSemaphore(value: 0)
        var store = GigaAMCompiledModelStore(directory: self.temporary, pid: 100, isProcessAlive: { _ in true })
        store.compile = { package in
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success, "Preview and Stop must finish before compilation")
            return try MLModel.compileModel(at: package)
        }
        await runtime.setCompiledModelStore(store)
        let before = try await runtime.recognizePreview(pcm, longContext: false)
        XCTAssertEqual(before, canonical)
        let preparing = Task { try await runtime.prepareAdaptivePreview() }
        await fulfillment(of: [started], timeout: 10)
        let during = try await runtime.recognizePreview(pcm, longContext: false)
        XCTAssertEqual(during, canonical)
        let final = try await runtime.transcribe(pcm)
        XCTAssertEqual(final.text, "")
        release.signal()
        let prepared = try await preparing.value
        XCTAssertTrue(prepared)
        await runtime.unload()
    }
    #endif

    /// Opt-in: with the verified public package, a second runtime reuses both compiled graphs.
    func testRealCoreMLLoadReusesCachedGraphsAcrossRuntimes() async throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_GIGAAM_COMPILE_TEST_MODEL_DIR"] else {
            throw XCTSkip("Set PICHI_GIGAAM_COMPILE_TEST_MODEL_DIR to the verified Core ML package directory")
        }
        let installed = try XCTUnwrap(GigaAMModelCatalog.discover(in: URL(fileURLWithPath: path, isDirectory: true)))
        let compilations = Counter()
        var store = GigaAMCompiledModelStore(directory: self.temporary, pid: 100, isProcessAlive: { _ in true })
        store.cacheDirectory = self.cache
        store.compile = { compilations.increment(); return try MLModel.compileModel(at: $0) }
        for round in 1...2 {
            let runtime = try GigaAMRuntime()
            await runtime.setCompiledModelStore(store)
            try await runtime.load(descriptor: installed.descriptor, directory: installed.directory)
            let prepared = try await runtime.prepareAdaptivePreview()
            XCTAssertEqual(compilations.value, prepared ? 2 : 1, "round \(round)")
            await runtime.unload()
        }
        XCTAssertEqual(self.names(self.temporary), [])
    }
}
