import CoreML
import Foundation
@testable import PichiGigaAM
import XCTest

final class GigaAMCompiledModelOwnershipTests: XCTestCase {
    private let uuid = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
    private var root: URL!

    override func setUpWithError() throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-ownership-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.root)
    }

    private func store(pid: Int32 = 100, alive: Set<Int32> = []) -> GigaAMCompiledModelStore {
        GigaAMCompiledModelStore(directory: self.root, pid: pid, isProcessAlive: { alive.contains($0) })
    }

    private func plant(_ name: String) throws -> URL {
        let url = self.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url.appendingPathComponent("file"))
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: - Name parsing

    func testParsesOwnerTaggedNamesForBothExtensions() {
        XCTAssertEqual(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: "pichi-gigaam-4242-\(self.uuid).mlmodelc"), 4242)
        XCTAssertEqual(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: "pichi-gigaam-7-\(self.uuid).mlpackage"), 7)
    }

    func testLegacyAndForeignNamesHaveNoOwner() {
        let names = [
            "pichi-gigaam-\(self.uuid).mlmodelc",
            "pichi-gigaam-\(self.uuid).mlpackage",
            // Legacy UUID whose first group is all digits must not read as a pid.
            "pichi-gigaam-12345678-1234-1234-1234-123456789ABC.mlmodelc",
            "pichi-gigaam-42-\(self.uuid).txt",
            "pichi-gigaam-42-\(self.uuid)",
            "pichi-gigaam-42-not-a-uuid.mlmodelc",
            "pichi-gigaam-0-\(self.uuid).mlmodelc",
            "pichi-gigaam--5-\(self.uuid).mlmodelc",
            "pichi-gigaam-99999999999-\(self.uuid).mlmodelc",
            "pichi-gigaam-x1-\(self.uuid).mlmodelc",
            "other-42-\(self.uuid).mlmodelc",
            "parakeet-4242-\(self.uuid).mlmodelc",
        ]
        for name in names {
            XCTAssertNil(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: name), name)
        }
    }

    func testNewURLsAreOwnerTaggedAndRoundTrip() {
        let store = self.store(pid: 321)
        for ext in [GigaAMCompiledModelStore.packageExtension, GigaAMCompiledModelStore.compiledExtension] {
            let url = store.newURL(extension: ext)
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, self.root.standardizedFileURL)
            XCTAssertEqual(url.pathExtension, ext)
            XCTAssertEqual(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: url.lastPathComponent), 321)
        }
        XCTAssertNotEqual(store.newURL(extension: "mlmodelc"), store.newURL(extension: "mlmodelc"))
    }

    // MARK: - Liveness

    func testSystemLivenessSeesCurrentProcessAndAnUnusedPID() {
        XCTAssertTrue(GigaAMCompiledModelStore.systemProcessIsAlive(ProcessInfo.processInfo.processIdentifier))
        XCTAssertTrue(GigaAMCompiledModelStore.systemProcessIsAlive(1), "EPERM or success both mean alive")
        #if os(macOS)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        XCTAssertNoThrow(try child.run())
        child.waitUntilExit()
        XCTAssertFalse(GigaAMCompiledModelStore.systemProcessIsAlive(child.processIdentifier))
        #endif
    }

    // MARK: - Sweep

    func testSweepRemovesDeadOwnersOfBothKindsAndKeepsEverythingElse() throws {
        let deadPackage = try self.plant("pichi-gigaam-200-\(self.uuid).mlpackage")
        let deadCompiled = try self.plant("pichi-gigaam-200-\(self.uuid).mlmodelc")
        let alive = try self.plant("pichi-gigaam-300-\(self.uuid).mlmodelc")
        let current = try self.plant("pichi-gigaam-100-\(self.uuid).mlmodelc")
        let legacy = try self.plant("pichi-gigaam-\(self.uuid).mlmodelc")
        let unrelated = try self.plant("something-else.mlmodelc")
        let foreignDead = try self.plant("other-200-\(self.uuid).mlmodelc")

        // The current pid is reported dead too: it must still be kept.
        self.store(pid: 100, alive: [300]).sweepAbandonedEntries()

        XCTAssertFalse(self.exists(deadPackage))
        XCTAssertFalse(self.exists(deadCompiled))
        for kept in [alive, current, legacy, unrelated, foreignDead] {
            XCTAssertTrue(self.exists(kept), kept.lastPathComponent)
        }
    }

    func testPermissionDeniedLivenessKeepsEntry() throws {
        let entry = try self.plant("pichi-gigaam-1-\(self.uuid).mlmodelc")
        GigaAMCompiledModelStore(directory: self.root, pid: 100, isProcessAlive: GigaAMCompiledModelStore.systemProcessIsAlive)
            .sweepAbandonedEntries()
        XCTAssertTrue(self.exists(entry), "launchd answers EPERM, which means alive")
    }

    func testSweepIgnoresMissingDirectoryAndUnremovableEntries() throws {
        GigaAMCompiledModelStore(
            directory: self.root.appendingPathComponent("absent"), pid: 100, isProcessAlive: { _ in false }
        ).sweepAbandonedEntries()

        let locked = try self.plant("pichi-gigaam-200-\(self.uuid).mlmodelc")
        let removable = try self.plant("pichi-gigaam-201-\(self.uuid).mlmodelc")
        // A non-writable directory cannot have its child unlinked, so removing `locked` fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        self.store().sweepAbandonedEntries()
        XCTAssertTrue(self.exists(locked), "the failed removal leaves the entry")
        XCTAssertFalse(self.exists(removable), "the sweep continues after one removal fails")
    }

    // MARK: - Adoption

    func testAdoptMovesCompiledResultToOwnerTaggedPath() throws {
        let compiled = try self.plant("compiler-output.mlmodelc")
        let adopted = try self.store(pid: 55).adoptCompiled(compiled)
        XCTAssertFalse(self.exists(compiled))
        XCTAssertTrue(self.exists(adopted))
        XCTAssertEqual(GigaAMCompiledModelStore.ownerPID(ofEntryNamed: adopted.lastPathComponent), 55)
        XCTAssertEqual(adopted.pathExtension, "mlmodelc")
    }

    func testFailedAdoptionRemovesCompilerOutput() throws {
        let compiled = try self.plant("compiler-output.mlmodelc")
        let missing = GigaAMCompiledModelStore(
            directory: self.root.appendingPathComponent("absent"), pid: 55, isProcessAlive: { _ in true }
        )
        XCTAssertThrowsError(try missing.adoptCompiled(compiled))
        XCTAssertFalse(self.exists(compiled))
    }

    // MARK: - End to end with a real tiny Core ML model

    func testCompiledModelSitsAtOwnerPathIsSweptAroundAndRemovedOnDeinit() throws {
        let source = self.root.appendingPathComponent("tiny.mlmodel")
        try Self.tinyModelData().write(to: source)
        let deadLeftover = try self.plant("pichi-gigaam-200-\(self.uuid).mlmodelc")
        let legacy = try self.plant("pichi-gigaam-\(self.uuid).mlmodelc")
        let store = self.store(pid: 100, alive: [])

        var inference: GigaAMCoreMLInference? = try GigaAMCoreMLInference(
            packageURL: source, featureFrameCount: 599, store: store
        )
        XCTAssertFalse(self.exists(deadLeftover), "a dead owner's leftover is swept before compiling")
        XCTAssertTrue(self.exists(legacy))
        let owned = try FileManager.default.contentsOfDirectory(atPath: self.root.path)
            .filter { GigaAMCompiledModelStore.ownerPID(ofEntryNamed: $0) == 100 }
        XCTAssertEqual(owned.count, 1)
        let name = try XCTUnwrap(owned.first)
        XCTAssertTrue(name.hasSuffix(".mlmodelc"))
        // The moved directory opens: only the shape check after MLModel(contentsOf:) throws this.
        XCTAssertThrowsError(try inference?.load(gpu: false)) { error in
            guard case GigaAMError.incompatibleModel = error else { return XCTFail("unexpected \(error)") }
        }

        inference = nil
        let after = try FileManager.default.contentsOfDirectory(atPath: self.root.path)
        XCTAssertFalse(after.contains { GigaAMCompiledModelStore.ownerPID(ofEntryNamed: $0) == 100 })
        XCTAssertTrue(after.contains(legacy.lastPathComponent))
    }

    /// Opt-in: the real load path compiles the main graph and the six-second preview
    /// graph, each at an owner-tagged path, and leaves nothing after unload.
    func testRealCoreMLLoadCompilesOnlyOwnerTaggedGraphsAndCleansUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_GIGAAM_COMPILE_TEST_MODEL_DIR"] else {
            throw XCTSkip("Set PICHI_GIGAAM_COMPILE_TEST_MODEL_DIR to the verified Core ML package directory")
        }
        let installed = try XCTUnwrap(GigaAMModelCatalog.discover(in: URL(fileURLWithPath: path, isDirectory: true)))
        let runtime = try GigaAMRuntime()
        let pid = ProcessInfo.processInfo.processIdentifier
        await runtime.setCompiledModelStore(self.store(pid: pid, alive: [pid]))
        try await runtime.load(descriptor: installed.descriptor, directory: installed.directory)
        let prepared = try await runtime.prepareAdaptivePreview()
        let names = try FileManager.default.contentsOfDirectory(atPath: self.root.path)
        XCTAssertTrue(names.allSatisfy { GigaAMCompiledModelStore.ownerPID(ofEntryNamed: $0) == pid }, "\(names)")
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix(".mlmodelc") }, "staging packages are removed: \(names)")
        XCTAssertEqual(names.count, prepared ? 2 : 1)
        await runtime.unload()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.root.path), [])
    }

    /// Smallest valid neural-network specification: one float32 input, one activation layer.
    private static func tinyModelData() -> Data {
        func varint(_ value: Int) -> [UInt8] {
            var v = UInt64(value), out = [UInt8]()
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }
        func field(_ number: Int, varint value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
        func field(_ number: Int, bytes: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(bytes.count) + bytes }
        func field(_ number: Int, string: String) -> [UInt8] { field(number, bytes: Array(string.utf8)) }
        func feature(_ name: String) -> [UInt8] {
            let array = field(1, bytes: varint(1)) + field(2, varint: 65_568)
            return field(1, string: name) + field(3, bytes: field(5, bytes: array))
        }
        let linear = field(10, bytes: [])
        let layer = field(1, string: "linear") + field(2, string: "x") + field(3, string: "y")
            + field(130, bytes: linear)
        let network = field(1, bytes: layer)
        let description = field(1, bytes: feature("x")) + field(10, bytes: feature("y"))
        let model = field(1, varint: 1) + field(2, bytes: description) + field(500, bytes: network)
        return Data(model)
    }
}
