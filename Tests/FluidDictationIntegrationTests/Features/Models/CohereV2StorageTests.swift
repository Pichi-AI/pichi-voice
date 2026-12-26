@testable import FluidVoice_Debug
import XCTest

/// Pichi: the FluidAudio library's own folder also holds FluidVoice's copies of the Cohere v2 models.
@MainActor
final class CohereV2StorageTests: XCTestCase {
    private let files = FileManager.default

    #if arch(arm64)
    func testAnInstalledModelIsFoundAndRemovedInTheFolderOfThisApp() async throws {
        let nano = CohereV2SpeechModelCatalog.nano
        let root = try XCTUnwrap(CohereV2SpeechModelCatalog.defaultModelsDirectory())
        XCTAssertEqual(root.standardizedFileURL, AppBrand.modelsDirectory.standardizedFileURL, "Every other model is kept here")
        let folder = nano.cacheDirectory(in: root)
        guard !self.files.fileExists(atPath: folder.path) else {
            return XCTFail("The test home already has this model, so the test would remove it")
        }
        defer { try? self.files.removeItem(at: folder) }
        try self.install(nano, at: folder)

        let probes = [SpeechModelInstallationSnapshot.Probe(modelID: nano.modelID, kind: .cohereV2(nano))]
        let installed = try await SpeechModelInstallationSnapshot.scan(probes)
        XCTAssertEqual(installed, [nano.modelID], "The models page looks where the model was installed")
        XCTAssertTrue(SettingsStore.SpeechModel.cohereV2Nano.isInstalled)

        try await CohereV2Provider(model: .cohereV2Nano).clearCache()
        XCTAssertFalse(self.files.fileExists(atPath: folder.path))
        let left = try await SpeechModelInstallationSnapshot.scan(probes)
        XCTAssertTrue(left.isEmpty)
    }
    #endif

    func testEveryProblemOfADownloadHasWordsOfItsOwn() {
        let problems: [PinnedSpeechArchiveDownloader.DownloadError] = [
            .invalidDescriptor, .invalidResponse, .checksumMismatch, .incompleteModel, .targetExists,
            .insufficientSpace(required: 2, available: 1), .capacityUnavailable,
        ]
        let english = PichiInterfaceLanguageOverride.run(.english) { problems.compactMap(\.errorDescription) }
        let russian = PichiInterfaceLanguageOverride.run(.russian) { problems.compactMap(\.errorDescription) }
        XCTAssertEqual(Set(english).count, problems.count)
        XCTAssertEqual(Set(russian).count, problems.count)
        XCTAssertEqual(russian.filter { $0.range(of: "[а-яё]", options: .regularExpression) == nil }, [], "Told in the language of the interface")
    }

    /// The finished download lies outside the folder that a stopped installation removes.
    func testADownloadCancelledAsItEndsLeavesNothingBehind() async throws {
        let root = self.files.temporaryDirectory.appendingPathComponent("CohereV2Cancelled-\(UUID().uuidString)", isDirectory: true)
        try self.files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? self.files.removeItem(at: root) }
        let archive = root.appendingPathComponent("ready.tar")
        do {
            _ = try await PinnedSpeechArchiveDownloader.ensurePresent(descriptor: CohereV2SpeechModelCatalog.nano, in: root, transport: { url, _ in
                try Data("archive".utf8).write(to: archive)
                withUnsafeCurrentTask { $0?.cancel() }
                return (archive, URLResponse(url: url, mimeType: nil, expectedContentLength: 7, textEncodingName: nil))
            })
            XCTFail("The download was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try self.files.contentsOfDirectory(atPath: root.path), [])
    }

    /// The files that make a Core ML export complete, without a model in them.
    private func install(_ model: CohereV2SpeechModelCatalog.Descriptor, at folder: URL) throws {
        let models = ["CohereEncoder.mlmodelc", "CohereTimingHeads.mlmodelc", "CohereCrossKV.mlmodelc", "CohereDecoderStep.mlmodelc"]
        for name in models {
            let weights = folder.appendingPathComponent("\(name)/weights", isDirectory: true)
            try self.files.createDirectory(at: weights, withIntermediateDirectories: true)
            for part in ["coremldata.bin", "metadata.json", "weights/weight.bin"] {
                try Data([1]).write(to: folder.appendingPathComponent("\(name)/\(part)"))
            }
        }
        for name in ["mel_filters.bin", "ctc_vocab.json", "tokenizer.json", "tokenizer_config.json"] {
            try Data("fixture".utf8).write(to: folder.appendingPathComponent(name))
        }
        let manifest: [String: Any] = [
            "size": model.variant.rawValue,
            "files": [
                "encoder": ["file": models[0]],
                "timing_heads": ["file": models[1]],
                "cross_kv": ["file": models[2]],
                "decoder_step": ["file": models[3]],
            ],
            "mel": ["filters": "mel_filters.bin"],
            "timing": ["ctc_vocab": "ctc_vocab.json"],
            "tokenizer": "tokenizer.json",
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("cohere_v2.json"))
    }
}
