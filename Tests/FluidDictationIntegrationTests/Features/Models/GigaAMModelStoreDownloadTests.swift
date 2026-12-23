import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import PichiGigaAM
import XCTest

final nonisolated class GigaAMModelStoreDownloadTests: XCTestCase {
    func testPinnedUniversalCPUFallbackKeepsReasonWithoutMisclassifyingImports() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = GigaAMModelCatalog.coreMLModel
        let canonical = PichiGigaAMModelStore.defaultDirectory.appendingPathComponent(model.id, isDirectory: true)
        let store = PichiGigaAMModelStore(directory: canonical, preferences: fixture.preferences, environment: [:],
                                         resourcePolicy: .init(hasGPU: false, physicalMemory: 2_000_000_000))
        XCTAssertEqual(store.automaticCPUReason(forFingerprint: model.fingerprint, directory: canonical), .gpuUnavailable)
        XCTAssertNil(store.automaticCPUReason(forFingerprint: model.fingerprint, directory: fixture.directory))
        XCTAssertNil(store.automaticCPUReason(forFingerprint: GigaAMModelCatalog.compactONNXModel.fingerprint, directory: canonical))
        fixture.preferences.set(model.id, forKey: "pichiGigaAMImportedModelID")
        XCTAssertNil(store.automaticCPUReason(forFingerprint: model.fingerprint, directory: canonical))
    }

    func testAutomaticMacDownloadAlwaysUsesTheOnePinnedCoreMLPackage() async throws {
        let profiles = [GigaAMResourcePolicy(hasGPU: true, physicalMemory: 16_000_000_000),
                        GigaAMResourcePolicy(hasGPU: true, physicalMemory: 4_166_696_960),
                        GigaAMResourcePolicy(hasGPU: true, physicalMemory: 2_000_000_000),
                        GigaAMResourcePolicy(hasGPU: true, physicalMemory: 2_000_000_000, availableProcessMemory: 0),
                        GigaAMResourcePolicy(hasGPU: false, physicalMemory: 2_000_000_000)]
        for profile in profiles {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let requests = DownloadRequests()
            let store = PichiGigaAMModelStore(directory: fixture.directory, preferences: fixture.preferences,
                                             environment: [:], resourcePolicy: profile) { url, _, _ in
                await requests.add(url)
                throw URLError(.notConnectedToInternet)
            }
            let selection = try store.selectedArtifact()
            XCTAssertEqual(selection.descriptor, GigaAMModelCatalog.coreMLModel)
            XCTAssertFalse(selection.descriptor.artifacts.contains { $0.path.hasSuffix(".gguf") })
            XCTAssertEqual(selection.fallbackReason, profile.defaultCPUReason)
            do { _ = try await store.ensureInstalled(selection: selection); XCTFail("Fixture must not access the network") }
            catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
            let urls = await requests.urls
            XCTAssertEqual(urls.count, 1)
            XCTAssertEqual(urls[0].absoluteString, "https://huggingface.co/inhum/gigaam-v3-coreml/resolve/43dc96918bc232deafa7b7d0600fb499806f7ac1/gigaam-melfb.f32")
            XCTAssertEqual(try store.selectedArtifact().descriptor, selection.descriptor)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
        }
    }

    func testOldAutomaticONNXRemainsAvailableOnlyToExplicitImportsAndPinnedJobs() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let old = GigaAMModelCatalog.compactONNXModel
        let oldDirectory = fixture.directory.appendingPathComponent(old.id, isDirectory: true)
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        let bytes = Data("synthetic legacy artifact presence; inference is not run".utf8)
        for artifact in old.artifacts { try bytes.write(to: oldDirectory.appendingPathComponent(artifact.path)) }
        let store = PichiGigaAMModelStore(directory: fixture.directory, preferences: fixture.preferences, environment: [:],
                                         resourcePolicy: .init(hasGPU: true, physicalMemory: 2_000_000_000))
        XCTAssertEqual(try store.selectedArtifact().descriptor, GigaAMModelCatalog.coreMLModel)
        XCTAssertFalse(store.modelsExistOnDisk(), "Legacy ONNX must not satisfy Core ML readiness")
        XCTAssertFalse(store.usesImportedModelSource)
        XCTAssertEqual(try store.installedModel(matchingFingerprint: old.fingerprint).directory, oldDirectory)
        let pinned = PichiGigaAMModelStore(directory: oldDirectory, preferences: fixture.preferences, environment: [:])
        XCTAssertEqual(try pinned.installedModelFingerprint(), old.fingerprint)
        fixture.preferences.set(old.id, forKey: "pichiGigaAMImportedModelID")
        XCTAssertEqual(try store.installedModel().descriptor, old)
        try await store.restoreDefaultModelSource()
        XCTAssertEqual(try store.selectedArtifact().descriptor, GigaAMModelCatalog.coreMLModel)
        for artifact in old.artifacts {
            XCTAssertEqual(try Data(contentsOf: oldDirectory.appendingPathComponent(artifact.path)), bytes)
        }
    }

    func testUpgradeUsesPreviouslyDownloadedPreviewPackageAndKeepsPinnedGGUFLocal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let core = GigaAMModelCatalog.coreMLModel
        let old = GigaAMModelCatalog.downloadableModel
        let nested = fixture.directory.appendingPathComponent("DictationPreview/" + core.id, isDirectory: true)
        let gguf = fixture.directory.appendingPathComponent(old.id, isDirectory: true)
        try FileManager.default.createDirectory(at: gguf, withIntermediateDirectories: true)
        try Data([1]).write(to: gguf.appendingPathComponent(old.modelFile))
        let store = PichiGigaAMModelStore(directory: fixture.directory, preferences: fixture.preferences, environment: [:]) { _, _, _ in
            XCTFail("The upgrade must use the installed public package"); throw URLError(.notConnectedToInternet)
        }
        XCTAssertFalse(store.modelsExistOnDisk())
        for artifact in core.artifacts {
            let file = nested.appendingPathComponent(artifact.path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        XCTAssertTrue(store.modelsExistOnDisk())
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.descriptor, core)
        XCTAssertEqual(installed.directory.standardizedFileURL, nested.standardizedFileURL)
        XCTAssertEqual(try store.installedModel(matchingFingerprint: old.fingerprint).directory, gguf)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(core.id).path))
    }

    private actor DownloadRequests {
        private(set) var urls: [URL] = []
        func add(_ url: URL) { self.urls.append(url) }
    }

    func testNestedCoreMLArtifactsUseTheSameVerifiedInstallationOperation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = ["Ready.mlpackage/Manifest.json": Data("synthetic manifest".utf8),
                     "Ready.mlpackage/Data/model.mlmodel": Data("synthetic graph".utf8),
                     "Ready.mlpackage/Data/weights/weight.bin": Data("synthetic weights".utf8),
                     "vocabulary.txt": fixture.vocabularyBytes]
        let artifacts = files.keys.sorted().map { name in
            GigaAMModelArtifact(path: name, sha256: SHA256.hash(data: files[name]!).map { String(format: "%02x", $0) }.joined(),
                               byteCount: Int64(files[name]!.count))
        }
        let descriptor = GigaAMModelDescriptor(id: "synthetic-package", modelFile: "Ready.mlpackage", modelSHA256: artifacts[0].sha256,
                                               vocabularyFile: "vocabulary.txt", vocabularySHA256: artifacts.last!.sha256,
                                               endOfUtteranceThreshold: nil, downloadBaseURL: URL(string: "https://fixture.invalid/revision/")!,
                                               artifacts: artifacts)
        let store = PichiGigaAMModelStore(directory: fixture.directory, downloadDescriptor: descriptor,
                                         preferences: fixture.preferences, environment: [:]) { url, limit, progress in
            let name = String(url.path.dropFirst("/revision/".count))
            let bytes = try XCTUnwrap(files[name])
            XCTAssertEqual(limit, Int64(bytes.count))
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try bytes.write(to: temporary)
            progress(Int64(bytes.count), Int64(bytes.count))
            return (temporary, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let installed = try await store.ensureInstalled()
        try descriptor.verify(in: installed.directory)
        for (name, bytes) in files { XCTAssertEqual(try Data(contentsOf: installed.directory.appendingPathComponent(name)), bytes) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [descriptor.id])
    }

    func testDownloadPublishesCompleteHashVerifiedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let installed = try await fixture.store().ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.descriptor)
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.descriptor.id)
        XCTAssertEqual(try Data(contentsOf: installed.directory.appendingPathComponent(fixture.descriptor.modelFile)), fixture.modelBytes)
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [fixture.descriptor.id])
    }

    func testDownloadReplacesIncompleteFolderInPlaceAndRemovesOnlyStaleOwnStages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let outside = fixture.directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let target = fixture.directory.appendingPathComponent(fixture.descriptor.id, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("incomplete".utf8).write(to: target.appendingPathComponent("leftover.bin"))
        let leftovers = try StagedLeftovers(in: fixture.directory, stagePrefix: ".download-", backupPrefix: ".backup-", outside: outside)
        let installed = try await fixture.store().ensureInstalled()
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("leftover.bin").path),
                       "The incomplete folder is replaced, not merged")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)),
                       Set([fixture.descriptor.id] + leftovers.kept), "No stage or backup of this install, and no stale stage, remains")
        leftovers.assertOutsideUntouched()
    }

    func testImportedModelLeftUnderAnEarlierBuildsBackupNameIsRestoredWithoutDownload() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // An earlier build died between moving the installed import aside and moving its stage in.
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let installed = try await fixture.store().ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.importedDescriptor)
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.importedDescriptor.id)
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [fixture.importedDescriptor.id])
    }

    @MainActor
    func testLegacyBackupIsHashedOffTheMainActorWhenPreparationStartsThere() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        let isCompleteBackup: @Sendable (GigaAMModelDescriptor, URL) -> Bool = { descriptor, folder in
            checks.record(Thread.isMainThread)
            return (try? descriptor.verify(in: folder)) != nil
        }
        let store = PichiGigaAMModelStore(
            directory: fixture.directory,
            downloadDescriptor: fixture.descriptor,
            importDescriptors: [fixture.importedDescriptor],
            preferences: fixture.preferences,
            environment: [:],
            isCompleteBackup: isCompleteBackup
        )
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.importedDescriptor.id)
        XCTAssertEqual(checks.values, [false], "The provider prepares from the main actor; the full digest must run elsewhere")
    }

    func testAmbiguousLegacyBackupsAreHashedOnceAcrossLaunchesAndRestoredOnceOneIsRemoved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        let second = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        let store = fixture.backupStore(checks)
        for _ in 0..<2 {
            do { _ = try await store.ensureInstalled(); XCTFail("Two complete copies are ambiguous") }
            catch GigaAMError.missingModels {}
        }
        XCTAssertEqual(checks.values.count, 2, "Each copy is hashed by the first preparation only")

        let relaunched = MainThreadChecks()
        do { _ = try await fixture.backupStore(relaunched).ensureInstalled(); XCTFail("Still ambiguous after a relaunch") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(relaunched.values.count, 0, "The failed restore is remembered across launches")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path),
                      "An ambiguous copy is never deleted")

        try FileManager.default.removeItem(at: second)
        let installed = try await fixture.backupStore(relaunched).ensureInstalled()
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.importedDescriptor.id)
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(relaunched.values.count, 1, "Removing a copy makes the remaining one restorable")
        XCTAssertEqual(fixture.failedBackupRestores, [:], "A restore forgets the earlier failure")
    }

    func testInstalledModelKeepsRememberedFailedRestoreAndIncompleteFolderErasesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for _ in 0..<2 {
            try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        }
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("Two complete copies are ambiguous") }
        catch GigaAMError.missingModels {}
        let remembered = fixture.failedBackupRestores
        XCTAssertEqual(remembered.count, 1)
        XCTAssertEqual(checks.values.count, 2)

        // A complete model installed later is used as it is and leaves the remembered failure alone.
        let target = fixture.directory.appendingPathComponent(fixture.importedDescriptor.id, isDirectory: true)
        try fixture.writeImported(to: target)
        let installed = try await fixture.backupStore(checks).ensureInstalled()
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.importedDescriptor.id)
        XCTAssertEqual(fixture.failedBackupRestores, remembered, "An installed model does not touch the remembered failure")

        // Removed again, with the copies unchanged: the failure still applies and nothing is hashed.
        try FileManager.default.removeItem(at: target)
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("Still ambiguous") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 2, "The unchanged copies are not hashed again")

        // An incomplete folder at the model path erases the record; once it is gone the copies are weighed again.
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("An empty folder is not a model") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores, [:], "An incomplete folder at the model path erases the record")
        try FileManager.default.removeItem(at: target)
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("Still ambiguous") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 4)
    }

    func testCorruptFullSizeLegacyBackupIsHashedAgainOnlyAfterItChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        let model = backup.appendingPathComponent(fixture.importedDescriptor.modelFile)
        try Data(repeating: 120, count: fixture.modelBytes.count).write(to: model)
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        let store = fixture.backupStore(checks)
        for _ in 0..<3 {
            do { _ = try await store.ensureInstalled(); XCTFail("A corrupt copy is never restored") }
            catch GigaAMError.missingModels {}
        }
        XCTAssertEqual(checks.values.count, 1)
        XCTAssertEqual(try Data(contentsOf: model), Data(repeating: 120, count: fixture.modelBytes.count), "The copy is kept")

        // Same size, new modification time: the repaired copy is hashed again and restored.
        try fixture.modelBytes.write(to: model)
        let installed = try await store.ensureInstalled()
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(checks.values.count, 2)
    }

    func testCancelledBackupHashIsNotRememberedAndVanishedBackupsAreForgotten() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let store = PichiGigaAMModelStore(
            directory: fixture.directory, downloadDescriptor: fixture.descriptor, importDescriptors: [fixture.importedDescriptor],
            preferences: fixture.preferences, environment: [:],
            isCompleteBackup: { _, _ in
                started.signal()
                _ = release.wait(timeout: .now() + 60) // Bounded: a failed test never parks the worker.
                return false // A hash interrupted by cancellation reports an incomplete copy.
            }
        )
        let preparation = Task { try await store.ensureInstalled() }
        defer { release.signal() }
        let didStart = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: started.wait(timeout: .now() + 60) == .success) }
        }
        XCTAssertTrue(didStart, "The preparation never reached the backup check")
        preparation.cancel()
        release.signal()
        _ = try? await preparation.value
        XCTAssertEqual(fixture.failedBackupRestores, [:], "A cancelled hash proves nothing about the copy")

        let checks = MainThreadChecks()
        let installed = try await fixture.backupStore(checks).ensureInstalled()
        XCTAssertEqual(checks.values.count, 1, "The next preparation hashes the copy again and restores it")
        try FileManager.default.removeItem(at: installed.directory)

        // A remembered failure whose backups are gone is dropped, without hashing anything.
        try fixture.writeImported(to: backup)
        try Data(repeating: 120, count: fixture.modelBytes.count).write(to: backup.appendingPathComponent(fixture.importedDescriptor.modelFile))
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("A corrupt copy is never restored") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores.count, 1)
        try FileManager.default.removeItem(at: backup)
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("Nothing is left to restore") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores, [:])
        XCTAssertEqual(checks.values.count, 2)
    }

    func testRestoreThatWeighedNoCopyIsNotRemembered() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let real = fixture.directory.appendingPathComponent("Real", isDirectory: true)
        let linked = fixture.directory.appendingPathComponent("Models", isDirectory: true)
        try fixture.writeImported(to: real.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        do { _ = try await fixture.backupStore(checks, directory: linked).ensureInstalled(); XCTFail("A linked root is never restored into") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 0, "The root is refused before any copy is hashed")
        XCTAssertEqual(fixture.failedBackupRestores, [:], "A restore that weighed no copy proves nothing about it")

        // The real folder moves into place: inodes and times of the copy stay the same.
        try FileManager.default.removeItem(at: linked)
        try FileManager.default.moveItem(at: real, to: linked)
        let installed = try await fixture.backupStore(checks, directory: linked).ensureInstalled()
        XCTAssertEqual(installed.directory.lastPathComponent, fixture.importedDescriptor.id)
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(checks.values.count, 1, "The only copy of an imported model is restored")
    }

    func testSingleCompleteCopyThatDidNotMoveIsNotRemembered() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let target = fixture.directory.appendingPathComponent(fixture.importedDescriptor.id, isDirectory: true)
        // Another writer takes the target between the hash and the exclusive rename.
        let blocked = PichiGigaAMModelStore(
            directory: fixture.directory, downloadDescriptor: fixture.descriptor, importDescriptors: [fixture.importedDescriptor],
            preferences: fixture.preferences, environment: [:],
            isCompleteBackup: { _, _ in
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                return true
            }
        )
        do { _ = try await blocked.ensureInstalled(); XCTFail("The rename cannot replace an existing target") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores, [:], "A complete copy that did not move is not a failed restore")

        try FileManager.default.removeItem(at: target)
        let checks = MainThreadChecks()
        let installed = try await fixture.backupStore(checks).ensureInstalled()
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(checks.values.count, 1, "The next preparation hashes the copy again and restores it")
    }

    func testRememberedFailedRestoreIsPerModelFingerprint() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        let otherBytes = Data(repeating: 120, count: fixture.modelBytes.count)
        try otherBytes.write(to: backup.appendingPathComponent(fixture.importedDescriptor.modelFile))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("The copy does not match this model") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 1)
        XCTAssertEqual(fixture.failedBackupRestores.count, 1)

        // The same ID and files, pinned to the bytes the copy holds: the unchanged copy is weighed again.
        let revised = fixture.importedDescriptor(pinning: otherBytes)
        XCTAssertNotEqual(revised.fingerprint, fixture.importedDescriptor.fingerprint)
        let installed = try await fixture.backupStore(checks, importedDescriptor: revised).ensureInstalled()
        XCTAssertEqual(installed.descriptor, revised)
        try revised.verify(in: installed.directory)
        XCTAssertEqual(checks.values.count, 2, "A failure remembered for one fingerprint does not skip another")
    }

    func testBackupThatCouldNotBeReadIsNotRememberedAsFailedRestore() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        let model = backup.appendingPathComponent(fixture.importedDescriptor.modelFile)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: model.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: model.path) }
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        // The production check: the copy has the right size, but its bytes cannot be read.
        let store = PichiGigaAMModelStore(directory: fixture.directory, downloadDescriptor: fixture.descriptor,
                                         importDescriptors: [fixture.importedDescriptor], preferences: fixture.preferences,
                                         environment: [:])
        do { _ = try await store.ensureInstalled(); XCTFail("A copy that cannot be read is not restored") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores, [:], "A read error says nothing about the copy")
        XCTAssertThrowsError(try PichiGigaAMModelStore.backupHolds(fixture.importedDescriptor, in: backup))

        // A transient read error leaves the files as they were: the next preparation hashes and restores the copy.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: model.path)
        let failing = PichiGigaAMModelStore(directory: fixture.directory, downloadDescriptor: fixture.descriptor,
                                           importDescriptors: [fixture.importedDescriptor], preferences: fixture.preferences,
                                           environment: [:], isCompleteBackup: { _, _ in throw POSIXError(.EIO) })
        do { _ = try await failing.ensureInstalled(); XCTFail("A copy that cannot be read is not restored") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(fixture.failedBackupRestores, [:])
        let checks = MainThreadChecks()
        let installed = try await fixture.backupStore(checks).ensureInstalled()
        try installed.descriptor.verify(in: installed.directory)
        XCTAssertEqual(checks.values.count, 1)

        // A copy that is not this model is a verdict, and so is a missing file.
        let other = try fixture.writeImported(to: fixture.directory.appendingPathComponent("Other", isDirectory: true))
        XCTAssertTrue(try PichiGigaAMModelStore.backupHolds(fixture.importedDescriptor, in: other))
        try Data(repeating: 120, count: fixture.modelBytes.count).write(to: other.appendingPathComponent(fixture.importedDescriptor.modelFile))
        XCTAssertFalse(try PichiGigaAMModelStore.backupHolds(fixture.importedDescriptor, in: other))
        try FileManager.default.removeItem(at: other.appendingPathComponent(fixture.importedDescriptor.modelFile))
        XCTAssertFalse(try PichiGigaAMModelStore.backupHolds(fixture.importedDescriptor, in: other))
    }

    func testFailedRestoreRememberedUnderEarlierRulesIsWeighedAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.writeImported(to: fixture.directory.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true))
        try Data(repeating: 120, count: fixture.modelBytes.count).write(to: backup.appendingPathComponent(fixture.importedDescriptor.modelFile))
        fixture.preferences.set(fixture.importedDescriptor.id, forKey: "pichiGigaAMImportedModelID")
        let checks = MainThreadChecks()
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("A corrupt copy is never restored") }
        catch GigaAMError.missingModels {}
        let key = try XCTUnwrap(fixture.failedBackupRestores.keys.first)
        XCTAssertEqual(checks.values.count, 1)

        // The same copy, remembered as the first build that kept failed restores wrote it: fingerprint and file state only.
        let target = fixture.directory.appendingPathComponent(fixture.importedDescriptor.id, isDirectory: true)
        let state = try XCTUnwrap(PichiStagedModelDirectory.legacyBackupState(
            in: fixture.directory, prefix: ".backup-", to: target, files: fixture.importedDescriptor.artifacts.map(\.path)))
        fixture.preferences.set([key: "\(fixture.importedDescriptor.fingerprint)\n\(state)"], forKey: "pichiGigaAMFailedBackupRestores")
        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("A corrupt copy is never restored") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 2, "A failure remembered under other restore rules is not trusted")

        do { _ = try await fixture.backupStore(checks).ensureInstalled(); XCTFail("A corrupt copy is never restored") }
        catch GigaAMError.missingModels {}
        XCTAssertEqual(checks.values.count, 2, "The failure is remembered again under the current rules")
    }

    func testCorruptDownloadNeverPublishesModelFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store(modelOverride: Data(repeating: 120, count: fixture.modelBytes.count))
        do {
            _ = try await store.ensureInstalled()
            XCTFail("Corrupt model must fail before publication")
        } catch GigaAMError.checksumMismatch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
    }

    func testWrongSizeDownloadNeverPublishesModelFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        do {
            _ = try await fixture.store(modelOverride: Data("short".utf8)).ensureInstalled()
            XCTFail("Downloaded bytes must equal the registered artifact size")
        } catch GigaAMError.checksumMismatch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
    }

    func testHTTPErrorNeverPublishesModelFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        do {
            _ = try await fixture.store(statusCode: 403).ensureInstalled()
            XCTFail("HTTP error must not become an installed model")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
    }

    func testCancellationJoinsDownloaderAndRemovesIncompleteStage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = DownloadGate()
        let store = PichiGigaAMModelStore(directory: fixture.directory, downloadDescriptor: fixture.descriptor, preferences: fixture.preferences, environment: [:]) { _, _, _ in
            await gate.started()
            do {
                try await Task.sleep(for: .seconds(30))
                throw URLError(.unknown)
            } catch {
                await gate.ended()
                throw error
            }
        }
        let operation = Task { try await store.ensureInstalled() }
        await gate.waitUntilStarted()
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Cancelled installation must fail") }
        catch is CancellationError {}
        let didEnd = await gate.didEnd
        XCTAssertTrue(didEnd, "Cancellation must await the downloader before returning")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
    }

    func testSymlinkedDownloadDirectoryIsNeverWritten() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let alias = fixture.directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: alias) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
        let store = PichiGigaAMModelStore(directory: alias, downloadDescriptor: fixture.descriptor, preferences: fixture.preferences, environment: [:]) { _, _, _ in
            XCTFail("Unsafe model directory must fail before downloading")
            throw URLError(.unknown)
        }
        do { _ = try await store.ensureInstalled(); XCTFail("Symlinked destination must fail") }
        catch let error as PichiModelFolderLink { XCTAssertEqual(error.link.lastPathComponent, alias.lastPathComponent) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty)
    }

    /// A home folder kept on another disk, or behind any link above the model folder, still installs.
    func testModelFolderBehindALinkedAncestorInstalls() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let alias = fixture.directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: alias) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
        let store = fixture.store(at: alias.appendingPathComponent("Models", isDirectory: true))
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.descriptor)
        XCTAssertTrue(store.modelsExistOnDisk())
    }

    func testPublicDefaultIgnoresOldPrivateFilesAndLegacyDirectoryPreference() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let old = try fixture.writeImported(to: fixture.directory)
        fixture.preferences.set(old.path, forKey: "pichiGigaAMModelDirectory")
        let store = fixture.store()
        XCTAssertFalse(store.modelsExistOnDisk(), "Old private weights must not satisfy public-source readiness")
        XCTAssertFalse(store.usesImportedModelSource)
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.descriptor)
        XCTAssertEqual(try store.installedModelFingerprint(), fixture.descriptor.fingerprint)
        XCTAssertTrue(fixture.importedDescriptor.filesExist(in: old), "Changing defaults must retain private files")
    }

    func testVerifiedImportPersistsExplicitSelectionAndRestoringDefaultRetainsBothArtifacts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.directory.appendingPathComponent("import-source", isDirectory: true)
        try fixture.writeImported(to: source)
        let store = fixture.store()
        _ = try await store.ensureInstalled()
        try await store.importModel(from: source)
        let imported = try store.installedModel()
        XCTAssertTrue(store.usesImportedModelSource)
        XCTAssertEqual(imported.descriptor, fixture.importedDescriptor)
        XCTAssertEqual(imported.directory.lastPathComponent, fixture.importedDescriptor.id)
        XCTAssertEqual(try fixture.store().installedModelFingerprint(), fixture.importedDescriptor.fingerprint,
                       "Explicit import selection must survive a new provider/store")
        try await store.restoreDefaultModelSource()
        XCTAssertFalse(store.usesImportedModelSource)
        XCTAssertEqual(try fixture.store().installedModelFingerprint(), fixture.descriptor.fingerprint)
        XCTAssertTrue(fixture.importedDescriptor.filesExist(in: imported.directory))
        XCTAssertTrue(fixture.descriptor.filesExist(in: try store.installedModel().directory))
        let pinned = try store.installedModel(matchingFingerprint: fixture.importedDescriptor.fingerprint)
        XCTAssertEqual(pinned.directory, imported.directory, "Existing meetings must still locate their pinned import")
        let pinnedStore = PichiGigaAMModelStore(directory: imported.directory, downloadDescriptor: fixture.descriptor,
                                              importDescriptors: [fixture.importedDescriptor], preferences: fixture.preferences,
                                              environment: [:])
        XCTAssertEqual(try pinnedStore.installedModelFingerprint(), fixture.importedDescriptor.fingerprint)
    }

    func testFailedOrCancelledImportNeverSelectsPrivateArtifact() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.directory.appendingPathComponent("import-source", isDirectory: true)
        try fixture.writeImported(to: source)
        let store = fixture.store()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.importModel(from: source)
        }
        do { try await cancelled.value; XCTFail("Cancelled import must not commit selection") }
        catch is CancellationError {}
        XCTAssertFalse(store.usesImportedModelSource)
        try Data("corrupt".utf8).write(to: source.appendingPathComponent(fixture.importedDescriptor.modelFile))
        do { try await store.importModel(from: source); XCTFail("Import must verify full digests before selection") }
        catch GigaAMError.checksumMismatch {}
        XCTAssertFalse(store.usesImportedModelSource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(fixture.importedDescriptor.id).path))
    }

    func testMissingExplicitImportDoesNotSilentlyFallBackToPublicDownload() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.directory.appendingPathComponent("import-source", isDirectory: true)
        try fixture.writeImported(to: source)
        let store = fixture.store()
        try await store.importModel(from: source)
        try FileManager.default.removeItem(at: try store.installedModel().directory)
        XCTAssertFalse(store.modelsExistOnDisk())
        do { _ = try await store.ensureInstalled(); XCTFail("An explicit missing source must remain missing") }
        catch GigaAMError.missingModels {}
        XCTAssertTrue(store.usesImportedModelSource)
        try await store.restoreDefaultModelSource()
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.descriptor)
    }

    func testPublicPreparationFreezesArtifactWhileExplicitSelectionChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.directory.appendingPathComponent("import-source", isDirectory: true)
        try fixture.writeImported(to: source)
        let gate = DownloadGate()
        let store = fixture.store(downloadGate: gate)
        let operation = Task { try await store.ensureInstalled() }
        await gate.waitUntilStarted()
        do { try await store.importModel(from: source) }
        catch {
            await gate.open()
            _ = try? await operation.value
            throw error
        }
        await gate.open()
        let installed = try await operation.value
        XCTAssertEqual(installed.descriptor, fixture.descriptor, "The operation must return its captured public artifact")
        XCTAssertEqual(try store.installedModel().descriptor, fixture.importedDescriptor,
                       "A later source selection governs only subsequent operations")
        let pinned = try store.installedModel(matchingFingerprint: fixture.descriptor.fingerprint)
        XCTAssertEqual(pinned.directory, installed.directory)
    }

    func testEnvironmentOverrideIsExplicitAndReadOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = PichiGigaAMModelStore(downloadDescriptor: fixture.descriptor,
                                         importDescriptors: [fixture.importedDescriptor], preferences: fixture.preferences,
                                         environment: ["PICHI_GIGAAM_MODEL_DIR": fixture.directory.path]) { _, _, _ in
            XCTFail("External override must never receive downloaded weights")
            throw URLError(.unknown)
        }
        do { _ = try await store.ensureInstalled(); XCTFail("Empty external source must remain read-only") }
        catch GigaAMError.missingModels {}
        try fixture.writeImported(to: fixture.directory)
        let installed = try await store.ensureInstalled()
        XCTAssertEqual(installed.descriptor, fixture.importedDescriptor)
    }

    private struct Fixture: @unchecked Sendable {
        let directory: URL
        let descriptor: GigaAMModelDescriptor
        let importedDescriptor: GigaAMModelDescriptor
        let preferences: UserDefaults
        let preferencesSuite: String
        let modelBytes = Data("synthetic ONNX artifact fixture".utf8)
        let vocabularyBytes = Data("<unk> 0\n<blk> 1\n".utf8)

        init() throws {
            self.preferencesSuite = "GigaAMModelStoreTests.\(UUID().uuidString)"
            self.preferences = UserDefaults(suiteName: self.preferencesSuite)!
            self.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            self.descriptor = GigaAMModelDescriptor(
                id: "synthetic-download", modelFile: "model.onnx", modelSHA256: Self.hash(self.modelBytes),
                vocabularyFile: "vocab.txt", vocabularySHA256: Self.hash(self.vocabularyBytes), endOfUtteranceThreshold: nil,
                downloadBaseURL: URL(string: "https://fixture.invalid/pinned-revision/")!,
                modelByteCount: Int64(self.modelBytes.count), vocabularyByteCount: Int64(self.vocabularyBytes.count)
            )
            self.importedDescriptor = GigaAMModelDescriptor(
                id: "synthetic-import", modelFile: "local.fp16.onnx", modelSHA256: Self.hash(self.modelBytes),
                vocabularyFile: "local-vocab.txt", vocabularySHA256: Self.hash(self.vocabularyBytes), endOfUtteranceThreshold: 0.48
            )
        }

        @discardableResult
        func writeImported(to root: URL) throws -> URL {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try self.modelBytes.write(to: root.appendingPathComponent(self.importedDescriptor.modelFile))
            try self.vocabularyBytes.write(to: root.appendingPathComponent(self.importedDescriptor.vocabularyFile!))
            return root
        }

        func store(at directory: URL? = nil, modelOverride: Data? = nil, statusCode: Int = 200,
                   downloadGate: DownloadGate? = nil) -> PichiGigaAMModelStore {
            PichiGigaAMModelStore(directory: directory ?? self.directory, downloadDescriptor: self.descriptor,
                                 importDescriptors: [self.importedDescriptor], preferences: self.preferences, environment: [:]) { source, maximumBytes, progress in
                if let downloadGate { await downloadGate.started(); await downloadGate.waitUntilOpen() }
                let bytes = source.lastPathComponent == self.descriptor.modelFile ? modelOverride ?? self.modelBytes : self.vocabularyBytes
                let temporaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try bytes.write(to: temporaryURL)
                progress(Int64(bytes.count), maximumBytes)
                return (temporaryURL, HTTPURLResponse(url: source, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
        }

        /// The imported model's ID and files, pinned to other model bytes: another fingerprint.
        func importedDescriptor(pinning modelBytes: Data) -> GigaAMModelDescriptor {
            GigaAMModelDescriptor(
                id: self.importedDescriptor.id, modelFile: self.importedDescriptor.modelFile, modelSHA256: Self.hash(modelBytes),
                vocabularyFile: self.importedDescriptor.vocabularyFile, vocabularySHA256: Self.hash(self.vocabularyBytes),
                endOfUtteranceThreshold: 0.48
            )
        }

        /// A store that records every full backup check, as a new launch with these preferences would.
        func backupStore(_ checks: MainThreadChecks, directory: URL? = nil,
                         importedDescriptor: GigaAMModelDescriptor? = nil) -> PichiGigaAMModelStore {
            PichiGigaAMModelStore(directory: directory ?? self.directory, downloadDescriptor: self.descriptor,
                                 importDescriptors: [importedDescriptor ?? self.importedDescriptor], preferences: self.preferences,
                                 environment: [:],
                                 isCompleteBackup: { descriptor, folder in
                                     checks.record(Thread.isMainThread)
                                     return (try? descriptor.verify(in: folder)) != nil
                                 })
        }

        var failedBackupRestores: [String: String] {
            self.preferences.dictionary(forKey: "pichiGigaAMFailedBackupRestores") as? [String: String] ?? [:]
        }

        func remove() {
            try? FileManager.default.removeItem(at: self.directory)
            self.preferences.removePersistentDomain(forName: self.preferencesSuite)
        }
        private static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    }

    private final class MainThreadChecks: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Bool] = []
        func record(_ isMainThread: Bool) { self.lock.withLock { self.recorded.append(isMainThread) } }
        var values: [Bool] { self.lock.withLock { self.recorded } }
    }

    private actor DownloadGate {
        private var didStart = false
        private var isOpen = false
        private var openWaiter: CheckedContinuation<Void, Never>?
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var didEnd = false

        func started() {
            self.didStart = true
            self.waiter?.resume()
            self.waiter = nil
        }
        func waitUntilStarted() async {
            if self.didStart { return }
            await withCheckedContinuation { self.waiter = $0 }
        }
        func ended() { self.didEnd = true }
        func waitUntilOpen() async {
            if self.isOpen { return }
            await withCheckedContinuation { self.openWaiter = $0 }
        }
        func open() {
            self.isOpen = true
            self.openWaiter?.resume()
            self.openWaiter = nil
        }
    }
}
